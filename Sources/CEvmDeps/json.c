#include "cevm_json.h"
#include <yyjson.h>

cevm_json_doc *cevm_json_parse(const char *data, size_t len) {
    return (cevm_json_doc *)yyjson_read(data, len, 0);
}
void cevm_json_free(cevm_json_doc *doc) { yyjson_doc_free((yyjson_doc *)doc); }
const cevm_json_val *cevm_json_root(const cevm_json_doc *doc) {
    return (const cevm_json_val *)yyjson_doc_get_root((yyjson_doc *)doc);
}
int cevm_json_is_obj(const cevm_json_val *v) { return yyjson_is_obj((yyjson_val *)v); }
int cevm_json_is_arr(const cevm_json_val *v) { return yyjson_is_arr((yyjson_val *)v); }
int cevm_json_is_str(const cevm_json_val *v) { return yyjson_is_str((yyjson_val *)v); }
int cevm_json_is_num(const cevm_json_val *v) { return yyjson_is_num((yyjson_val *)v); }
int cevm_json_is_uint(const cevm_json_val *v) { return yyjson_is_uint((yyjson_val *)v); }
int cevm_json_is_bool(const cevm_json_val *v) { return yyjson_is_bool((yyjson_val *)v); }
const cevm_json_val *cevm_json_get(const cevm_json_val *v, const char *key) {
    return (const cevm_json_val *)yyjson_obj_get((yyjson_val *)v, key);
}
size_t cevm_json_len(const cevm_json_val *v) { return yyjson_get_len((yyjson_val *)v); }
const cevm_json_val *cevm_json_first(const cevm_json_val *c) {
    yyjson_val *v = (yyjson_val *)c;
    if (!yyjson_is_ctn(v) || yyjson_get_len(v) == 0) return NULL;
    return (const cevm_json_val *)unsafe_yyjson_get_first(v);
}
const cevm_json_val *cevm_json_next(const cevm_json_val *v) {
    return (const cevm_json_val *)unsafe_yyjson_get_next((yyjson_val *)v);
}
const char *cevm_json_str(const cevm_json_val *v, size_t *len) {
    yyjson_val *val = (yyjson_val *)v;
    if (!yyjson_is_str(val)) return NULL;
    *len = yyjson_get_len(val);
    return yyjson_get_str(val);
}
uint64_t cevm_json_u64(const cevm_json_val *v) { return yyjson_get_uint((yyjson_val *)v); }
int cevm_json_bool(const cevm_json_val *v) { return yyjson_get_bool((yyjson_val *)v); }
