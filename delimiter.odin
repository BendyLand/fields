package main

import "core:fmt"
import "core:strings"

// Shape 2: Consistent Delimiter (`\t`, `|`, `,`, `:`) or Leading Prefix Skeleton (`file:line:col: message`),
// plus single-record flat `Key: Value` summary blocks.
try_parse_delimiter :: proc(inp: ^Sanitized_Input) -> (Json_Value, bool) {
	lines := inp.non_blank_lines[:]
	if len(lines) == 0 {
		return nil, false
	}

	// Filter out pure Markdown/ASCII separator rows like `|---|---|` or `----+----` when checking `|` tables
	if val, ok := try_pipe_table(lines); ok {
		return val, true
	}

	// Check strict zero-variance delimiters in priority order: `\t`, `|`, `,`, `:`
	// Require >= 2 lines so single sentences with a comma or colon don't falsely split as CSV/colon tables
	// (except `\t` or `|` with >= 2 occurrences on a single line, which is unambiguously tabular).
	delims := [4]byte{'\t', '|', ',', ':'}
	for d in delims {
		if val, ok := try_strict_delimiter(lines, d); ok {
			return val, true
		}
	}

	// Check flat single-record `Key: Value` summary block (e.g. `lscpu`, `systemctl`, `git show` header, HTTP headers)
	// Triggered when every line is `Key: Value` with distinct keys (not repeating keys across rows).
	if val, ok := try_flat_kv_block(lines); ok {
		return val, true
	}

	// Check leading `<token><delim>` prefix skeleton across >= 2 lines
	// (e.g., `main.c:42:10: error: expected ';'` where messages may contain extra colons!)
	if len(lines) >= 2 {
		if val, ok := try_prefix_skeleton(lines, ':'); ok {
			return val, true
		}
	}

	return nil, false
}

// Handles Markdown / SQL / CLI box tables using `|` (with optional outer `| ... |` borders and `+---+` / `|---|` separator rule lines).
try_pipe_table :: proc(lines: []Line) -> (Json_Value, bool) {
	data_lines := make([dynamic]string)
	has_rule_line := false
	header_before_rule := false

	for ln, idx in lines {
		s := ln.trimmed
		if is_box_separator_line(s) {
			has_rule_line = true
			if idx == 1 && len(data_lines) == 1 {
				header_before_rule = true
			}
			continue
		}
		append(&data_lines, s)
	}

	if len(data_lines) < 2 && !(len(data_lines) == 1 && has_rule_line) {
		return nil, false
	}

	// Count `|` outside quotes/brackets on each data line
	first_cnt := count_delim_outside(data_lines[0], '|')
	if first_cnt == 0 {
		return nil, false
	}
	for s in data_lines[1:] {
		if count_delim_outside(s, '|') != first_cnt {
			return nil, false
		}
	}

	// Check if every line has outer leading and trailing `|`
	strip_outer_left := true
	strip_outer_right := true
	for s in data_lines {
		if len(s) == 0 || s[0] != '|' {
			strip_outer_left = false
		}
		if len(s) == 0 || s[len(s) - 1] != '|' {
			strip_outer_right = false
		}
	}

	rows := make([dynamic][dynamic]string)
	for s in data_lines {
		dyn_parts := split_outside(s, '|')
		parts := dyn_parts[:]
		if strip_outer_left && len(parts) > 0 {
			parts = parts[1:]
		}
		if strip_outer_right && len(parts) > 0 {
			parts = parts[:len(parts) - 1]
		}
		if len(parts) < 2 {
			return nil, false
		}
		row := make([dynamic]string)
		for p in parts {
			append(&row, strings.trim_space(p))
		}
		append(&rows, row)
	}

	return build_table_json(rows[:], header_before_rule), true
}

is_box_separator_line :: proc(s: string) -> bool {
	if len(s) < 3 {
		return false
	}
	dashes := 0
	pipes_or_plus := 0
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch ch {
		case '-', '=':
			dashes += 1
		case '|', '+':
			pipes_or_plus += 1
		case ':', ' ':
			// Markdown alignment colons `:---:` or spaces
		case:
			return false
		}
	}
	return dashes >= 2 && pipes_or_plus >= 1
}

