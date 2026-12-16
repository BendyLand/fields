package main

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

Json_Null :: struct {}

Json_Field :: struct {
	key:   string,
	value: Json_Value,
}

Json_Object :: struct {
	fields: [dynamic]Json_Field,
}

Json_Array :: struct {
	items: [dynamic]Json_Value,
}

Json_Value :: union {
	Json_Null,
	bool,
	i64,
	f64,
	string,
	Json_Array,
	Json_Object,
}

make_json_object :: proc() -> Json_Object {
	return Json_Object{fields = make([dynamic]Json_Field)}
}

make_json_array :: proc() -> Json_Array {
	return Json_Array{items = make([dynamic]Json_Value)}
}

obj_get :: proc(obj: ^Json_Object, key: string) -> (^Json_Value, bool) {
	for &f in obj.fields {
		if f.key == key {
			return &f.value, true
		}
	}
	return nil, false
}

// Sets a key on an object, replacing if it already exists.
obj_set :: proc(obj: ^Json_Object, key: string, val: Json_Value) {
	for &f in obj.fields {
		if f.key == key {
			f.value = val
			return
		}
	}
	append(&obj.fields, Json_Field{key = key, value = val})
}

// Adds a key-value pair to an object; if the key already exists, coalesces
// repeated occurrences into a Json_Array (per stanza repeated-child semantics).
obj_add_or_coalesce :: proc(obj: ^Json_Object, key: string, val: Json_Value) {
	for &f in obj.fields {
		if f.key == key {
			#partial switch &existing in f.value {
			case Json_Array:
				append(&existing.items, val)
			case:
				arr := make_json_array()
				append(&arr.items, f.value)
				append(&arr.items, val)
				f.value = arr
			}
			return
		}
	}
	append(&obj.fields, Json_Field{key = key, value = val})
}

// Casts a trimmed leaf token in strict order:
// null (empty) -> bool ("true"/"false") -> i64 -> f64 -> string.
cast_scalar :: proc(raw: string, empty_is_null := true) -> Json_Value {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		if empty_is_null {
			return Json_Null{}
		}
		return ""
	}

	// Unwrap matching outer quotes if the entire scalar is quoted; quoted strings stay strings.
	if len(s) >= 2 {
		if (s[0] == '"' && s[len(s) - 1] == '"') || (s[0] == '\'' && s[len(s) - 1] == '\'') {
			inner := s[1 : len(s) - 1]
			// Ensure the quote wasn't closed and reopened in the middle
			quote_ch := s[0]
			has_unescaped_mid := false
			for i := 0; i < len(inner); i += 1 {
				if inner[i] == '\\' {
					i += 1
					continue
				}
				if inner[i] == quote_ch {
					has_unescaped_mid = true
					break
				}
			}
			if !has_unescaped_mid {
				return unescape_quoted(inner, quote_ch)
			}
		}
	}

	if s == "true" {
		return true
	}
	if s == "false" {
		return false
	}

	// Strict base-10 integer check (avoid leading zero octals/IDs like "007" or "+123" unless "-123" or "0")
	if is_strict_int(s) {
		if iv, ok := strconv.parse_i64_of_base(s, 10); ok {
			return iv
		}
	}

	// Strict float check (avoid NaN, Inf, hex floats, trailing dots without digits, IPs like 1.2.3.4)
	if is_strict_float(s) {
		if fv, ok := strconv.parse_f64(s); ok && !math.is_nan(fv) && !math.is_inf(fv, 0) {
			return fv
		}
	}

	return s
}

