#ifndef AGGREGATE_H
#define AGGREGATE_H

#include "pathlilt.h"

#define EVERYTHING3_USERAPI
#include "Everything3.h"

/* Keep SDK property selection and row decoding in sync. */
static inline DWORD aggregate_text_property(const Request *req)
{
    if (req->top != 0 || (req->group_by & GROUP_DIR) != 0)
        return EVERYTHING3_PROPERTY_ID_FULL_PATH;
    if (has_year_filter(req) || (req->group_by & (GROUP_EXT | GROUP_NAME_YEAR)) != 0)
        return EVERYTHING3_PROPERTY_ID_NAME;
    return EVERYTHING3_INVALID_PROPERTY_ID;
}

/* Reused across rows. Retained paths and group keys must own their text
   before the next load. ASCII extensions need one terminator slot. The
   FULL_PATH fetch needs two spare units (terminator and SDK copy margin). */
#define AGGREGATE_EXTENSION_SCRATCH 32
#define AGGREGATE_PATH_SCRATCH 512

typedef struct {
    wchar_t path[AGGREGATE_PATH_SCRATCH];
    wchar_t extension[AGGREGATE_EXTENSION_SCRATCH];
} AggScratch;

typedef struct {
    wchar_t *path, *directory, *extension;
    uint64_t size, modified;
    unsigned year;
    unsigned name_year;
    const char *bucket;
    /* Non-zero marks a borrowed FULL_PATH of this UTF-16 length (no NUL). */
    uint32_t borrowed_path_length;
    bool extension_borrowed;
} AggRow;

unsigned derive_name_year(const wchar_t *path, size_t length);
bool validate_result_text(const wchar_t *text, size_t length, Error *err);
bool load_row(AggRow *row, const EVERYTHING3_RESULT_LIST *results, SIZE_T index,
              const Request *req, Error *err);
bool load_row_scratch(AggRow *row, const EVERYTHING3_RESULT_LIST *results,
                      SIZE_T index, const Request *req,
                      AggScratch *scratch, Error *err);
void free_row(AggRow *row);
/* Copy a borrowed path into row-owned storage; the row is untouched on OOM. */
bool own_path(AggRow *row, Error *err);
yyjson_mut_val *row_key(yyjson_mut_doc *doc, const AggRow *row, uint32_t by);
yyjson_mut_val *row_path(yyjson_mut_doc *doc, const AggRow *row);
bool append_projection(const Request *req, const EVERYTHING3_RESULT_LIST *results,
                       SIZE_T index, const wchar_t *path, size_t length,
                       yyjson_mut_doc *doc, yyjson_mut_val *items,
                       uint64_t *minimum_bytes, Error *err);
yyjson_mut_val *row_item(yyjson_mut_doc *doc, const AggRow *row);
bool aggregate_results(const Request *req, const EVERYTHING3_RESULT_LIST *results,
                       yyjson_mut_doc *doc, Error *err);

#endif