try_strict_delimiter :: proc(lines: []Line, delim: byte) -> (Json_Value, bool) {
	if len(lines) == 1 {
		// On a 1-line slice, only split if `\t` or `|` appears >= 2 times
		if delim != '\t' && delim != '|' {
			return nil, false
		}
	}

	use_raw := delim == '\t'
	first_s := use_raw ? lines[0].raw : lines[0].trimmed
	cnt := count_delim_outside(first_s, delim)
	if cnt == 0 {
		return nil, false
	}
	if len(lines) == 1 && cnt < 2 {
		return nil, false
	}

	// Guard against false-positive `:` or `,` splits:
	// - For `:`: if `cnt == 1` across lines, check whether this is actually a `Key: Value` record block
	//   (distinct keys on LHS) OR timestamp column inside a whitespace-aligned 2D table (like `ls -la` `15:35` on every row!).
	// - For `,`: ensure lines don't look like whitespace-aligned prose or `ping` summary with `k=v`.
	for ln in lines[1:] {
		s := use_raw ? ln.raw : ln.trimmed
		if count_delim_outside(s, delim) != cnt {
			return nil, false
		}
	}

	if delim == '\t' {
		// Beware visual tab alignment where tabs are used for variable-width column padding (1 tab on narrow word, 1 tab on another? Wait: if count is identical on 100% of lines, check that no empty middle cells came purely from `\t\t` padding unless consistent).
		// Actually, TSV always has exact same tab count across rows; variable-width tab padding usually has DIFFERENT tab counts across rows unless every cell happened to have 1 tab.
	}

	if delim == ':' {
		// Critical false-positive guard:
		// 1. In `ls -la` or `ps aux` or syslog, every row has `12:34` (1 colon) or `12:34:56` (2 colons) INSIDE a single timestamp column,
		//    surrounded by multiple whitespace-separated columns (`-rw-r--r-- 1 user group 4096 Dec 16 15:35 main.odin`)!
		//    In true colon-delimited records (`/etc/passwd`, `grep -n`), tokens adjacent to `:` do NOT have multiple unquoted whitespace columns on BOTH sides of every colon!
		if looks_like_embedded_colon_in_table(lines, cnt) {
			return nil, false
		}
		// 2. If `cnt == 1` and every line is `Key: Value` with unique LHS labels (a single summary record like `MemTotal: 32 GB\nMemFree: 16 GB`? Wait: `/proc/meminfo` vs `lscpu`):
		//    Let `try_flat_kv_block` turn a unique-key `Key: Value` block into `{ "Key1": Val1, "Key2": Val2 }` instead of `[ {"c0": "Key1", "c1": Val1}, ... ]`!
		if cnt == 1 && is_unique_colon_kv_block(lines) {
			return nil, false
		}
		// 3. Also guard against `ping` reply lines (`64 bytes from 1.1.1.1: icmp_seq=1 ttl=57 time=11.4 ms`)
		//    which have exactly 1 colon AND multiple `k=v` pairs on the RHS! Those belong to Shape 4 (Token-Template + `k=v`).
		if cnt == 1 && lines_have_multiple_inline_eq(lines) {
			return nil, false
		}
		// 4. Guard against `grep -rn` / compiler output where every matched line happened to have the exact same number of extra colons
		//    inside the matched code/message text (`file.odin:8:foo :: proc(x: int)` -> 4 colons, with spaces/tabs inside middle segments!).
		//    When lines start with `<nospace>:<int>:` followed by matched text containing spaces/tabs before subsequent colons,
		//    let `try_prefix_skeleton` peel off `<file>:<line>:` (or `<file>:<line>:<col>: <level>:`) and keep the code/message intact!
		if cnt >= 2 && looks_like_file_line_prefix_with_code_colons(lines) {
			return nil, false
		}
	}

	if delim == ',' {
		// Guard against log/template lines that have `k=v` pairs alongside commas,
		// or prose sentences that happen to each have 1 comma with wildly different word counts per segment.
		if lines_have_multiple_inline_eq(lines) {
			return nil, false
		}
		if cnt == 1 && looks_like_prose_commas(lines) {
			return nil, false
		}
	}

	rows := make([dynamic][dynamic]string)
	for ln in lines {
		s := use_raw ? ln.raw : ln.trimmed
		parts := split_outside(s, delim)
		row := make([dynamic]string)
		for p in parts {
			append(&row, strings.trim_space(p))
		}
		append(&rows, row)
	}

	return build_table_json(rows[:], false), true
}

