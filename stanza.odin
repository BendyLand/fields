package main

import "core:fmt"
import "core:strings"

Stanza_Node :: struct {
	line:     string,
	src_line: Line,
	indent:   int,
	children: [dynamic]^Stanza_Node,
}

Inline_Token_Kind :: enum {
	Word,
	Quoted,
	Angle_List,   // <A,B,C>
	Bracket_Item, // [foo]
	Paren_Group,  // (foo bar)
}

Inline_Token :: struct {
	kind: Inline_Token_Kind,
	raw:  string, // full slice including quotes/brackets
	text: string, // inner content for Quoted / Angle_List / Bracket_Item, or raw for Word
}

make_stanza_node :: proc(src: Line) -> ^Stanza_Node {
	n := new(Stanza_Node)
	n.line = src.trimmed
	n.src_line = src
	n.indent = src.indent
	n.children = make([dynamic]^Stanza_Node)
	return n
}

// Determines whether input should be parsed by Shape 1 (Indented / Stanza Tree)
// and parses it if so.
try_parse_stanza :: proc(inp: ^Sanitized_Input) -> (Json_Value, bool) {
	if len(inp.non_blank_lines) == 0 {
		return nil, false
	}

	flat_section_bullets := !inp.indent_varies && is_flat_section_bullet_list(inp)

	// Check whether indent variation is actually hierarchical vs a right-aligned table header!
	// A common false positive: in `free -h` or `ps`, row 0 (header) starts at indent 14 (`              total        used...`)
	// while rows 1..N start at indent 0 (`Mem: ...`, `Swap: ...`), OR right-aligned first column (`  1 root`, `123 user`).
	if !flat_section_bullets && !inp.has_blank_sep && !is_true_indent_hierarchy(inp) {
		return nil, false
	}

	// If separated by blank lines with flat indent, check that at least one paragraph has >= 2 lines
	// (otherwise blank-separated single lines are just spaced rows of a table/log).
	if !flat_section_bullets && inp.has_blank_sep && !inp.indent_varies {
		max_para_len := 0
		cur_para_len := 0
		for ln in inp.all_lines {
			if ln.is_blank {
				if cur_para_len > max_para_len {
					max_para_len = cur_para_len
				}
				cur_para_len = 0
			} else {
				cur_para_len += 1
			}
		}
		if cur_para_len > max_para_len {
			max_para_len = cur_para_len
		}
		if max_para_len < 2 {
			return nil, false
		}
	}

	// Also support flat `Key: Value` single-record block when N >= 2 lines and 100% of lines are clean `Key: Value`
	// with distinct keys (e.g. `sed`-sliced `systemctl` / `git commit` / HTTP / `lscpu` summary block).
	if !flat_section_bullets && !inp.indent_varies && !inp.has_blank_sep {
		return nil, false
	}

	// Partition into top-level blocks/stanzas
	if !flat_section_bullets && inp.has_blank_sep && !inp.indent_varies {
		return parse_flat_blank_separated_stanzas(inp)
	}

	// Build indent-stack forest across inp.all_lines.
	// Blank lines close deeper levels back to min_indent when separating top-level stanzas.
	roots := make([dynamic]^Stanza_Node)
	stack := make([dynamic]^Stanza_Node)

	for ln in inp.all_lines {
		if ln.is_blank {
			// Blank line resets stack so next top-level block starts cleanly,
			// unless the next non-blank line is still indented beneath the root.
			continue
		}
		node := make_stanza_node(ln)
		if flat_section_bullets && is_bullet_line(ln.trimmed) {
			node.indent = inp.min_indent + 1
		}
		for len(stack) > 0 && stack[len(stack) - 1].indent >= node.indent {
			pop(&stack)
		}
		if len(stack) == 0 {
			append(&roots, node)
		} else {
			parent := stack[len(stack) - 1]
			append(&parent.children, node)
		}
		append(&stack, node)
	}

	if len(roots) == 0 {
		return nil, false
	}

	// Discover cross-stanza constant alternating keys at each structural signature if multiple roots exist
	hint_keys := collect_cross_node_keys(roots[:])

	arr := make_json_array()
	for r in roots {
		val := node_to_json_root(r, &hint_keys)
		append(&arr.items, val)
	}

	// If there is only 1 root and it has only Key: Value style lines or looks like a single summary object?
	// Keep consistent contract: top-level array of stanza records `[ {...} ]` when roots look like list items
	// (e.g. `1: lo: ...` or multiple stanzas), or single `{...}` if 1 root with pure `key: value` children and no header value.
	if len(arr.items) == 1 {
		// Note: `ip addr` single interface slice in prompt.md (lines 233-268) emits `[ { "id": 1, "name": "lo", ... } ]`!
		// So returning `arr` (an array of 1 stanza object) matches prompt.md's exact example!
		return arr, true
	}

	return arr, true
}

// Distinguishes true parent->child indentation (`0 -> 4 -> 8`) from:
// 1. Shifted table header (`row 0` indented, `rows 1..N` at 0, like `free -h`)
// 2. Right-aligned leading numeric column (`  1 foo`, ` 12 bar`, `123 baz`, like `ps` or `nl` or `wc`)
is_true_indent_hierarchy :: proc(inp: ^Sanitized_Input) -> bool {
	lines := inp.non_blank_lines[:]
	if len(lines) < 2 || !inp.indent_varies {
		return false
	}

	// Case A: First line has greater indent than ALL subsequent lines (shifted header like `free -h`, `df`)
	if lines[0].indent > inp.min_indent {
		rest_same := true
		first_rest := lines[1].indent
		for ln in lines[1:] {
			if ln.indent != first_rest {
				rest_same = false
				break
			}
		}
		if rest_same {
			return false
		}
		// Even if rest vary slightly due to right-aligned leading numbers, line 0 being indented is never a tree root!
		// Check if line 0 starts deeper than line 1: a tree cannot start with an orphan child before any parent.
		if lines[0].indent > lines[1].indent {
			return false
		}
	}

	// Case B: Right-aligned leading column (e.g. `   1 root`, `  42 daemon`, `1024 user`)
	// Check if the first whitespace-delimited token on >= 75% of lines aligns its RIGHT edge
	// across >= 2 distinct indent levels (genuine `%Ns`/`%Nd` right-alignment, rather than
	// fixed-indent child bullets like ` - upper` or fixed-width child modes like `   1920x1080`).
	first_tok_end_counts := make(map[int]int)
	end_min_indent := make(map[int]int)
	end_max_indent := make(map[int]int)
	numeric_first_tok := 0
	for ln in lines {
		first_word := first_word_slice(ln.trimmed)
		if is_strict_int(first_word) || is_strict_float(first_word) {
			numeric_first_tok += 1
		}
		if ln.indent > inp.min_indent && is_bullet_line(ln.trimmed) {
			continue
		}
		end_col := first_token_end_col(ln.runes)
		if end_col > 0 {
			prev_cnt := first_tok_end_counts[end_col]
			first_tok_end_counts[end_col] = prev_cnt + 1
			if prev_cnt == 0 {
				end_min_indent[end_col] = ln.indent
				end_max_indent[end_col] = ln.indent
			} else {
				if ln.indent < end_min_indent[end_col] {
					end_min_indent[end_col] = ln.indent
				}
				if ln.indent > end_max_indent[end_col] {
					end_max_indent[end_col] = ln.indent
				}
			}
		}
	}

	max_same_end := 0
	best_end_col := -1
	for end_col, cnt in first_tok_end_counts {
		if cnt > max_same_end {
			max_same_end = cnt
			best_end_col = end_col
		}
	}
	// If >= 75% of lines align the RIGHT edge of their first token across multiple indents (classic `%4d` printf column), it's a 2D table, not a tree!
	if len(lines) >= 3 && max_same_end * 4 >= len(lines) * 3 && best_end_col > 0 && end_max_indent[best_end_col] > end_min_indent[best_end_col] {
		return false
	}
	if numeric_first_tok == len(lines) {
		return false
	}

	// In a real indent tree, at least one line is at min_indent (typically 0) and is followed immediately by a deeper line
	// whose indent step is >= 2 spaces (or 1 space for bullet lists / `Section:` headers), and children don't just drift by 1 space randomly like right-aligned numbers.
	// Guard against 2D tables with empty leading cells (like sandbox `df -h` where col 0 `Filesystem` is blank `""` on some rows,
	// jumping straight to col 1 at x=16 while sharing the exact same vertical whitespace rivers across all rows!).
	if looks_like_table_with_blank_first_col(lines) {
		return false
	}

	parent_child_transitions := 0
	for i := 0; i + 1 < len(lines); i += 1 {
		if lines[i].indent == inp.min_indent {
			step := lines[i + 1].indent - inp.min_indent
			if step >= 2 || (step == 1 && is_valid_single_space_indent_step(lines[i], lines[i + 1])) {
				parent_child_transitions += 1
			}
		}
	}

	return parent_child_transitions > 0
}

