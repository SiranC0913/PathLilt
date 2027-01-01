#include "aggregate.h"

#include <emmintrin.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

static bool row_fail(Error *err, const char *code, const char *message)
{
    if (err != NULL) {
        err->code = code;
        err->message = message;
        err->exit = 7;
    }
    return false;
}

static bool row_out_of_memory(Error *err)
{
    return row_fail(err, "OUT_OF_MEMORY", "Out of memory");
}

static bool is_path_separator(wchar_t value)
{
    return value == L'\\' || value == L'/';
}

static bool valid_utf16(const wchar_t *text, size_t length)
{
    size_t index;

    for (index = 0; index < length; ++index) {
        uint32_t unit = (uint16_t)text[index];

        if (unit >= 0xD800u && unit <= 0xDBFFu) {
            uint32_t low;

            if (++index >= length)
                return false;
            low = (uint16_t)text[index];
            if (low < 0xDC00u || low > 0xDFFFu)
                return false;
        } else if (unit >= 0xDC00u && unit <= 0xDFFFu) {
            return false;
        }
    }
    return true;
}

static bool wide_to_utf8(const wchar_t *text, size_t length,
                         char **out, size_t *out_length)
{
    int required;
    char *buffer;

    *out = NULL;
    *out_length = 0;
    if (length > (size_t)INT_MAX || !valid_utf16(text, length))
        return false;
    if (length == 0) {
        buffer = (char *)malloc(1);
        if (buffer == NULL)
            return false;
        buffer[0] = '\0';
        *out = buffer;
        return true;
    }
    if (wmemchr(text, L'\0', length) != NULL)
        return false;
    required = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text,
                                   (int)length, NULL, 0, NULL, NULL);
    if (required <= 0)
        return false;
    buffer = (char *)malloc((size_t)required + 1);
    if (buffer == NULL)
        return false;
    if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text,
                            (int)length, buffer, required, NULL, NULL) != required) {
        free(buffer);
        return false;
    }
    buffer[required] = '\0';
    *out = buffer;
    *out_length = (size_t)required;
    return true;
}

static bool lowercase_wide(const wchar_t *text, size_t length,
                           wchar_t **out, Error *err)
{
    int required;
    int written;
    wchar_t *buffer;

    *out = NULL;
    if (length > (size_t)INT_MAX || !valid_utf16(text, length))
        return row_fail(err, "EVERYTHING_IPC_ERROR", "invalid result path");
    if (wmemchr(text, L'\0', length) != NULL)
        return row_fail(err, "EVERYTHING_IPC_ERROR", "invalid result path");
    if (length == 0) {
        buffer = (wchar_t *)malloc(sizeof(*buffer));
        if (buffer == NULL)
            return row_out_of_memory(err);
        buffer[0] = L'\0';
        *out = buffer;
        return true;
    }
    {
        size_t index;
        bool ascii = true;

        for (index = 0; index < length; ++index) {
            if ((uint32_t)text[index] > 0x7Fu) {
                ascii = false;
                break;
            }
        }
        if (ascii) {
            if (length > SIZE_MAX / sizeof(*buffer) - 1)
                return row_out_of_memory(err);
            buffer = (wchar_t *)malloc((length + 1) * sizeof(*buffer));
            if (buffer == NULL)
                return row_out_of_memory(err);
            for (index = 0; index < length; ++index) {
                wchar_t value = text[index];

                if (value >= L'A' && value <= L'Z')
                    value += L'a' - L'A';
                buffer[index] = value;
            }
            buffer[length] = L'\0';
            *out = buffer;
            return true;
        }
    }
    required = LCMapStringEx(LOCALE_NAME_INVARIANT, LCMAP_LOWERCASE,
                             text, (int)length, NULL, 0, NULL, NULL, 0);
    if (required <= 0)
        return row_fail(err, "EVERYTHING_IPC_ERROR", "invalid result path");
    if ((size_t)required > SIZE_MAX / sizeof(*buffer) - 1)
        return row_out_of_memory(err);
    buffer = (wchar_t *)calloc((size_t)required + 1, sizeof(*buffer));
    if (buffer == NULL)
        return row_out_of_memory(err);
    written = LCMapStringEx(LOCALE_NAME_INVARIANT, LCMAP_LOWERCASE,
                            text, (int)length, buffer, required,
                            NULL, NULL, 0);
    if (written <= 0 || written > required) {
        free(buffer);
        return row_fail(err, "EVERYTHING_IPC_ERROR", "invalid result path");
    }
    buffer[written] = L'\0';
    *out = buffer;
    return true;
}