// Detects when `:` is merely inside a timestamp (`15:35` or `12:34:56`) or MAC/IPv6 inside a whitespace-separated table.
looks_like_file_line_prefix_with_code_colons :: proc(lines: []Line) -> bool {
	if len(lines) < 2 {
		return false
	}
	spaced_after_line_num := 0
	for ln in lines {
		c1 := strings.index_byte(ln.trimmed, ':')
		if c1 <= 0 || strings.contains_any(ln.trimmed[:c1], " \t") {
			return false
		}
		rest1 := ln.trimmed[c1 + 1:]
		c2 := strings.index_byte(rest1, ':')
		if c2 <= 0 || !is_strict_int(rest1[:c2]) {
			return false
		}
		after_line := rest1[c2 + 1:]
		// Check if there is another colon after whitespace/code (unlike `/etc/passwd` where fields 2 & 3 are integers `0:0:` and GECOS has no `::` / tabs / syntax)
		if c3 := strings.index_byte(after_line, ':'); c3 >= 0 {
			seg := after_line[:c3]
			if strings.contains_any(seg, "\t/(`;") || (len(seg) > 0 && seg[len(seg) - 1] == ' ') {
				spaced_after_line_num += 1
			}
		}
	}
	return spaced_after_line_num > 0
}

looks_like_embedded_colon_in_table :: proc(lines: []Line, colon_cnt: int) -> bool {
	multi_space_segments := 0
	time_like_colons := 0
	for ln in lines {
		parts := split_outside(ln.trimmed, ':')
		if len(parts) < 2 {
			continue
		}
		// Check if first segment has >= 2 spaces (e.g. `drwxr-xr-x 3 user group 4096 Dec 16 15` before `:53 .`)
		p0 := strings.trim_space(parts[0])
		if count_word_gaps(p0) >= 2 {
			multi_space_segments += 1
		}
		// Check if characters immediately flanking `:` are digits (`15:53`) while line also contains spaces
		for idx := 0; idx + 1 < len(parts); idx += 1 {
			left := parts[idx]
			right := parts[idx + 1]
			if len(left) > 0 && len(right) > 0 {
				lc := left[len(left) - 1]
				rc := right[0]
				if lc >= '0' && lc <= '9' && rc >= '0' && rc <= '9' && strings.index_byte(ln.trimmed, ' ') >= 0 {
					time_like_colons += 1
					break
				}
			}
		}
	}
	if multi_space_segments * 2 >= len(lines) {
		return true
	}
	if time_like_colons * 2 >= len(lines) {
		return true
	}
	return false
}

count_word_gaps :: proc(s: string) -> int {
	gaps := 0
	in_space := false
	for i := 0; i < len(s); i += 1 {
		if s[i] == ' ' || s[i] == '\t' {
			if !in_space {
				gaps += 1
				in_space = true
			}
		} else {
			in_space = false
		}
	}
	return gaps
}

lines_have_multiple_inline_eq :: proc(lines: []Line) -> bool {
	matched := 0
	for ln in lines {
		toks := lex_inline_tokens(ln.trimmed)
		eq_cnt := 0
		for t in toks {
			if t.kind == .Word {
				if eq := strings.index_byte(t.text, '='); eq > 0 && is_ident_key_candidate(t.text[:eq]) {
					eq_cnt += 1
				}
			}
		}
		if eq_cnt >= 2 {
			matched += 1
		}
	}
	return matched * 2 >= len(lines)
}

looks_like_prose_commas :: proc(lines: []Line) -> bool {
	long_clauses := 0
	for ln in lines {
		parts := split_outside(ln.trimmed, ',')
		for p in parts {
			if count_word_gaps(strings.trim_space(p)) >= 4 {
				long_clauses += 1
				break
			}
		}
	}
	return long_clauses * 2 >= len(lines)
}

is_unique_colon_kv_block :: proc(lines: []Line) -> bool {
	if len(lines) < 2 {
		return false
	}
	seen := make(map[string]bool)
	for ln in lines {
		k, v, ok := split_colon_kv(ln.trimmed)
		if !ok || len(v) == 0 {
			return false
		}
		// Beware `free -h` rows (`Mem:  31Gi  12Gi  4Gi ...` / `Swap: 15Gi  0B  15Gi`) where RHS is a multi-column numeric row!
		if count_distinct_columns_in_rhs(v) >= 2 {
			return false
		}
		if seen[k] {
			return false
		}
		seen[k] = true
	}
	return true
}

