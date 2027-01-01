#include "aggregate.h"

#include <stdlib.h>
#include <string.h>
#include <wchar.h>

typedef struct {
    uint64_t files;
    uint64_t total_size;
    uint64_t unknown_size;
} Sums;

typedef struct {
    Sums sums;
    AggRow key;
    AggRow *top_rows;
    size_t top_count;
    size_t top_capacity;
    uint64_t hash;
    size_t next;
} Group;

typedef struct {
    uint32_t group_by;
    uint32_t top;
    uint32_t rank;
} RowOrder;

typedef struct {
    uint32_t group_by;
} GroupOrder;

static const struct {
    uint32_t bit;
    const char *name;
} fields[] = {
    { GROUP_EXT, "extension" },
    { GROUP_DIR, "directory" },
    { GROUP_YEAR, "year" },
    { GROUP_SIZE, "size_bucket" },
    { GROUP_NAME_YEAR, "name_year" }
};

static bool fail(Error *err, const char *code, const char *message)
{
    if (err != NULL) {
        err->code = code;
        err->message = message;
        err->exit = 7;
    }
    return false;
}

static bool out_of_memory(Error *err)
{
    return fail(err, "OUT_OF_MEMORY", "Out of memory");
}

static bool overflow(Error *err, const char *message)
{
    return fail(err, "AGGREGATE_OVERFLOW", message);
}

static bool add_u64(uint64_t *value, uint64_t amount)
{
    if (*value > UINT64_MAX - amount)
        return false;
    *value += amount;
    return true;
}

static bool add_file(Sums *sums, const AggRow *row, Error *err)
{
    if (!add_u64(&sums->files, 1))
        return overflow(err, "aggregate count overflow");
    if (row->size == UINT64_MAX) {
        if (!add_u64(&sums->unknown_size, 1))
            return overflow(err, "aggregate count overflow");
    } else if (!add_u64(&sums->total_size, row->size)) {
        return overflow(err, "aggregate total size overflow");
    }
    return true;
}

static int compare_utf16(const wchar_t *left, const wchar_t *right)
{
    if (left == NULL)
        left = L"";
    if (right == NULL)
        right = L"";
    while (*left != L'\0' && *left == *right) {
        ++left;
        ++right;
    }
    uint16_t a = (uint16_t)*left;
    uint16_t b = (uint16_t)*right;
    return (a > b) - (a < b);
}

static int compare_keys(const AggRow *left, const AggRow *right, uint32_t group_by)
{
    int order;

    if ((group_by & GROUP_EXT) != 0 &&
        (order = compare_utf16(left->extension, right->extension)) != 0)
        return order;
    if ((group_by & GROUP_DIR) != 0 &&
        (order = compare_utf16(left->directory, right->directory)) != 0)
        return order;
    if ((group_by & GROUP_YEAR) != 0 && left->year != right->year)
        return left->year < right->year ? -1 : 1;
    if ((group_by & GROUP_SIZE) != 0) {
        const char *a = left->bucket != NULL ? left->bucket : "";
        const char *b = right->bucket != NULL ? right->bucket : "";
        order = strcmp(a, b);
        if (order != 0)
            return order < 0 ? -1 : 1;
    }
    if ((group_by & GROUP_NAME_YEAR) != 0 &&
        left->name_year != right->name_year)
        return left->name_year < right->name_year ? -1 : 1;
    return 0;
}

static bool has_rank(const AggRow *row, uint32_t rank)
{
    if (rank == RANK_LARGEST || rank == RANK_SMALLEST)
        return row->size != UINT64_MAX;
    return row->modified != UINT64_MAX;
}

static int compare_rank(const AggRow *left, const AggRow *right, uint32_t rank)
{
    bool left_has = has_rank(left, rank);
    bool right_has = has_rank(right, rank);
    uint64_t a, b;
    bool descending;

    if (left_has != right_has)
        return left_has ? -1 : 1;
    if (!left_has)
        return 0;

    if (rank == RANK_LARGEST || rank == RANK_SMALLEST) {
        a = left->size;
        b = right->size;
    } else {
        a = left->modified;
        b = right->modified;
    }
    descending = rank == RANK_LARGEST || rank == RANK_LATEST;
    if (a != b) {
        if (descending)
            return a > b ? -1 : 1;
        return a < b ? -1 : 1;
    }
    return compare_utf16(left->path, right->path);
}