is_colon_section_header :: proc(trimmed: string) -> bool {
	if is_bullet_line(trimmed) {
		return false
	}
	_, v, ok := split_colon_kv(trimmed)
	return ok && len(v) == 0
}

is_valid_single_space_indent_step :: proc(parent_ln: Line, child_ln: Line) -> bool {
	if is_bullet_line(child_ln.trimmed) {
		return true
	}
	if is_colon_section_header(parent_ln.trimmed) {
		return true
	}
	if _, _, _, ok := match_numbered_colon_header(parent_ln.trimmed); ok {
		return true
	}
	if first_token_end_col(parent_ln.runes) != first_token_end_col(child_ln.runes) {
		if _, _, ok_child := split_colon_kv(child_ln.trimmed); ok_child {
			return true
		}
	}
	return false
}

// Detects flat `Section:` headers followed directly by unindented `- item` / `* item` bullet lines.
is_flat_section_bullet_list :: proc(inp: ^Sanitized_Input) -> bool {
	lines := inp.non_blank_lines[:]
	if len(lines) < 2 || inp.indent_varies {
		return false
	}
	if !is_colon_section_header(lines[0].trimmed) {
		return false
	}
	has_section_with_bullet := false
	prev_was_section_or_bullet := false
	for ln in lines {
		if is_bullet_line(ln.trimmed) {
			if !prev_was_section_or_bullet {
				return false
			}
			has_section_with_bullet = true
			prev_was_section_or_bullet = true
		} else if is_colon_section_header(ln.trimmed) {
			prev_was_section_or_bullet = true
		} else {
			return false
		}
	}
	return has_section_with_bullet
}

// Detects when indent variation (`0 -> 16 -> 0` or `0 -> 38` continuation lines) is actually a 2D table
// whose leading column(s) are blank on some rows (e.g., `df -h` with empty `Filesystem` cells, or `lsblk`
// where multi-mountpoint rows like `/nix` and `/home` wrap under `MOUNTPOINTS` at column 38!)
// rather than an indented parent-child tree.
looks_like_table_with_blank_first_col :: proc(lines: []Line) -> bool {
	if len(lines) < 3 {
		return false
	}
	min_ind := 1_000_000
	for ln in lines {
		if is_bullet_line(ln.trimmed) {
			return false
		}
		if _, _, _, ok := match_numbered_colon_header(ln.trimmed); ok {
			return false
		}
		if ln.indent < min_ind {
			min_ind = ln.indent
		}
	}
	// Find the minimum indent strictly deeper than `min_ind`
	deep_indent := 1_000_000
	for ln in lines {
		if ln.indent > min_ind && ln.indent < deep_indent {
			deep_indent = ln.indent
		}
	}
	if deep_indent == 1_000_000 || deep_indent - min_ind < 2 {
		return false
	}

	max_w := 0
	for ln in lines {
		if len(ln.runes) > max_w {
			max_w = len(ln.runes)
		}
	}
	if deep_indent >= max_w {
		return false
	}

	// Check that shallow rows do not pierce `deep_indent` mid-token:
	// - When `deep_indent - min_ind < 8` (e.g. CLI flag tables where `-i, --ignore-case` starts at 2 and `    --no-recursive` starts at 6),
	//   require `deep_indent - 1` itself to be whitespace on >= 85% of shallow rows and >= 85% of all rows.
	// - When `deep_indent - min_ind >= 8` (e.g. `df -h` col 1 at 16 or `lsblk` continuation at 38), check `[deep_indent - 4 .. deep_indent]`.
	has_col_gutter_at_indent := false
	if deep_indent - min_ind < 8 {
		chk := deep_indent - 1
		sp_all := 0
		sp_shallow := 0
		shallow_cnt := 0
		for ln in lines {
			is_sp := chk >= len(ln.runes) || ln.runes[chk] == ' '
			if is_sp {
				sp_all += 1
			}
			if ln.indent == min_ind {
				shallow_cnt += 1
				if is_sp {
					sp_shallow += 1
				}
			}
		}
		if sp_all * 100 >= len(lines) * 85 && shallow_cnt > 0 && sp_shallow * 100 >= shallow_cnt * 85 {
			has_col_gutter_at_indent = true
		}
	} else {
		start_chk := max(min_ind + 1, deep_indent - 4)
		for x := start_chk; x <= deep_indent && x < max_w; x += 1 {
			sp := 0
			for ln in lines {
				if x >= len(ln.runes) || ln.runes[x] == ' ' {
					sp += 1
				}
			}
			if sp * 100 >= len(lines) * 85 {
				has_col_gutter_at_indent = true
				break
			}
		}
	}
	if !has_col_gutter_at_indent {
		return false
	}

	// Count shared vertical rune gutters across ALL rows (both before `deep_indent` on shallow rows AND after `deep_indent`).
	// Accept either >= 3 total shared gutters (multi-column tables like `df -h` / `lsblk`) OR >= 1 wide (>= 2-space) shared river
	// (2-column tables like CLI `--help` flags where `--no-recursive` omits the `-x, ` short-flag prefix or wraps descriptions).
	total_shared_gutters := 0
	wide_shared_gutters := 0
	cur_gutter_w := 0
	for x := min_ind + 1; x < max_w - 1; x += 1 {
		sp := 0
		has_before := 0
		has_after := 0
		for ln in lines {
			if x >= len(ln.runes) || ln.runes[x] == ' ' {
				sp += 1
			}
			if ln.indent < x && len(ln.runes) > 0 {
				has_before += 1
			}
			if len(ln.runes) > x + 1 {
				has_after += 1
			}
		}
		passes_sp := len(lines) <= 4 ? (sp == len(lines)) : (sp * 100 >= len(lines) * 85)
		if has_before * 2 >= len(lines) && has_after * 2 >= len(lines) && passes_sp {
			if cur_gutter_w == 0 {
				total_shared_gutters += 1
			}
			cur_gutter_w += 1
			if cur_gutter_w == 2 {
				wide_shared_gutters += 1
			}
		} else {
			cur_gutter_w = 0
		}
	}

	return total_shared_gutters >= 3 || wide_shared_gutters >= 1
}

first_token_end_col :: proc(runes: []rune) -> int {
	i := 0
	for i < len(runes) && runes[i] == ' ' {
		i += 1
	}
	if i >= len(runes) {
		return -1
	}
	for i < len(runes) && runes[i] != ' ' {
		i += 1
	}
	return i
}

