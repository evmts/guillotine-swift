#ifndef CEVM_JSON_H
#define CEVM_JSON_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

/// Thin immutable-JSON reader over yyjson. Values are borrowed from the document.
typedef struct cevm_json_doc cevm_json_doc;
typedef struct cevm_json_val cevm_json_val;

/// Parses `len` bytes of JSON. Returns NULL on a syntax error.
cevm_json_doc *cevm_json_parse(const char *data, size_t len);
void cevm_json_free(cevm_json_doc *doc);
const cevm_json_val *cevm_json_root(const cevm_json_doc *doc);

int cevm_json_is_obj(const cevm_json_val *v);
int cevm_json_is_arr(const cevm_json_val *v);
int cevm_json_is_str(const cevm_json_val *v);
int cevm_json_is_num(const cevm_json_val *v);
int cevm_json_is_uint(const cevm_json_val *v);
int cevm_json_is_bool(const cevm_json_val *v);

/// Member `key` of object `v`, or NULL when `v` is not an object or has no such member.
const cevm_json_val *cevm_json_get(const cevm_json_val *v, const char *key);
/// Number of array elements or object members; 0 for scalars.
size_t cevm_json_len(const cevm_json_val *v);
/// First array element, or first object KEY; NULL when empty.
const cevm_json_val *cevm_json_first(const cevm_json_val *container);
/// The value that follows `v` inside its container. In an object, keys and values alternate.
const cevm_json_val *cevm_json_next(const cevm_json_val *v);

/// String bytes (not NUL-terminated for the purposes of `*len`); NULL when `v` is not a string.
const char *cevm_json_str(const cevm_json_val *v, size_t *len);
uint64_t cevm_json_u64(const cevm_json_val *v);
int cevm_json_bool(const cevm_json_val *v);

#ifdef __cplusplus
}
#endif
#endif