static int compare_rows(const RowOrder *order, const AggRow *left, const AggRow *right)
{
    int result;

    if (order->group_by != 0) {
        result = compare_keys(left, right, order->group_by);
        if (result != 0)
            return result;
    }
    if (order->top != 0)
        return compare_rank(left, right, order->rank);
    return 0;
}

static void swap_rows(AggRow *left, AggRow *right)
{
    AggRow temp = *left;
    *left = *right;
    *right = temp;
}

static void sift_rows(AggRow *rows, size_t root, size_t end, const RowOrder *order)
{
    for (;;) {
        size_t child;

        if (end == 0 || root > (end - 1) / 2)
            return;
        child = root * 2 + 1;
        if (child < end && compare_rows(order, &rows[child], &rows[child + 1]) < 0)
            ++child;
        if (compare_rows(order, &rows[root], &rows[child]) >= 0)
            return;
        swap_rows(&rows[root], &rows[child]);
        root = child;
    }
}

static void sort_rows(AggRow *rows, size_t count, const RowOrder *order)
{
    size_t start;

    if (count < 2)
        return;
    for (start = count / 2; start > 0; --start)
        sift_rows(rows, start - 1, count - 1, order);
    for (size_t end = count - 1; end > 0; --end) {
        swap_rows(&rows[0], &rows[end]);
        sift_rows(rows, 0, end - 1, order);
    }
}

static void release_extension(AggRow *row)
{
    if (!row->extension_borrowed)
        free(row->extension);
    row->extension = NULL;
    row->extension_borrowed = false;
}

/* Give a borrowed extension its own storage before it outlives the scratch. */
static bool own_extension(AggRow *row, Error *err)
{
    size_t length;
    wchar_t *copy;

    if (!row->extension_borrowed)
        return true;
    length = row->extension != NULL ? wcslen(row->extension) : 0;
    if (length > SIZE_MAX / sizeof(*copy) - 1)
        return overflow(err, "aggregate key allocation overflow");
    copy = (wchar_t *)malloc((length + 1) * sizeof(*copy));
    if (copy == NULL)
        return out_of_memory(err);
    if (length != 0)
        memcpy(copy, row->extension, length * sizeof(*copy));
    copy[length] = L'\0';
    row->extension = copy;
    row->extension_borrowed = false;
    return true;
}

static bool retain_candidate(Group *group, AggRow *row,
                             const RowOrder *order, uint32_t top, Error *err)
{
    if (top == 0 || !has_rank(row, order->rank)) {
        free_row(row);
        return true;
    }
    free(row->directory);
    row->directory = NULL;
    release_extension(row);
    row->bucket = NULL;
    if (group->top_count < (size_t)top) {
        if (group->top_count == group->top_capacity) {
            size_t capacity;
            AggRow *grown;

            if (group->top_capacity == 0) {
                capacity = 1;
            } else {
                if (group->top_capacity > SIZE_MAX / 2)
                    return overflow(err,
                                    "aggregate group allocation overflow");
                capacity = group->top_capacity * 2;
            }
            if (capacity > (size_t)top)
                capacity = (size_t)top;
            if (capacity > SIZE_MAX / sizeof(*group->top_rows))
                return overflow(err, "aggregate group allocation overflow");
            grown = (AggRow *)realloc(group->top_rows,
                                      capacity * sizeof(*grown));
            if (grown == NULL)
                return out_of_memory(err);
            group->top_rows = grown;
            group->top_capacity = capacity;
        }
        if (!own_path(row, err))
            return false;
        group->top_rows[group->top_count++] = *row;
        memset(row, 0, sizeof(*row));
        if (group->top_count == (size_t)top) {
            for (size_t start = group->top_count / 2; start > 0; --start)
                sift_rows(group->top_rows, start - 1,
                          group->top_count - 1, order);
        }
        return true;
    }
    if (compare_rows(order, row, &group->top_rows[0]) < 0) {
        if (!own_path(row, err))
            return false;
        free_row(&group->top_rows[0]);
        group->top_rows[0] = *row;
        memset(row, 0, sizeof(*row));
        sift_rows(group->top_rows, 0, group->top_count - 1, order);
    } else {
        free_row(row);
    }
    return true;
}