first_word_slice :: proc(s: string) -> string {
	for i := 0; i < len(s); i += 1 {
		if s[i] == ' ' || s[i] == '\t' {
			return s[:i]
		}
	}
	return s
}

// Parses blank-line separated multi-line paragraphs where indent is flat (e.g. Debian control / `apt show` / `git log` / kv blocks).
parse_flat_blank_separated_stanzas :: proc(inp: ^Sanitized_Input) -> (Json_Value, bool) {
	arr := make_json_array()
	cur := make([dynamic]Line)

	flush_para :: proc(para: []Line, out_arr: ^Json_Array) {
		if len(para) == 0 {
			return
		}
		obj := make_json_object()
		unstructured := make([dynamic]string)
		for ln, idx in para {
			if k, v, ok := split_colon_kv(ln.trimmed); ok {
				if len(v) == 0 {
					obj_add_or_coalesce(&obj, k, Json_Null{})
				} else {
					obj_add_or_coalesce(&obj, k, cast_scalar(v))
				}
			} else if k_eq, v_eq, ok_eq := split_single_eq_kv(ln.trimmed); ok_eq {
				obj_add_or_coalesce(&obj, k_eq, cast_scalar(v_eq))
			} else {
				// Try inline extraction on the line
				line_obj := make_json_object()
				parse_inline_content_into_object(ln.trimmed, &line_obj, nil, idx == 0)
				if len(line_obj.fields) > 1 || (len(line_obj.fields) == 1 && line_obj.fields[0].key != "value") {
					for f in line_obj.fields {
						obj_add_or_coalesce(&obj, f.key, f.value)
					}
				} else {
					append(&unstructured, ln.trimmed)
				}
			}
		}
		for s, i in unstructured {
			if len(obj.fields) == 0 && len(unstructured) == 1 {
				obj_set(&obj, "value", cast_scalar(s))
			} else if i == 0 && len(obj.fields) > 0 {
				obj_set(&obj, "header", cast_scalar(s))
			} else {
				obj_add_or_coalesce(&obj, "lines", cast_scalar(s))
			}
		}
		append(&out_arr.items, obj)
	}

	for ln in inp.all_lines {
		if ln.is_blank {
			flush_para(cur[:], &arr)
			clear(&cur)
		} else {
			append(&cur, ln)
		}
	}
	flush_para(cur[:], &arr)

	if len(arr.items) == 0 {
		return nil, false
	}
	return arr, true
}

// Collects words that appear in >= 2 sibling structured nodes at even-cadence key slots or before numbers,
// helping resolve N >= 2 `key value` alternating runs without letting tabular prose pollute hint keys.
collect_cross_node_keys :: proc(roots: []^Stanza_Node) -> map[string]int {
	counts := make(map[string]int)
	walk :: proc(nodes: []^Stanza_Node, counts: ^map[string]int, is_root_level: bool) {
		if !is_root_level {
			if len(nodes) >= 2 && are_tabular_leaf_children(nodes, nil) {
				return
			}
			if has_nested_children(nodes) {
				desc := make([dynamic]Line)
				collect_descendant_lines(nodes, &desc)
				if can_flatten_descendants_as_table(desc[:], nil) {
					return
				}
			}
		}
		if len(nodes) >= 2 {
			// Count identifier words appearing across multiple sibling structured lines
			for n in nodes {
				toks := lex_inline_tokens(n.line)
				if !line_has_structural_anchor(n.line, toks[:]) {
					continue
				}
				seen_in_line := make(map[string]bool)
				for t in toks {
					if t.kind == .Word && is_ident_key_candidate(t.text) {
						clean := strings.trim_right(t.text, ":=")
						if len(clean) > 0 && !seen_in_line[clean] {
							seen_in_line[clean] = true
							counts[clean] += 1
						}
					}
				}
			}
		}
		for n in nodes {
			if len(n.children) > 0 {
				walk(n.children[:], counts, false)
			}
		}
	}
	walk(roots, &counts, true)
	return counts
}

line_has_structural_anchor :: proc(line: string, toks: []Inline_Token) -> bool {
	if _, _, _, ok := match_numbered_colon_header(line); ok {
		return true
	}
	if has_structured_tokens(toks, nil) || is_pure_property_bag(toks, nil) {
		return true
	}
	if count_kv_pair_anchors(toks, nil) >= 1 {
		return true
	}
	return false
}

// Converts a top-level stanza root node into a Json_Object.
node_to_json_root :: proc(node: ^Stanza_Node, hint_keys: ^map[string]int) -> Json_Value {
	obj := make_json_object()
	if len(node.children) == 0 {
		trimmed := strings.trim_space(node.line)
		_, _, _, is_num_hdr := match_numbered_colon_header(trimmed)
		_, _, is_colon_kv := split_colon_kv(trimmed)
		_, _, is_eq_kv := split_single_eq_kv(trimmed)
		if !is_num_hdr && !is_colon_kv && !is_eq_kv {
			toks := coalesce_dimension_triples(lex_inline_tokens(trimmed)[:])
			if !has_structured_tokens(toks[:], hint_keys) && count_kv_pair_anchors(toks[:], hint_keys) == 0 {
				obj_set(&obj, "value", cast_scalar(trimmed, false))
				return obj
			}
		}
	}
	parse_inline_content_into_object(node.line, &obj, hint_keys, true)
	attach_children(&obj, node.children[:], hint_keys)
	return obj
}

// Attaches child nodes onto parent `obj`, extracting child key names and coalescing repeated child keys into arrays.
attach_children :: proc(parent: ^Json_Object, children: []^Stanza_Node, hint_keys: ^map[string]int) {
	if len(children) == 0 {
		return
	}

	// Check if ALL children are pure bullet list items (`- foo`, `* bar`) with no children
	all_bullets := true
	for ch in children {
		if !is_bullet_line(ch.line) {
			all_bullets = false
			break
		}
	}
	if all_bullets {
		items_arr := make_json_array()
		for ch in children {
			rest := strings.trim_space(ch.line[1:])
			if len(ch.children) == 0 {
				// Could still be `- key: val`
				if k, v, ok := split_colon_kv(rest); ok {
					sub := make_json_object()
					obj_set(&sub, k, len(v) == 0 ? Json_Value(Json_Null{}) : cast_scalar(v))
					append(&items_arr.items, sub)
				} else {
					append(&items_arr.items, cast_scalar(rest))
				}
			} else {
				sub := make_json_object()
				parse_inline_content_into_object(rest, &sub, hint_keys, false)
				attach_children(&sub, ch.children[:], hint_keys)
				append(&items_arr.items, sub)
			}
		}
		obj_add_or_coalesce(parent, "items", items_arr)
		return
	}

	// Check if nested descendants are actually a single 2D aligned sub-table where some rows had blank leading
	// sub-columns or wrapped continuation cells (e.g. `--no-recursive` indented to the `--long-flag` column under `Search Flags:`).
	if has_nested_children(children) {
		desc_lines := make([dynamic]Line)
		collect_descendant_lines(children, &desc_lines)
		if can_flatten_descendants_as_table(desc_lines[:], hint_keys) {
			child_san := make_sanitized_from_lines(desc_lines[:])
			if tbl, ok := try_parse_grid(&child_san); ok {
				obj_add_or_coalesce(parent, "rows", tbl)
				return
			}
		}
	}

	// Check if ALL children are uniform tabular leaf rows (e.g. `xrandr` mode tables, CLI `--help` `Usage:` / `Flags:` / `Commands:` tables),
	// preserving their original `grid` column alignment when passing to `try_parse_grid`!
	if len(children) >= 2 && are_tabular_leaf_children(children, hint_keys) {
		child_lines := make([dynamic]Line, 0, len(children))
		for ch in children {
			append(&child_lines, ch.src_line)
		}
		child_san := make_sanitized_from_lines(child_lines[:])
		if tbl, ok := try_parse_grid(&child_san); ok {
			obj_add_or_coalesce(parent, "rows", tbl)
			return
		}
	}

	for ch in children {
		attach_single_child(parent, ch, hint_keys)
	}
}

