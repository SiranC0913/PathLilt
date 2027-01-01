#include "aggregate.h"

#include <emmintrin.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

static EVERYTHING3_CLIENT *g_client;
static wchar_t *g_instance;

typedef struct {
    wchar_t *wide;
    size_t wide_cap;
    char *utf8;
    size_t utf8_cap;
    uint64_t path_bytes;
    bool over_budget;
} PathBuffers;

static bool fail(Error *err, const char *code, const char *message, int exit_code) {
    if (err) { err->code = code; err->message = message; err->exit = exit_code; }
    return false;
}

static bool api_fail(Error *err, DWORD code) {
    if (code == EVERYTHING3_ERROR_IPC_PIPE_NOT_FOUND)
        return fail(err, "EVERYTHING_NOT_RUNNING", "Everything instance is not running", 8);
    if (code == EVERYTHING3_ERROR_OUT_OF_MEMORY)
        return fail(err, "OUT_OF_MEMORY", "Out of memory", 7);
    return fail(err, "EVERYTHING_IPC_ERROR", "Everything IPC request failed", 7);
}

static void drop_client(void) {
    if (g_client) { Everything3_DestroyClient(g_client); g_client = NULL; }
    free(g_instance); g_instance = NULL;
}

void close_client(void) {
    drop_client();
}

static bool same_instance(const wchar_t *instance) {
    if (!g_instance || !instance) return g_instance == instance;
    return wcscmp(g_instance, instance) == 0;
}

static bool ensure_client(const wchar_t *instance, Error *err) {
    EVERYTHING3_CLIENT *connected;
    wchar_t *copy = NULL;

    if (g_client && same_instance(instance)) return true;
    if (g_client) drop_client();
    connected = Everything3_ConnectW(instance);
    if (!connected) return api_fail(err, Everything3_GetLastError());
    if (instance) {
        size_t count = wcslen(instance) + 1;
        copy = (wchar_t *)malloc(count * sizeof(*copy));
        if (!copy) {
            Everything3_DestroyClient(connected);
            return fail(err, "OUT_OF_MEMORY", "Out of memory", 7);
        }
        memcpy(copy, instance, count * sizeof(*copy));
    }
    g_client = connected;
    g_instance = copy;
    return true;
}

/* name_only requests just the file name; folders are skipped by the caller. */
static bool read_result_path(const EVERYTHING3_RESULT_LIST *results, SIZE_T index,
                             PathBuffers *buf, size_t *out_length, bool name_only,
                             Error *err) {
    SIZE_T needed = name_only
        ? Everything3_GetResultNameW(results, index, NULL, 0)
        : Everything3_GetResultFullPathNameW(results, index, NULL, 0);
    SIZE_T length, wide_cap;
    wchar_t *wide;

    if (needed < 2 || needed > (SIZE_T)INT_MAX || needed > SIZE_MAX / sizeof(wchar_t) - 1)
        return fail(err, "EVERYTHING_IPC_ERROR", "invalid result path", 7);
    wide_cap = (size_t)needed + 1;
    if (wide_cap > buf->wide_cap) {
        wide = (wchar_t *)realloc(buf->wide, wide_cap * sizeof(*wide));
        if (!wide) return fail(err, "OUT_OF_MEMORY", "Out of memory", 7);
        buf->wide = wide; buf->wide_cap = wide_cap;
    }
    /* The size probe includes the terminator. Require this copy to write it. */
    buf->wide[needed - 1] = L'\x01';
    length = name_only
        ? Everything3_GetResultNameW(results, index, buf->wide, wide_cap)
        : Everything3_GetResultFullPathNameW(results, index, buf->wide, wide_cap);
    if (length != needed - 1 || buf->wide[length] != L'\0')
        return fail(err, "EVERYTHING_IPC_ERROR", "invalid result path", 7);
    if (!validate_result_text(buf->wide, (size_t)length, err))
        return false;
    if (!name_only && Everything3_IsFolderResult(results, index)) {
        if (buf->wide[length - 1] == L'/') {
            buf->wide[length - 1] = L'\\';
        } else if (buf->wide[length - 1] != L'\\') {
            buf->wide[length++] = L'\\';
            buf->wide[length] = L'\0';
        }
    }
    if (length > (SIZE_T)INT_MAX)
        return fail(err, "EVERYTHING_IPC_ERROR", "result path is too long", 7);
    *out_length = (size_t)length;
    return true;
}