count_distinct_columns_in_rhs :: proc(v: string) -> int {
	// If RHS has 2+ multi-space gaps (`31Gi       12Gi       4Gi`), it's a table row (`free -h`), not a scalar KV property!
	runs := 0
	i := 0
	for i < len(v) {
		if v[i] == ' ' {
			start := i
			for i < len(v) && v[i] == ' ' {
				i += 1
			}
			if i - start >= 2 {
				runs += 1
			}
		} else {
			i += 1
		}
	}
	return runs
}

// Parses a flat 1-record `Key: Value` summary slice into a single Json_Object `{ "Key1": Val1, ... }`.
try_flat_kv_block :: proc(lines: []Line) -> (Json_Value, bool) {
	if !is_unique_colon_kv_block(lines) {
		return nil, false
	}
	obj := make_json_object()
	for ln in lines {
		k, v, _ := split_colon_kv(ln.trimmed)
		obj_set(&obj, k, cast_scalar(v))
	}
	return obj, true
}

// Prefix skeleton parser (prompt.md line 333 & 340):
// Detects when every line shares an identical leading `<token_class><delim>` prefix skeleton
// (e.g. `main.c:42:10: error: expected ';'` -> `<nospace>:<int>:<int>: <word>: <rest>` or `file.odin:12: message`),
// splitting the deterministic prefix colons and keeping the trailing message intact even if the message contains colons!
try_prefix_skeleton :: proc(lines: []Line, delim: byte) -> (Json_Value, bool) {
	if len(lines) < 2 {
		return nil, false
	}

	Prefix_Class :: enum {
		None,
		Int,
		Word, // single identifier word (`error`, `warning`, `note`, `fatal`)
		Path, // non-space token (`main.c`, `src/foo.odin`, `/etc/hosts`)
	}

	classify_seg :: proc(raw_seg: string) -> Prefix_Class {
		// Allow at most 1 single leading space right after `: ` (like `: error:` in `main.c:42:10: error: msg`),
		// NOT trailing spaces before `::` (like `foo :: proc` in `grep -rn` output) or leading tabs (`\tfoo := bar` indented code)!
		s := raw_seg
		if len(s) > 0 && s[0] == ' ' {
			s = s[1:]
		}
		if len(s) == 0 || strings.contains_any(s, " \t") {
			return .None
		}
		if is_strict_int(s) {
			return .Int
		}
		all_alpha := true
		for i := 0; i < len(s); i += 1 {
			ch := s[i]
			if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_' || ch == '-') {
				all_alpha = false
				break
			}
		}
		if all_alpha {
			return .Word
		}
		return .Path
	}

	// Note: Do NOT reject via `looks_like_embedded_colon_in_table` here!
	// Why? Because `main.c:42:10:` HAS digits flanking `:` (`42:10`) AND spaces in the trailing message,
	// whereas in an embedded timestamp table (`-rw-r--r-- 1 user group 82 Dec 16 15:47 main.odin`),
	// segment 0 BEFORE the first colon contains multiple spaces (`"-rw-r--r-- 1 user group 82 Dec 16 15"`),
	// which `classify_seg` already rejects (`cls == .None`) on `col == 0`!
	// One extra guard: reject leading `HH:MM:SS` timestamps where col 0 is purely an integer (`15:47:01 ...`),
	// by requiring `col == 0` NOT to be pure digits (`all_int` on col 0 is a timestamp, not a filename/label!).

	// Find maximum prefix depth K >= 2 where every line has at least K colons and segment 0..K-1 match compatible classes!
	// Specifically: segment j across all lines must all be `.Int`, OR all be `.Word`, OR all be `.Path`/`.Word` (file path).
	max_check := 6
	line_colon_positions := make([dynamic][dynamic]int)
	min_colons := 1_000_000

	for ln in lines {
		pos := make([dynamic]int)
		for i := 0; i < len(ln.trimmed); i += 1 {
			if ln.trimmed[i] == delim && len(pos) < max_check {
				append(&pos, i)
			}
		}
		if len(pos) < min_colons {
			min_colons = len(pos)
		}
		append(&line_colon_positions, pos)
	}

	if min_colons < 2 {
		return nil, false
	}

	valid_prefix_cols := 0
	has_int_col := false
	for col := 0; col < min_colons; col += 1 {
		all_int := true
		all_word := true
		all_nospace := true

		for ln, row_idx in lines {
			pos := line_colon_positions[row_idx]
			seg_start := col == 0 ? 0 : pos[col - 1] + 1
			seg_end := pos[col]
			seg := ln.trimmed[seg_start:seg_end]
			cls := classify_seg(seg)
			if cls == .None {
				all_nospace = false
				break
			}
			if cls != .Int {
				all_int = false
			}
			if cls != .Word {
				all_word = false
			}
		}

		if !all_nospace {
			break
		}
		// Reject `HH:MM:SS` leading timestamps where col 0 is also pure digits
		if col == 0 && all_int {
			break
		}
		// For col == 0, allow Path/Word mix (`main.c` vs `Makefile`).
		// For col >= 1, require strict class agreement (either 100% Int like line/col number, or 100% single Word like `error`/`warning`).
		if col == 0 || all_int || all_word {
			valid_prefix_cols = col + 1
			if col > 0 && all_int {
				has_int_col = true
			}
		} else {
			break
		}
	}

	// Require at least 2 prefix delimiters AND at least one integer slot (e.g. `file:line: msg` or `file:line:col: level: msg`)
	// so arbitrary prose with colons isn't split.
	if valid_prefix_cols < 2 || !has_int_col {
		return nil, false
	}

	rows := make([dynamic][dynamic]string)
	for ln, row_idx in lines {
		pos := line_colon_positions[row_idx]
		row := make([dynamic]string)
		for col := 0; col < valid_prefix_cols; col += 1 {
			seg_start := col == 0 ? 0 : pos[col - 1] + 1
			seg_end := pos[col]
			append(&row, strings.trim_space(ln.trimmed[seg_start:seg_end]))
		}
		tail := strings.trim_space(ln.trimmed[pos[valid_prefix_cols - 1] + 1:])
		append(&row, tail)
		append(&rows, row)
	}

	return build_table_json(rows[:], false), true
}

