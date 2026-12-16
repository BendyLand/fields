package main

import "core:fmt"
import "core:strings"

Template_Item_Kind :: enum {
	Positional,
	KV,
}

Template_Item :: struct {
	kind:  Template_Item_Kind,
	key:   string,
	value: string,
	raw:   string,
}

// Shape 4: Token-Template + `key=value` Fallback (plus slash-paired `a/b/c = x/y/z` & unstructured fallback).
// Handles:
// - `ping` reply lines (`64 bytes from 1.1.1.1: icmp_seq=1 ttl=57 time=11.4 ms`)
// - `k=v` log lines (`ts=2026-12-16 level=info msg="started server" port=8080`)
// - Unaligned template rows with constant boilerplate words + varying values (`Processed 42 files in 12.3 ms`)
// - Slash-paired metric summary (`rtt min/avg/max/mdev = 10.912/11.168/11.401/0.201 ms`)
// - Single-line or unstructured prose fallback (`[ {"value": ...} ]` or `{ "lines": [...] }`? Wait: let's check our guaranteed flat record array contract!).
parse_template_or_fallback :: proc(inp: ^Sanitized_Input) -> Json_Value {
	lines := inp.non_blank_lines[:]
	if len(lines) == 0 {
		return make_json_array()
	}

	// 1. Check slash-paired `lhs k1/k2/k3 = v1/v2/v3 [unit]` (e.g. `rtt min/avg/max/mdev = 10.912/11.168/11.401/0.201 ms`)
	if len(lines) == 1 {
		if obj, ok := try_slash_paired_summary(lines[0].trimmed); ok {
			return obj
		}
	}

	// 2. Lex every line into normalized template items:
	//    - `key=val` (plus optional trailing bare unit word like `ms` if consistent across lines? Wait:
	//      in `ping`: `time=11.4 ms` -> either `"time": 11.4` (dropping constant `"ms"`) or `"time": "11.4 ms"`.
	//      Even better: `"time": 11.4` is numeric and filterable (`where time < 12`), OR let's check how constant words behave!).
	line_items := make([dynamic][dynamic]Template_Item)
	has_any_kv := false
	same_len := true

	for ln, idx in lines {
		items := lex_template_items(ln.trimmed)
		for it in items {
			if it.kind == .KV {
				has_any_kv = true
			}
		}
		if idx > 0 && len(items) != len(line_items[0]) {
			same_len = false
		}
		append(&line_items, items)
	}

	// Case A: Fixed-arity token stream across >= 2 lines (`same_len && len(lines) >= 2 && len(line_items[0]) >= 2`)!
	// Variance across rows separates constant boilerplate words (`bytes`, `from`, `ms`) from varying data slots (`1.1.1.1`, `1`, `11.4`)!
	if same_len && len(lines) >= 2 && len(line_items[0]) >= 2 {
		if val, ok := build_aligned_template_records(line_items[:]); ok {
			return val
		}
	}

	// Case B: Variable-length lines that contain `key=value` pairs (e.g. structured/semi-structured log lines, or 1-line `ping` / log slice)
	if has_any_kv {
		return build_kv_log_records(line_items[:])
	}

	// Case C: Single line with no delimiters/indent/kv — try inline alternating `key val` or `Key: Value`, else `[ {"c0": ...} ]`
	if len(lines) == 1 {
		if k, v, ok := split_colon_kv(lines[0].trimmed); ok && len(v) > 0 {
			obj := make_json_object()
			obj_set(&obj, k, cast_scalar(v))
			return obj
		}
		toks := lex_inline_tokens(lines[0].trimmed)
		if len(toks) >= 2 && has_structured_tokens(toks[:], nil) {
			obj := make_json_object()
			extract_tokens_into_object(toks[:], &obj, nil)
			arr := make_json_array()
			append(&arr.items, obj)
			return arr
		}
		// Whitespace-split single line if >= 2 tokens, or emit single `"value"`?
		// Wait: on a single headerless row of `ls -la` (`sed -n '2p'`) or `ps` (`-rw-r--r-- 1 user group 82 Dec 16 15:47 main.odin`),
		// splitting whitespace tokens into `c0, c1, ...` makes `sed -n '2p' | fields -k perm,links,user,...` work seamlessly even on N=1!
		if len(toks) >= 2 && looks_like_tabular_single_line(toks[:]) {
			arr := make_json_array()
			obj := make_json_object()
			for t, i in toks {
				obj_set(&obj, fmt.aprintf("c%d", i), token_to_json_value(t))
			}
			append(&arr.items, obj)
			return arr
		}
	}

	// Case D: Unaligned variable-length lines without `k=v`:
	// Check if all lines have the exact same whitespace token count (even if horizontal character columns didn't align in Shape 3)!
	if same_len && len(lines) >= 2 && len(line_items[0]) >= 2 {
		rows := make([dynamic][dynamic]string)
		for items in line_items {
			row := make([dynamic]string)
			for it in items {
				append(&row, it.value)
			}
			append(&rows, row)
		}
		return build_table_json(rows[:], false)
	}

	// Ultimate lossless fallback: array of flat objects `[ {"c0": line}, ... ]` so `-k` and downstream `jq`/`nu` always get uniform records!
	arr := make_json_array()
	for ln in lines {
		obj := make_json_object()
		obj_set(&obj, "c0", cast_scalar(ln.trimmed, false))
		append(&arr.items, obj)
	}
	return arr
}