is_bullet_line :: proc(s: string) -> bool {
	if len(s) >= 3 && (s[0] == '-' || s[0] == '*') && s[1] == ' ' && s[2] != ' ' {
		return true
	}
	return false
}

has_nested_children :: proc(children: []^Stanza_Node) -> bool {
	for ch in children {
		if len(ch.children) > 0 {
			return true
		}
	}
	return false
}

collect_descendant_lines :: proc(nodes: []^Stanza_Node, out: ^[dynamic]Line) {
	for n in nodes {
		append(out, n.src_line)
		if len(n.children) > 0 {
			collect_descendant_lines(n.children[:], out)
		}
	}
}

make_sanitized_from_lines :: proc(lines: []Line) -> Sanitized_Input {
	res := Sanitized_Input{
		all_lines       = make([dynamic]Line, 0, len(lines)),
		non_blank_lines = make([dynamic]Line, 0, len(lines)),
		min_indent      = 1_000_000,
		max_indent      = 0,
	}
	for ln in lines {
		append(&res.all_lines, ln)
		if !ln.is_blank {
			append(&res.non_blank_lines, ln)
			if ln.indent < res.min_indent {
				res.min_indent = ln.indent
			}
			if ln.indent > res.max_indent {
				res.max_indent = ln.indent
			}
		}
	}
	if len(res.non_blank_lines) == 0 {
		res.min_indent = 0
	}
	res.indent_varies = res.max_indent > res.min_indent
	return res
}

can_flatten_descendants_as_table :: proc(lines: []Line, hint_keys: ^map[string]int) -> bool {
	if len(lines) < 3 {
		return false
	}
	min_ind := 1_000_000
	for ln in lines {
		if is_bullet_line(ln.trimmed) {
			return false
		}
		if _, _, ok := split_colon_kv(ln.trimmed); ok {
			return false
		}
		toks := lex_inline_tokens(ln.trimmed)
		if len(toks) == 0 || is_pure_property_bag(toks[:], hint_keys) {
			return false
		}
		if ln.indent < min_ind {
			min_ind = ln.indent
		}
	}
	if !looks_like_table_with_blank_first_col(lines) {
		return false
	}
	// Verify every deeper row's `indent` aligns with an actual token-start column of the shallow (`min_ind`) rows
	// (e.g. `      --no-recursive` aligning at col 6 under `--ignore-case`, or a wrapped description aligning at col 28),
	// rather than an arbitrary nested sub-tree indent (`  cmd    desc` -> `    -f    flag`).
	for ln in lines {
		if ln.indent > min_ind {
			d := ln.indent
			aligned_on_shallow := 0
			for sl in lines {
				if sl.indent == min_ind && d < len(sl.runes) && sl.runes[d] != ' ' && (d == 0 || sl.runes[d - 1] == ' ') {
					aligned_on_shallow += 1
				}
			}
			if aligned_on_shallow == 0 {
				return false
			}
		}
	}
	return true
}

lines_share_multispace_river :: proc(lines: []Line) -> bool {
	if len(lines) < 2 {
		return false
	}
	min_ind := 1_000_000
	max_w := 0
	for ln in lines {
		if ln.indent < min_ind {
			min_ind = ln.indent
		}
		if len(ln.runes) > max_w {
			max_w = len(ln.runes)
		}
	}
	if max_w <= min_ind + 3 {
		return false
	}
	cur_w := 0
	for x := min_ind + 1; x < max_w - 1; x += 1 {
		sp := 0
		has_before := 0
		has_after := 0
		for ln in lines {
			if x >= len(ln.runes) || ln.runes[x] == ' ' {
				sp += 1
			}
			if ln.indent < x && len(ln.runes) > 0 {
				has_before += 1
			}
			if len(ln.runes) > x + 1 {
				has_after += 1
			}
		}
		passes_sp := len(lines) <= 4 ? (sp == len(lines)) : (sp * 100 >= len(lines) * 85)
		if has_before * 2 >= len(lines) && has_after * 2 >= len(lines) && passes_sp {
			cur_w += 1
			if cur_w >= 2 {
				return true
			}
		} else {
			cur_w = 0
		}
	}
	return false
}

are_tabular_leaf_children :: proc(children: []^Stanza_Node, hint_keys: ^map[string]int) -> bool {
	has_word_head := false
	has_three_plus_toks := false
	head_counts := make(map[string]int)
	lines := make([dynamic]Line, 0, len(children))

	for ch in children {
		if len(ch.children) > 0 {
			return false
		}
		if is_bullet_line(ch.line) {
			return false
		}
		if _, _, ok := split_colon_kv(ch.line); ok {
			return false
		}
		toks := lex_inline_tokens(ch.line)
		if len(toks) < 2 {
			return false
		}
		if is_pure_property_bag(toks[:], hint_keys) {
			return false
		}
		if len(toks) >= 3 {
			has_three_plus_toks = true
		}
		if toks[0].kind == .Word && is_child_head_key(toks[0].text) {
			has_word_head = true
			head_counts[toks[0].text] += 1
		}
		append(&lines, ch.src_line)
	}

	if has_word_head {
		head_repeats := false
		for _, cnt in head_counts {
			if cnt >= 2 {
				head_repeats = true
				break
			}
		}
		if !has_three_plus_toks && !head_repeats {
			return false
		}
		if !lines_share_multispace_river(lines[:]) {
			return false
		}
	}
	return true
}

attach_single_child :: proc(parent: ^Json_Object, ch: ^Stanza_Node, hint_keys: ^map[string]int) {
	line := ch.line

	// 1. Check `Key: Value` or `Key:` section header
	if k, v, ok := split_colon_kv(line); ok {
		if len(v) == 0 {
			// Section header like `Capabilities:` or `ports:` owning children
			if len(ch.children) == 0 {
				obj_add_or_coalesce(parent, k, Json_Null{})
			} else {
				sub := make_json_object()
				attach_children(&sub, ch.children[:], hint_keys)
				// Unwrap if sub only has `"items"` from bullet list
				if len(sub.fields) == 1 && sub.fields[0].key == "items" {
					obj_add_or_coalesce(parent, k, sub.fields[0].value)
				} else {
					obj_add_or_coalesce(parent, k, sub)
				}
			}
			return
		} else {
			if len(ch.children) == 0 {
				// Simple `Key: Value` leaf property (or check if value has inline k=v? Keep clean scalar unless children exist)
				obj_add_or_coalesce(parent, k, cast_scalar(v))
			} else {
				sub := make_json_object()
				parse_inline_content_into_object(v, &sub, hint_keys, false)
				attach_children(&sub, ch.children[:], hint_keys)
				obj_add_or_coalesce(parent, k, sub)
			}
			return
		}
	}

	// 2. Check pure alternating / inline key-value property line with NO leading head subject
	// Example: `valid_lft forever preferred_lft forever` or `RX packets 1234 bytes 56789` or `foo=1 bar=2`
	if len(ch.children) == 0 {
		toks := lex_inline_tokens(line)
		if is_pure_property_bag(toks[:], hint_keys) {
			extract_tokens_into_object(toks[:], parent, hint_keys)
			return
		}
	}

	// 3. Otherwise, first identifier/command token is the child's relation key!
	// Example: `link/loopback 00:00:00:00:00:00 brd 00:00:00:00:00:00`
	//          `inet 127.0.0.1/8 scope host lo` (with child `valid_lft forever preferred_lft forever`)
	toks := lex_inline_tokens(line)
	if len(toks) > 0 && toks[0].kind == .Word && is_child_head_key(toks[0].text) {
		head_key := strings.trim_right(toks[0].text, ":")
		rest_toks := toks[1:]

		if len(rest_toks) == 0 && len(ch.children) == 0 {
			// Bare single flag word line
			obj_add_or_coalesce(parent, "flags", cast_scalar(head_key))
			return
		}

		if len(rest_toks) == 1 && len(ch.children) == 0 && rest_toks[0].kind != .Angle_List && !strings.contains(rest_toks[0].raw, "=") {
			// Single `key val` pair on its own indented line -> direct property!
			obj_add_or_coalesce(parent, head_key, token_to_json_value(rest_toks[0]))
			return
		}

		// Only split a multi-token leaf line into `head_key: {...}` when its tail actually carries structured tokens/literals
		// (like `link/loopback 00:00:... brd 00:00:...`), rather than unstructured command examples or prose (`free -h | fields`).
		if len(ch.children) > 0 ||
		   looks_like_structured_literal(rest_toks[0].text) ||
		   has_structured_tokens(rest_toks, hint_keys) ||
		   first_token_starts_kv_pair(rest_toks, hint_keys) {
			sub := make_json_object()
			extract_child_rest_into_object(rest_toks, &sub, hint_keys)
			attach_children(&sub, ch.children[:], hint_keys)
			obj_add_or_coalesce(parent, head_key, sub)
			return
		}
	}

	// 4. Fallback: parse inline into sub-object or attach as line
	if len(ch.children) > 0 {
		sub := make_json_object()
		parse_inline_content_into_object(line, &sub, hint_keys, false)
		attach_children(&sub, ch.children[:], hint_keys)
		obj_add_or_coalesce(parent, "children", sub)
	} else {
		obj_add_or_coalesce(parent, "lines", cast_scalar(line))
	}
}