count_delim_outside :: proc(s: string, delim: byte) -> int {
	cnt := 0
	in_quote: byte = 0
	angle_d := 0
	bracket_d := 0
	paren_d := 0

	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if in_quote != 0 {
			if ch == '\\' && i + 1 < len(s) {
				i += 1
				continue
			}
			if ch == in_quote {
				// CSV doubled quote `""`
				if delim == ',' && i + 1 < len(s) && s[i + 1] == in_quote {
					i += 1
					continue
				}
				in_quote = 0
			}
			continue
		}
		switch ch {
		case '"', '\'':
			in_quote = ch
			continue
		case '<':
			if delim != '\t' {
				angle_d += 1
			}
		case '>':
			if angle_d > 0 {
				angle_d -= 1
			}
		case '[':
			if delim != '\t' {
				bracket_d += 1
			}
		case ']':
			if bracket_d > 0 {
				bracket_d -= 1
			}
		case '(':
			if delim != '\t' && delim != '|' {
				paren_d += 1
			}
		case ')':
			if paren_d > 0 {
				paren_d -= 1
			}
		}

		if ch == delim && angle_d == 0 && bracket_d == 0 && paren_d == 0 {
			cnt += 1
		}
	}
	return cnt
}

split_outside :: proc(s: string, delim: byte) -> [dynamic]string {
	parts := make([dynamic]string)
	in_quote: byte = 0
	angle_d := 0
	bracket_d := 0
	paren_d := 0
	start := 0

	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if in_quote != 0 {
			if ch == '\\' && i + 1 < len(s) {
				i += 1
				continue
			}
			if ch == in_quote {
				if delim == ',' && i + 1 < len(s) && s[i + 1] == in_quote {
					i += 1
					continue
				}
				in_quote = 0
			}
			continue
		}
		switch ch {
		case '"', '\'':
			in_quote = ch
			continue
		case '<':
			if delim != '\t' {
				angle_d += 1
			}
		case '>':
			if angle_d > 0 {
				angle_d -= 1
			}
		case '[':
			if delim != '\t' {
				bracket_d += 1
			}
		case ']':
			if bracket_d > 0 {
				bracket_d -= 1
			}
		case '(':
			if delim != '\t' && delim != '|' {
				paren_d += 1
			}
		case ')':
			if paren_d > 0 {
				paren_d -= 1
			}
		}

		if ch == delim && angle_d == 0 && bracket_d == 0 && paren_d == 0 {
			append(&parts, s[start:i])
			start = i + 1
		}
	}
	append(&parts, s[start:])
	return parts
}

