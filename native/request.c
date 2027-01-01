#include "pathlilt.h"
#include <limits.h>
#include <stdlib.h>
#include <string.h>
enum {
    F_QUERY = 1u, F_SORT = 2u, F_DESC = 4u, F_LIMIT = 8u, F_OFFSET = 16u,
    F_META = 32u, F_COUNT = 64u, F_AGGREGATE = 128u, F_GROUP_BY = 256u,
    F_TOP = 512u, F_RANK = 1024u, F_GROUP_LIMIT = 2048u, F_SCAN_LIMIT = 4096u,
    F_INTENT = 8192u, F_MAX_BYTES = 16384u, F_NAME_YEAR = 32768u,
    F_NAME_YEAR_MISSING = 65536u, F_NAME_YEAR_IN = 131072u,
    F_NAME_YEAR_NOT_IN = 262144u, F_FIELDS = 524288u,
    F_YEAR_FILTERS = F_NAME_YEAR | F_NAME_YEAR_MISSING |
                     F_NAME_YEAR_IN | F_NAME_YEAR_NOT_IN
};
enum {
    F_LEGACY_OPTIONS = F_SORT | F_DESC | F_LIMIT | F_OFFSET | F_META | F_COUNT,
    F_AGGREGATE_OPTIONS = F_GROUP_BY | F_TOP | F_RANK | F_GROUP_LIMIT | F_SCAN_LIMIT
};
enum { SORT_NAME = 0, SORT_PATH = 1, SORT_SIZE = 2, SORT_EXTENSION = 3, SORT_MODIFIED = 5, SORT_CREATED = 6 };
static bool fail(Error *err, const char *message)
{
    if (err != NULL) {
        err->code = "INVALID_ARGUMENT";
        err->message = message;
        err->exit = 3;
    }
    return false;
}

/* Match exact byte slices, including any embedded NUL, before the JSON
   input is freed. Only the validated column IDs survive parsing. */
static bool parse_fields(yyjson_val *value, Request *req, Error *err)
{
    const char *start = yyjson_get_str(value);
    if (!start) return fail(err, "fields must be a comma-separated string");
    const char *end = start + yyjson_get_len(value);
    for (;;) {
        const char *stop = memchr(start, ',', (size_t)(end - start));
        if (!stop) stop = end;
        size_t len = (size_t)(stop - start);
        unsigned id = 0;
        while (id < COL_COUNT) {
            const char *name = column_name(id);
            if (strlen(name) == len && !memcmp(name, start, len)) break;
            ++id;
        }
        if (id == COL_COUNT) return fail(err, "unknown or empty field in fields");
        if (req->column_mask & (1u << id)) return fail(err, "duplicate field in fields");
        req->column_mask |= 1u << id;
        req->columns[req->column_count++] = (uint8_t)id;
        if (stop == end) return true;
        start = stop + 1;
    }
}

static bool wide_space(wchar_t c)
{
    uint32_t cp = (uint32_t)(uint16_t)c;
    return cp == 0x20 || cp == 0xA0 || cp == 0x1680
        || (cp >= 0x2000 && cp <= 0x200A) || cp == 0x2028 || cp == 0x2029
        || cp == 0x202F || cp == 0x205F || cp == 0x3000 || cp == 0xFEFF;
}
bool uint_range(yyjson_val *value, uint32_t low, uint32_t high,
                       uint32_t *out)
{
    if (yyjson_is_sint(value)) {
        int64_t number = yyjson_get_sint(value);
        if (number < 0 || (uint64_t)number < low || (uint64_t)number > high)
            return false;
        *out = (uint32_t)number; return true;
    }
    if (yyjson_is_uint(value)) {
        uint64_t number = yyjson_get_uint(value);
        if (number < low || number > high)
            return false;
        *out = (uint32_t)number; return true;
    }
    return false;
}
static bool add_group_token(const char *text, size_t len, uint32_t *group_by)
{
    static const struct {
        const char *name;
        size_t len;
        uint32_t bit;
    } groups[] = {
        { "extension", sizeof("extension") - 1, GROUP_EXT },
        { "directory", sizeof("directory") - 1, GROUP_DIR },
        { "year", sizeof("year") - 1, GROUP_YEAR },
        { "size_bucket", sizeof("size_bucket") - 1, GROUP_SIZE },
        { "name_year", sizeof("name_year") - 1, GROUP_NAME_YEAR }
    };
    size_t i;
    for (i = 0; i < sizeof(groups) / sizeof(groups[0]); i++) {
        if (len == groups[i].len && memcmp(text, groups[i].name, len) == 0) {
            if ((*group_by & groups[i].bit) != 0)
                return false;
            *group_by |= groups[i].bit;
            return true;
        }
    }
    return false;
}
static bool make_group_by(yyjson_val *value, uint32_t *out, Error *err)
{
    const char *text;
    size_t len, start = 0, i;
    uint32_t group_by = 0;
    if (!yyjson_is_str(value))
        return fail(err, "group_by must be a string");
    text = yyjson_get_str(value);
    len = yyjson_get_len(value);
    if (len == 0)
        return fail(err, "group_by must not be empty");
    for (i = 0; i < len; i++) {
        if (text[i] != ',')
            continue;
        if (i == start || !add_group_token(text + start, i - start, &group_by))
            return fail(err, "group_by is invalid");
        start = i + 1;
    }
    if (start == len || !add_group_token(text + start, len - start, &group_by))
        return fail(err, "group_by is invalid");
    *out = group_by;
    return true;
}
/* Validate each contract branch before adding union syntax. Otherwise a
   whitespace-only branch would become nonblank inside angle brackets. */