static wchar_t *wide_slice_copy(const wchar_t *text, size_t length)
{
    wchar_t *copy;

    if (length > SIZE_MAX / sizeof(*copy) - 1)
        return NULL;
    copy = (wchar_t *)malloc((length + 1) * sizeof(*copy));
    if (copy == NULL)
        return NULL;
    if (length != 0)
        memcpy(copy, text, length * sizeof(*copy));
    copy[length] = L'\0';
    return copy;
}

static bool validate_result_text_scalar(const wchar_t *text, size_t length,
                                        Error *err)
{
    if (wmemchr(text, L'\0', length) != NULL)
        return row_fail(err, "EVERYTHING_IPC_ERROR", "invalid result path");
    if (!valid_utf16(text, length))
        return row_fail(err, "EVERYTHING_IPC_ERROR", "invalid UTF-16 result path");
    return true;
}

bool validate_result_text(const wchar_t *text, size_t length, Error *err)
{
    size_t index = 0;

    /* All UTF-16 surrogates have the same upper five bits (D800..DFFF).
       Fall back at the start of the block so pairs may span two blocks. */
    while (length - index >= 8) {
        __m128i block = _mm_loadu_si128((const __m128i *)(text + index));
        __m128i zero = _mm_cmpeq_epi16(block, _mm_setzero_si128());
        __m128i prefix = _mm_srli_epi16(block, 11);
        __m128i surrogate = _mm_cmpeq_epi16(prefix, _mm_set1_epi16(0xD800 >> 11));
        __m128i special = _mm_or_si128(zero, surrogate);

        if (_mm_movemask_epi8(special) != 0)
            return validate_result_text_scalar(text + index,
                                               length - index, err);
        index += 8;
    }
    while (index < length) {
        uint32_t unit = (uint16_t)text[index];

        if (unit == 0 || (unit >= 0xD800u && unit <= 0xDFFFu))
            return validate_result_text_scalar(text + index,
                                               length - index, err);
        ++index;
    }
    return true;
}

static bool fetch_result_path(const EVERYTHING3_RESULT_LIST *results, SIZE_T index,
                              bool name_only, wchar_t *scratch,
                              SIZE_T scratch_capacity, wchar_t **out,
                              size_t *out_length, Error *err)
{
    wchar_t *buffer = NULL;
    unsigned attempt;

    *out = NULL;
    *out_length = 0;
    for (attempt = 0; attempt < 4; ++attempt) {
        SIZE_T needed = name_only
            ? Everything3_GetResultNameW(results, index, NULL, 0)
            : Everything3_GetResultFullPathNameW(results, index, NULL, 0);
        SIZE_T capacity;
        SIZE_T copied;
        wchar_t *grown;
        wchar_t *target;

        if (needed < 2 || needed > (SIZE_T)INT_MAX ||
            needed > SIZE_MAX / sizeof(*buffer) - 1) {
            free(buffer);
            return row_fail(err, "EVERYTHING_IPC_ERROR", "invalid result path");
        }
        capacity = needed + 1;
        /* Borrow the caller's scratch for any property while it fits and
           no heap buffer has been allocated yet. */
        if (scratch != NULL && buffer == NULL && capacity <= scratch_capacity) {
            target = scratch;
        } else {
            grown = (wchar_t *)realloc(buffer, (size_t)capacity * sizeof(*buffer));
            if (grown == NULL) {
                free(buffer);
                return row_out_of_memory(err);
            }
            buffer = grown;
            target = buffer;
        }
        /* Non-zero sentinel so a stale NUL cannot fake a successful copy. */
        target[needed - 1] = L'\x01';
        copied = name_only
            ? Everything3_GetResultNameW(results, index, target, capacity)
            : Everything3_GetResultFullPathNameW(results, index, target, capacity);
        if (copied != needed - 1 || target[copied] != L'\0')
            continue;
        if (!validate_result_text(target, (size_t)copied, err)) {
            free(buffer);
            return false;
        }
        *out = target;
        *out_length = (size_t)copied;
        return true;
    }
    free(buffer);
    return row_fail(err, "EVERYTHING_IPC_ERROR", "invalid result path");
}

