#include "pathlilt.h"
#include <fcntl.h>
#include <io.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define VERSION_TEXT "PathLilt 0.10.0-dev"
#define LINE_MAX_BYTES 65536

static const char help_text[] =
    VERSION_TEXT "\n"
    "Usage:\n"
    "  pathlilt.exe [--instance NAME] --query TEXT [--sort name|path|size|extension|modified|created]\n"
    "      [--descending] [--limit 1..50000] [--offset 0..2147483647] [--include-meta] [--count-only]\n"
    "      [--fields LIST]\n"
    "      [--name-year 1900..2099 | --name-year-missing | --name-year-in LIST |\n"
    "       --name-year-not-in LIST] [--scan-limit 1..250000]\n"
    "  pathlilt.exe [--instance NAME] --query TEXT --intent INTENT [intent options]\n"
    "      count\n"
    "      paths          [--limit N] [--offset N] [--include-meta] [--fields LIST]\n"
    "      latest|largest [--limit N] [--offset N] [--include-meta] [--fields LIST]\n"
    "      summary        [--scan-limit N]\n"
    "      groups|sizes   --group-by DIMENSIONS [--group-limit N] [--scan-limit N]\n"
    "      top            --top N [--rank R] [--group-by DIMENSIONS] [--group-limit N] [--scan-limit N]\n"
    "      INTENT is one lowercase name; unlisted options are rejected.\n"
    "  pathlilt.exe [--instance NAME] --query TEXT --aggregate [--group-by DIMENSIONS]\n"
    "      [--rank largest|smallest|latest|oldest] [--top 1..50] [--group-limit 1..1000]\n"
    "      [--scan-limit 1..250000]\n"
    "      rank requires top; group-limit requires group-by.\n"
    "      DIMENSIONS: extension,directory,year,size_bucket,name_year (comma-separated, lowercase)\n"
    "  pathlilt.exe [--instance NAME] --worker [--normalize] [--guided]\n"
    "  pathlilt.exe [--instance NAME] --worker --contract  (result requests)\n"
    "  pathlilt.exe [--instance NAME] --doctor\n"
    "  --fields LIST          distinct comma-separated keys, in output order:\n"
    "                         full_path,name,dir,extension,is_dir,size_bytes,date_modified,date_created\n"
    "  pathlilt.exe --help | --version\n"
    "  --name-year N          match files by year N (1900..2099) in the file name body\n"
    "  --name-year-missing    match files with no year (1900..2099) in the file name body\n"
    "  --name-year-in LIST    comma-separated years (1900..2099) or missing; no spaces,\n"
    "                         leading zeros, or empty items\n"
    "  --name-year-not-in LIST exclude listed years (1900..2099); keep no-year files unless\n"
    "                         missing is included; no spaces, leading zeros, or empty items\n"
    "      Year filters apply to all intents and legacy queries, are mutually exclusive, and never\n"
    "      match directories. --scan-limit N (1..250000, default 100000) is accepted for aggregate\n"
    "      and year-filtered queries.\n"
    "  --normalize            with --worker only: ignore boolean include_meta:false for explicit\n"
    "                         count, summary, groups, sizes, or top intent; all else stays strict\n"
    "  --guided               Worker only: top is global; use top_each with group_by.\n"
    "                         Explicit summary may pass an array of\n"
    "                         2..8 query strings and return a JSON array in input order\n"
    "  --max-bytes N (128..16777216) limits successful UTF-8 JSON output including the trailing LF.\n";

static void set_error(Error *err, const char *code, const char *message, int exit_code) {
    err->code = code; err->message = message; err->exit = exit_code;
}

static void invalid_argument(Error *err, const char *message) {
    set_error(err, "INVALID_ARGUMENT", message, 3);
}

static bool write_all(HANDLE out, const void *data, size_t len) {
    const char *p = (const char *)data;
    while (len) {
        DWORD want = len > 0x7fffffffU ? 0x7fffffffU : (DWORD)len, wrote = 0;
        if (!WriteFile(out, p, want, &wrote, NULL) || !wrote) return false;
        p += wrote; len -= wrote;
    }
    return true;
}