unescape_quoted :: proc(s: string, quote_ch: byte) -> string {
	has_backslash := false
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' {
			has_backslash = true
			break
		}
	}
	if !has_backslash {
		return s
	}
	b := strings.builder_make()
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' && i + 1 < len(s) {
			next := s[i + 1]
			switch next {
			case '"', '\'', '\\', '/':
				strings.write_byte(&b, next)
				i += 1
			case 'n':
				strings.write_byte(&b, '\n')
				i += 1
			case 'r':
				strings.write_byte(&b, '\r')
				i += 1
			case 't':
				strings.write_byte(&b, '\t')
				i += 1
			case:
				strings.write_byte(&b, s[i])
			}
		} else {
			strings.write_byte(&b, s[i])
		}
	}
	return strings.to_string(b)
}

is_strict_int :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	idx := 0
	if s[0] == '-' {
		if len(s) == 1 {
			return false
		}
		idx = 1
	}
	digits := s[idx:]
	if len(digits) > 1 && digits[0] == '0' {
		// Preserve zero-padded strings like "01", "0000" as strings
		return false
	}
	for i := 0; i < len(digits); i += 1 {
		if digits[i] < '0' || digits[i] > '9' {
			return false
		}
	}
	return true
}

is_strict_float :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	idx := 0
	if s[0] == '-' {
		idx += 1
	}
	if idx >= len(s) {
		return false
	}

	int_digits := 0
	if s[idx] == '0' && idx + 1 < len(s) && s[idx + 1] >= '0' && s[idx + 1] <= '9' {
		// Zero-padded leading part like 00.5 -> keep as string
		return false
	}
	for idx < len(s) && s[idx] >= '0' && s[idx] <= '9' {
		int_digits += 1
		idx += 1
	}

	has_dot := false
	frac_digits := 0
	if idx < len(s) && s[idx] == '.' {
		has_dot = true
		idx += 1
		for idx < len(s) && s[idx] >= '0' && s[idx] <= '9' {
			frac_digits += 1
			idx += 1
		}
	}

	// Require digits on both sides of '.' if dot is present (so ".5" or "5." aren't misread from paths/prose)
	if has_dot && (int_digits == 0 || frac_digits == 0) {
		return false
	}

	has_exp := false
	if idx < len(s) && (s[idx] == 'e' || s[idx] == 'E') {
		if int_digits == 0 {
			return false
		}
		has_exp = true
		idx += 1
		if idx < len(s) && (s[idx] == '+' || s[idx] == '-') {
			idx += 1
		}
		exp_digits := 0
		for idx < len(s) && s[idx] >= '0' && s[idx] <= '9' {
			exp_digits += 1
			idx += 1
		}
		if exp_digits == 0 {
			return false
		}
	}

	if !has_dot && !has_exp {
		return false
	}
	return idx == len(s)
}

Scalar_Kind :: enum {
	Null,
	Bool,
	Int,
	Float,
	String,
}

scalar_kind :: proc(v: Json_Value) -> Scalar_Kind {
	#partial switch _ in v {
	case Json_Null:
		return .Null
	case bool:
		return .Bool
	case i64:
		return .Int
	case f64:
		return .Float
	case:
		return .String
	}
}

is_numeric_or_bool :: proc(v: Json_Value) -> bool {
	#partial switch _ in v {
	case i64, f64, bool:
		return true
	case:
		return false
	}
}

apply_keys_to_value :: proc(val: Json_Value, keys: []string) -> Json_Value {
	if len(keys) == 0 {
		return val
	}
	#partial switch v in val {
	case Json_Array:
		out := make_json_array()
		for item in v.items {
			#partial switch obj in item {
			case Json_Object:
				append(&out.items, apply_keys_to_object(obj, keys))
			case:
				append(&out.items, item)
			}
		}
		return out
	case Json_Object:
		return apply_keys_to_object(v, keys)
	case:
		return val
	}
}

apply_keys_to_object :: proc(obj: Json_Object, keys: []string) -> Json_Object {
	out := make_json_object()
	for f, idx in obj.fields {
		if idx < len(keys) {
			k := keys[idx]
			if k == "_" {
				continue
			}
			if len(k) > 0 {
				obj_set(&out, k, f.value)
			} else {
				obj_set(&out, f.key, f.value)
			}
		} else {
			obj_set(&out, f.key, f.value)
		}
	}
	return out
}