static size_t directory_length(const wchar_t *path, size_t length)
{
    size_t end = length;
    size_t base;
    size_t parent_length;

    while (end != 0 && is_path_separator(path[end - 1]))
        --end;
    base = end;
    while (base != 0 && !is_path_separator(path[base - 1]))
        --base;
    if (base == 0) return 0;
    parent_length = base;
    while (parent_length != 0 && is_path_separator(path[parent_length - 1]))
        --parent_length;
    if (parent_length == 0) {
        parent_length = base;
    } else if (parent_length == 2 &&
               ((path[0] >= L'A' && path[0] <= L'Z') ||
                (path[0] >= L'a' && path[0] <= L'z')) &&
               path[1] == L':' && base == 3 && is_path_separator(path[2])) {
        parent_length = 3;
    } else if (parent_length == 6 && path[0] == L'\\' &&
               path[1] == L'\\' && path[2] == L'?' &&
               path[3] == L'\\' &&
               ((path[4] >= L'A' && path[4] <= L'Z') ||
                (path[4] >= L'a' && path[4] <= L'z')) &&
               path[5] == L':' && base == 7 && is_path_separator(path[6])) {
        parent_length = 7;
    }
    return parent_length;
}

static bool derive_directory(const wchar_t *path, size_t length,
                             wchar_t **out, Error *err)
{
    *out = wide_slice_copy(path, directory_length(path, length));
    if (*out == NULL)
        return row_out_of_memory(err);
    return true;
}

typedef struct {
    size_t base;
    size_t body_end;
} NameParts;

static NameParts locate_name_parts(const wchar_t *path, size_t length, bool name_only)
{
    NameParts parts = {0, length};
    size_t scan = length;

    if (!name_only) {
        parts.base = length;
        while (parts.base != 0 && !is_path_separator(path[parts.base - 1]))
            --parts.base;
    }
    while (scan > parts.base && path[scan - 1] != L'.')
        --scan;
    /* A leading or trailing dot belongs to the file name body. */
    if (scan > parts.base + 1 && scan < length)
        parts.body_end = scan - 1;
    return parts;
}

static bool derive_extension(const wchar_t *path, size_t length,
                             NameParts parts, wchar_t *scratch,
                             size_t scratch_count, bool *borrowed,
                             wchar_t **out, Error *err)
{
    const wchar_t *text;
    size_t text_length;
    size_t index;

    *out = NULL;
    *borrowed = false;
    if (parts.body_end == length) {
        if (scratch != NULL && scratch_count >= 1) {
            scratch[0] = L'\0';
            *out = scratch;
            *borrowed = true;
            return true;
        }
        *out = wide_slice_copy(path, 0);
        if (*out == NULL)
            return row_out_of_memory(err);
        return true;
    }
    text = path + parts.body_end + 1;
    text_length = length - parts.body_end - 1;
    /* Only short pure-ASCII extensions borrow; anything else keeps the
       heap path with its existing checks and case mapping. */
    if (scratch != NULL && text_length < scratch_count) {
        for (index = 0; index < text_length; ++index) {
            wchar_t value = text[index];

            if (value == L'\0' || (uint32_t)value > 0x7Fu)
                break;
            if (value >= L'A' && value <= L'Z')
                value += L'a' - L'A';
            scratch[index] = value;
        }
        if (index == text_length) {
            scratch[text_length] = L'\0';
            *out = scratch;
            *borrowed = true;
            return true;
        }
    }
    return lowercase_wide(text, text_length, out, err);
}

static bool ascii_digit(wchar_t value)
{
    return value >= L'0' && value <= L'9';
}

static unsigned year_from_body(const wchar_t *path, NameParts parts)
{
    size_t base = parts.base;
    size_t body_end = parts.body_end;
    size_t index;

    for (index = base; index < body_end;) {
        size_t start;
        unsigned year;

        if (!ascii_digit(path[index])) {
            ++index;
            continue;
        }
        start = index;
        while (index < body_end && ascii_digit(path[index]))
            ++index;
        if (index - start != 4)
            continue;
        year = (unsigned)(path[start] - L'0') * 1000u
             + (unsigned)(path[start + 1] - L'0') * 100u
             + (unsigned)(path[start + 2] - L'0') * 10u
             + (unsigned)(path[start + 3] - L'0');
        if (year >= 1900u && year <= 2099u)
            return year;
    }
    return 0;
}

unsigned derive_name_year(const wchar_t *path, size_t length)
{
    return year_from_body(path, locate_name_parts(path, length, false));
}

static uint64_t known_modified(uint64_t value)
{
    return value == 0 || value == UINT64_MAX ? UINT64_MAX : value;
}