static uint64_t hash_u64(uint64_t hash, uint64_t value)
{
    for (unsigned shift = 0; shift < 64; shift += 8) {
        hash ^= (unsigned char)(value >> shift);
        hash *= UINT64_C(1099511628211);
    }
    return hash;
}

static uint64_t hash_utf16(uint64_t hash, const wchar_t *text)
{
    if (text == NULL)
        text = L"";
    while (*text != L'\0') {
        hash ^= (uint16_t)*text;
        hash *= UINT64_C(1099511628211);
        ++text;
    }
    hash ^= UINT64_C(0x10000);
    return hash * UINT64_C(1099511628211);
}

static uint64_t hash_cstr(uint64_t hash, const char *text)
{
    if (text == NULL)
        text = "";
    while (*text != '\0') {
        hash ^= (unsigned char)*text++;
        hash *= UINT64_C(1099511628211);
    }
    hash ^= UINT64_C(0x100);
    return hash * UINT64_C(1099511628211);
}

static uint64_t hash_key(const AggRow *row, uint32_t group_by)
{
    uint64_t hash = UINT64_C(14695981039346656037);

    if ((group_by & GROUP_EXT) != 0)
        hash = hash_utf16(hash, row->extension);
    if ((group_by & GROUP_DIR) != 0)
        hash = hash_utf16(hash, row->directory);
    if ((group_by & GROUP_YEAR) != 0)
        hash = hash_u64(hash, row->year);
    if ((group_by & GROUP_SIZE) != 0)
        hash = hash_cstr(hash, row->bucket);
    if ((group_by & GROUP_NAME_YEAR) != 0)
        hash = hash_u64(hash, row->name_year);
    return hash;
}

static bool reserve_group(Group **groups, size_t *capacity, size_t count,
                          Error *err)
{
    size_t new_capacity;
    Group *grown;

    if (count < *capacity)
        return true;
    if (*capacity == 0) {
        new_capacity = 8;
    } else {
        if (*capacity > SIZE_MAX / 2)
            return overflow(err, "aggregate group allocation overflow");
        new_capacity = *capacity * 2;
    }
    if (new_capacity > SIZE_MAX / sizeof(**groups))
        return overflow(err, "aggregate group allocation overflow");
    grown = (Group *)realloc(*groups, new_capacity * sizeof(*grown));
    if (grown == NULL)
        return out_of_memory(err);
    *groups = grown;
    *capacity = new_capacity;
    return true;
}

static bool resize_buckets(size_t **buckets, size_t *bucket_count,
                           Group *groups, size_t group_count, Error *err)
{
    size_t new_count;
    size_t *grown;

    if (*bucket_count == 0) {
        new_count = 16;
    } else {
        if (*bucket_count > SIZE_MAX / 2)
            return overflow(err, "aggregate hash allocation overflow");
        new_count = *bucket_count * 2;
    }
    if (new_count > SIZE_MAX / sizeof(*grown))
        return overflow(err, "aggregate hash allocation overflow");
    grown = (size_t *)calloc(new_count, sizeof(*grown));
    if (grown == NULL)
        return out_of_memory(err);
    for (size_t index = 0; index < group_count; ++index) {
        size_t bucket = (size_t)(groups[index].hash &
                                 (uint64_t)(new_count - 1));

        groups[index].next = grown[bucket];
        grown[bucket] = index + 1;
    }
    free(*buckets);
    *buckets = grown;
    *bucket_count = new_count;
    return true;
}

static void capture_group_key(Group *group, AggRow *row)
{
    group->key = *row;
    group->key.path = NULL;
    group->key.borrowed_path_length = 0;
    group->key.size = UINT64_MAX;
    group->key.modified = UINT64_MAX;
    row->directory = NULL;
    row->extension = NULL;
    row->bucket = NULL;
}

static int compare_groups(const GroupOrder *order,
                          const Group *left, const Group *right)
{
    if (left->sums.files != right->sums.files)
        return left->sums.files > right->sums.files ? -1 : 1;
    return compare_keys(&left->key, &right->key, order->group_by);
}