static bool decode_query(yyjson_val *value, wchar_t **out, bool scalar, Error *err)
{
    const bool condition = out == NULL;
    const char *text = yyjson_get_str(value);
    size_t len = yyjson_get_len(value);
    const char *blank = condition ? (scalar ? "where must not be blank"
                                           : "where conditions must not be blank")
                                  : "query must not be empty or whitespace";
    wchar_t *wide;
    int count;
    bool visible = false;

    if (!len) {
        if (condition && scalar) return true;
        return fail(err, blank);
    }
    if (len > (size_t)INT_MAX)
        return fail(err, "query is too long");
    if (!condition && memchr(text, '\0', len) != NULL)
        return fail(err, "query contains a NUL character");
    wide = (wchar_t *)malloc((len + 1) * sizeof(*wide));
    if (wide == NULL)
        return fail(err, "out of memory");
    count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, (int)len,
                                wide, (int)len);
    if (count <= 0) {
        free(wide);
        return fail(err, condition ? "where is not valid UTF-8" : "query is not valid UTF-8");
    }
    wide[count] = L'\0';
    for (int i = 0; i < count; i++) {
        uint32_t cp = (uint32_t)(uint16_t)wide[i];
        if (cp < 0x20 || (cp >= 0x7F && cp <= 0x9F)) {
            free(wide);
            return fail(err, condition ? "where contains a control character"
                                       : "query contains a control character");
        }
        if (!wide_space(wide[i]))
            visible = true;
    }
    if (!visible || condition) free(wide);
    else *out = wide;
    return visible || fail(err, blank);
}

bool validate_condition(yyjson_val *value, bool scalar, Error *err)
{
    if (!yyjson_is_str(value))
        return fail(err, scalar ? "where must be a string or an array of 2 to 8 conditions"
                                : "where conditions must be strings");
    return decode_query(value, NULL, scalar, err);
}

static bool make_query(yyjson_val *value, wchar_t **out, Error *err)
{
    if (!yyjson_is_str(value)) return fail(err, "query must be a string");
    *out = NULL;
    return decode_query(value, out, false, err);
}