// Converts a 2D slice of string cells into a JSON array of flat objects,
// automatically promoting row 0 to column keys if `force_header` is true OR
// row 0 passes header type-contrast / identifier detection against rows 1..N.
build_table_json :: proc(rows: [][dynamic]string, force_header: bool) -> Json_Value {
	arr := make_json_array()
	if len(rows) == 0 {
		return arr
	}
	ncols := len(rows[0])
	use_header := force_header || should_promote_header(rows, ncols)

	col_names := make([dynamic]string, ncols)
	if use_header {
		seen := make(map[string]int)
		for col := 0; col < ncols; col += 1 {
			raw_h := strings.trim_space(rows[0][col])
			if len(raw_h) == 0 {
				raw_h = fmt.aprintf("c%d", col)
			}
			cnt := seen[raw_h]
			seen[raw_h] = cnt + 1
			if cnt > 0 {
				col_names[col] = fmt.aprintf("%s_%d", raw_h, cnt)
			} else {
				col_names[col] = raw_h
			}
		}
	} else {
		for col := 0; col < ncols; col += 1 {
			col_names[col] = fmt.aprintf("c%d", col)
		}
	}

	start_row := use_header ? 1 : 0
	for r := start_row; r < len(rows); r += 1 {
		obj := make_json_object()
		row := rows[r]
		for col := 0; col < ncols; col += 1 {
			cell := col < len(row) ? row[col] : ""
			obj_set(&obj, col_names[col], cast_scalar(cell, true))
		}
		append(&arr.items, obj)
	}
	return arr
}

// Determines whether row 0 should be promoted to column keys:
// 1. Every non-empty cell in row 0 must cast to `string` (not a number or bool).
// 2. If any column in rows 1..N contains numbers/bools (or size units like `31Gi`, `4.2M`, `0%`, `12ms`) while row 0 is pure label words, promote!
// 3. For all-string CSV/TSV/pipe tables (e.g. `name,role,team` / `alice,eng,core`), also promote if row 0 cells are unique, concise header identifiers
//    and distinct from data patterns (e.g. ALL-CAPS headers like `NAME`, `STATUS`, `PORTS` while body rows are mixed/lowercase/values).
should_promote_header :: proc(rows: [][dynamic]string, ncols: int) -> bool {
	if len(rows) < 2 || ncols == 0 {
		return false
	}

	row0 := rows[0]
	non_empty_h := 0
	all_upper_h := 0
	seen_h := make(map[string]bool)

	for col := 0; col < ncols; col += 1 {
		cell := strings.trim_space(row0[col])
		if len(cell) == 0 {
			// Allow col 0 to be empty ONLY when shifted header (handled in 2D grid); in delimiter tables empty header cell -> not a header unless col 0
			if col > 0 {
				return false
			}
			continue
		}
		v := cast_scalar(cell, true)
		if is_numeric_or_bool(v) {
			return false
		}
		// Header labels don't look like paths (`/bin/bash`), IPs (`127.0.0.1`), timestamps (`12:34`), or `k=v`
		if looks_like_data_token(cell) {
			return false
		}
		if seen_h[cell] {
			return false
		}
		seen_h[cell] = true
		non_empty_h += 1
		if is_uppercase_header_label(cell) {
			all_upper_h += 1
		}
	}

	if non_empty_h == 0 {
		return false
	}

	// Criterion 1: Type contrast (row 0 is all strings while >= 1 column in rows 1..N is numeric/bool or unit-number like `31Gi` / `45%`)
	typed_cols := 0
	for col := 0; col < ncols; col += 1 {
		body_non_null := 0
		body_typed := 0
		for r := 1; r < len(rows); r += 1 {
			if col >= len(rows[r]) {
				continue
			}
			c := strings.trim_space(rows[r][col])
			if len(c) == 0 {
				continue
			}
			body_non_null += 1
			v := cast_scalar(c, true)
			if is_numeric_or_bool(v) || is_number_with_unit(c) {
				body_typed += 1
			}
		}
		if body_non_null > 0 && body_typed * 2 >= body_non_null {
			typed_cols += 1
		}
	}
	if typed_cols >= 1 {
		return true
	}

	// Criterion 2: CLI ALL-CAPS header row (`CONTAINER ID   IMAGE   COMMAND   STATUS`, `NAME   TYPE   MOUNTPOINT`)
	// where row 0 is 100% uppercase labels while body rows are NOT 100% uppercase labels.
	if all_upper_h == non_empty_h && non_empty_h >= 2 {
		body_all_upper_rows := 0
		for r := 1; r < len(rows); r += 1 {
			row_up := true
			for col := 0; col < ncols; col += 1 {
				c := strings.trim_space(rows[r][col])
				if len(c) > 0 && !is_uppercase_header_label(c) {
					row_up = false
					break
				}
			}
			if row_up {
				body_all_upper_rows += 1
			}
		}
		if body_all_upper_rows == 0 {
			return true
		}
	}

	// Criterion 3: Body rows have paths/IPs/emails/punctuation-heavy data values in >= 1 column while row 0 is pure clean identifiers
	data_like_cols := 0
	row0_all_clean_ident := true
	for col := 0; col < ncols; col += 1 {
		c0 := strings.trim_space(row0[col])
		if len(c0) > 0 && !is_clean_header_word(c0) {
			row0_all_clean_ident = false
		}
		body_data := 0
		body_total := 0
		for r := 1; r < len(rows); r += 1 {
			c := strings.trim_space(rows[r][col])
			if len(c) == 0 {
				continue
			}
			body_total += 1
			if looks_like_data_token(c) {
				body_data += 1
			}
		}
		if body_total > 0 && body_data * 2 >= body_total {
			data_like_cols += 1
		}
	}
	if row0_all_clean_ident && data_like_cols >= 1 {
		return true
	}

	return false
}