static void swap_groups(Group *left, Group *right)
{
    Group temp = *left;
    *left = *right;
    *right = temp;
}

static void sift_groups(Group *groups, size_t root, size_t end,
                        const GroupOrder *order)
{
    for (;;) {
        size_t child;

        if (end == 0 || root > (end - 1) / 2)
            return;
        child = root * 2 + 1;
        if (child < end &&
            compare_groups(order, &groups[child], &groups[child + 1]) < 0)
            ++child;
        if (compare_groups(order, &groups[root], &groups[child]) >= 0)
            return;
        swap_groups(&groups[root], &groups[child]);
        root = child;
    }
}

static void drain_groups(Group *groups, size_t count,
                         const GroupOrder *order)
{
    for (size_t end = count - 1; end > 0; --end) {
        swap_groups(&groups[0], &groups[end]);
        sift_groups(groups, 0, end - 1, order);
    }
}

static void sort_groups(Group *groups, size_t count, const GroupOrder *order)
{
    size_t start;

    if (count < 2)
        return;
    for (start = count / 2; start > 0; --start)
        sift_groups(groups, start - 1, count - 1, order);
    drain_groups(groups, count, order);
}

static void select_groups(Group *groups, size_t count, size_t keep,
                          const GroupOrder *order)
{
    size_t start;

    for (start = keep / 2; start > 0; --start)
        sift_groups(groups, start - 1, keep - 1, order);
    for (size_t index = keep; index < count; ++index) {
        if (compare_groups(order, &groups[index], &groups[0]) < 0) {
            swap_groups(&groups[index], &groups[0]);
            sift_groups(groups, 0, keep - 1, order);
        }
    }
    drain_groups(groups, keep, order);
}

static bool add_top(yyjson_mut_doc *doc, yyjson_mut_val *top_array,
                    const AggRow *rows, size_t count,
                    uint32_t rank, uint32_t top, Error *err)
{
    uint32_t added = 0;

    for (size_t index = 0; index < count && added < top; ++index) {
        yyjson_mut_val *item;

        if (!has_rank(&rows[index], rank))
            continue;
        item = row_item(doc, &rows[index]);
        if (item == NULL)
            return out_of_memory(err);
        if (!yyjson_mut_arr_add_val(top_array, item))
            return out_of_memory(err);
        ++added;
    }
    return true;
}

static bool add_group_key(yyjson_mut_doc *doc, yyjson_mut_val *key,
                          const AggRow *row, uint32_t group_by, Error *err)
{
    for (size_t index = 0; index < sizeof(fields) / sizeof(fields[0]); ++index) {
        yyjson_mut_val *value;

        if ((group_by & fields[index].bit) == 0)
            continue;
        value = row_key(doc, row, fields[index].bit);
        if (value == NULL)
            return out_of_memory(err);
        if (!yyjson_mut_obj_add_val(doc, key, fields[index].name, value))
            return out_of_memory(err);
    }
    return true;
}

static bool add_group(yyjson_mut_doc *doc, yyjson_mut_val *groups_array,
                      const Group *group,
                      uint32_t group_by, uint32_t top, uint32_t rank, Error *err)
{
    yyjson_mut_val *object = yyjson_mut_obj(doc);
    yyjson_mut_val *key = yyjson_mut_obj(doc);
    yyjson_mut_val *items = yyjson_mut_arr(doc);

    if (object == NULL || key == NULL || items == NULL)
        return out_of_memory(err);
    if (!add_group_key(doc, key, &group->key, group_by, err))
        return false;
    if (!yyjson_mut_obj_add_val(doc, object, "key", key) ||
        !yyjson_mut_obj_add_uint(doc, object, "files", group->sums.files) ||
        !yyjson_mut_obj_add_uint(doc, object, "total_size_bytes",
                                 group->sums.total_size) ||
        !yyjson_mut_obj_add_uint(doc, object, "unknown_size",
                                 group->sums.unknown_size))
        return out_of_memory(err);
    if (top != 0 &&
        !add_top(doc, items, group->top_rows, group->top_count,
                 rank, top, err))
        return false;
    if (!yyjson_mut_obj_add_val(doc, object, "top", items) ||
        !yyjson_mut_arr_add_val(groups_array, object))
        return out_of_memory(err);
    return true;
}