// Parses a line's inline content into `obj`.
// If `is_root_header` is true, recognizes leading `<id>: <name>:` or `<name>:` header prefixes
// (such as `1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536 ...` or `eth0: flags=4163<UP,...> mtu 1500` or `00:02.0 VGA compatible controller: Intel...`).
parse_inline_content_into_object :: proc(
	line: string,
	obj: ^Json_Object,
	hint_keys: ^map[string]int,
	is_root_header: bool,
) {
	rem := strings.trim_space(line)
	if len(rem) == 0 {
		return
	}

	if is_root_header {
		// Pattern A: `<int>: <name>: <rest>` (e.g. `ip addr` / `ip link`: `1: lo: <LOOPBACK,...> mtu 65536`)
		if id_val, name_str, after, ok := match_numbered_colon_header(rem); ok {
			obj_set(obj, "id", id_val)
			obj_set(obj, "name", name_str)
			rem = after
			if len(rem) == 0 {
				return
			}
		} else if k, v, ok_kv := split_colon_kv(rem); ok_kv {
			// Pattern B: `Key: Value` at root
			// Distinguish `eth0: flags=... mtu 1500` (where rhs has multiple tokens/kv pairs) vs simple `Key: Value`
			rhs_toks := lex_inline_tokens(v)
			if len(v) == 0 {
				obj_set(obj, "name", k)
				return
			} else if has_structured_tokens(rhs_toks[:], hint_keys) {
				obj_set(obj, "name", k)
				rem = v
			} else {
				obj_set(obj, k, cast_scalar(v))
				return
			}
		}
	} else {
		if k, v, ok_kv := split_colon_kv(rem); ok_kv && len(v) > 0 {
			rhs_toks := lex_inline_tokens(v)
			if !has_structured_tokens(rhs_toks[:], hint_keys) {
				obj_set(obj, k, cast_scalar(v))
				return
			}
		}
	}

	toks := lex_inline_tokens(rem)
	toks = coalesce_dimension_triples(toks[:])
	// On a root stanza header without `:` (like `DP-3 connected 1920x1080+3280+0 ...` or `eth0 Link encap:Ethernet ...`),
	// if token 0 is a capitalized/device identifier (`DP-3`, `HDMI-A-1`, `eDP-1`) that does NOT start a `key val` pair,
	// promote token 0 to `"name"` so sibling stanzas share `"name"`!
	start_idx := 0
	if is_root_header && !has_key(obj, "name") && len(toks) >= 2 && toks[0].kind == .Word && !strings.contains(toks[0].text, "=") {
		if !is_lowercase_ident(toks[0].text) && is_root_entity_name(toks[0].text) {
			obj_set(obj, "name", cast_scalar(toks[0].text, false))
			start_idx = 1
		}
	}
	extract_tokens_into_object(toks[start_idx:], obj, hint_keys)
}

is_root_entity_name :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	c0 := s[0]
	cn := s[len(s) - 1]
	is_alnum0 := (c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || (c0 >= '0' && c0 <= '9')
	is_alnumN := (cn >= 'a' && cn <= 'z') || (cn >= 'A' && cn <= 'Z') || (cn >= '0' && cn <= '9')
	if !is_alnum0 || !is_alnumN {
		return false
	}
	return !strings.contains_any(s, "(),;\"'")
}

// Joins `<dim1> x <dim2>` triples (e.g. `16 x 16,` -> `16x16`, `530mm x 300mm` -> `530mm x 300mm`) so dimension values stay intact.
coalesce_dimension_triples :: proc(toks: []Inline_Token) -> [dynamic]Inline_Token {
	out := make([dynamic]Inline_Token)
	i := 0
	for i < len(toks) {
		if i + 2 < len(toks) &&
		   toks[i].kind == .Word &&
		   toks[i + 1].kind == .Word &&
		   (toks[i + 1].text == "x" || toks[i + 1].text == "X") &&
		   toks[i + 2].kind == .Word &&
		   has_leading_digit(toks[i].text) &&
		   has_leading_digit(toks[i + 2].text) {
			rhs := strings.trim_right(toks[i + 2].text, ",;")
			joined := fmt.aprintf("%s x %s", toks[i].text, rhs)
			append(&out, Inline_Token{kind = .Word, raw = joined, text = joined})
			i += 3
			continue
		}
		append(&out, toks[i])
		i += 1
	}
	return out
}

has_leading_digit :: proc(s: string) -> bool {
	return len(s) > 0 && s[0] >= '0' && s[0] <= '9'
}

// Matches `<int>: <token>: <rest>` (like `1: lo: <LOOPBACK,UP> mtu 65536`)
match_numbered_colon_header :: proc(s: string) -> (i64, string, string, bool) {
	c1 := strings.index_byte(s, ':')
	if c1 <= 0 {
		return 0, "", "", false
	}
	id_part := s[:c1]
	if !is_strict_int(id_part) {
		return 0, "", "", false
	}
	id_v := cast_scalar(id_part)
	id_int, is_i := id_v.(i64)
	if !is_i {
		return 0, "", "", false
	}

	after_c1 := strings.trim_left_space(s[c1 + 1:])
	c2 := strings.index_byte(after_c1, ':')
	if c2 <= 0 {
		return 0, "", "", false
	}
	// Ensure name doesn't contain spaces (or at most 1 identifier like `eth0@if2`)
	name_part := after_c1[:c2]
	if strings.contains_any(name_part, " \t=") {
		return 0, "", "", false
	}
	// Check that c2 is followed by end-of-string or whitespace (not a MAC/IPv6 like `1: aa:bb:cc`)
	if c2 + 1 < len(after_c1) && after_c1[c2 + 1] != ' ' && after_c1[c2 + 1] != '\t' {
		return 0, "", "", false
	}
	rest := strings.trim_space(after_c1[c2 + 1:])
	return id_int, name_part, rest, true
}