/* Raw path bytes alone can rule out a successful JSON line. Once the budget is
   reached, flag it so callers stop appending while still validating paths. */
static bool raw_path_exceeds_budget(PathBuffers *buf, size_t path_size,
                                    uint32_t max_bytes) {
    if (!max_bytes) return false;
    buf->path_bytes += path_size;
    if (buf->path_bytes >= max_bytes) buf->over_budget = true;
    return buf->over_budget;
}

static bool append_utf8_path(yyjson_mut_doc *doc, yyjson_mut_val *items,
                             PathBuffers *buf, size_t length, uint32_t max_bytes,
                             Error *err) {
    size_t utf8_len;
    char *utf8;
    int converted;

    /* Already over budget: validated UTF-16 paths of this length encode to
       at most 3 bytes per unit, so the int conversion size cannot overflow. */
    if (buf->over_budget && length <= (size_t)(INT_MAX / 3))
        return true;
    converted = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, buf->wide,
                                    (int)length, NULL, 0, NULL, NULL);
    if (converted <= 0)
        return fail(err, "EVERYTHING_IPC_ERROR", "invalid UTF-16 result path", 7);
    utf8_len = (size_t)converted;
    /* Continue validating paths so a later SDK or result limit error takes
       priority over OUTPUT_LIMIT. */
    if (raw_path_exceeds_budget(buf, utf8_len, max_bytes)) return true;
    if (utf8_len > buf->utf8_cap) {
        utf8 = (char *)realloc(buf->utf8, utf8_len);
        if (!utf8) return fail(err, "OUT_OF_MEMORY", "Out of memory", 7);
        buf->utf8 = utf8; buf->utf8_cap = utf8_len;
    }
    if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, buf->wide, (int)length,
                            buf->utf8, converted, NULL, NULL) != converted)
        return fail(err, "EVERYTHING_IPC_ERROR", "invalid UTF-16 result path", 7);
    if (!yyjson_mut_arr_add_strncpy(doc, items, buf->utf8, utf8_len))
        return fail(err, "OUT_OF_MEMORY", "Out of memory", 7);
    return true;
}

/* Maximum path byte count before directory suffix normalization. */
#define ASCII_PATH_MAX 511

/* Every byte must be non-zero 7-bit ASCII. SSE2 rejects 16 bytes at a time;
   the tail stays scalar. */
static bool ascii_path_bytes_valid(const char *text, size_t length) {
    size_t index = 0;

    while (length - index >= 16) {
        __m128i block = _mm_loadu_si128((const __m128i *)(text + index));
        __m128i zero = _mm_cmpeq_epi8(block, _mm_setzero_si128());

        if (_mm_movemask_epi8(_mm_or_si128(zero, block)) != 0)
            return false;
        index += 16;
    }
    while (index < length) {
        unsigned char value = (unsigned char)text[index];

        if (value == 0 || value >= 0x80u) return false;
        ++index;
    }
    return true;
}

/* A validated ASCII path is handled even if the budget prevents appending it.
   An inconclusive read leaves validation to the wide getter. */