static bool read_size(const EVERYTHING3_RESULT_LIST *results, SIZE_T index,
                      uint64_t *out, Error *err)
{
    uint64_t value = Everything3_GetResultSize(results, index);

    if (value == UINT64_MAX && Everything3_GetLastError() != EVERYTHING3_OK)
        return row_fail(err, "EVERYTHING_IPC_ERROR", "Everything IPC request failed");
    *out = value;
    return true;
}

static bool read_modified(const EVERYTHING3_RESULT_LIST *results, SIZE_T index,
                          uint64_t *out, Error *err)
{
    uint64_t value = Everything3_GetResultDateModified(results, index);

    if (value == UINT64_MAX && Everything3_GetLastError() != EVERYTHING3_OK)
        return row_fail(err, "EVERYTHING_IPC_ERROR", "Everything IPC request failed");
    *out = known_modified(value);
    return true;
}

static unsigned local_year(uint64_t modified)
{
    ULARGE_INTEGER value;
    FILETIME utc;
    FILETIME local;
    SYSTEMTIME system_time;

    if (modified == UINT64_MAX)
        return 0;
    value.QuadPart = modified;
    utc.dwLowDateTime = value.LowPart;
    utc.dwHighDateTime = value.HighPart;
    if (!FileTimeToLocalFileTime(&utc, &local) ||
        !FileTimeToSystemTime(&local, &system_time))
        return 0;
    return system_time.wYear;
}

static const char *size_bucket(uint64_t size)
{
    if (size == UINT64_MAX)
        return "unknown";
    if (size == 0)
        return "0";
    if (size < UINT64_C(1024))
        return "1-1023";
    if (size < UINT64_C(1048576))
        return "1KiB-1MiB";
    if (size < UINT64_C(1073741824))
        return "1MiB-1GiB";
    return "1GiB+";
}

bool load_row(AggRow *row, const EVERYTHING3_RESULT_LIST *results,
              SIZE_T index, const Request *req, Error *err)
{
    return load_row_scratch(row, results, index, req, NULL, err);
}

bool load_row_scratch(AggRow *row, const EVERYTHING3_RESULT_LIST *results,
                      SIZE_T index, const Request *req,
                      AggScratch *scratch, Error *err)
{
    AggRow loaded;
    wchar_t name_buffer[128];
    wchar_t *text = NULL;
    size_t path_length = 0;
    DWORD text_property;
    bool need_modified;
    bool need_name_year;
    bool need_extension;

    memset(&loaded, 0, sizeof(loaded));
    loaded.size = UINT64_MAX;
    loaded.modified = UINT64_MAX;
    if (row == NULL || results == NULL || req == NULL)
        return row_fail(err, "INVALID_ARGUMENT", "invalid aggregate row request");

    if (!read_size(results, index, &loaded.size, err))
        goto failed;
    need_name_year = has_year_filter(req) || (req->group_by & GROUP_NAME_YEAR) != 0;
    need_extension = (req->group_by & GROUP_EXT) != 0;
    text_property = aggregate_text_property(req);
    need_modified = req->top != 0 || (req->group_by & GROUP_YEAR) != 0;
    if (text_property != EVERYTHING3_INVALID_PROPERTY_ID) {
        bool name_only = text_property == EVERYTHING3_PROPERTY_ID_NAME;
        wchar_t *path_scratch = NULL;
        SIZE_T path_scratch_capacity = 0;

        /* NAME keeps its local buffer; FULL_PATH borrows scratch->path. */
        if (name_only) {
            path_scratch = name_buffer;
            path_scratch_capacity = sizeof(name_buffer) / sizeof(name_buffer[0]);
        } else if (scratch != NULL) {
            path_scratch = scratch->path;
            path_scratch_capacity = AGGREGATE_PATH_SCRATCH;
        }
        if (!fetch_result_path(results, index, name_only, path_scratch,
                               path_scratch_capacity, &text, &path_length, err))
            goto failed;
        /* Only owned storage or a borrowed FULL_PATH outlives this call. */
        if (text != name_buffer) {
            loaded.path = text;
            if (text == path_scratch)
                loaded.borrowed_path_length = (uint32_t)path_length;
        }
    }
    if (need_modified) {
        if (!read_modified(results, index, &loaded.modified, err))
            goto failed;
    }
    if ((req->group_by & GROUP_DIR) != 0) {
        if (!derive_directory(text, path_length,
                              &loaded.directory, err))
            goto failed;
    }
    if (need_extension || need_name_year) {
        NameParts parts = locate_name_parts(text, path_length,
                                            text_property == EVERYTHING3_PROPERTY_ID_NAME);
        if (need_extension &&
            !derive_extension(text, path_length, parts,
                              scratch != NULL ? scratch->extension : NULL,
                              AGGREGATE_EXTENSION_SCRATCH,
                              &loaded.extension_borrowed,
                              &loaded.extension, err))
            goto failed;
        if (need_name_year)
            loaded.name_year = year_from_body(text, parts);
    }
    if ((req->group_by & GROUP_YEAR) != 0)
        loaded.year = local_year(loaded.modified);
    if ((req->group_by & GROUP_SIZE) != 0)
        loaded.bucket = size_bucket(loaded.size);
    *row = loaded;
    return true;

failed:
    free_row(&loaded);
    return false;
}