static bool emit_error(HANDLE out, const Error *err) {
    char buf[384];
    int n = snprintf(buf, sizeof buf, "{\"error\":{\"code\":\"%s\",\"message\":\"%s\",\"exit\":%d}}\n",
                     err->code, err->message, err->exit);
    return n > 0 && (size_t)n < sizeof buf && write_all(out, buf, (size_t)n);
}

static bool is_unicode_space(uint32_t c) {
    return c == 0x20 || (c >= 0x2000 && c <= 0x200a) || c == 0xa0 || c == 0x1680 ||
           c == 0x2028 || c == 0x2029 || c == 0x202f || c == 0x205f || c == 0x3000 || c == 0x85;
}

static bool valid_wide(const wchar_t *s) {
    for (size_t i = 0; s[i]; ++i) {
        uint32_t c = (uint16_t)s[i];
        if (c >= 0xd800 && c <= 0xdbff) {
            uint32_t lo = (uint16_t)s[i + 1];
            if (lo < 0xdc00 || lo > 0xdfff) return false;
            ++i;
        } else if (c >= 0xdc00 && c <= 0xdfff) return false;
    }
    return true;
}

static bool valid_instance(const wchar_t *s) {
    bool content = false;
    if (!s || !*s || !valid_wide(s)) return false;
    for (size_t i = 0; s[i]; ++i) {
        uint32_t c = (uint16_t)s[i];
        if (c >= 0xd800 && c <= 0xdbff) {
            uint32_t lo = (uint16_t)s[++i];
            c = 0x10000 + ((c - 0xd800) << 10) + (lo - 0xdc00);
        }
        if (c <= 0x1f || (c >= 0x7f && c <= 0x9f) || c == '\\' || c == '/') return false;
        if (!is_unicode_space(c)) content = true;
    }
    return content;
}

static char *wide_to_utf8(const wchar_t *w) {
    size_t wl = wcslen(w);
    if (wl > (size_t)INT_MAX) return NULL;
    int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, (int)wl, NULL, 0, NULL, NULL);
    if (wl && n <= 0) return NULL;
    char *s = (char *)malloc((size_t)n + 1);
    if (!s) return NULL;
    if (wl && WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, (int)wl, s, n, NULL, NULL) != n) {
        free(s); return NULL;
    }
    s[n] = 0; return s;
}

static int emit_doc(HANDLE out, yyjson_mut_doc *doc, uint32_t max_bytes, Error *err) {
    size_t len = 0;
    char *json = yyjson_mut_write(doc, YYJSON_WRITE_NEWLINE_AT_END, &len);
    if (!json) {
        set_error(err, "OUT_OF_MEMORY", "failed to encode output JSON", 7);
        emit_error(out, err);
        return 7;
    }
    if (max_bytes && len > (size_t)max_bytes) {
        free(json);
        set_error(err, "OUTPUT_LIMIT", "output exceeds max bytes limit", 3);
        return emit_error(out, err) ? 3 : 7;
    }
    bool ok = write_all(out, json, len);
    free(json);
    return ok ? 0 : 7;
}

static int report_error(HANDLE out, const Error *err) {
    emit_error(out, err); return 3;
}

static int bad_cli(HANDLE out, const char *message) {
    Error err; invalid_argument(&err, message); return report_error(out, &err);
}

static bool parse_u64_n(const wchar_t *s, size_t len, uint64_t *out) {
    uint64_t value = 0;
    if (!len) return false;
    for (size_t i = 0; i < len; ++i) {
        if (s[i] < L'0' || s[i] > L'9') return false;
        unsigned digit = (unsigned)(s[i] - L'0');
        if (value > (UINT64_MAX - digit) / 10) return false;
        value = value * 10 + digit;
    }
    *out = value; return true;
}

static bool parse_u64(const wchar_t *s, uint64_t *out) {
    return parse_u64_n(s, wcslen(s), out);
}