looks_like_data_token :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if s[0] == '/' || s[0] == '~' || (len(s) >= 2 && s[0] == '.' && s[1] == '/') {
		return true
	}
	if is_number_with_unit(s) {
		return true
	}
	// Contains `@`, `://`, IP/MAC digits+colons/dots, or permissions like `drwxr-xr-x` / `-rw-r--r--`
	if strings.contains(s, "://") || strings.index_byte(s, '@') > 0 || strings.index_byte(s, '=') > 0 {
		return true
	}
	if len(s) == 10 && (s[0] == '-' || s[0] == 'd' || s[0] == 'l') && (s[1] == 'r' || s[1] == '-') && (s[2] == 'w' || s[2] == '-') {
		return true
	}
	if strings.contains_any(s, " \t") {
		return false
	}
	// Digit + colon/dot/slash (timestamps `12:34`, dates `2026-12-16`, IPs `10.0.0.1`)
	has_digit := false
	has_sep := false
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch >= '0' && ch <= '9' {
			has_digit = true
		} else if ch == ':' || ch == '.' || ch == '/' {
			has_sep = true
		}
	}
	if has_digit && has_sep {
		return true
	}
	return false
}

is_number_with_unit :: proc(s: string) -> bool {
	if len(s) < 2 {
		return false
	}
	idx := 0
	if s[0] == '-' || s[0] == '+' {
		idx += 1
	}
	digits := 0
	for idx < len(s) && ((s[idx] >= '0' && s[idx] <= '9') || s[idx] == '.') {
		if s[idx] >= '0' && s[idx] <= '9' {
			digits += 1
		}
		idx += 1
	}
	if digits == 0 || idx >= len(s) {
		return false
	}
	unit := s[idx:]
	// Common CLI units: %, B, K, M, G, T, P, Ki, Mi, Gi, Ti, KB, MB, GB, TB, KiB, MiB, GiB, ms, s, us, ns, Hz, MHz, GHz
	switch unit {
	case "%", "B", "K", "M", "G", "T", "P", "k", "m", "g",
	     "Ki", "Mi", "Gi", "Ti", "Pi",
	     "KB", "MB", "GB", "TB", "KiB", "MiB", "GiB", "TiB",
	     "ms", "us", "ns", "s", "Hz", "KHz", "MHz", "GHz":
		return true
	}
	return false
}

is_uppercase_header_label :: proc(s: string) -> bool {
	has_upper := false
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch >= 'a' && ch <= 'z' {
			return false
		}
		if ch >= 'A' && ch <= 'Z' {
			has_upper = true
		}
	}
	return has_upper
}

is_clean_header_word :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 32 {
		return false
	}
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		ok :=
			(ch >= 'a' && ch <= 'z') ||
			(ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9' && i > 0) ||
			ch == '_' ||
			ch == '-' ||
			ch == ' ' ||
			ch == '%'
		if !ok {
			return false
		}
	}
	return true
}
