#ifndef PATHLILT_H
#define PATHLILT_H

#include <windows.h>
#include <stdint.h>
#include <stdbool.h>
#include <yyjson.h>

enum {
    COL_FULL_PATH, COL_NAME, COL_DIR, COL_EXTENSION, COL_IS_DIR,
    COL_SIZE, COL_MODIFIED, COL_CREATED, COL_COUNT
};

static inline const char *column_name(unsigned column)
{
    static const char *const names[COL_COUNT] = {
        "full_path", "name", "dir", "extension", "is_dir",
        "size_bytes", "date_modified", "date_created"
    };
    return names[column];
}

typedef struct {
    wchar_t *query;
    uint8_t columns[COL_COUNT], column_count;
    uint32_t column_mask;
    uint32_t limit, offset, sort;
    bool descending, count_only, include_meta, report_matched, require_all;
    bool aggregate;
    uint32_t group_by, top, rank, group_limit, scan_limit;
    uint32_t intent, max_bytes;
    uint32_t name_year;
    bool name_year_missing;
    bool year_set_active;
    bool year_set_exclude;
    bool year_set[201];
    wchar_t *batch[8];
    uint32_t batch_count;
} Request;

enum {
    INTENT_NONE = 0,
    INTENT_COUNT,
    INTENT_PATHS,
    INTENT_LATEST,
    INTENT_LARGEST,
    INTENT_SUMMARY,
    INTENT_GROUPS,
    INTENT_SIZES,
    INTENT_TOP
};
enum {
    GROUP_EXT = 1,
    GROUP_DIR = 2,
    GROUP_YEAR = 4,
    GROUP_SIZE = 8,
    GROUP_NAME_YEAR = 16
};
enum { RANK_LARGEST = 0, RANK_SMALLEST = 1, RANK_LATEST = 2, RANK_OLDEST = 3 };

typedef struct {
    const char *code, *message;
    int exit;
} Error;

static inline bool has_year_filter(const Request *r)
{
    return r != NULL &&
           (r->name_year != 0 || r->name_year_missing || r->year_set_active);
}

static inline bool matches_year(const Request *r, unsigned year)
{
    unsigned index;

    if (r == NULL)
        return false;
    if (r->name_year_missing)
        return year == 0;
    if (r->name_year != 0)
        return year == r->name_year;
    if (!r->year_set_active)
        return true;
    if (year == 0)
        index = 200;
    else if (year >= 1900 && year <= 2099)
        index = year - 1900;
    else
        return r->year_set_exclude;
    return r->year_set_exclude ? !r->year_set[index] : r->year_set[index];
}

bool uint_range(yyjson_val *value, uint32_t low, uint32_t high, uint32_t *out);
bool validate_condition(yyjson_val *value, bool scalar, Error *err);
bool parse_contract(yyjson_val *obj, Request *req, Error *err);
bool parse_request(yyjson_val *obj, Request *req, Error *err, bool normalize,
                   bool guided);
bool run_query(const Request *req, const wchar_t *instance, yyjson_mut_doc *doc, Error *err);
void close_client(void);

#endif