// Splits `Key: Value` where the colon is followed by whitespace or end-of-line,
// and `Key` is a clean key label (not a URL, timestamp `12:34:56`, MAC address, or IPv6).
split_colon_kv :: proc(s: string) -> (string, string, bool) {
	in_quote: byte = 0
	bracket_depth := 0
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if in_quote != 0 {
			if ch == '\\' && i + 1 < len(s) {
				i += 1
				continue
			}
			if ch == in_quote {
				in_quote = 0
			}
			continue
		}
		switch ch {
		case '"', '\'':
			in_quote = ch
		case '<', '[', '(':
			bracket_depth += 1
		case '>', ']', ')':
			if bracket_depth > 0 {
				bracket_depth -= 1
			}
		case ':':
			if bracket_depth > 0 {
				continue
			}
			// Colon must be at end of line or followed by space/tab
			if i + 1 < len(s) && s[i + 1] != ' ' && s[i + 1] != '\t' {
				continue
			}
			key := strings.trim_space(s[:i])
			if !is_valid_colon_key(key) {
				return "", "", false
			}
			val := strings.trim_space(s[i + 1:])
			return key, val, true
		}
	}
	return "", "", false
}

is_valid_colon_key :: proc(key: string) -> bool {
	if len(key) == 0 || len(key) > 48 {
		return false
	}
	if strings.contains(key, "  ") {
		return false
	}
	// Reject if it contains `:`, `=`, quotes, or excessive words (> 4 words looks like prose sentence)
	spaces := 0
	has_alpha := false
	for i := 0; i < len(key); i += 1 {
		ch := key[i]
		if ch == ':' || ch == '=' || ch == '"' || ch == '\'' {
			return false
		}
		if ch == ' ' {
			spaces += 1
		}
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') {
			has_alpha = true
		}
	}
	// Pure integer keys like `1:` are numbered items, handled separately
	if !has_alpha || spaces > 4 {
		return false
	}
	return true
}

split_single_eq_kv :: proc(s: string) -> (string, string, bool) {
	eq := strings.index_byte(s, '=')
	if eq <= 0 {
		return "", "", false
	}
	key := strings.trim_space(s[:eq])
	if !is_valid_colon_key(key) {
		return "", "", false
	}
	val := strings.trim_space(s[eq + 1:])
	// Only treat as single whole-line `k = v` if rhs has no additional `k=v` pairs (or spaces around `=`)
	if s[eq - 1] == ' ' || (eq + 1 < len(s) && s[eq + 1] == ' ') {
		return key, val, true
	}
	if !strings.contains_any(val, " \t=") {
		return key, val, true
	}
	return "", "", false
}

// Lexes an inline string into whitespace-separated tokens while keeping quoted strings,
// `<A,B,C>` angle-bracket tag lists, `[...]` bracketed items, and `key="quoted val"` intact.
lex_inline_tokens :: proc(s: string) -> [dynamic]Inline_Token {
	toks := make([dynamic]Inline_Token)
	i := 0
	n := len(s)
	for i < n {
		for i < n && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i >= n {
			break
		}

		ch := s[i]
		if ch == '"' || ch == '\'' {
			q := ch
			start := i
			i += 1
			for i < n {
				if s[i] == '\\' && i + 1 < n {
					i += 2
					continue
				}
				if s[i] == q {
					i += 1
					break
				}
				i += 1
			}
			raw := s[start:i]
			inner := len(raw) >= 2 && raw[len(raw) - 1] == q ? raw[1 : len(raw) - 1] : raw[1:]
			append(&toks, Inline_Token{kind = .Quoted, raw = raw, text = unescape_quoted(inner, q)})
			continue
		}

		if ch == '<' {
			end := strings.index_byte(s[i:], '>')
			if end > 1 {
				raw := s[i : i + end + 1]
				inner := s[i + 1 : i + end]
				if !strings.contains_any(inner, " \t") && is_angle_tag_list_content(inner) {
					append(&toks, Inline_Token{kind = .Angle_List, raw = raw, text = inner})
					i += end + 1
					continue
				}
			}
		}

		if ch == '[' {
			end := strings.index_byte(s[i:], ']')
			if end >= 1 {
				raw := s[i : i + end + 1]
				inner := strings.trim_space(s[i + 1 : i + end])
				append(&toks, Inline_Token{kind = .Bracket_Item, raw = raw, text = inner})
				i += end + 1
				continue
			}
		}

		if ch == '(' {
			end := strings.index_byte(s[i:], ')')
			if end >= 1 {
				raw := s[i : i + end + 1]
				inner := strings.trim_space(s[i + 1 : i + end])
				append(&toks, Inline_Token{kind = .Paren_Group, raw = raw, text = inner})
				i += end + 1
				continue
			}
		}

		// Regular word token (may contain inline quotes like `msg="hello world"` or `flags=4163<UP,LOOPBACK>`)
		start := i
		in_q: byte = 0
		angle_d := 0
		for i < n {
			c := s[i]
			if in_q != 0 {
				if c == '\\' && i + 1 < n {
					i += 2
					continue
				}
				if c == in_q {
					in_q = 0
				}
				i += 1
				continue
			}
			if c == '"' || c == '\'' {
				in_q = c
				i += 1
				continue
			}
			if c == '<' {
				angle_d += 1
			} else if c == '>' && angle_d > 0 {
				angle_d -= 1
			}
			if angle_d == 0 && (c == ' ' || c == '\t') {
				break
			}
			i += 1
		}
		raw := s[start:i]
		append(&toks, Inline_Token{kind = .Word, raw = raw, text = raw})
	}
	return toks
}

has_structured_tokens :: proc(toks: []Inline_Token, hint_keys: ^map[string]int) -> bool {
	if len(toks) == 0 {
		return false
	}
	for t in toks {
		if t.kind == .Angle_List {
			return true
		}
		if t.kind == .Word {
			if eq := strings.index_byte(t.text, '='); eq > 0 && is_ident_key_candidate(t.text[:eq]) {
				return true
			}
		}
	}
	return count_kv_pair_anchors(toks, hint_keys) >= 2
}

// Checks if an indented child line has no leading subject entity, i.e. all tokens form `k=v` or alternating `key value` pairs
// (e.g. `valid_lft forever preferred_lft forever` or `mtu 1500 state UP`).
is_pure_property_bag :: proc(toks: []Inline_Token, hint_keys: ^map[string]int) -> bool {
	if len(toks) < 2 {
		return false
	}

	// All `k=v` tokens?
	all_eq := true
	for t in toks {
		if t.kind != .Word || strings.index_byte(t.text, '=') <= 0 {
			all_eq = false
			break
		}
	}
	if all_eq {
		return true
	}

	// Even-length run of >= 4 tokens (`k1 v1 k2 v2 ...`) where EVERY even slot (0, 2, 4...) is a clean identifier key,
	// AND token 0 does NOT look like a child subject/type header (like `link/loopback` or `ether` followed by a MAC/IP)!
	if len(toks) >= 4 && len(toks) % 2 == 0 {
		// Reject if token 0 contains `/` (like `link/loopback`, `link/ether`, `tcp/80`) — those are child entity keys whose token 1 is `"value"`!
		if strings.index_byte(toks[0].text, '/') >= 0 {
			return false
		}
		all_even_keys := true
		strong_anchors := 0
		for idx := 0; idx < len(toks); idx += 2 {
			k_tok := toks[idx]
			v_tok := toks[idx + 1]
			if k_tok.kind != .Word || !is_ident_key_candidate(k_tok.text) {
				all_even_keys = false
				break
			}
			if is_strong_kv_pair(k_tok.text, v_tok, hint_keys) {
				strong_anchors += 1
			}
		}
		// Require ALL pairs (or >= 2 pairs when first key is an underscore/hinted property key, not an entity type) to be strong/valid
		first_is_prop := strings.index_byte(toks[0].text, '_') >= 0 || (hint_keys != nil && hint_keys[toks[0].text] >= 2)
		if all_even_keys && (strong_anchors == len(toks) / 2 && first_is_prop || (first_is_prop && strong_anchors >= 1)) {
			return true
		}
	}

	return false
}

