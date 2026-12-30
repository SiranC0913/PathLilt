#ifndef AGGREGATE_H
#define AGGREGATE_H

#include "pathlilt.h"

#define EVERYTHING3_USERAPI
#include "Everything3.h"

typedef struct {
    wchar_t *path, *directory, *extension;
    uint64_t size, modified;
    unsigned year;
    unsigned name_year;
    const char *bucket;
} AggRow;

unsigned derive_name_year(const wchar_t *path, size_t length);
bool load_row(AggRow *row, const EVERYTHING3_RESULT_LIST *results, SIZE_T index,
              const Request *req, Error *err);
void free_row(AggRow *row);
yyjson_mut_val *row_key(yyjson_mut_doc *doc, const AggRow *row, uint32_t by);
yyjson_mut_val *row_path(yyjson_mut_doc *doc, const AggRow *row);
yyjson_mut_val *row_item(yyjson_mut_doc *doc, const AggRow *row);
bool aggregate_results(const Request *req, const EVERYTHING3_RESULT_LIST *results,
                       yyjson_mut_doc *doc, Error *err);

#endif