// Handles `rtt min/avg/max/mdev = 10.912/11.168/11.401/0.201 ms` -> `{"min": 10.912, "avg": 11.168, "max": 11.401, "mdev": 0.201, "unit": "ms"}`
try_slash_paired_summary :: proc(s: string) -> (Json_Value, bool) {
	eq := strings.index_byte(s, '=')
	if eq <= 0 {
		return nil, false
	}
	lhs := strings.trim_space(s[:eq])
	rhs := strings.trim_space(s[eq + 1:])
	if strings.index_byte(lhs, '/') <= 0 || strings.index_byte(rhs, '/') <= 0 {
		return nil, false
	}

	// LHS might have a prefix word before the slash-separated keys (`rtt min/avg/max/mdev`)
	lhs_words := strings.fields(lhs)
	if len(lhs_words) == 0 {
		return nil, false
	}
	slash_keys_str := lhs_words[len(lhs_words) - 1]
	keys := strings.split(slash_keys_str, "/")
	if len(keys) < 2 {
		return nil, false
	}

	// RHS might have a trailing unit word (`10.912/11.168/11.401/0.201 ms`)
	rhs_words := strings.fields(rhs)
	if len(rhs_words) == 0 {
		return nil, false
	}
	vals := strings.split(rhs_words[0], "/")
	if len(vals) != len(keys) {
		return nil, false
	}

	obj := make_json_object()
	for i := 0; i < len(keys); i += 1 {
		obj_set(&obj, strings.trim_space(keys[i]), cast_scalar(vals[i], false))
	}
	if len(rhs_words) == 2 {
		obj_set(&obj, "unit", cast_scalar(rhs_words[1], false))
	}
	return obj, true
}

// Lexes a line into `Template_Item`s:
// - Splits whitespace (preserving quotes and brackets via `lex_inline_tokens`).
// - Strips trailing sentence/clause punctuation (`:`, `,`, `;`) off positional words so `"1.1.1.1:"` cleanly casts/extracts as `"1.1.1.1"`.
// - Recognizes `key=value` tokens as `.KV`.
lex_template_items :: proc(s: string) -> [dynamic]Template_Item {
	toks := lex_inline_tokens(s)
	items := make([dynamic]Template_Item)

	for i := 0; i < len(toks); i += 1 {
		t := toks[i]
		if t.kind == .Word {
			// Check `key=value`
			if eq := strings.index_byte(t.text, '='); eq > 0 {
				k := strings.trim_left(t.text[:eq], "([")
				v := strings.trim_right(t.text[eq + 1:], ",;)]")
				if is_ident_key_candidate(k) {
					// Strip matching quotes around `v` if `k="foo bar"`
					append(&items, Template_Item{kind = .KV, key = k, value = v, raw = t.raw})
					continue
				}
			}
			// Check `key:` followed immediately by value when `key` is lowercase identifier?
			// Wait: in `64 bytes from 1.1.1.1: icmp_seq=1`, `from` has no colon and `1.1.1.1:` has trailing colon!
			// Because `1.1.1.1` is NOT `is_ident_key_candidate`, stripping trailing `:` turns `"1.1.1.1:"` into `"1.1.1.1"`!
			cleaned := strings.trim_right(t.text, ":,;")
			if len(cleaned) == 0 {
				cleaned = t.text
			}
			append(&items, Template_Item{kind = .Positional, value = cleaned, raw = t.raw})
		} else {
			append(&items, Template_Item{kind = .Positional, value = t.text, raw = t.raw})
		}
	}
	return items
}