// Extracts child tokens after the child head key (e.g. after `link/loopback` or `inet`).
// Leading non-key literal value (like `00:00:00:00:00:00` or `127.0.0.1/8`) becomes `"value"`.
extract_child_rest_into_object :: proc(
	toks: []Inline_Token,
	obj: ^Json_Object,
	hint_keys: ^map[string]int,
) {
	if len(toks) == 0 {
		return
	}

	idx := 0
	// If token 0 is not `k=v`, not `<TAGS>`, and not part of an immediate pure `key val` pair
	// (or token 0 is clearly a literal like IP/MAC/number/path/quoted), assign it to `"value"`.
	first := toks[0]
	if first.kind == .Angle_List {
		obj_add_or_coalesce(obj, "tags", parse_angle_list(first.text))
		idx = 1
	} else if first.kind == .Word && strings.index_byte(first.text, '=') > 0 {
		// Handled in main loop
	} else if !first_token_starts_kv_pair(toks, hint_keys) {
		obj_set(obj, "value", token_to_json_value(first))
		idx = 1
	}

	extract_tokens_into_object(toks[idx:], obj, hint_keys, true)
}

first_token_starts_kv_pair :: proc(toks: []Inline_Token, hint_keys: ^map[string]int) -> bool {
	if len(toks) < 2 {
		return false
	}
	t0 := toks[0]
	if t0.kind != .Word || !is_ident_key_candidate(t0.text) {
		return false
	}
	// If t0 looks like a literal value (contains digits/dots/colons/slashes like `127.0.0.1/8` or `00:00:00:00:00:00`), it's a value, not a key.
	// (`is_ident_key_candidate` already rejects leading digits, colons, dots, IPs, MACs.)
	if len(toks) % 2 == 0 && is_strong_kv_pair(t0.text, toks[1], hint_keys) {
		return true
	}
	if hint_keys != nil && hint_keys[t0.text] >= 2 && (len(toks) % 2 == 0) {
		return true
	}
	return false
}

// Extracts inline tokens into `obj`:
// - `<A,B,C>` -> `"tags": ["A", "B", "C"]`
// - `key=val` (or `flags=4163<UP,LOOPBACK>`) -> `"key": val`
// - Alternating `ident value` runs anchored by `ident literal` / cross-stanza hints -> `"ident": value`
// - Trailing single bare flag in child context -> `"flag": val` (or positional `"arg0"` / `"value"`).
extract_tokens_into_object :: proc(
	toks: []Inline_Token,
	obj: ^Json_Object,
	hint_keys: ^map[string]int,
	in_child_tail: bool = false,
) {
	n := len(toks)
	if n == 0 {
		return
	}

	// Determine if alternating `key value` mode is warranted across the remaining non-tag/non-eq tokens
	kv_anchors := count_kv_pair_anchors(toks, hint_keys)
	allow_alternating_kv := kv_anchors >= 1

	pos_idx := 0
	i := 0
	for i < n {
		t := toks[i]

		// 1. Angle-bracketed comma list `<LOOPBACK,UP,LOWER_UP>`
		if t.kind == .Angle_List {
			obj_add_or_coalesce(obj, "tags", parse_angle_list(t.text))
			i += 1
			continue
		}

		// 2. Bracketed item `[foo]` or parenthesized group `(foo bar)`
		if t.kind == .Bracket_Item {
			if eq := strings.index_byte(t.text, '='); eq > 0 && is_ident_key_candidate(t.text[:eq]) {
				obj_add_or_coalesce(obj, t.text[:eq], cast_scalar(t.text[eq + 1:]))
			} else {
				obj_add_or_coalesce(obj, "tags", cast_scalar(t.text))
			}
			i += 1
			continue
		}
		if t.kind == .Paren_Group {
			if eq := strings.index_byte(t.text, '='); eq > 0 && is_ident_key_candidate(t.text[:eq]) {
				obj_add_or_coalesce(obj, t.text[:eq], cast_scalar(t.text[eq + 1:]))
			} else {
				key_name := fmt.aprintf("arg%d", pos_idx)
				obj_set(obj, key_name, cast_scalar(t.text, false))
				pos_idx += 1
			}
			i += 1
			continue
		}

		// 3. Inline `key=value` (including `flags=4163<UP,BROADCAST>`)
		if t.kind == .Word {
			if eq := strings.index_byte(t.text, '='); eq > 0 {
				k := strings.trim_left(t.text[:eq], "([")
				v_raw := strings.trim_right(t.text[eq + 1:], ",;)]")
				if is_ident_key_candidate(k) {
					// Check `4163<UP,BROADCAST>` hybrid value
					if lt := strings.index_byte(v_raw, '<'); lt > 0 && v_raw[len(v_raw) - 1] == '>' {
						num_part := v_raw[:lt]
						tags_part := v_raw[lt + 1 : len(v_raw) - 1]
						obj_add_or_coalesce(obj, k, cast_scalar(num_part))
						obj_add_or_coalesce(obj, "tags", parse_angle_list(tags_part))
					} else {
						obj_add_or_coalesce(obj, k, cast_scalar(v_raw))
					}
					i += 1
					continue
				}
			}

			// Inline `key:` followed by next token (e.g. `inet addr: 127.0.0.1` or `ether: aa:bb...`)
			if len(t.text) > 1 && t.text[len(t.text) - 1] == ':' && i + 1 < n {
				k := t.text[:len(t.text) - 1]
				if is_ident_key_candidate(k) {
					obj_add_or_coalesce(obj, k, token_to_json_value(toks[i + 1]))
					i += 2
					continue
				}
			}
		}

		// 4. Alternating `key value` pair (`mtu 65536`, `qdisc noqueue`, `scope host`, `brd 00:00:...`)
		if allow_alternating_kv && i + 1 < n && t.kind == .Word && is_ident_key_candidate(t.text) && !(in_child_tail && is_standalone_modifier_flag(t.text)) {
			next_t := toks[i + 1]
			// Ensure `next_t` isn't itself an explicit `k=v`, `<tags>`, or `(...)` group
			next_is_eq := next_t.kind == .Word && strings.index_byte(next_t.text, '=') > 0
			if next_t.kind != .Angle_List && next_t.kind != .Paren_Group && !next_is_eq {
				// Pair `(t, next_t)` if:
				// - `(t, next_t)` is a strong pair (`mtu 65536`, `brd 00:...`, underscore key, hinted key), OR
				// - remaining tokens form a clean cadence with other anchors (e.g. `qdisc noqueue` sandwiched between `mtu 65536` and `qlen 1000`, or `scope host` followed by trailing flags)
				if is_strong_kv_pair(t.text, next_t, hint_keys) || can_pair_in_cadence(toks[i:], hint_keys, in_child_tail) {
					obj_add_or_coalesce(obj, t.text, token_to_json_value(next_t))
					i += 2
					continue
				}
			}
		}

		// 5. Trailing or positional token
		if in_child_tail && len(obj.fields) > 0 && (i == n - 1 || is_standalone_modifier_flag(t.text)) {
			// Trailing flag/modifier token(s) on a structured child line
			// (e.g. `inet 127.0.0.1/8 scope host lo` -> `"flag": "lo"`,
			//  `inet 192.168.1.193/24 brd ... scope global dynamic noprefixroute enp4s0` -> `"flag": ["dynamic", "noprefixroute", "enp4s0"]`)
			obj_add_or_coalesce(obj, "flag", token_to_json_value(t))
		} else if n == 1 && len(obj.fields) == 0 {
			obj_set(obj, "value", token_to_json_value(t))
		} else {
			key_name := pos_idx == 0 && !has_key(obj, "value") && !allow_alternating_kv ? "value" : fmt.aprintf("arg%d", pos_idx)
			obj_set(obj, key_name, token_to_json_value(t))
			pos_idx += 1
		}
		i += 1
	}
}