static bool make_year_set(yyjson_val *value, bool *set, bool exclude, Error *err)
{
    size_t count;
    yyjson_arr_iter iter;
    yyjson_val *item;

    if (!yyjson_is_arr(value)) {
        return fail(err, exclude
            ? "name_year_not_in must be an array"
            : "name_year_in must be an array");
    }
    count = yyjson_arr_size(value);
    if (count < 1 || count > 201) {
        return fail(err, exclude
            ? "name_year_not_in must contain 1 to 201 distinct years or null"
            : "name_year_in must contain 1 to 201 distinct years or null");
    }
    memset(set, 0, 201 * sizeof(*set));
    iter = yyjson_arr_iter_with(value);
    while ((item = yyjson_arr_iter_next(&iter)) != NULL) {
        uint32_t year, slot;

        if (yyjson_is_null(item)) {
            slot = 200;
        } else if (uint_range(item, 1900, 2099, &year)) {
            slot = year - 1900;
        } else {
            return fail(err, exclude
                ? "name_year_not_in entries must be integers from 1900 to 2099 or null"
                : "name_year_in entries must be integers from 1900 to 2099 or null");
        }
        if (set[slot]) {
            return fail(err, exclude
                ? "name_year_not_in entries must be distinct"
                : "name_year_in entries must be distinct");
        }
        set[slot] = true;
    }
    return true;
}
static bool normalize_include_meta(uint32_t intent)
{
    switch (intent) {
    case INTENT_COUNT:
    case INTENT_SUMMARY:
    case INTENT_GROUPS:
    case INTENT_SIZES:
    case INTENT_TOP:
        return true;
    default:
        return false;
    }
}
bool parse_request(yyjson_val *obj, Request *req, Error *err, bool normalize,
                   bool guided)
{
    uint32_t seen = 0, limit = 50, offset = 0, sort = SORT_NAME;
    uint32_t group_by = 0, top = 0, rank = RANK_LARGEST;
    uint32_t group_limit = 50, scan_limit = 100000;
    uint32_t intent = INTENT_NONE, max_bytes = 0;
    uint32_t name_year = 0;
    bool descending = false, include_meta = false, count_only = false;
    bool aggregate = false, batch_query = false, top_each = false;
    bool name_year_missing = false, name_year_filter = false;
    bool year_set_active = false, year_set_exclude = false;
    bool year_set[201] = { false };
    yyjson_val *key, *value, *query = NULL;
    yyjson_obj_iter iter;
    wchar_t *wide = NULL;
    if (req == NULL)
        return fail(err, "request output is null");
    memset(req, 0, sizeof(*req));
    if (!yyjson_is_obj(obj))
        return fail(err, "request must be a JSON object");
    iter = yyjson_obj_iter_with(obj);
    while ((key = yyjson_obj_iter_next(&iter)) != NULL) {
        uint32_t field;
        value = yyjson_obj_iter_get_val(key);
        if (yyjson_equals_str(key, "query")) field = F_QUERY;
        else if (yyjson_equals_str(key, "fields")) field = F_FIELDS;
        else if (yyjson_equals_str(key, "sort")) field = F_SORT;
        else if (yyjson_equals_str(key, "descending")) field = F_DESC;
        else if (yyjson_equals_str(key, "limit")) field = F_LIMIT;
        else if (yyjson_equals_str(key, "offset")) field = F_OFFSET;
        else if (yyjson_equals_str(key, "include_meta")) field = F_META;
        else if (yyjson_equals_str(key, "count_only")) field = F_COUNT;
        else if (yyjson_equals_str(key, "aggregate")) field = F_AGGREGATE;
        else if (yyjson_equals_str(key, "group_by")) field = F_GROUP_BY;
        else if (yyjson_equals_str(key, "top")) field = F_TOP;
        else if (yyjson_equals_str(key, "rank")) field = F_RANK;
        else if (yyjson_equals_str(key, "group_limit")) field = F_GROUP_LIMIT;
        else if (yyjson_equals_str(key, "scan_limit")) field = F_SCAN_LIMIT;
        else if (yyjson_equals_str(key, "intent")) field = F_INTENT;
        else if (yyjson_equals_str(key, "max_bytes")) field = F_MAX_BYTES;
        else if (yyjson_equals_str(key, "name_year")) field = F_NAME_YEAR;
        else if (yyjson_equals_str(key, "name_year_missing")) field = F_NAME_YEAR_MISSING;
        else if (yyjson_equals_str(key, "name_year_in")) field = F_NAME_YEAR_IN;
        else if (yyjson_equals_str(key, "name_year_not_in")) field = F_NAME_YEAR_NOT_IN;
        else return fail(err, "unknown request field");
        if ((seen & field) != 0)
            return fail(err, "duplicate request field");
        seen |= field;
        if (field == F_QUERY) {
            if (yyjson_is_str(value)) {
                query = value;
            } else if (guided && yyjson_is_arr(value)) {
                query = value;
                batch_query = true;
            } else {
                return fail(err, "query must be a string");
            }
        } else if (field == F_FIELDS) {
            if (!parse_fields(value, req, err)) return false;
        } else if (field == F_SORT) {
            if (!yyjson_is_str(value))
                return fail(err, "sort must be a string");
            if (yyjson_equals_str(value, "name")) sort = SORT_NAME;
            else if (yyjson_equals_str(value, "path")) sort = SORT_PATH;
            else if (yyjson_equals_str(value, "size")) sort = SORT_SIZE;
            else if (yyjson_equals_str(value, "extension")) sort = SORT_EXTENSION;
            else if (yyjson_equals_str(value, "modified")) sort = SORT_MODIFIED;
            else if (yyjson_equals_str(value, "created")) sort = SORT_CREATED;
            else return fail(err, "sort is not a supported field");
        } else if (field == F_DESC || field == F_META || field == F_COUNT) {
            if (!yyjson_is_bool(value))
                return fail(err, "boolean request field has invalid type");
            if (field == F_DESC) descending = yyjson_get_bool(value);
            else if (field == F_META) include_meta = yyjson_get_bool(value);
            else count_only = yyjson_get_bool(value);
        } else if (field == F_AGGREGATE) {
            if (!yyjson_is_bool(value))
                return fail(err, "aggregate must be a boolean");
            aggregate = yyjson_get_bool(value);
        } else if (field == F_GROUP_BY) {
            if (!make_group_by(value, &group_by, err))
                return false;
        } else if (field == F_TOP) {
            if (!uint_range(value, 1, 50, &top))
                return fail(err, "top must be an integer from 1 to 50");
        } else if (field == F_RANK) {
            if (!yyjson_is_str(value))
                return fail(err, "rank must be a string");
            if (yyjson_equals_str(value, "largest")) rank = RANK_LARGEST;
            else if (yyjson_equals_str(value, "smallest")) rank = RANK_SMALLEST;
            else if (yyjson_equals_str(value, "latest")) rank = RANK_LATEST;
            else if (yyjson_equals_str(value, "oldest")) rank = RANK_OLDEST;
            else return fail(err, "rank is not a supported value");
        } else if (field == F_GROUP_LIMIT) {
            if (!uint_range(value, 1, 1000, &group_limit))
                return fail(err, "group_limit must be an integer from 1 to 1000");
        } else if (field == F_SCAN_LIMIT) {
            if (!uint_range(value, 1, 250000, &scan_limit))
                return fail(err, "scan_limit must be an integer from 1 to 250000");
        } else if (field == F_INTENT) {
            if (!yyjson_is_str(value))
                return fail(err, "intent must be a string");
            if (yyjson_equals_str(value, "count")) intent = INTENT_COUNT;
            else if (yyjson_equals_str(value, "paths")) intent = INTENT_PATHS;
            else if (yyjson_equals_str(value, "latest")) intent = INTENT_LATEST;
            else if (yyjson_equals_str(value, "largest")) intent = INTENT_LARGEST;
            else if (yyjson_equals_str(value, "summary")) intent = INTENT_SUMMARY;
            else if (yyjson_equals_str(value, "groups")) intent = INTENT_GROUPS;
            else if (yyjson_equals_str(value, "sizes")) intent = INTENT_SIZES;
            else if (yyjson_equals_str(value, "top")) intent = INTENT_TOP;
            else if (guided && yyjson_equals_str(value, "top_each")) {
                intent = INTENT_TOP;
                top_each = true;
            }
            else return fail(err, "intent is not a supported value");
        } else if (field == F_MAX_BYTES) {
            if (!uint_range(value, 128, 16777216, &max_bytes))
                return fail(err, "max_bytes must be an integer from 128 to 16777216");
        } else if (field == F_NAME_YEAR) {
            if (!uint_range(value, 1900, 2099, &name_year))
                return fail(err, "name_year must be an integer from 1900 to 2099");
        } else if (field == F_NAME_YEAR_MISSING) {
            if (!yyjson_is_bool(value) || !yyjson_get_bool(value))
                return fail(err, "name_year_missing must be true");
            name_year_missing = true;
        } else if (field == F_NAME_YEAR_IN || field == F_NAME_YEAR_NOT_IN) {
            bool exclude = field == F_NAME_YEAR_NOT_IN;

            if (!make_year_set(value, year_set, exclude, err))
                return false;
            year_set_active = true;
            year_set_exclude = exclude;
        } else if (field == F_LIMIT) {
            if (!uint_range(value, 1, 50000, &limit))
                return fail(err, "limit must be an integer from 1 to 50000");
        } else if (!uint_range(value, 0, 2147483647u, &offset)) {
            return fail(err, "offset must be an integer from 0 to 2147483647");
        }
    }
    if ((seen & F_QUERY) == 0)
        return fail(err, "query is required");
    if ((seen & F_NAME_YEAR) != 0 && (seen & F_NAME_YEAR_MISSING) != 0)
        return fail(err, "name_year conflicts with name_year_missing");
    {
        uint32_t filters = seen & F_YEAR_FILTERS;

        if ((filters & (filters - 1)) != 0)
            return fail(err, "year filter fields are mutually exclusive");
    }
    name_year_filter = (seen & F_YEAR_FILTERS) != 0;
    if (batch_query &&
        ((seen & F_INTENT) == 0 || intent != INTENT_SUMMARY))
        return fail(err, "query array requires explicit summary intent");
    if (normalize && (seen & F_INTENT) != 0 && (seen & F_META) != 0 &&
        !include_meta && normalize_include_meta(intent))
        seen &= ~F_META;
    if ((seen & F_INTENT) != 0) {
        uint32_t allowed = F_QUERY | F_INTENT | F_MAX_BYTES |
                           F_YEAR_FILTERS;
        uint32_t filtered_scan = name_year_filter ? F_SCAN_LIMIT : 0;

        switch (intent) {
        case INTENT_COUNT:
            allowed |= filtered_scan;
            break;
        case INTENT_PATHS:
            allowed |= F_LIMIT | F_OFFSET | F_META | F_FIELDS | filtered_scan;
            break;
        case INTENT_LATEST:
        case INTENT_LARGEST:
            allowed |= F_LIMIT | F_OFFSET | F_META | F_FIELDS | filtered_scan;
            break;
        case INTENT_SUMMARY:
            allowed |= F_SCAN_LIMIT;
            break;
        case INTENT_GROUPS:
        case INTENT_SIZES:
            allowed |= F_GROUP_BY | F_GROUP_LIMIT | F_SCAN_LIMIT;
            break;
        case INTENT_TOP:
            allowed |= F_TOP | F_RANK | F_GROUP_LIMIT | F_SCAN_LIMIT;
            if (!guided || top_each)
                allowed |= F_GROUP_BY;
            break;
        }
        if ((seen & ~allowed) != 0)
            return fail(err, "request field is not allowed for intent");

        switch (intent) {
        case INTENT_COUNT:
            count_only = true;
            break;
        case INTENT_LATEST:
        case INTENT_LARGEST:
            sort = intent == INTENT_LATEST ? SORT_MODIFIED : SORT_SIZE;
            descending = true;
            if ((seen & F_LIMIT) == 0)
                limit = 5;
            break;
        case INTENT_SUMMARY:
        case INTENT_TOP:
            aggregate = true;
            break;
        case INTENT_GROUPS:
        case INTENT_SIZES:
            if ((seen & F_GROUP_BY) == 0)
                return fail(err, "group_by is required for intent");
            aggregate = true;
            break;
        default:
            break;
        }
        if (intent == INTENT_TOP) {
            if ((seen & F_TOP) == 0)
                return fail(err, "top is required for intent");
            if (guided && top_each && (seen & F_GROUP_BY) == 0)
                return fail(err, "group_by is required for intent");
            if ((seen & F_GROUP_LIMIT) != 0 && (seen & F_GROUP_BY) == 0)
                return fail(err, "group_limit requires group_by");
        }
    } else {
        if (aggregate && (seen & F_LEGACY_OPTIONS) != 0)
            return fail(err, "aggregate conflicts with limit, offset, sort, descending, count_only, or include_meta");
        if (!aggregate && (seen & F_AGGREGATE_OPTIONS) != 0 &&
            !(name_year_filter && (seen & F_AGGREGATE_OPTIONS) == F_SCAN_LIMIT))
            return fail(err, "aggregate options require aggregate:true");
    }
    if ((seen & F_RANK) != 0 && (seen & F_TOP) == 0)
        return fail(err, "rank requires top");
    if ((seen & F_GROUP_LIMIT) != 0 && (seen & F_GROUP_BY) == 0)
        return fail(err, "group_limit requires group_by");
    if (req->column_count && (count_only || aggregate))
        return fail(err, "fields requires a list request");
    if (count_only && (seen & (F_LIMIT | F_OFFSET | F_META)) != 0)
        return fail(err, "count_only conflicts with limit, offset, or include_meta");
    if ((uint64_t)offset + limit > 2147483647u)
        return fail(err, "offset plus limit must not exceed 2147483647");
    if (batch_query) {
        size_t count = yyjson_arr_size(query);
        if (count < 2 || count > 8)
            return fail(err, "query array must contain 2 to 8 strings");
        for (size_t i = 0; i < count; ++i) {
            if (!make_query(yyjson_arr_get(query, i), &req->batch[i], err)) {
                while (i) free(req->batch[--i]);
                return false;
            }
        }
        req->batch_count = (uint32_t)count;
    } else {
        if (!make_query(query, &wide, err)) return false;
        req->query = wide;
    }
    req->limit = limit;
    req->offset = offset;
    req->sort = sort;
    req->descending = descending;
    req->count_only = count_only;
    req->include_meta = include_meta;
    req->aggregate = aggregate;
    req->group_by = group_by;
    req->top = top;
    req->rank = rank;
    req->group_limit = group_limit;
    req->scan_limit = scan_limit;
    req->intent = intent;
    req->max_bytes = max_bytes;
    req->name_year = name_year;
    req->name_year_missing = name_year_missing;
    req->year_set_active = year_set_active;
    req->year_set_exclude = year_set_exclude;
    memcpy(req->year_set, year_set, sizeof(year_set));
    return true;
}