static bool try_append_ascii_path(yyjson_mut_doc *doc, yyjson_mut_val *items,
                                  const EVERYTHING3_RESULT_LIST *results,
                                  SIZE_T index, PathBuffers *buf,
                                  uint32_t max_bytes, bool *handled, Error *err) {
    char buffer[ASCII_PATH_MAX + 2];
    SIZE_T needed, copied;
    size_t length;

    needed = Everything3_GetResultFullPathNameUTF8(results, index, NULL, 0);
    if (needed < 2 || needed > ASCII_PATH_MAX + 1) return true;
    /* Allow one extra byte so an unexpectedly longer ASCII path cannot look
       like a successful copy. Mark the expected terminator slot first. */
    buffer[needed - 1] = '\x01';
    copied = Everything3_GetResultFullPathNameUTF8(
        results, index, (EVERYTHING3_UTF8 *)buffer, needed + 1);
    if (copied != needed - 1 || buffer[needed - 1] != '\0') return true;
    length = (size_t)copied;
    if (!ascii_path_bytes_valid(buffer, length)) return true;
    if (Everything3_IsFolderResult(results, index)) {
        if (buffer[length - 1] == '/') {
            buffer[length - 1] = '\\';
        } else if (buffer[length - 1] != '\\') {
            buffer[length++] = '\\';
        }
    }
    if (raw_path_exceeds_budget(buf, length, max_bytes)) {
        *handled = true;
        return true;
    }
    if (!yyjson_mut_arr_add_strncpy(doc, items, buffer, length))
        return fail(err, "OUT_OF_MEMORY", "Out of memory", 7);
    *handled = true;
    return true;
}

static bool append_path(yyjson_mut_doc *doc, yyjson_mut_val *items,
                        const EVERYTHING3_RESULT_LIST *results, SIZE_T index,
                        PathBuffers *buf, uint32_t max_bytes, Error *err) {
    size_t length;
    bool handled = false;

    /* Validated 1..511 byte ASCII paths are trusted with or without a budget;
       anything else falls back to the wide getter below. */
    if (!try_append_ascii_path(doc, items, results, index, buf, max_bytes,
                               &handled, err))
        return false;
    if (handled) return true;
    if (!read_result_path(results, index, buf, &length, false, err))
        return false;
    return append_utf8_path(doc, items, buf, length, max_bytes, err);
}

/* matched counts the filtered set, even for a page past the last hit.
   Keep the existing include_meta wire shape for legacy consumers. */
static yyjson_mut_val *path_result(const Request *req, yyjson_mut_doc *doc,
                                   yyjson_mut_val *items, uint64_t matched, Error *err) {
    if (!req->include_meta) return items;
    uint64_t returned = yyjson_mut_arr_size(items);
    uint64_t end = (uint64_t)req->offset + returned;
    bool more = end < matched;
    yyjson_mut_val *meta = yyjson_mut_obj(doc);
    if (!meta ||
        !yyjson_mut_obj_add_val(doc, meta, "items", items) ||
        (req->report_matched && !yyjson_mut_obj_add_uint(doc, meta, "matched", matched)) ||
        !yyjson_mut_obj_add_uint(doc, meta, "returned", returned) ||
        !yyjson_mut_obj_add_uint(doc, meta, "limit", req->limit) ||
        !yyjson_mut_obj_add_uint(doc, meta, "offset", req->offset) ||
        !yyjson_mut_obj_add_bool(doc, meta, "has_more", more) ||
        !(more ? yyjson_mut_obj_add_uint(doc, meta, "next_offset", end)
               : yyjson_mut_obj_add_null(doc, meta, "next_offset"))) {
        fail(err, "OUT_OF_MEMORY", "Out of memory", 7);
        return NULL;
    }
    return meta;
}

/* Count backslashes with SSE2, reading 16 bytes only when 16 remain. */
static size_t count_path_backslashes(const char *str, size_t len) {
    size_t i = 0, total = 0;
    const __m128i slash = _mm_set1_epi8('\\');
    const __m128i ones = _mm_set1_epi8(1);
    const __m128i zero = _mm_setzero_si128();

    while (len - i >= 16) {
        __m128i chunk = _mm_loadu_si128((const __m128i *)(const void *)(str + i));
        __m128i bits = _mm_and_si128(_mm_cmpeq_epi8(chunk, slash), ones);
        __m128i sad = _mm_sad_epu8(bits, zero);
        total += (size_t)_mm_cvtsi128_si64(sad);
        total += (size_t)_mm_cvtsi128_si64(_mm_unpackhi_epi64(sad, sad));
        i += 16;
    }
    for (; i < len; ++i) total += str[i] == '\\';
    return total;
}