static bool add_complete(yyjson_mut_doc *doc, yyjson_mut_val *root,
                         uint64_t matched, uint64_t scanned, Error *err)
{
    if (!yyjson_mut_obj_add_bool(doc, root, "complete", matched == scanned))
        return out_of_memory(err);
    if (matched != scanned &&
        (!yyjson_mut_obj_add_uint(doc, root, "matched", matched) ||
         !yyjson_mut_obj_add_uint(doc, root, "scanned", scanned)))
        return out_of_memory(err);
    return true;
}

static bool add_compact_columns(yyjson_mut_doc *doc, yyjson_mut_val *columns,
                                uint32_t group_by, uint32_t intent, Error *err)
{
    for (size_t index = 0; index < sizeof(fields) / sizeof(fields[0]); ++index) {
        if ((group_by & fields[index].bit) != 0 &&
            !yyjson_mut_arr_add_strcpy(doc, columns, fields[index].name))
            return out_of_memory(err);
    }
    if (!yyjson_mut_arr_add_strcpy(doc, columns, "files"))
        return out_of_memory(err);
    if (intent == INTENT_SIZES &&
        (!yyjson_mut_arr_add_strcpy(doc, columns, "total_size_bytes") ||
         !yyjson_mut_arr_add_strcpy(doc, columns, "unknown_size")))
        return out_of_memory(err);
    if (intent == INTENT_TOP &&
        !yyjson_mut_arr_add_strcpy(doc, columns, "paths"))
        return out_of_memory(err);
    return true;
}

static bool add_compact_paths(yyjson_mut_doc *doc, yyjson_mut_val *paths,
                              const AggRow *rows, size_t count,
                              uint32_t rank, uint32_t top, Error *err)
{
    uint32_t added = 0;

    for (size_t index = 0; index < count && added < top; ++index) {
        yyjson_mut_val *path;

        if (!has_rank(&rows[index], rank))
            continue;
        path = row_path(doc, &rows[index]);
        if (path == NULL || !yyjson_mut_arr_add_val(paths, path))
            return out_of_memory(err);
        ++added;
    }
    return true;
}

static bool add_compact_rows(yyjson_mut_doc *doc, yyjson_mut_val *root,
                             const Group *groups,
                             size_t group_count, uint32_t group_limit,
                             uint32_t group_by, uint32_t intent,
                             uint32_t rank, uint32_t top, Error *err)
{
    yyjson_mut_val *columns = yyjson_mut_arr(doc);
    yyjson_mut_val *rows_array = yyjson_mut_arr(doc);
    size_t shown = group_count > group_limit
                 ? (size_t)group_limit : group_count;

    if (columns == NULL || rows_array == NULL)
        return out_of_memory(err);
    if (!add_compact_columns(doc, columns, group_by, intent, err))
        return false;
    for (size_t index = 0; index < shown; ++index) {
        const Group *group = &groups[index];
        yyjson_mut_val *item = yyjson_mut_arr(doc);

        if (item == NULL)
            return out_of_memory(err);
        for (size_t field = 0; field < sizeof(fields) / sizeof(fields[0]); ++field) {
            yyjson_mut_val *value;

            if ((group_by & fields[field].bit) == 0)
                continue;
            value = row_key(doc, &group->key, fields[field].bit);
            if (value == NULL || !yyjson_mut_arr_add_val(item, value))
                return out_of_memory(err);
        }
        if (!yyjson_mut_arr_add_uint(doc, item, group->sums.files))
            return out_of_memory(err);
        if (intent == INTENT_SIZES &&
            (!yyjson_mut_arr_add_uint(doc, item, group->sums.total_size) ||
             !yyjson_mut_arr_add_uint(doc, item, group->sums.unknown_size)))
            return out_of_memory(err);
        if (intent == INTENT_TOP) {
            yyjson_mut_val *paths = yyjson_mut_arr(doc);

            if (paths == NULL)
                return out_of_memory(err);
            if (!add_compact_paths(doc, paths, group->top_rows,
                                   group->top_count,
                                   rank, top, err))
                return false;
            if (!yyjson_mut_arr_add_val(item, paths))
                return out_of_memory(err);
        }
        if (!yyjson_mut_arr_add_val(rows_array, item))
            return out_of_memory(err);
    }
    if (!yyjson_mut_obj_add_uint(doc, root, "group_count", group_count) ||
        !yyjson_mut_obj_add_bool(doc, root, "groups_truncated",
                                 group_count > (size_t)group_limit) ||
        !yyjson_mut_obj_add_val(doc, root, "columns", columns) ||
        !yyjson_mut_obj_add_val(doc, root, "rows", rows_array))
        return out_of_memory(err);
    return true;
}