// Builds records from equal-length token streams across >= 2 lines:
// - `.KV` columns with identical key across all lines emit under `key`.
// - `.Positional` columns with ZERO variance across rows:
//   * If a pure alphabetic word (`bytes`, `from`, `in`, `ms`), it is boilerplate syntax and dropped!
//     Even better: if a constant preposition/label word (`from`, `to`, `on`, `port`, `user`, `id`, `status`)
//     immediately precedes a varying positional column, promote that constant label to the varying column's key name
//     (just like prompt.md lines 147-149: `"64 bytes from 1.1.1.1: ..."` -> `{"c0": 64, "from": "1.1.1.1", "icmp_seq": 1, "ttl": 57, "time": 11.4}`)!
//   * Wait: what if a DATA column just happens to have the same value across all 3 sampled rows (like `"64"` in `64 bytes from 1.1.1.1` or `ttl=57`)?
//     Notice! `"64"` is a NUMBER (or data token like an IP `1.1.1.1`), NOT a pure alphabetic boilerplate word!
//     Only pure alphabetic words (`is_boilerplate_word`) are dropped as zero-variance boilerplate; numbers, IPs, paths, and booleans are ALWAYS kept as data columns even when constant across the slice!
build_aligned_template_records :: proc(line_items: [][dynamic]Template_Item) -> (Json_Value, bool) {
	nrows := len(line_items)
	ncols := len(line_items[0])

	// Verify compatibility of each slot across rows
	col_is_kv := make([]bool, ncols)
	col_is_const := make([]bool, ncols)
	col_is_boilerplate := make([]bool, ncols)
	col_kv_key := make([]string, ncols)

	varying_or_data_cols := 0
	boilerplate_cols := 0

	for col := 0; col < ncols; col += 1 {
		first := line_items[0][col]
		all_kv_same_key := first.kind == .KV
		all_same_val := true

		for r := 1; r < nrows; r += 1 {
			it := line_items[r][col]
			if it.kind != .KV || it.key != first.key {
				all_kv_same_key = false
			}
			if it.value != first.value || it.kind != first.kind {
				all_same_val = false
			}
		}

		if all_kv_same_key {
			col_is_kv[col] = true
			col_kv_key[col] = first.key
			varying_or_data_cols += 1
		} else {
			col_is_const[col] = all_same_val
			if all_same_val && is_boilerplate_word(first.value) {
				col_is_boilerplate[col] = true
				boilerplate_cols += 1
			} else {
				varying_or_data_cols += 1
			}
		}
	}

	// Only activate template boilerplate-dropping if there is at least 1 `.KV` column OR at least 1 boilerplate word alongside data!
	// Wait: what if it's just a whitespace-delimited table where row 0 is a header (`name age` / `alice 30` / `bob 25`)?
	// In `name age` / `alice 30` / `bob 25`, NO column is constant across all 3 rows (`name != alice != bob`), so `boilerplate_cols == 0`!
	// If `boilerplate_cols == 0` and no `.KV` columns exist, delegate to `build_table_json` so header promotion (`name`, `age`) works!
	has_kv := false
	for b in col_is_kv {
		if b {
			has_kv = true
			break
		}
	}
	if !has_kv && boilerplate_cols == 0 {
		rows := make([dynamic][dynamic]string)
		for items in line_items {
			row := make([dynamic]string)
			for it in items {
				append(&row, it.value)
			}
			append(&rows, row)
		}
		return build_table_json(rows[:], false), true
	}

	if varying_or_data_cols == 0 {
		return nil, false
	}

	// Assign column names for kept columns
	col_keep := make([]bool, ncols)
	col_name := make([]string, ncols)
	used_names := make(map[string]bool)
	for col := 0; col < ncols; col += 1 {
		if col_is_kv[col] {
			col_keep[col] = true
			col_name[col] = col_kv_key[col]
			used_names[col_kv_key[col]] = true
		}
	}

	pos_counter := 0
	for col := 0; col < ncols; col += 1 {
		if col_is_kv[col] || col_is_boilerplate[col] {
			continue
		}
		col_keep[col] = true

		// Check if immediately preceded by a dropped constant boilerplate label (like `"from"` before `"1.1.1.1"`),
		// AND that boilerplate word wasn't itself preceded by an unlabeled value? Wait:
		// In `64 bytes from 1.1.1.1:`:
		// - col 0: `64` (data, no preceding boilerplate -> `c0`)
		// - col 1: `bytes` (boilerplate)
		// - col 2: `from` (boilerplate right before col 3 -> names col 3 `"from"`!)
		// - col 3: `1.1.1.1` (data, preceded by boilerplate `"from"`! Note: if col 1 `"bytes"` had named col 0? No, `"bytes"` follows `64`; `"from"` precedes `1.1.1.1`!)
		// Only promote a preceding boilerplate word as a key when it is a preposition/label (`from`, `to`, `by`, `at`, `on`, `for`, `via`, `user`, `host`, `port`, `id`, `file`, `path`, `status`, `code`)
		// OR preceded by another boilerplate/punctuation boundary, so a unit after col 0 (`"ms"` or `"bytes"`) doesn't mislabel the next column unless it's actually a label!
		named := ""
		if col > 0 && col_is_boilerplate[col - 1] {
			prev_word := line_items[0][col - 1].value
			prev_raw := line_items[0][col - 1].raw
			prev_is_unit_for_left := col >= 2 && col_keep[col - 2] && is_unit_word(prev_word)
			prev_ended_clause := len(prev_raw) > 0 && (prev_raw[len(prev_raw) - 1] == ',' || prev_raw[len(prev_raw) - 1] == ';')
			if !prev_is_unit_for_left && !prev_ended_clause && is_ident_key_candidate(prev_word) && !used_names[prev_word] {
				named = prev_word
			}
		}

		if len(named) > 0 {
			col_name[col] = named
			used_names[named] = true
		} else {
			for {
				cand := fmt.aprintf("c%d", pos_counter)
				pos_counter += 1
				if !used_names[cand] {
					col_name[col] = cand
					used_names[cand] = true
					break
				}
			}
		}
	}

	arr := make_json_array()
	for r := 0; r < nrows; r += 1 {
		obj := make_json_object()
		for col := 0; col < ncols; col += 1 {
			if !col_keep[col] {
				continue
			}
			val_str := line_items[r][col].value
			obj_set(&obj, col_name[col], cast_scalar(val_str, false))
		}
		append(&arr.items, obj)
	}
	return arr, true
}