void free_row(AggRow *row)
{
    if (row == NULL)
        return;
    /* Borrowed path and extension live in the caller's scratch, not here. */
    if (row->borrowed_path_length == 0)
        free(row->path);
    free(row->directory);
    if (!row->extension_borrowed)
        free(row->extension);
    memset(row, 0, sizeof(*row));
}

bool own_path(AggRow *row, Error *err)
{
    wchar_t *copy;

    if (row == NULL || row->path == NULL)
        return row_fail(err, "INVALID_ARGUMENT", "invalid aggregate row request");
    if (row->borrowed_path_length == 0)
        return true;
    copy = wide_slice_copy(row->path, row->borrowed_path_length);
    if (copy == NULL)
        return row_out_of_memory(err);
    row->path = copy;
    row->borrowed_path_length = 0;
    return true;
}

static yyjson_mut_val *wide_slice_value(yyjson_mut_doc *doc,
                                        const wchar_t *text, size_t length)
{
    char *utf8 = NULL;
    size_t utf8_length = 0;
    yyjson_mut_val *value = NULL;

    if (wide_to_utf8(text, length, &utf8, &utf8_length)) {
        value = yyjson_mut_strncpy(doc, utf8, utf8_length);
        free(utf8);
    }
    return value;
}

static yyjson_mut_val *wide_string_value(yyjson_mut_doc *doc,
                                         const wchar_t *text)
{
    if (doc == NULL || text == NULL) return NULL;
    return wide_slice_value(doc, text, wcslen(text));
}

yyjson_mut_val *row_path(yyjson_mut_doc *doc, const AggRow *row)
{
    if (doc == NULL || row == NULL)
        return NULL;
    return wide_string_value(doc, row->path);
}

yyjson_mut_val *row_key(yyjson_mut_doc *doc, const AggRow *row, uint32_t by)
{
    if (doc == NULL || row == NULL)
        return NULL;
    switch (by) {
    case GROUP_EXT:
        return wide_string_value(doc, row->extension);
    case GROUP_DIR:
        return wide_string_value(doc, row->directory);
    case GROUP_YEAR:
        if (row->year == 0)
            return yyjson_mut_null(doc);
        return yyjson_mut_uint(doc, (uint64_t)row->year);
    case GROUP_NAME_YEAR:
        if (row->name_year == 0)
            return yyjson_mut_null(doc);
        return yyjson_mut_uint(doc, (uint64_t)row->name_year);
    case GROUP_SIZE: {
        const char *bucket = row->bucket != NULL
                           ? row->bucket : size_bucket(row->size);
        return yyjson_mut_strncpy(doc, bucket, strlen(bucket));
    }
    default:
        return NULL;
    }
}

static bool format_utc(uint64_t modified, char output[21])
{
    ULARGE_INTEGER value;
    FILETIME utc;
    SYSTEMTIME system_time;
    int written;

    if (modified == 0 || modified == UINT64_MAX)
        return false;
    value.QuadPart = modified - modified % UINT64_C(10000000);
    utc.dwLowDateTime = value.LowPart;
    utc.dwHighDateTime = value.HighPart;
    if (!FileTimeToSystemTime(&utc, &system_time))
        return false;
    written = snprintf(output, 21, "%04u-%02u-%02uT%02u:%02u:%02uZ",
                       system_time.wYear, system_time.wMonth, system_time.wDay,
                       system_time.wHour, system_time.wMinute,
                       system_time.wSecond);
    return written == 20;
}

/* Use the same file name, directory, size and time rules as aggregation.
   Projection preserves extension case and also includes folder rows. */