/* A nonempty array needs two quotes per path, n-1 commas, two brackets and LF.
   Each backslash adds one escape byte. Other escapes and metadata can only
   increase this lower bound, so the writer still checks the final length. */
static bool path_array_over_budget(yyjson_mut_val *items, uint64_t raw_bytes,
                                   uint32_t max_bytes) {
    size_t idx, count;
    yyjson_mut_val *val;

    if (!max_bytes || !items) return false;
    count = yyjson_mut_arr_size(items);
    if (!count) return false;
    uint64_t lower = raw_bytes + 3 * (uint64_t)count + 2;
    if (lower > max_bytes) return true;
    if (max_bytes - lower >= raw_bytes) return false;
    yyjson_mut_arr_foreach(items, idx, count, val) {
        const char *str = yyjson_mut_get_str(val);
        size_t len = yyjson_mut_get_len(val);
        size_t escapes = count_path_backslashes(str, len);
        lower += escapes;
        if (lower > max_bytes) return true;
    }
    return false;
}

static bool request_columns(EVERYTHING3_SEARCH_STATE *state, uint32_t mask) {
    return (!(mask & (1u << COL_SIZE)) ||
            Everything3_AddSearchPropertyRequest(state, EVERYTHING3_PROPERTY_ID_SIZE)) &&
           (!(mask & (1u << COL_MODIFIED)) ||
            Everything3_AddSearchPropertyRequest(state, EVERYTHING3_PROPERTY_ID_DATE_MODIFIED)) &&
           (!(mask & (1u << COL_CREATED)) ||
            Everything3_AddSearchPropertyRequest(state, EVERYTHING3_PROPERTY_ID_DATE_CREATED));
}