// Builds records from variable-length lines containing `k=v` tokens:
// Lifts all `k=v` pairs by name, drops common constant boilerplate words if >= 2 lines share prefix/tokens,
// and emits remaining positional tokens (or joins trailing text message).
build_kv_log_records :: proc(line_items: [][dynamic]Template_Item) -> Json_Value {
	nrows := len(line_items)

	// Find positional words that appear identically on 100% of rows (when nrows >= 2)
	const_words := make(map[string]int)
	if nrows >= 2 {
		for items in line_items {
			seen := make(map[string]bool)
			for it in items {
				if it.kind == .Positional && is_boilerplate_word(it.value) && !seen[it.value] {
					seen[it.value] = true
					const_words[it.value] += 1
				}
			}
		}
	}

	arr := make_json_array()
	for items in line_items {
		obj := make_json_object()
		pos_idx := 0
		for it, idx in items {
			if it.kind == .KV {
				obj_add_or_coalesce(&obj, it.key, cast_scalar(it.value, false))
			} else {
				if nrows >= 2 && const_words[it.value] == nrows {
					continue
				}
				// Check if preceded by a constant boilerplate label word
				if nrows >= 2 && idx > 0 && items[idx - 1].kind == .Positional {
					pw := items[idx - 1].value
					if const_words[pw] == nrows && !is_unit_word(pw) && is_ident_key_candidate(pw) && !has_key(&obj, pw) {
						obj_set(&obj, pw, cast_scalar(it.value, false))
						continue
					}
				}
				obj_set(&obj, fmt.aprintf("c%d", pos_idx), cast_scalar(it.value, false))
				pos_idx += 1
			}
		}
		append(&arr.items, obj)
	}
	return arr
}

// Pure alphabetic lowercase/mixed word (no digits, not `"true"`/`"false"`, not path/IP) that can act as fixed boilerplate syntax when constant across 100% of rows.
is_boilerplate_word :: proc(s: string) -> bool {
	if len(s) == 0 || s == "true" || s == "false" {
		return false
	}
	has_lower := false
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch >= 'a' && ch <= 'z' {
			has_lower = true
		} else if !(ch >= 'A' && ch <= 'Z') && ch != '-' && ch != '_' {
			return false
		}
	}
	return has_lower
}

is_unit_word :: proc(s: string) -> bool {
	switch s {
	case "ms", "us", "ns", "s", "sec", "secs", "seconds",
	     "byte", "bytes", "B", "KB", "MB", "GB", "TB", "KiB", "MiB", "GiB",
	     "packets", "packet", "files", "rows", "lines", "items":
		return true
	}
	return false
}

looks_like_tabular_single_line :: proc(toks: []Inline_Token) -> bool {
	// A single line looks like a data row (rather than an English sentence) if at least one token is numeric/bool/data-like (`4096`, `15:47`, `drwxr-xr-x`, `/dev/sda1`, `28%`)!
	for t in toks {
		if t.kind == .Word {
			v := cast_scalar(t.text, false)
			if is_numeric_or_bool(v) || looks_like_data_token(t.text) {
				return true
			}
		}
	}
	return false
}