has_key :: proc(obj: ^Json_Object, key: string) -> bool {
	_, ok := obj_get(obj, key)
	return ok
}

count_kv_pair_anchors :: proc(toks: []Inline_Token, hint_keys: ^map[string]int) -> int {
	anchors := 0
	i := 0
	for i + 1 < len(toks) {
		t := toks[i]
		if t.kind == .Angle_List || (t.kind == .Word && strings.index_byte(t.text, '=') > 0) {
			i += 1
			continue
		}
		if t.kind == .Word && is_ident_key_candidate(t.text) {
			if is_strong_kv_pair(t.text, toks[i + 1], hint_keys) {
				anchors += 1
				i += 2
				continue
			}
		}
		i += 1
	}
	return anchors
}

can_pair_in_cadence :: proc(rem: []Inline_Token, hint_keys: ^map[string]int, in_child_tail: bool = false) -> bool {
	if len(rem) < 2 {
		return false
	}
	if in_child_tail && rem[0].kind == .Word && is_standalone_modifier_flag(rem[0].text) {
		return false
	}
	// Count consecutive non-special, non-standalone-flag tokens ahead
	run_len := 0
	future_anchors := 0
	for idx := 0; idx < len(rem); idx += 1 {
		rt := rem[idx]
		if rt.kind == .Angle_List || rt.kind == .Paren_Group || (rt.kind == .Word && strings.index_byte(rt.text, '=') > 0) {
			break
		}
		if in_child_tail && idx >= 2 && rt.kind == .Word && is_standalone_modifier_flag(rt.text) {
			break
		}
		run_len += 1
	}
	for idx := 0; idx + 1 < run_len; idx += 2 {
		if rem[idx].kind != .Word || !is_ident_key_candidate(rem[idx].text) {
			return false
		}
		if is_strong_kv_pair(rem[idx].text, rem[idx + 1], hint_keys) {
			future_anchors += 1
		}
	}
	// If even run of `ident val` pairs, allow if at least one anchor or clean 2-token key/val before flags (`scope global`)
	if run_len % 2 == 0 {
		if run_len == 2 && in_child_tail {
			return is_lowercase_ident(rem[0].text)
		}
		return future_anchors >= 1 || !in_child_tail
	}
	// Odd run (like `scope host lo` -> run_len 3: pair `scope host` + trailing `lo`!)
	if run_len == 3 && rem[0].kind == .Word && is_ident_key_candidate(rem[0].text) {
		return is_lowercase_ident(rem[0].text)
	}
	return future_anchors >= 1
}

is_standalone_modifier_flag :: proc(s: string) -> bool {
	switch s {
	case "dynamic", "secondary", "noprefixroute", "deprecated", "tentative",
	     "permanent", "mngtmpaddr", "optimistic", "dadfailed", "temporary", "autojoin":
		return true
	}
	return false
}

// A `(key, val)` candidate is a strong anchor if:
// - `val` is a number, boolean, IP/CIDR, MAC address, hex literal, or quoted string, OR
// - `key` has an underscore/hyphen convention (`valid_lft`, `preferred_lft`, `txqueuelen`) and is lowercase, OR
// - `key` appeared across >= 2 sibling stanzas in `hint_keys`.
is_strong_kv_pair :: proc(key: string, val_tok: Inline_Token, hint_keys: ^map[string]int) -> bool {
	if !is_ident_key_candidate(key) {
		return false
	}
	if hint_keys != nil && hint_keys[key] >= 2 {
		return true
	}
	if val_tok.kind == .Quoted {
		return true
	}
	v := cast_scalar(val_tok.text, false)
	if is_numeric_or_bool(v) {
		return true
	}
	if looks_like_structured_literal(val_tok.text) {
		return true
	}
	if is_lowercase_ident(key) && strings.index_byte(key, '_') >= 0 {
		return true
	}
	return false
}

looks_like_structured_literal :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	// Contains digits + punctuation (e.g. `127.0.0.1/8`, `00:00:00:00:00:00`, `fe80::1/64`, `0x100`, `10.5ms`, `64Gi`)
	has_digit := false
	has_punct := false
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch >= '0' && ch <= '9' {
			has_digit = true
		} else if ch == ':' || ch == '/' || ch == '.' {
			has_punct = true
		}
	}
	if has_digit && (has_punct || (s[0] >= '0' && s[0] <= '9')) {
		return true
	}
	return false
}

is_ident_key_candidate :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 32 {
		return false
	}
	// Reject bare 1-letter dimension/operator connectors like `"x"` in `16 x 16` or `530mm x 300mm`
	if s == "x" || s == "X" {
		return false
	}
	// Must start with ASCII letter
	c0 := s[0]
	if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z')) {
		return false
	}
	// All uppercase words like `UNKNOWN`, `UP`, `BROADCAST` are usually enum values/states, not keys!
	all_upper := true
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch >= 'a' && ch <= 'z' {
			all_upper = false
		}
		valid :=
			(ch >= 'a' && ch <= 'z') ||
			(ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9') ||
			ch == '_' ||
			ch == '-' ||
			ch == '/'
		if !valid {
			return false
		}
	}
	if all_upper && len(s) > 1 {
		return false
	}
	return true
}

is_lowercase_ident :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch >= 'A' && ch <= 'Z' {
			return false
		}
	}
	return is_ident_key_candidate(s)
}

is_child_head_key :: proc(s: string) -> bool {
	clean := strings.trim_right(s, ":")
	if len(clean) == 0 || len(clean) > 40 {
		return false
	}
	c0 := clean[0]
	if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z')) {
		return false
	}
	if strings.index_byte(clean, '=') >= 0 {
		return false
	}
	return true
}

parse_angle_list :: proc(inner: string) -> Json_Array {
	arr := make_json_array()
	parts := strings.split(inner, ",")
	for p in parts {
		trimmed := strings.trim_space(p)
		if len(trimmed) > 0 {
			append(&arr.items, cast_scalar(trimmed, false))
		}
	}
	return arr
}

// Distinguishes `<LOOPBACK,UP,LOWER_UP>` / `<UP>` flag tag lists from CLI placeholder metavariables like `<num>`, `<str>`, `<path|->`.
is_angle_tag_list_content :: proc(inner: string) -> bool {
	if len(inner) == 0 || strings.index_byte(inner, '|') >= 0 {
		return false
	}
	if strings.index_byte(inner, ',') >= 0 {
		return true
	}
	upper_cnt := 0
	for i := 0; i < len(inner); i += 1 {
		ch := inner[i]
		if ch >= 'A' && ch <= 'Z' {
			upper_cnt += 1
		} else if !((ch >= '0' && ch <= '9') || ch == '_' || ch == '-') {
			return false
		}
	}
	return upper_cnt >= 2
}

token_to_json_value :: proc(t: Inline_Token) -> Json_Value {
	switch t.kind {
	case .Quoted:
		return t.text
	case .Angle_List:
		return parse_angle_list(t.text)
	case .Bracket_Item, .Paren_Group:
		return cast_scalar(t.text, false)
	case .Word:
		return cast_scalar(t.text, false)
	}
	return t.text
}