bool run_query(const Request *req, const wchar_t *instance,
               yyjson_mut_doc *doc, Error *err) {
    EVERYTHING3_SEARCH_STATE *state = NULL;
    EVERYTHING3_RESULT_LIST *results = NULL;
    yyjson_mut_val *items = NULL, *root = NULL;
    PathBuffers buf = {0};
    uint64_t projected_bytes = 0;
    SIZE_T total, viewport, take, wanted_offset, index;
    bool retried = false, need_path, need_modified, name_year_filter, name_only;

    if (!req || !req->query || !doc ||
        (!req->aggregate && req->count_only &&
         (req->offset != 0 || req->limit != 50 || req->include_meta)))
        return fail(err, "INVALID_ARGUMENT", "invalid request", 3);
    name_year_filter = has_year_filter(req);
    if ((req->name_year != 0 &&
         (req->name_year < 1900 || req->name_year > 2099)) ||
        (req->name_year != 0 && req->name_year_missing))
        return fail(err, "INVALID_ARGUMENT", "invalid request parameters", 3);
    if (req->aggregate) {
        if (req->scan_limit < 1 || req->scan_limit > 250000)
            return fail(err, "INVALID_ARGUMENT", "invalid request parameters", 3);
    } else {
        if (req->limit < 1 || req->limit > 50000 || req->offset > 2147483647U ||
            (uint64_t)req->offset + req->limit > 2147483647ULL ||
            (req->require_all && (req->offset != 0 || req->count_only)) ||
            req->sort == EVERYTHING3_INVALID_PROPERTY_ID ||
            (name_year_filter &&
             (req->scan_limit < 1 || req->scan_limit > 250000)))
            return fail(err, "INVALID_ARGUMENT", "invalid request parameters", 3);
    }
    if (!ensure_client(instance, err)) return false;

    state = Everything3_CreateSearchState();
    if (!state) {
        fail(err, "OUT_OF_MEMORY", "Everything SDK ran out of memory", 7);
        goto done;
    }
    if (!Everything3_SetSearchTextW(state, req->query)) {
        api_fail(err, Everything3_GetLastError());
        goto done;
    }
    name_only = !req->aggregate && req->count_only && name_year_filter;
    if (req->aggregate) {
        DWORD text_property = aggregate_text_property(req);
        need_modified = req->top > 0 || (req->group_by & GROUP_YEAR) != 0;
        if (!Everything3_AddSearchSort(state, EVERYTHING3_PROPERTY_ID_PATH, TRUE) ||
            !Everything3_AddSearchPropertyRequest(state, EVERYTHING3_PROPERTY_ID_SIZE) ||
            (text_property != EVERYTHING3_INVALID_PROPERTY_ID &&
             !Everything3_AddSearchPropertyRequest(state, text_property)) ||
            (need_modified &&
             !Everything3_AddSearchPropertyRequest(state, EVERYTHING3_PROPERTY_ID_DATE_MODIFIED))) {
            api_fail(err, Everything3_GetLastError());
            goto done;
        }
        wanted_offset = 0;
        take = (SIZE_T)req->scan_limit;
    } else {
        need_path = name_year_filter || !req->count_only;
        if (!Everything3_AddSearchSort(state, req->sort, req->descending ? FALSE : TRUE) ||
            (need_path && !name_only &&
             !Everything3_AddSearchPropertyRequest(state, EVERYTHING3_PROPERTY_ID_FULL_PATH)) ||
            (name_only &&
             !Everything3_AddSearchPropertyRequest(state, EVERYTHING3_PROPERTY_ID_NAME)) ||
            (req->column_count && !request_columns(state, req->column_mask))) {
            api_fail(err, Everything3_GetLastError());
            goto done;
        }
        if (name_year_filter) {
            wanted_offset = 0;
            take = (SIZE_T)req->scan_limit;
        } else {
            wanted_offset = req->count_only ? 0 : (SIZE_T)req->offset;
            take = req->count_only ? 1 : (SIZE_T)req->limit;
        }
    }
    (void)Everything3_SetSearchViewportOffset(state, wanted_offset);
    (void)Everything3_SetSearchViewportCount(state, take);
    if (Everything3_GetSearchViewportOffset(state) != wanted_offset ||
        Everything3_GetSearchViewportCount(state) != take) {
        fail(err, "EVERYTHING_IPC_ERROR", "viewport readback mismatch", 7);
        goto done;
    }

    for (;;) {
        DWORD code;
        results = Everything3_Search(g_client, state);
        if (results) break;
        code = Everything3_GetLastError();
        if (code == EVERYTHING3_ERROR_DISCONNECTED && !retried) {
            retried = true;
            drop_client();
            if (!ensure_client(instance, err)) goto done;
            continue;
        }
        if (code == EVERYTHING3_ERROR_DISCONNECTED) drop_client();
        api_fail(err, code);
        goto done;
    }

    total = Everything3_GetResultListCount(results);
    viewport = Everything3_GetResultListViewportCount(results);
    if (viewport > take || (uint64_t)viewport > (uint64_t)total) {
        fail(err, "EVERYTHING_IPC_ERROR", "invalid result viewport", 7);
        goto done;
    }
    if (name_year_filter) {
        if ((uint64_t)total > (uint64_t)req->scan_limit) {
            fail(err, "SCAN_LIMIT_EXCEEDED",
                 "candidate count exceeds scan_limit", 3);
            goto done;
        }
        if (viewport != total) {
            fail(err, "EVERYTHING_IPC_ERROR", "incomplete result viewport", 7);
            goto done;
        }
    } else if (req->aggregate || req->report_matched || req->require_all) {
        SIZE_T remaining = total > wanted_offset ? total - wanted_offset : 0;
        SIZE_T expected = remaining < take ? remaining : take;
        if (viewport != expected) {
            fail(err, "EVERYTHING_IPC_ERROR", "incomplete result viewport", 7);
            goto done;
        }
    }
    if (req->require_all && !name_year_filter &&
        (uint64_t)total > (uint64_t)take) {
        fail(err, "RESULT_LIMIT_EXCEEDED", "matched count exceeds limit", 3);
        goto done;
    }
    if (req->aggregate) {
        if (!aggregate_results(req, results, doc, err)) goto done;
        root = yyjson_mut_doc_get_root(doc);
        if (!root) {
            fail(err, "OUT_OF_MEMORY", "aggregation returned no document root", 7);
            goto done;
        }
    } else if (name_year_filter) {
        uint64_t matched = 0;
        uint64_t window_start = req->offset;
        uint64_t window_end = window_start + req->limit;

        if (!req->count_only) {
            items = yyjson_mut_arr(doc);
            if (!items) {
                fail(err, "OUT_OF_MEMORY", "Out of memory", 7);
                goto done;
            }
        }
        for (index = 0; index < viewport; ++index) {
            size_t path_length;
            unsigned year;
            bool match;

            if (Everything3_IsFolderResult(results, index))
                continue;
            if (!read_result_path(results, index, &buf, &path_length, name_only, err))
                goto done;
            year = derive_name_year(buf.wide, path_length);
            match = matches_year(req, year);
            if (!match)
                continue;
            if (req->require_all && matched >= (uint64_t)req->limit) {
                fail(err, "RESULT_LIMIT_EXCEEDED",
                     "matched count exceeds limit", 3);
                goto done;
            }
            if (!req->count_only &&
                matched >= window_start && matched < window_end) {
                if (req->column_count) {
                    if (!append_projection(req, results, index, buf.wide, path_length,
                                           doc, items, &projected_bytes, err)) goto done;
                } else if (!append_utf8_path(doc, items, &buf, path_length,
                                             req->max_bytes, err)) goto done;
            }
            ++matched;
        }
        if (req->count_only) {
            root = yyjson_mut_uint(doc, matched);
            if (!root) {
                fail(err, "OUT_OF_MEMORY", "Out of memory", 7);
                goto done;
            }
        } else {
            root = path_result(req, doc, items, matched, err);
        }
    } else if (req->count_only) {
        root = yyjson_mut_uint(doc, (uint64_t)total);
        if (!root) {
            fail(err, "OUT_OF_MEMORY", "Out of memory", 7);
            goto done;
        }
    } else {
        items = yyjson_mut_arr(doc);
        if (!items) {
            fail(err, "OUT_OF_MEMORY", "Out of memory", 7);
            goto done;
        }
        for (index = 0; index < viewport; ++index) {
            if (req->column_count) {
                size_t length;
                if (!read_result_path(results, index, &buf, &length, false, err) ||
                    !append_projection(req, results, index, buf.wide, length,
                                       doc, items, &projected_bytes, err)) goto done;
            } else if (!append_path(doc, items, results, index, &buf, req->max_bytes, err))
                goto done;
        }
        root = path_result(req, doc, items, (uint64_t)total, err);
    }

done:
    free(buf.wide);
    free(buf.utf8);
    if (results && !Everything3_DestroyResultList(results) && root) {
        root = NULL;
        fail(err, "EVERYTHING_IPC_ERROR", "could not release result list", 7);
    }
    if (state && !Everything3_DestroySearchState(state) && root) {
        root = NULL;
        fail(err, "EVERYTHING_IPC_ERROR", "could not release search state", 7);
    }
    if (!root) return false;
    if (buf.over_budget ||
        (req->column_count ? req->max_bytes && projected_bytes >= req->max_bytes
                           : path_array_over_budget(items, buf.path_bytes, req->max_bytes)))
        return fail(err, "OUTPUT_LIMIT", "output exceeds max bytes limit", 3);
    yyjson_mut_doc_set_root(doc, root);
    return true;
}