static int add_name_year_list(yyjson_mut_doc *doc, yyjson_mut_val *obj,
                              const char *key, const wchar_t *list) {
    yyjson_mut_val *arr = yyjson_mut_obj_add_arr(doc, obj, key);
    const wchar_t *token = list;
    if (!arr) return -1;
    for (;;) {
        const wchar_t *end = token;
        while (*end && *end != L',') ++end;
        size_t len = (size_t)(end - token);
        if (!len) return 0;
        if (len == 7 && !wmemcmp(token, L"missing", 7)) {
            if (!yyjson_mut_arr_add_null(doc, arr)) return -1;
        } else {
            uint64_t year;
            if (token[0] == L'0' && len > 1) return 0;
            if (!parse_u64_n(token, len, &year)) return 0;
            if (!yyjson_mut_arr_add_uint(doc, arr, year)) return -1;
        }
        if (!*end) return 1;
        token = end + 1;
    }
}

static bool add_wide_string(yyjson_mut_doc *doc, yyjson_mut_val *obj, const char *key, const wchar_t *value) {
    if (!valid_wide(value)) return false;
    char *utf8 = wide_to_utf8(value);
    if (!utf8) return false;
    bool ok = yyjson_mut_obj_add_strcpy(doc, obj, key, utf8);
    free(utf8); return ok;
}

static void free_request(Request *req) {
    free(req->query);
    for (uint32_t i = 0; i < req->batch_count; ++i) free(req->batch[i]);
}

/* Only guided summary accepts arrays. All entries share the same options.
   Keep results in one document, with a separate node for every array slot. */
static bool run_request(const Request *req, const wchar_t *instance,
                        yyjson_mut_doc *doc, Error *err) {
    if (!req->batch_count) return run_query(req, instance, doc, err);

    yyjson_mut_val *items = yyjson_mut_arr(doc);
    if (!items) goto oom;
    Request single = *req;
    single.batch_count = 0;
    for (uint32_t i = 0; i < req->batch_count; ++i) {
        uint32_t j = 0;
        while (j < i && wcscmp(req->batch[j], req->batch[i])) ++j;
        yyjson_mut_val *value;
        if (j < i) {
            value = yyjson_mut_val_mut_copy(doc, yyjson_mut_arr_get(items, j));
        } else {
            single.query = req->batch[i];
            yyjson_mut_doc_set_root(doc, NULL);
            if (!run_query(&single, instance, doc, err)) return false;
            value = yyjson_mut_doc_get_root(doc);
        }
        if (!value || !yyjson_mut_arr_append(items, value)) goto oom;
    }
    yyjson_mut_doc_set_root(doc, items);
    return true;
oom:
    set_error(err, "OUT_OF_MEMORY", "memory allocation failed", 7);
    return false;
}

static int handle_line(HANDLE out, const char *line, size_t len,
                       const wchar_t *instance, bool normalize, bool guided, bool contract) {
    Error err;
    if (memchr(line, 0, len)) {
        invalid_argument(&err, "worker line contains a NUL byte");
        return emit_error(out, &err) ? 0 : 7;
    }
    yyjson_read_err read_err;
    yyjson_doc *input = yyjson_read_opts((char *)line, len, YYJSON_READ_NOFLAG, NULL, &read_err);
    if (!input) {
        if (read_err.code == YYJSON_READ_ERROR_MEMORY_ALLOCATION)
            set_error(&err, "OUT_OF_MEMORY", "memory allocation failed", 7);
        else invalid_argument(&err, "invalid UTF-8 JSON request line");
        return emit_error(out, &err) ? 0 : 7;
    }
    Request req;
    yyjson_val *root = yyjson_doc_get_root(input);
    bool parsed = contract ? parse_contract(root, &req, &err)
                           : parse_request(root, &req, &err, normalize, guided);
    if (!parsed) {
        yyjson_doc_free(input); return emit_error(out, &err) ? 0 : 7;
    }
    yyjson_doc_free(input);
    yyjson_mut_doc *doc = yyjson_mut_doc_new(NULL);
    if (!doc) {
        free_request(&req);
        set_error(&err, "OUT_OF_MEMORY", "memory allocation failed", 7);
        return emit_error(out, &err) ? 0 : 7;
    }
    bool ok = run_request(&req, instance, doc, &err);
    free_request(&req);
    int status = 0;
    if (ok) {
        status = emit_doc(out, doc, req.max_bytes, &err);
        if (status == 3) status = 0;
    }
    else if (!emit_error(out, &err)) status = 7;
    yyjson_mut_doc_free(doc); return status;
}

