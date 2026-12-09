// JSON 层：transcript 里存的就是 Responses API 自己的 item 格式，所以这里只做薄封装，
// 不做 schema 映射。对象用 map 表示，键顺序不保留（写文件时按 key 排序，便于比较差异）。
package main

import "core:encoding/json"

Json_Value :: json.Value
Json_Object :: json.Object
Json_Array :: json.Array

json_null :: proc() -> json.Value {
	return json.Null(nil)
}

// json_compact 编成单行 JSON，用于 HTTP 请求体和 journal。
json_compact :: proc(value: any) -> []byte {
	data, err := json.marshal(value, json.Marshal_Options{spec = .JSON})
	if err != nil {
		return nil
	}
	return data
}

// json_pretty 编成两空格缩进、键排好序的 JSON，用于落在磁盘上的文件。
json_pretty :: proc(value: any) -> []byte {
	options := json.Marshal_Options {
		spec                = .JSON,
		pretty              = true,
		use_spaces          = true,
		spaces              = 2,
		sort_maps_by_key    = true,
		non_finite_as_null  = true,
	}
	data, err := json.marshal(value, options)
	if err != nil {
		return nil
	}
	return data
}

// read_json_file 读并解析一个 JSON 文件；文件不存在或内容不合法都返回 false。
read_json_file :: proc(path: string) -> (json.Value, bool) {
	text, ok := read_text(path)
	if !ok {
		return nil, false
	}
	value, err := json.parse_string(text, .JSON5, true)
	if err != nil {
		return nil, false
	}
	return value, true
}

// write_json_file 写一个 JSON 文件并返回写下的字节，调用方要用它算 SHA-256。
write_json_file :: proc(path: string, value: any) -> ([]byte, bool) {
	encoded := json_pretty(value)
	if encoded == nil {
		return nil, false
	}
	out := make([]byte, len(encoded) + 1)
	copy(out, encoded)
	out[len(encoded)] = '\n'
	if !write_bytes_atomic(path, out) {
		return nil, false
	}
	return out, true
}

// --- 取值 ---

// object_of 取出 JSON 对象。
object_of :: proc(value: json.Value) -> (json.Object, bool) {
	object, ok := value.(json.Object)
	return object, ok
}

// array_of 取出 JSON 数组。
array_of :: proc(value: json.Value) -> (json.Array, bool) {
	array, ok := value.(json.Array)
	return array, ok
}

// string_of 取出字符串。
string_of :: proc(value: json.Value) -> (string, bool) {
	text, ok := value.(string)
	return text, ok
}

// int_of 取出整数；整数和小数都算。
int_of :: proc(value: json.Value) -> (i64, bool) {
	#partial switch v in value {
	case json.Integer:
		return i64(v), true
	case json.Float:
		return i64(v), true
	}
	return 0, false
}

// float_of 取出浮点数。
float_of :: proc(value: json.Value) -> (f64, bool) {
	#partial switch v in value {
	case json.Integer:
		return f64(v), true
	case json.Float:
		return f64(v), true
	}
	return 0, false
}

// bool_of 取出布尔值。
bool_of :: proc(value: json.Value) -> (bool, bool) {
	flag, ok := value.(bool)
	return flag, ok
}

// obj_get 取一个键；没有这个键时返回 false。
obj_get :: proc(object: json.Object, key: string) -> (json.Value, bool) {
	value, ok := object[key]
	return value, ok
}

// obj_value 取一个键的原始值；没有这个键时给 JSON null。
obj_value :: proc(object: json.Object, key: string) -> json.Value {
	if value, ok := obj_get(object, key); ok {
		return value
	}
	return json_null()
}

// obj_string 取字符串字段，缺省或类型不对时用默认值。
obj_string :: proc(object: json.Object, key: string, fallback: string = "") -> string {
	if value, ok := obj_get(object, key); ok {
		if text, is_text := string_of(value); is_text {
			return text
		}
	}
	return fallback
}

// obj_int 取整数字段，缺省或类型不对时用默认值。
obj_int :: proc(object: json.Object, key: string, fallback: i64 = 0) -> i64 {
	if value, ok := obj_get(object, key); ok {
		if number, is_number := int_of(value); is_number {
			return number
		}
	}
	return fallback
}

// obj_float 取浮点字段，缺省或类型不对时用默认值。
obj_float :: proc(object: json.Object, key: string, fallback: f64 = 0) -> f64 {
	if value, ok := obj_get(object, key); ok {
		if number, is_number := float_of(value); is_number {
			return number
		}
	}
	return fallback
}

// obj_bool 取布尔字段，缺省或类型不对时用默认值。
obj_bool :: proc(object: json.Object, key: string, fallback: bool) -> bool {
	if value, ok := obj_get(object, key); ok {
		if flag, is_bool := bool_of(value); is_bool {
			return flag
		}
	}
	return fallback
}

// obj_object 取对象字段。
obj_object :: proc(object: json.Object, key: string) -> (json.Object, bool) {
	value, ok := obj_get(object, key)
	if !ok {
		return nil, false
	}
	return object_of(value)
}

// obj_array 取数组字段。
obj_array :: proc(object: json.Object, key: string) -> (json.Array, bool) {
	value, ok := obj_get(object, key)
	if !ok {
		return nil, false
	}
	return array_of(value)
}

// obj_is_null 判断字段是不是 JSON null（或没有这个字段）。
obj_is_null :: proc(object: json.Object, key: string) -> bool {
	value, ok := obj_get(object, key)
	if !ok {
		return true
	}
	_, is_null := value.(json.Null)
	return is_null
}

// --- 构造 ---

// new_object 建一个空 JSON 对象。
new_object :: proc(capacity: int = 4) -> json.Object {
	return make(json.Object, capacity)
}

// new_array 建一个空的 JSON 数组。
new_array :: proc(capacity: int = 4) -> [dynamic]json.Value {
	return make([dynamic]json.Value, 0, capacity)
}

// array_value 把动态数组变成 union 里的数组值。
array_value :: proc(elements: [dynamic]json.Value) -> json.Value {
	return json.Array(elements)
}

// object_value 把 map 变成 union 里的对象值。
object_value :: proc(object: json.Object) -> json.Value {
	return object
}

// item_type 返回一个 transcript item 的 type 字段，没有就返回空串。
item_type :: proc(item: json.Value) -> string {
	object, ok := object_of(item)
	if !ok {
		return ""
	}
	return obj_string(object, "type")
}

// without_key 复制一个对象，去掉某个键（id 不必回传给 store=false 的接口）。
without_key :: proc(object: json.Object, key: string) -> json.Object {
	out := make(json.Object, len(object))
	for k, v in object {
		if k != key {
			out[k] = v
		}
	}
	return out
}
