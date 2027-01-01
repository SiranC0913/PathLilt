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

/* Scratch capacity used by aggregate_results: one wchar_t[32] per row.
   load_row_scratch may borrow extension_scratch for the empty extension or
   an ASCII extension of 1..capacity-1 chars and then sets
   row->extension_borrowed. Borrowed text lives only in the caller's scratch:
   free_row skips it, and a row that outlives the scratch must first be
   materialised by the caller. Every other extension stays heap-owned with
   the unchanged validation, case mapping and allocation behaviour. */
#define AGGREGATE_EXTENSION_SCRATCH 32

typedef struct {
    wchar_t *path, *directory, *extension;
    uint64_t size, modified;
    unsigned year;
    unsigned name_year;
    const char *bucket;
    bool extension_borrowed;
} AggRow;

unsigned derive_name_year(const wchar_t *path, size_t length);
bool validate_result_text(const wchar_t *text, size_t length, Error *err);
bool load_row(AggRow *row, const EVERYTHING3_RESULT_LIST *results, SIZE_T index,
              const Request *req, Error *err);
bool load_row_scratch(AggRow *row, const EVERYTHING3_RESULT_LIST *results,
                      SIZE_T index, const Request *req,
                      wchar_t *extension_scratch,
                      size_t extension_scratch_count, Error *err);
void free_row(AggRow *row);
yyjson_mut_val *row_key(yyjson_mut_doc *doc, const AggRow *row, uint32_t by);
yyjson_mut_val *row_path(yyjson_mut_doc *doc, const AggRow *row);
yyjson_mut_val *row_item(yyjson_mut_doc *doc, const AggRow *row);
bool aggregate_results(const Request *req, const EVERYTHING3_RESULT_LIST *results,
                       yyjson_mut_doc *doc, Error *err);

#endif