static int run_worker(HANDLE out, HANDLE in, const wchar_t *instance,
                      bool normalize, bool guided, bool contract) {
    char line[LINE_MAX_BYTES], chunk[8192];
    size_t len = 0;
    bool overflow = false;
    for (;;) {
        DWORD count = 0, i;
        if (!ReadFile(in, chunk, sizeof chunk, &count, NULL)) {
            DWORD e = GetLastError();
            if (e == ERROR_HANDLE_EOF || e == ERROR_BROKEN_PIPE) break;
            Error err; set_error(&err, "IO_ERROR", "failed to read worker input", 7);
            emit_error(out, &err); return 7;
        }
        if (!count) break;
        for (i = 0; i < count; ++i) {
            unsigned char c = (unsigned char)chunk[i];
            if (c == '\n') {
                int status;
                if (overflow) {
                    Error err; invalid_argument(&err, "worker line exceeds 65536 bytes");
                    status = emit_error(out, &err) ? 0 : 7;
                } else status = handle_line(out, line, len, instance, normalize, guided, contract);
                len = 0; overflow = false;
                if (status) return status;
            } else if (!overflow) {
                if (len < sizeof line) line[len++] = (char)c;
                else overflow = true;
            }
        }
    }
    if (overflow) {
        Error err; invalid_argument(&err, "worker line exceeds 65536 bytes");
        return emit_error(out, &err) ? 0 : 7;
    }
    return len ? handle_line(out, line, len, instance, normalize, guided, contract) : 0;
}

enum { C_INSTANCE = 1, C_QUERY = 2, C_SORT = 4, C_DESC = 8, C_LIMIT = 16,
       C_OFFSET = 32, C_META = 64, C_COUNT = 128, C_WORKER = 256, C_AGGREGATE = 512,
       C_GROUP_BY = 1024, C_RANK = 2048, C_TOP = 4096, C_GROUP_LIMIT = 8192,
       C_SCAN_LIMIT = 16384, C_INTENT = 32768, C_MAX_BYTES = 65536,
       C_NAME_YEAR = 131072, C_NAME_YEAR_MISSING = 262144,
       C_NAME_YEAR_IN = 524288, C_NAME_YEAR_NOT_IN = 1048576,
       C_NORMALIZE = 2097152, C_GUIDED = 4194304, C_CONTRACT = 8388608,
       C_FIELDS = 16777216, C_DOCTOR = 33554432 };

/* Exercise the usual IPC, viewport and retry path without requesting any
   result properties. Never print the count, instance name or local paths. */
static int doctor(HANDLE out, const wchar_t *instance) {
    Request req = { .query = L"*", .limit = 50, .count_only = true };
    Error err;
    yyjson_mut_doc *doc = yyjson_mut_doc_new(NULL);
    int status;
    if (!doc) {
        set_error(&err, "OUT_OF_MEMORY", "memory allocation failed", 7);
        return report_error(out, &err);
    }
    if (run_query(&req, instance, doc, &err)) {
        const char *line = instance
            ? "{\"ok\":true,\"instance\":\"named\",\"search\":true}\n"
            : "{\"ok\":true,\"instance\":\"default\",\"search\":true}\n";
        status = write_all(out, line, strlen(line)) ? 0 : 7;
    } else {
        status = report_error(out, &err);
    }
    yyjson_mut_doc_free(doc);
    close_client();
    return status;
}