static yyjson_mut_val *compact_result(const Request *req, yyjson_mut_doc *doc,
                                      const AggRow *rows, size_t row_count,
                                      const Group *groups, size_t group_count,
                                      uint64_t matched, uint64_t scanned,
                                      uint64_t folders, const Sums *totals,
                                      Error *err)
{
    yyjson_mut_val *root = yyjson_mut_obj(doc);

    if (root == NULL) {
        out_of_memory(err);
        return NULL;
    }
    if (!add_complete(doc, root, matched, scanned, err))
        return NULL;
    if (req->intent == INTENT_SUMMARY) {
        if (!yyjson_mut_obj_add_uint(doc, root, "files", totals->files) ||
            !yyjson_mut_obj_add_uint(doc, root, "folders", folders) ||
            !yyjson_mut_obj_add_uint(doc, root, "total_size_bytes",
                                     totals->total_size) ||
            !yyjson_mut_obj_add_uint(doc, root, "unknown_size",
                                     totals->unknown_size)) {
            out_of_memory(err);
            return NULL;
        }
        return root;
    }
    if (req->intent == INTENT_TOP && req->group_by == 0) {
        yyjson_mut_val *paths = yyjson_mut_arr(doc);

        if (paths == NULL) {
            out_of_memory(err);
            return NULL;
        }
        if (!add_compact_paths(doc, paths, rows, row_count,
                               req->rank, req->top, err))
            return NULL;
        if (!yyjson_mut_obj_add_val(doc, root, "paths", paths)) {
            out_of_memory(err);
            return NULL;
        }
        return root;
    }
    if (!add_compact_rows(doc, root, groups, group_count,
                          req->group_limit, req->group_by, req->intent,
                          req->rank, req->top, err))
        return NULL;
    return root;
}

