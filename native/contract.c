#include "pathlilt.h"
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum { RESULT_COUNT = 1, RESULT_TOTAL, RESULT_TOP, RESULT_PATHS, RESULT_COMPARE, RESULT_PAGE, RESULT_ALL };

typedef struct {
    const char *name;
    yyjson_val **slot;
    const char *target;
} Field;

static bool fail(Error *err, const char *message)
{
    if (err != NULL) {
        err->code = "INVALID_ARGUMENT";
        err->message = message;
        err->exit = 3;
    }
    return false;
}

static bool out_of_memory(Error *err)
{
    if (err != NULL) {
        err->code = "OUT_OF_MEMORY";
        err->message = "memory allocation failed";
        err->exit = 7;
    }
    return false;
}

static bool ascii_is(unsigned char c, char want)
{
    if (c >= 'A' && c <= 'Z')
        c = (unsigned char)(c - 'A' + 'a');
    return c == (unsigned char)want;
}

static bool size_comparator_at(const char *text, size_t len, size_t index)
{
    if (len - index < 6 ||
        !ascii_is((unsigned char)text[index], 's') ||
        !ascii_is((unsigned char)text[index + 1], 'i') ||
        !ascii_is((unsigned char)text[index + 2], 'z') ||
        !ascii_is((unsigned char)text[index + 3], 'e') ||
        text[index + 4] != ':' ||
        (text[index + 5] != '<' && text[index + 5] != '>'))
        return false;
    if (index != 0) {
        unsigned char prev = (unsigned char)text[index - 1];
        if ((prev >= 'a' && prev <= 'z') ||
            (prev >= 'A' && prev <= 'Z') ||
            (prev >= '0' && prev <= '9') ||
            prev == '_' || prev == ':')
            return false;
    }
    return true;
}

static bool check_query_syntax(const char *text, size_t len, Error *err)
{
    size_t index = 0, depth = 0;
    bool quoted = false;

    while (index < len) {
        unsigned char c = (unsigned char)text[index];
        if (c == '"') {
            quoted = !quoted;
            index++;
            continue;
        }
        if (quoted) {
            index++;
            continue;
        }
        if (size_comparator_at(text, len, index)) {
            index += 6;
            continue;
        }
        if (c == '<') {
            depth++;
        } else if (c == '>') {
            if (depth == 0)
                return fail(err, "where has unpaired angle brackets");
            depth--;
        } else if (c == '|' && depth == 0) {
            return fail(err, "where has a bare top-level pipe");
        }
        index++;
    }
    if (quoted)
        return fail(err, "where has an unpaired quote");
    if (depth != 0)
        return fail(err, "where has unpaired angle brackets");
    return true;
}

static bool check_where_value(yyjson_val *value, bool scalar,
                              const char **out, size_t *out_len, Error *err)
{
    if (!validate_condition(value, scalar, err))
        return false;
    *out = yyjson_get_str(value);
    *out_len = yyjson_get_len(value);
    return check_query_syntax(*out, *out_len, err);
}

static bool validate_year_array(yyjson_val *value, bool exclude, Error *err)
{
    yyjson_arr_iter iter;
    yyjson_val *item;
    size_t count;

    if (!yyjson_is_arr(value))
        return fail(err, exclude ? "name_year_not_in must be an array"
                                 : "name_year_in must be an array");
    count = yyjson_arr_size(value);
    if (count < 1 || count > 201)
        return fail(err, exclude
            ? "name_year_not_in must contain 1 to 201 distinct years or null"
            : "name_year_in must contain 1 to 201 distinct years or null");
    iter = yyjson_arr_iter_with(value);
    while ((item = yyjson_arr_iter_next(&iter)) != NULL) {
        if (!yyjson_is_null(item) && !yyjson_is_int(item))
            return fail(err, exclude
                ? "name_year_not_in entries must be integers from 1900 to 2099 or null"
                : "name_year_in entries must be integers from 1900 to 2099 or null");
    }
    return true;
}