write_json :: proc(b: ^strings.Builder, val: Json_Value, indent: int = 0, pretty: bool = true) {
	switch v in val {
	case Json_Null:
		strings.write_string(b, "null")
	case bool:
		strings.write_string(b, v ? "true" : "false")
	case i64:
		fmt.sbprintf(b, "%d", v)
	case f64:
		if math.is_nan(v) || math.is_inf(v, 0) {
			strings.write_string(b, "null")
		} else {
			buf: [64]byte
			formatted := strconv.write_float(buf[:], v, 'g', -1, 64)
			if len(formatted) > 0 && formatted[0] == '+' {
				formatted = formatted[1:]
			}
			// Strip `+` in exponent? Actually `+` in `1e+10` IS valid JSON per RFC 8259 (`e [ minus / plus ] 1*DIGIT`), only leading `+` is invalid!
			if formatted == "-0" {
				formatted = "0"
			}
			strings.write_string(b, formatted)
		}
	case string:
		write_json_string(b, v)
	case Json_Array:
		if len(v.items) == 0 {
			strings.write_string(b, "[]")
			return
		}
		if pretty && array_is_all_scalars(v) && array_inline_len(v) <= 72 {
			strings.write_byte(b, '[')
			for item, i in v.items {
				if i > 0 {
					strings.write_string(b, ", ")
				}
				write_json(b, item, 0, false)
			}
			strings.write_byte(b, ']')
			return
		}
		strings.write_byte(b, '[')
		if pretty {
			strings.write_byte(b, '\n')
		}
		for item, i in v.items {
			if pretty {
				write_indent(b, indent + 1)
			}
			write_json(b, item, indent + 1, pretty)
			if i + 1 < len(v.items) {
				strings.write_byte(b, ',')
			}
			if pretty {
				strings.write_byte(b, '\n')
			}
		}
		if pretty {
			write_indent(b, indent)
		}
		strings.write_byte(b, ']')
	case Json_Object:
		if len(v.fields) == 0 {
			strings.write_string(b, "{}")
			return
		}
		strings.write_byte(b, '{')
		if pretty {
			strings.write_byte(b, '\n')
		}
		for f, i in v.fields {
			if pretty {
				write_indent(b, indent + 1)
			}
			write_json_string(b, f.key)
			strings.write_string(b, pretty ? ": " : ":")
			write_json(b, f.value, indent + 1, pretty)
			if i + 1 < len(v.fields) {
				strings.write_byte(b, ',')
			}
			if pretty {
				strings.write_byte(b, '\n')
			}
		}
		if pretty {
			write_indent(b, indent)
		}
		strings.write_byte(b, '}')
	}
}

array_is_all_scalars :: proc(arr: Json_Array) -> bool {
	for item in arr.items {
		#partial switch _ in item {
		case Json_Array, Json_Object:
			return false
		}
	}
	return true
}

array_inline_len :: proc(arr: Json_Array) -> int {
	total := 2
	for item, i in arr.items {
		if i > 0 {
			total += 2
		}
		#partial switch s in item {
		case string:
			total += len(s) + 2
		case:
			total += 8
		}
	}
	return total
}

write_indent :: proc(b: ^strings.Builder, depth: int) {
	for _ in 0 ..< depth {
		strings.write_string(b, "  ")
	}
}

write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch ch {
		case '"':
			strings.write_string(b, "\\\"")
		case '\\':
			strings.write_string(b, "\\\\")
		case '\b':
			strings.write_string(b, "\\b")
		case '\f':
			strings.write_string(b, "\\f")
		case '\n':
			strings.write_string(b, "\\n")
		case '\r':
			strings.write_string(b, "\\r")
		case '\t':
			strings.write_string(b, "\\t")
		case:
			if ch < 0x20 {
				fmt.sbprintf(b, "\\u%04x", int(ch))
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}