bool aggregate_results(const Request *req, const EVERYTHING3_RESULT_LIST *results,
                       yyjson_mut_doc *doc, Error *err)
{
    const uint32_t all_groups = GROUP_EXT | GROUP_DIR | GROUP_YEAR | GROUP_SIZE |
                                GROUP_NAME_YEAR;
    EVERYTHING3_SIZE_T matched_size, scanned_size, index;
    uint64_t matched, scanned, folders = 0;
    Sums totals = {0};
    AggRow *rows = NULL;
    size_t row_count = 0;
    Group *groups = NULL;
    size_t group_count = 0;
    size_t group_capacity = 0;
    size_t *buckets = NULL;
    size_t bucket_count = 0;
    bool global_top;
    RowOrder order;
    yyjson_mut_val *root = NULL;
    yyjson_mut_val *groups_array = NULL;
    yyjson_mut_val *top_array = NULL;
    bool compact;
    bool ok = false;
    bool name_year_filter;

    if (req == NULL || results == NULL || doc == NULL)
        return fail(err, "INVALID_ARGUMENT", "invalid aggregate request");
    name_year_filter = has_year_filter(req);
    compact = req->intent == INTENT_SUMMARY || req->intent == INTENT_GROUPS ||
              req->intent == INTENT_SIZES || req->intent == INTENT_TOP;
    if ((!compact && req->intent != INTENT_NONE) ||
        (req->intent == INTENT_SUMMARY &&
         (req->group_by != 0 || req->top != 0)) ||
        ((req->intent == INTENT_GROUPS || req->intent == INTENT_SIZES) &&
         (req->group_by == 0 || req->top != 0)) ||
        (req->intent == INTENT_TOP && req->top == 0) ||
        (req->group_by & ~all_groups) != 0 || req->top > 50 ||
        req->rank > RANK_OLDEST ||
        (req->group_by != 0 &&
         (req->group_limit < 1 || req->group_limit > 1000)) ||
        (req->name_year != 0 &&
         (req->name_year < 1900 || req->name_year > 2099)) ||
        (req->name_year != 0 && req->name_year_missing)) {
        return fail(err, "INVALID_ARGUMENT", "invalid aggregate request");
    }

    matched_size = Everything3_GetResultListCount(results);
    scanned_size = Everything3_GetResultListViewportCount(results);
    if (scanned_size > matched_size)
        return fail(err, "EVERYTHING_IPC_ERROR", "invalid result list viewport");
    matched = (uint64_t)matched_size;
    scanned = (uint64_t)scanned_size;

    global_top = req->group_by == 0 && req->top != 0;
    if (global_top && scanned_size != 0) {
        size_t row_capacity = (size_t)req->top;

        if (row_capacity > SIZE_MAX / sizeof(*rows))
            return overflow(err, "aggregate row allocation overflow");
        rows = (AggRow *)calloc(row_capacity, sizeof(*rows));
        if (rows == NULL)
            return out_of_memory(err);
    }
    order = (RowOrder){ 0, req->top, req->rank };

    AggScratch scratch;

    for (index = 0; index < scanned_size; ++index) {
        AggRow row = {0};

        if (Everything3_IsFolderResult(results, index)) {
            if (name_year_filter)
                continue;
            if (!add_u64(&folders, 1)) {
                fail(err, "AGGREGATE_OVERFLOW", "aggregate count overflow");
                goto done;
            }
            continue;
        }
        if (!load_row_scratch(&row, results, index, req, &scratch, err)) {
            free_row(&row);
            if (err != NULL) {
                if (err->code == NULL)
                    err->code = "AGGREGATION_FAILED";
                if (err->message == NULL)
                    err->message = "failed to load result row";
                err->exit = 7;
            }
            goto done;
        }
        if (name_year_filter &&
            !matches_year(req, row.name_year)) {
            free_row(&row);
            continue;
        }
        if (!add_file(&totals, &row, err)) {
            free_row(&row);
            goto done;
        }
        if (req->group_by != 0) {
            uint64_t hash = hash_key(&row, req->group_by);
            Group *group = NULL;

            if (bucket_count != 0) {
                size_t bucket = (size_t)(hash &
                                         (uint64_t)(bucket_count - 1));

                for (size_t slot = buckets[bucket]; slot != 0;
                     slot = groups[slot - 1].next) {
                    Group *found = &groups[slot - 1];

                    if (found->hash == hash &&
                        compare_keys(&found->key, &row,
                                     req->group_by) == 0) {
                        group = found;
                        break;
                    }
                }
            }
            if (group != NULL) {
                if (!add_file(&group->sums, &row, err)) {
                    free_row(&row);
                    goto done;
                }
                if (!retain_candidate(group, &row, &order,
                                      req->top, err)) {
                    free_row(&row);
                    goto done;
                }
                continue;
            }
            if (!reserve_group(&groups, &group_capacity,
                               group_count, err)) {
                free_row(&row);
                goto done;
            }
            if (bucket_count == 0 || group_count >= bucket_count) {
                if (!resize_buckets(&buckets, &bucket_count,
                                    groups, group_count, err)) {
                    free_row(&row);
                    goto done;
                }
            }
            group = &groups[group_count];
            memset(group, 0, sizeof(*group));
            if (!add_file(&group->sums, &row, err)) {
                free_row(&row);
                goto done;
            }
            if (!own_extension(&row, err)) {
                free_row(&row);
                goto done;
            }
            size_t bucket = (size_t)(hash & (uint64_t)(bucket_count - 1));

            /* Publish only after the key owns its text and sums succeeded. */
            capture_group_key(group, &row);
            group->hash = hash;
            group->next = buckets[bucket];
            buckets[bucket] = group_count + 1;
            ++group_count;
            if (!retain_candidate(group, &row, &order, req->top, err)) {
                free_row(&row);
                goto done;
            }
            continue;
        }
        if (global_top) {
            if (!has_rank(&row, req->rank)) {
                free_row(&row);
            } else if (row_count < (size_t)req->top) {
                if (!own_path(&row, err)) {
                    free_row(&row);
                    goto done;
                }
                rows[row_count++] = row;
                if (row_count == (size_t)req->top) {
                    for (size_t start = row_count / 2; start > 0; --start)
                        sift_rows(rows, start - 1, row_count - 1, &order);
                }
            } else if (compare_rows(&order, &row, &rows[0]) < 0) {
                if (!own_path(&row, err)) {
                    free_row(&row);
                    goto done;
                }
                free_row(&rows[0]);
                rows[0] = row;
                sift_rows(rows, 0, row_count - 1, &order);
            } else {
                free_row(&row);
            }
        } else {
            free_row(&row);
        }
    }

    if (name_year_filter) {
        matched = totals.files;
        scanned = totals.files;
    }
    if (global_top && row_count > 1)
        sort_rows(rows, row_count, &order);
    if (req->group_by != 0) {
        size_t keep = (size_t)req->group_limit;

        if (group_count > 1) {
            GroupOrder group_order = { req->group_by };

            if (keep < group_count && keep <= group_count / 2)
                select_groups(groups, group_count, keep, &group_order);
            else
                sort_groups(groups, group_count, &group_order);
        }
        size_t shown = group_count > req->group_limit
                     ? keep : group_count;

        for (size_t group = 0; group < shown; ++group) {
            if (groups[group].top_count > 1)
                sort_rows(groups[group].top_rows,
                          groups[group].top_count, &order);
        }
    }

    if (compact) {
        root = compact_result(req, doc, rows, row_count, groups, group_count,
                              matched, scanned, folders, &totals, err);
        if (root == NULL)
            goto done;
        ok = true;
        goto done;
    }

    root = yyjson_mut_obj(doc);
    groups_array = yyjson_mut_arr(doc);
    top_array = yyjson_mut_arr(doc);
    if (root == NULL || groups_array == NULL || top_array == NULL) {
        out_of_memory(err);
        goto done;
    }

    if (req->group_by == 0) {
        if (req->top != 0 && row_count != 0 &&
            !add_top(doc, top_array, rows, row_count,
                     req->rank, req->top, err))
            goto done;
    } else {
        size_t shown = group_count > req->group_limit
                     ? (size_t)req->group_limit : group_count;

        for (size_t group = 0; group < shown; ++group) {
            if (!add_group(doc, groups_array, &groups[group],
                           req->group_by, req->top, req->rank, err))
                goto done;
        }
    }

    if (!yyjson_mut_obj_add_uint(doc, root, "matched", matched) ||
        !yyjson_mut_obj_add_uint(doc, root, "scanned", scanned) ||
        !yyjson_mut_obj_add_bool(doc, root, "complete", matched == scanned) ||
        !yyjson_mut_obj_add_uint(doc, root, "files", totals.files) ||
        !yyjson_mut_obj_add_uint(doc, root, "folders", folders) ||
        !yyjson_mut_obj_add_uint(doc, root, "total_size_bytes", totals.total_size) ||
        !yyjson_mut_obj_add_uint(doc, root, "unknown_size", totals.unknown_size) ||
        !yyjson_mut_obj_add_uint(doc, root, "group_count",
                                 req->group_by != 0 ? (uint64_t)group_count : 0) ||
        !yyjson_mut_obj_add_bool(doc, root, "groups_truncated",
                                 req->group_by != 0 &&
                                 group_count > (size_t)req->group_limit) ||
        !yyjson_mut_obj_add_val(doc, root, "groups", groups_array) ||
        !yyjson_mut_obj_add_val(doc, root, "top", top_array)) {
        out_of_memory(err);
        goto done;
    }

    ok = true;

done:
    if (rows != NULL) {
        for (size_t index = 0; index < row_count; ++index)
            free_row(&rows[index]);
        free(rows);
    }
    if (groups != NULL) {
        for (size_t group = 0; group < group_count; ++group) {
            free_row(&groups[group].key);
            for (size_t item = 0; item < groups[group].top_count; ++item)
                free_row(&groups[group].top_rows[item]);
            free(groups[group].top_rows);
        }
        free(groups);
    }
    free(buckets);
    if (ok) {
        yyjson_mut_doc_set_root(doc, root);
        return true;
    }
    return false;
}