bool parse_contract(yyjson_val *obj, Request *req, Error *err)
{
    uint32_t result = 0, top_n = 0;
    yyjson_val *result_val = NULL, *where_val = NULL, *by_val = NULL;
    yyjson_val *n_val = NULL, *order_val = NULL, *limit_val = NULL;
    yyjson_val *offset_val = NULL, *name_year_val = NULL;
    yyjson_val *missing_val = NULL, *year_in_val = NULL;
    yyjson_val *year_not_in_val = NULL, *max_bytes_val = NULL;
    yyjson_val *scan_limit_val = NULL, *fields_val = NULL;
    Field fields[] = {
        {"result", &result_val, NULL}, {"where", &where_val, NULL}, {"by", &by_val, "group_by"},
        {"n", &n_val, "top"}, {"order", &order_val, "rank"}, {"limit", &limit_val, "limit"},
        {"offset", &offset_val, "offset"}, {"name_year", &name_year_val, "name_year"},
        {"name_year_missing", &missing_val, "name_year_missing"}, {"name_year_in", &year_in_val, "name_year_in"},
        {"name_year_not_in", &year_not_in_val, "name_year_not_in"}, {"max_bytes", &max_bytes_val, "max_bytes"},
        {"scan_limit", &scan_limit_val, "scan_limit"}, {"fields", &fields_val, "fields"}
    };
    const size_t field_count = sizeof(fields) / sizeof(fields[0]);
    const char *query_ptr = NULL;
    size_t query_len = 0;
    const char *branches[8];
    size_t branch_lens[8];
    size_t branch_count = 0;
    bool query_array = false, need_union = false;
    const char *intent;
    yyjson_obj_iter iter;
    yyjson_val *key;
    yyjson_mut_doc *doc = NULL;
    yyjson_mut_val *out = NULL;
    yyjson_doc *immutable = NULL;
    char *union_buf = NULL;
    bool ok = false;

    if (req == NULL)
        return fail(err, "request output is null");
    memset(req, 0, sizeof(*req));
    if (!yyjson_is_obj(obj))
        return fail(err, "request must be a JSON object");

    iter = yyjson_obj_iter_with(obj);
    while ((key = yyjson_obj_iter_next(&iter)) != NULL) {
        size_t index = 0;
        while (index < field_count && !yyjson_equals_str(key, fields[index].name))
            index++;
        if (index == field_count)
            return fail(err, "unknown request field");
        if (*fields[index].slot != NULL)
            return fail(err, "duplicate request field");
        *fields[index].slot = yyjson_obj_iter_get_val(key);
    }

    if (result_val == NULL || where_val == NULL)
        return fail(err, "result and where are required");
    if (!yyjson_is_str(result_val))
        return fail(err, "result must be a string");
    if (yyjson_equals_str(result_val, "count")) result = RESULT_COUNT;
    else if (yyjson_equals_str(result_val, "total")) result = RESULT_TOTAL;
    else if (yyjson_equals_str(result_val, "top")) result = RESULT_TOP;
    else if (yyjson_equals_str(result_val, "paths")) result = RESULT_PATHS;
    else if (yyjson_equals_str(result_val, "page")) result = RESULT_PAGE;
    else if (yyjson_equals_str(result_val, "compare")) result = RESULT_COMPARE;
    else if (yyjson_equals_str(result_val, "all")) result = RESULT_ALL;
    else return fail(err, "result is not a supported value");

    if (yyjson_is_str(where_val)) {
        const char *text;
        size_t len;
        if (result == RESULT_COMPARE)
            return fail(err, "compare requires a where array");
        if (!check_where_value(where_val, true, &text, &len, err))
            return false;
        if (len == 0) {
            text = "*";
            len = 1;
        }
        query_ptr = text;
        query_len = len;
    } else if (yyjson_is_arr(where_val)) {
        size_t count = yyjson_arr_size(where_val);
        yyjson_arr_iter array_iter;
        yyjson_val *item;

        if (count < 2 || count > 8)
            return fail(err, "where must be a string or an array of 2 to 8 conditions");
        query_array = result == RESULT_COMPARE;
        array_iter = yyjson_arr_iter_with(where_val);
        while ((item = yyjson_arr_iter_next(&array_iter)) != NULL) {
            const char *text;
            size_t len;
            if (!check_where_value(item, false, &text, &len, err))
                return false;
            /* Comparisons keep duplicate positions. Only unions deduplicate. */
            if (!query_array) {
                size_t i = 0;
                while (i < branch_count &&
                       (branch_lens[i] != len || memcmp(branches[i], text, len) != 0))
                    i++;
                if (i < branch_count) continue;
            }
            branches[branch_count] = text;
            branch_lens[branch_count++] = len;
        }
        if (branch_count == 1) {
            query_ptr = branches[0];
            query_len = branch_lens[0];
        } else {
            need_union = !query_array;
        }
    } else {
        return fail(err, "where must be a string or an array of 2 to 8 conditions");
    }

    if (by_val != NULL) {
        if (result != RESULT_COUNT && result != RESULT_TOTAL &&
            result != RESULT_TOP)
            return fail(err, "by is only allowed for count, total, or top");
        if (!yyjson_is_str(by_val))
            return fail(err, "by must be a string");
    }
    if (result == RESULT_TOP) {
        if (n_val == NULL)
            return fail(err, "n is required for top");
        if (!yyjson_is_int(n_val))
            return fail(err, "n must be an integer from 1 to 50");
        if (!uint_range(n_val, 1, 50, &top_n))
            return fail(err, "n must be an integer from 1 to 50. For unranked paths use "
                             "result=all with an explicit limit or result=page for pagination.");
        if (order_val != NULL && !yyjson_is_str(order_val))
            return fail(err, "order must be a string");
    } else {
        if (n_val != NULL)
            return fail(err, "n is only allowed for top");
        if (order_val != NULL)
            return fail(err, "order is only allowed for top");
    }
    if (result != RESULT_PATHS && result != RESULT_PAGE && result != RESULT_ALL) {
        if (fields_val != NULL)
            return fail(err, "fields is only allowed for paths, page, or all");
        if (limit_val != NULL)
            return fail(err, "limit is only allowed for paths, page, or all");
        if (offset_val != NULL)
            return fail(err, "offset is only allowed for paths or page");
    } else {
        if (fields_val != NULL && !yyjson_is_str(fields_val))
            return fail(err, "fields must be a comma-separated string");
        if (result == RESULT_ALL && limit_val == NULL)
            return fail(err, "limit is required for all");
        if (result == RESULT_ALL && offset_val != NULL)
            return fail(err, "offset is not allowed for all");
        if (limit_val != NULL && !yyjson_is_int(limit_val))
            return fail(err, "limit must be an integer from 1 to 50000");
        if (offset_val != NULL && !yyjson_is_int(offset_val))
            return fail(err, "offset must be an integer from 0 to 2147483647");
    }

    if (name_year_val != NULL && !yyjson_is_int(name_year_val))
        return fail(err, "name_year must be an integer from 1900 to 2099");
    if (missing_val != NULL &&
        (!yyjson_is_bool(missing_val) || !yyjson_get_bool(missing_val)))
        return fail(err, "name_year_missing must be true");
    if (year_in_val != NULL && !validate_year_array(year_in_val, false, err))
        return false;
    if (year_not_in_val != NULL &&
        !validate_year_array(year_not_in_val, true, err))
        return false;
    if (max_bytes_val != NULL && !yyjson_is_int(max_bytes_val))
        return fail(err, "max_bytes must be an integer from 128 to 16777216");
    if (scan_limit_val != NULL && !yyjson_is_int(scan_limit_val))
        return fail(err, "scan_limit must be an integer from 1 to 250000");

    switch (result) {
    case RESULT_COUNT:
        intent = by_val != NULL ? "groups" : "count";
        break;
    case RESULT_TOTAL:
        intent = by_val != NULL ? "sizes" : "summary";
        break;
    case RESULT_TOP:
        intent = by_val != NULL ? "top_each" : "top";
        break;
    case RESULT_PAGE:
    case RESULT_PATHS:
    case RESULT_ALL:
        intent = "paths";
        break;
    default:
        intent = "summary";
        break;
    }

    if (need_union) {
        size_t total = 2 + (branch_count - 1);
        for (size_t i = 0; i < branch_count; i++) {
            if (total > SIZE_MAX - 2 ||
                branch_lens[i] > SIZE_MAX - total - 2) {
                fail(err, "where is too long");
                goto done;
            }
            total += branch_lens[i] + 2;
        }
        union_buf = (char *)malloc(total);
        if (union_buf == NULL) {
            out_of_memory(err);
            goto done;
        }
        {
            char *cursor = union_buf;
            *cursor++ = '<';
            for (size_t i = 0; i < branch_count; i++) {
                if (i != 0)
                    *cursor++ = '|';
                *cursor++ = '<';
                if (branch_lens[i] != 0) {
                    memcpy(cursor, branches[i], branch_lens[i]);
                    cursor += branch_lens[i];
                }
                *cursor++ = '>';
            }
            *cursor++ = '>';
            query_ptr = union_buf;
            query_len = total;
        }
    }

    doc = yyjson_mut_doc_new(NULL);
    out = doc != NULL ? yyjson_mut_obj(doc) : NULL;
    if (out == NULL) {
        out_of_memory(err);
        goto done;
    }

    if (query_array) {
        yyjson_mut_val *array = yyjson_mut_obj_add_arr(doc, out, "query");
        if (array == NULL) {
            out_of_memory(err);
            goto done;
        }
        for (size_t i = 0; i < branch_count; i++) {
            if (!yyjson_mut_arr_add_strncpy(doc, array, branches[i],
                                            branch_lens[i])) {
                out_of_memory(err);
                goto done;
            }
        }
    } else if (!yyjson_mut_obj_add_strncpy(doc, out, "query", query_ptr,
                                           query_len)) {
        out_of_memory(err);
        goto done;
    }
    if (!yyjson_mut_obj_add_strcpy(doc, out, "intent", intent)) {
        out_of_memory(err);
        goto done;
    }
    /* Copy validated scalars and flat year lists. parse_request owns range,
       exclusivity and intent checks for all shared fields. */
    for (size_t i = 0; i < field_count; i++) {
        yyjson_val *value = *fields[i].slot;
        const char *name = fields[i].target;
        if (!value || !name) continue;
        yyjson_mut_val *copy = yyjson_val_mut_copy(doc, value);
        if (!copy || !yyjson_mut_obj_add_val(doc, out, name, copy)) {
            out_of_memory(err);
            goto done;
        }
    }

    yyjson_mut_doc_set_root(doc, out);
    immutable = yyjson_mut_doc_imut_copy(doc, NULL);
    if (immutable == NULL) {
        out_of_memory(err);
        goto done;
    }
    ok = parse_request(yyjson_doc_get_root(immutable), req, err, true, true);
    if (ok && result == RESULT_PAGE) {
        req->include_meta = true;
        req->report_matched = true;
    } else if (ok && result == RESULT_ALL) {
        req->require_all = true;
    }

done:
    if (immutable != NULL)
        yyjson_doc_free(immutable);
    if (doc != NULL)
        yyjson_mut_doc_free(doc);
    free(union_buf);
    return ok;
}