int wmain(int argc, wchar_t **argv) {
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    if (argc == 2 && !wcscmp(argv[1], L"--help"))
        return write_all(out, help_text, sizeof help_text - 1) ? 0 : 7;
    if (argc == 2 && !wcscmp(argv[1], L"--version"))
        return write_all(out, VERSION_TEXT "\n", sizeof(VERSION_TEXT "\n") - 1) ? 0 : 7;
    const wchar_t *instance = NULL, *query = NULL, *sort_value = NULL, *intent_value = NULL;
    const wchar_t *group_by_value = NULL, *rank_value = NULL, *fields = NULL;
    const wchar_t *name_year_in = NULL, *name_year_not_in = NULL;
    uint64_t limit = 0, offset = 0, top = 0, group_limit = 0, scan_limit = 0,
             name_year = 0, max_bytes = 0;
    unsigned seen = 0;
    for (int i = 1; i < argc; ++i) {
        const wchar_t *a = argv[i];
        unsigned bit;
        if (!wcscmp(a, L"--instance")) bit = C_INSTANCE;
        else if (!wcscmp(a, L"--query")) bit = C_QUERY;
        else if (!wcscmp(a, L"--fields")) bit = C_FIELDS;
        else if (!wcscmp(a, L"--doctor")) bit = C_DOCTOR;
        else if (!wcscmp(a, L"--sort")) bit = C_SORT;
        else if (!wcscmp(a, L"--descending")) bit = C_DESC;
        else if (!wcscmp(a, L"--limit")) bit = C_LIMIT;
        else if (!wcscmp(a, L"--offset")) bit = C_OFFSET;
        else if (!wcscmp(a, L"--include-meta")) bit = C_META;
        else if (!wcscmp(a, L"--count-only")) bit = C_COUNT;
        else if (!wcscmp(a, L"--worker")) bit = C_WORKER;
        else if (!wcscmp(a, L"--normalize")) bit = C_NORMALIZE;
        else if (!wcscmp(a, L"--guided")) bit = C_GUIDED;
        else if (!wcscmp(a, L"--contract")) bit = C_CONTRACT;
        else if (!wcscmp(a, L"--aggregate")) bit = C_AGGREGATE;
        else if (!wcscmp(a, L"--group-by")) bit = C_GROUP_BY;
        else if (!wcscmp(a, L"--rank")) bit = C_RANK;
        else if (!wcscmp(a, L"--top")) bit = C_TOP;
        else if (!wcscmp(a, L"--group-limit")) bit = C_GROUP_LIMIT;
        else if (!wcscmp(a, L"--scan-limit")) bit = C_SCAN_LIMIT;
        else if (!wcscmp(a, L"--name-year")) bit = C_NAME_YEAR;
        else if (!wcscmp(a, L"--name-year-missing")) bit = C_NAME_YEAR_MISSING;
        else if (!wcscmp(a, L"--name-year-in")) bit = C_NAME_YEAR_IN;
        else if (!wcscmp(a, L"--name-year-not-in")) bit = C_NAME_YEAR_NOT_IN;
        else if (!wcscmp(a, L"--intent")) bit = C_INTENT;
        else if (!wcscmp(a, L"--max-bytes")) bit = C_MAX_BYTES;
        else return bad_cli(out, "unknown command-line argument");
        if (seen & bit) return bad_cli(out, "duplicate command-line option");
        seen |= bit;
        if (bit == C_INSTANCE || bit == C_QUERY || bit == C_SORT || bit == C_LIMIT ||
            bit == C_OFFSET || bit == C_GROUP_BY || bit == C_RANK || bit == C_TOP ||
            bit == C_GROUP_LIMIT || bit == C_SCAN_LIMIT || bit == C_NAME_YEAR ||
            bit == C_NAME_YEAR_IN || bit == C_NAME_YEAR_NOT_IN ||
            bit == C_FIELDS || bit == C_INTENT || bit == C_MAX_BYTES) {
            if (++i >= argc) return bad_cli(out, "missing option value");
            if (bit == C_INSTANCE) {
                instance = argv[i];
                if (!valid_instance(instance)) return bad_cli(out, "invalid instance name");
            } else if (bit == C_QUERY) query = argv[i];
            else if (bit == C_FIELDS) fields = argv[i];
            else if (bit == C_SORT) sort_value = argv[i];
            else if (bit == C_LIMIT) { if (!parse_u64(argv[i], &limit)) return bad_cli(out, "invalid limit"); }
            else if (bit == C_OFFSET) { if (!parse_u64(argv[i], &offset)) return bad_cli(out, "invalid offset"); }
            else if (bit == C_GROUP_BY) group_by_value = argv[i];
            else if (bit == C_RANK) rank_value = argv[i];
            else if (bit == C_TOP) { if (!parse_u64(argv[i], &top)) return bad_cli(out, "invalid top"); }
            else if (bit == C_GROUP_LIMIT) { if (!parse_u64(argv[i], &group_limit)) return bad_cli(out, "invalid group limit"); }
            else if (bit == C_SCAN_LIMIT) { if (!parse_u64(argv[i], &scan_limit)) return bad_cli(out, "invalid scan limit"); }
            else if (bit == C_NAME_YEAR) { if (!parse_u64(argv[i], &name_year)) return bad_cli(out, "invalid name year"); }
            else if (bit == C_NAME_YEAR_IN) name_year_in = argv[i];
            else if (bit == C_NAME_YEAR_NOT_IN) name_year_not_in = argv[i];
            else if (bit == C_INTENT) intent_value = argv[i];
            else if (!parse_u64(argv[i], &max_bytes)) return bad_cli(out, "invalid max bytes");
        }
    }
    if (seen & C_DOCTOR) {
        if (seen & ~(C_DOCTOR | C_INSTANCE))
            return bad_cli(out, "--doctor only accepts --instance");
        return doctor(out, instance);
    }
    if ((seen & C_NORMALIZE) && !(seen & C_WORKER))
        return bad_cli(out, "--normalize requires --worker");
    if ((seen & C_GUIDED) && !(seen & C_WORKER))
        return bad_cli(out, "--guided requires --worker");
    if ((seen & C_CONTRACT) && (!(seen & C_WORKER) || (seen & (C_NORMALIZE | C_GUIDED))))
        return bad_cli(out, "--contract requires --worker without --normalize or --guided");
    if (seen & C_WORKER) {
        if (seen & ~(C_WORKER | C_INSTANCE | C_NORMALIZE | C_GUIDED | C_CONTRACT))
            return bad_cli(out, "unsupported option in worker mode");
        int status = run_worker(out, GetStdHandle(STD_INPUT_HANDLE), instance,
                                (seen & C_NORMALIZE) != 0, (seen & C_GUIDED) != 0,
                                (seen & C_CONTRACT) != 0);
        close_client(); return status;
    }
    if (!(seen & C_QUERY)) return bad_cli(out, "--query is required");
    if (!valid_wide(query) || ((seen & C_FIELDS) && !valid_wide(fields)) || ((seen & C_SORT) && !valid_wide(sort_value)) ||
        ((seen & C_INTENT) && !valid_wide(intent_value)) ||
        ((seen & C_GROUP_BY) && !valid_wide(group_by_value)) ||
        ((seen & C_RANK) && !valid_wide(rank_value)))
        return bad_cli(out, "argument is not valid UTF-16");
    yyjson_mut_doc *mut = yyjson_mut_doc_new(NULL);
    yyjson_mut_val *obj = mut ? yyjson_mut_obj(mut) : NULL;
    if (!mut || !obj) {
        if (mut) yyjson_mut_doc_free(mut);
        Error err; set_error(&err, "OUT_OF_MEMORY", "memory allocation failed", 7);
        return report_error(out, &err);
    }
    yyjson_mut_doc_set_root(mut, obj);
    bool built = add_wide_string(mut, obj, "query", query);
    int list_status = 1;
    if (built && (seen & C_INTENT)) built = add_wide_string(mut, obj, "intent", intent_value);
    if (built && (seen & C_FIELDS)) built = add_wide_string(mut, obj, "fields", fields);
    if (built && (seen & C_SORT)) built = add_wide_string(mut, obj, "sort", sort_value);
    if (built && (seen & C_DESC)) built = yyjson_mut_obj_add_bool(mut, obj, "descending", true);
    if (built && (seen & C_LIMIT)) built = yyjson_mut_obj_add_uint(mut, obj, "limit", limit);
    if (built && (seen & C_OFFSET)) built = yyjson_mut_obj_add_uint(mut, obj, "offset", offset);
    if (built && (seen & C_META)) built = yyjson_mut_obj_add_bool(mut, obj, "include_meta", true);
    if (built && (seen & C_COUNT)) built = yyjson_mut_obj_add_bool(mut, obj, "count_only", true);
    if (built && (seen & C_AGGREGATE)) built = yyjson_mut_obj_add_bool(mut, obj, "aggregate", true);
    if (built && (seen & C_GROUP_BY)) built = add_wide_string(mut, obj, "group_by", group_by_value);
    if (built && (seen & C_RANK)) built = add_wide_string(mut, obj, "rank", rank_value);
    if (built && (seen & C_TOP)) built = yyjson_mut_obj_add_uint(mut, obj, "top", top);
    if (built && (seen & C_GROUP_LIMIT)) built = yyjson_mut_obj_add_uint(mut, obj, "group_limit", group_limit);
    if (built && (seen & C_SCAN_LIMIT)) built = yyjson_mut_obj_add_uint(mut, obj, "scan_limit", scan_limit);
    if (built && (seen & C_NAME_YEAR)) built = yyjson_mut_obj_add_uint(mut, obj, "name_year", name_year);
    if (built && (seen & C_NAME_YEAR_MISSING)) built = yyjson_mut_obj_add_bool(mut, obj, "name_year_missing", true);
    if (built && (seen & C_NAME_YEAR_IN)) {
        list_status = add_name_year_list(mut, obj, "name_year_in", name_year_in);
        if (list_status <= 0) built = false;
    }
    if (built && (seen & C_NAME_YEAR_NOT_IN)) {
        list_status = add_name_year_list(mut, obj, "name_year_not_in", name_year_not_in);
        if (list_status <= 0) built = false;
    }
    if (built && (seen & C_MAX_BYTES)) built = yyjson_mut_obj_add_uint(mut, obj, "max_bytes", max_bytes);
    if (!built) {
        yyjson_mut_doc_free(mut);
        if (list_status == 0) return bad_cli(out, "invalid name year list");
        Error err; set_error(&err, "OUT_OF_MEMORY", "memory allocation failed", 7);
        return report_error(out, &err);
    }
    yyjson_doc *immutable = yyjson_mut_doc_imut_copy(mut, NULL);
    yyjson_mut_doc_free(mut);
    if (!immutable) {
        Error err; set_error(&err, "OUT_OF_MEMORY", "memory allocation failed", 7);
        return report_error(out, &err);
    }
    Request req;
    Error err;
    bool parsed = parse_request(yyjson_doc_get_root(immutable), &req, &err, false, false);
    yyjson_doc_free(immutable);
    if (!parsed) return report_error(out, &err);
    yyjson_mut_doc *doc = yyjson_mut_doc_new(NULL);
    if (!doc) {
        free_request(&req);
        set_error(&err, "OUT_OF_MEMORY", "memory allocation failed", 7);
        return report_error(out, &err);
    }
    bool ok = run_request(&req, instance, doc, &err);
    free_request(&req);
    int status = 0;
    if (!ok) status = report_error(out, &err);
    else status = emit_doc(out, doc, req.max_bytes, &err);
    yyjson_mut_doc_free(doc); close_client(); return status;
}