bool append_projection(const Request *req, const EVERYTHING3_RESULT_LIST *results,
                       SIZE_T index, const wchar_t *path, size_t length,
                       yyjson_mut_doc *doc, yyjson_mut_val *items,
                       uint64_t *minimum_bytes, Error *err)
{
    bool folder = Everything3_IsFolderResult(results, index);
    size_t end = length;
    uint64_t size = UINT64_MAX, modified = UINT64_MAX, created = UINT64_MAX;
    char stamp[21];

    /* Even beyond budget, surface later property errors before OUTPUT_LIMIT. */
    if (!folder && (req->column_mask & (1u << COL_SIZE)) &&
        !read_size(results, index, &size, err)) return false;
    if ((req->column_mask & (1u << COL_MODIFIED)) &&
        !read_modified(results, index, &modified, err)) return false;
    if (req->column_mask & (1u << COL_CREATED)) {
        created = Everything3_GetResultDateCreated(results, index);
        if (created == UINT64_MAX && Everything3_GetLastError() != EVERYTHING3_OK)
            return row_fail(err, "EVERYTHING_IPC_ERROR", "Everything IPC request failed");
    }
    if (req->max_bytes && *minimum_bytes >= req->max_bytes) return true;
    while (end && is_path_separator(path[end - 1])) --end;
    NameParts parts = locate_name_parts(path, end, false);
    yyjson_mut_val *item = yyjson_mut_obj(doc);
    if (!item) return row_out_of_memory(err);
    *minimum_bytes += 2; /* braces, excluding commas and array framing */
    for (unsigned i = 0; i < req->column_count; ++i) {
        unsigned id = req->columns[i];
        const char *key = column_name(id);
        yyjson_mut_val *val = NULL;
        if (id == COL_IS_DIR) {
            val = yyjson_mut_bool(doc, folder);
        } else if (id == COL_SIZE) {
            val = size == UINT64_MAX ? yyjson_mut_null(doc) : yyjson_mut_uint(doc, size);
        } else if (id == COL_MODIFIED || id == COL_CREATED) {
            val = format_utc(id == COL_MODIFIED ? modified : created, stamp)
                ? yyjson_mut_strncpy(doc, stamp, 20) : yyjson_mut_null(doc);
        } else {
            const wchar_t *text = path;
            size_t count = length;
            if (id == COL_NAME) {
                text += parts.base;
                count = end - parts.base;
            } else if (id == COL_DIR) {
                count = directory_length(path, length);
            } else if (id == COL_EXTENSION) {
                size_t start = !folder && parts.body_end < end ? parts.body_end + 1 : end;
                text += start;
                count = end - start;
            }
            val = wide_slice_value(doc, text, count);
        }
        if (!val || !yyjson_mut_obj_add_val(doc, item, key, val))
            return row_out_of_memory(err);
        /* Only a lower bound; emit_doc checks the escaped line including LF. */
        *minimum_bytes += strlen(key) + 3 +
            (yyjson_mut_is_str(val) ? yyjson_mut_get_len(val) + 2 : 1);
    }
    if (!yyjson_mut_arr_add_val(items, item)) return row_out_of_memory(err);
    return true;
}

yyjson_mut_val *row_item(yyjson_mut_doc *doc, const AggRow *row)
{
    char *utf8 = NULL;
    size_t utf8_length = 0;
    bool has_utf8;
    yyjson_mut_val *item;
    char modified_utc[21];

    if (doc == NULL || row == NULL || row->path == NULL)
        return NULL;
    has_utf8 = wide_to_utf8(row->path, wcslen(row->path),
                            &utf8, &utf8_length);
    item = yyjson_mut_obj(doc);
    if (item == NULL) {
        free(utf8);
        return NULL;
    }
    if (!has_utf8 ||
        !yyjson_mut_obj_add_strncpy(doc, item, "path", utf8, utf8_length)) {
        free(utf8);
        return NULL;
    }
    free(utf8);
    if (row->size == UINT64_MAX) {
        if (!yyjson_mut_obj_add_null(doc, item, "size_bytes"))
            return NULL;
    } else if (!yyjson_mut_obj_add_uint(doc, item, "size_bytes", row->size)) {
        return NULL;
    }
    if (format_utc(row->modified, modified_utc)) {
        if (!yyjson_mut_obj_add_strncpy(doc, item, "modified_utc",
                                        modified_utc, 20))
            return NULL;
    } else if (!yyjson_mut_obj_add_null(doc, item, "modified_utc")) {
        return NULL;
    }
    return item;
}
