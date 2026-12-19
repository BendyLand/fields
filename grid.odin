package main

import "core:strings"

Gutter_Span :: struct {
	start: int, // inclusive
	end:   int, // exclusive
	cut:   int, // best nominal cut column inside [start..end]
}

// Shape 3: 2D Spatial Grid (Vertical whitespace rivers >= 85% space density anchored by token_starts[x] / token_ends[x]).
// Handles:
// - `free -h` (shifted header row 0 + sparse `Swap:` row with `null` cells + separating `"Mem:"` from `"31Gi"`)
// - `ls -la` (single-space right-aligned link count & file size columns + keeping `"my file.txt"` or `"a -> b"` intact)
// - `df -h`, `docker ps`, `ps aux`, `ss` (multi-word header `"Mounted on"` / `"CONTAINER ID"` or multi-word values `"Up 2 hours"`)
// - Single outlier rows piercing a vertical gutter by snapping to nearest local whitespace.
try_parse_grid :: proc(inp: ^Sanitized_Input) -> (Json_Value, bool) {
	lines := inp.non_blank_lines[:]
	if len(lines) < 2 {
		return nil, false
	}

	// Guard: If lines are unaligned inline `k=v` templates (like `ping` replies), let Shape 4 handle them
	// so `icmp_seq=1` becomes `"icmp_seq": 1` rather than `"c4": "icmp_seq=1"`!
	if lines_have_multiple_inline_eq(lines) {
		return nil, false
	}

	nrows := len(lines)
	max_w := 0
	for ln in lines {
		if len(ln.runes) > max_w {
			max_w = len(ln.runes)
		}
	}
	if max_w < 3 {
		return nil, false
	}

	// Filter out optional ASCII horizontal divider rows (`----  ------  ----`) after row 0
	filtered := make([dynamic]Line)
	has_underline_header := false
	for ln, idx in lines {
		if idx == 1 && is_space_dash_underline(ln.grid) {
			has_underline_header = true
			continue
		}
		append(&filtered, ln)
	}
	if len(filtered) >= 2 {
		lines = filtered[:]
		nrows = len(lines)
	}

	// Compute histograms across all rows AND across body rows (1..N-1) separately.
	// Why both? Because a shifted header row (like `free -h` or `df -h` `"Mounted on"`) can span across a body gutter
	// OR leave column 0 blank!
	is_space_all := make([]int, max_w)
	tok_start_all := make([]int, max_w)
	tok_end_all := make([]int, max_w + 1)

	is_space_body := make([]int, max_w)
	tok_start_body := make([]int, max_w)
	tok_end_body := make([]int, max_w + 1)

	// Track active rows at x (rows that have non-space content BOTH somewhere <= x and somewhere >= x, or up to max_w)
	first_nonspace := make([]int, nrows)
	last_nonspace := make([]int, nrows)

	for r := 0; r < nrows; r += 1 {
		g := lines[r].runes
		fn := -1
		ln_end := -1
		for x := 0; x < len(g); x += 1 {
			if g[x] != ' ' {
				if fn < 0 {
					fn = x
				}
				ln_end = x
			}
		}
		first_nonspace[r] = fn
		last_nonspace[r] = ln_end

		for x := 0; x < max_w; x += 1 {
			ch: rune = x < len(g) ? g[x] : ' '
			prev: rune = x > 0 && (x - 1) < len(g) ? g[x - 1] : ' '

			if ch == ' ' {
				is_space_all[x] += 1
				if r > 0 {
					is_space_body[x] += 1
				}
			}
			if ch != ' ' && prev == ' ' {
				tok_start_all[x] += 1
				if r > 0 {
					tok_start_body[x] += 1
				}
			}
			if ch == ' ' && prev != ' ' {
				tok_end_all[x] += 1
				if r > 0 {
					tok_end_body[x] += 1
				}
			}
		}
		if len(g) > 0 && g[len(g) - 1] != ' ' {
			tok_end_all[len(g)] += 1
			if r > 0 {
				tok_end_body[len(g)] += 1
			}
		}
	}

	// Minimum start of content across all rows
	global_min_start := max_w
	for r := 0; r < nrows; r += 1 {
		if first_nonspace[r] >= 0 && first_nonspace[r] < global_min_start {
			global_min_start = first_nonspace[r]
		}
	}

	// Check if row 0 looks like a header row (either shifted right like `free -h`, underlined, or all-string header labels).
	// Specifically: if row 0 is shifted right (`first_nonspace[0] > global_min_start + 1`) AND `nrows >= 2`,
	// there is a label column in `[global_min_start .. first_nonspace[0])`!
	row0_is_shifted_header :=
		nrows >= 2 &&
		first_nonspace[0] > global_min_start + 1 &&
		!row0_looks_like_right_aligned_data(lines)

	// Identify candidate gutter columns `x`:
	// A column `x` is a gutter byte if:
	// 1. Across all rows, `is_space_all[x] / nrows >= 0.85` (for nrows <= 6, allow at most 1 outlier row when nrows >= 5, or 100% for nrows <= 4,
	//    EXCEPT if row 0 is a header whose multi-word label bridges a 100% body gutter? Wait: if row 0 says `"Mounted on"` over a single column,
	//    the body does NOT have a gutter there; if row 0 is shifted right over col 0, col 0's gutter in rows 1..N is 100% space in row 0 too!).
	is_gutter_col := make([]bool, max_w)
	for x := global_min_start + 1; x < max_w; x += 1 {
		// Ensure at least >= 2 rows (or 100% when nrows == 2) actually have content to the RIGHT of x,
		// AND at least one non-outlier row has a space at x BEFORE its own end-of-line (i.e. an actual in-line separator,
		// not just 6 short rows ending at col 53 while 1 long path `/run/systemd/resolve/...` gets sliced mid-word at col 54!).
		has_left := false
		rows_with_right := 0
		rows_with_inline_space := 0
		for r := 0; r < nrows; r += 1 {
			if first_nonspace[r] >= 0 && first_nonspace[r] < x {
				has_left = true
			}
			if last_nonspace[r] > x {
				rows_with_right += 1
				g := lines[r].runes
				if x < len(g) && g[x] == ' ' {
					rows_with_inline_space += 1
				}
			}
		}
		if !has_left || rows_with_right == 0 || rows_with_inline_space == 0 {
			continue
		}
		// Never slice mid-token on a non-outlier row! If more rows pierce `x` mid-token than have an actual inline space at `x`,
		// `x` is just past the end of short rows (like `bash`, `top`, `vim`) while longer values (`/sbin/init`, `python3 app.py`) continue!
		rows_piercing := rows_with_right - rows_with_inline_space
		if rows_piercing >= rows_with_inline_space && rows_piercing >= 1 {
			continue
		}

		// Threshold: >= 85% of all rows are space at x
		// Also handle overhanging header row 0 when `nrows >= 3` (`nrows - 1` body rows are 100% space at `x`, AND body rows have 2+ consecutive spaces there,
		// while row 0 is a header word overhanging the gutter, like `Netid State  Recv-Q Send-Q Local Address:Port` in `ss -tuln`!).
		space_cnt := is_space_all[x]
		passes_density := false
		if space_cnt == nrows {
			passes_density = true
		} else if nrows >= 5 && space_cnt * 100 >= nrows * 85 {
			passes_density = true
		} else if nrows >= 5 && nrows - space_cnt == 1 {
			// Allow 1 outlier row in 5..6-row slices if the other N-1 rows have a sharp edge right next to x
			if tok_end_all[x] >= nrows - 2 || (x + 1 < max_w && tok_start_all[x + 1] >= nrows - 2) {
				passes_density = true
			}
		} else if nrows >= 4 && is_space_body[x] == nrows - 1 {
			// All 3+ body rows are 100% space at x (only row 0 header overhangs x):
			// Accept if x is part of a >= 2-space body gutter OR all body rows share a sharp edge at x / x+1!
			body_wide := (x > 0 && is_space_body[x - 1] == nrows - 1) || (x + 1 < max_w && is_space_body[x + 1] == nrows - 1)
			body_sharp := tok_end_body[x] == nrows - 1 || (x + 1 < max_w && tok_start_body[x + 1] == nrows - 1)
			if body_wide || body_sharp {
				passes_density = true
			}
		}

		if passes_density {
			is_gutter_col[x] = true
		}
	}

	// Group contiguous `is_gutter_col[x]` into Gutter_Span intervals `[start, end)`
	raw_spans := make([dynamic]Gutter_Span)
	x := global_min_start + 1
	for x < max_w {
		if !is_gutter_col[x] {
			x += 1
			continue
		}
		s := x
		for x < max_w && is_gutter_col[x] {
			x += 1
		}
		e := x
		append(&raw_spans, Gutter_Span{start = s, end = e, cut = s})
	}

	if len(raw_spans) == 0 {
		return nil, false
	}

	// Filter & refine Gutter_Spans using edge alignment (`token_starts` & `token_ends`)!
	// Why? Consider two crucial cases:
	// 1. Wide river (width >= 2 spaces): Almost always a real table column separator!
	//    Wait: what if a right-aligned column has wide leading padding (e.g. col 1 ends at 14, col 2 has `"      31Gi"` ending at 24)?
	//    The entire span `[14..20)` is 6 spaces wide! That single span IS one gutter between col 1 and col 2.
	//    What if an optional middle column is ONLY populated in 1 out of 3 rows (like `free -h` where `Mem:` has `shared`, `buff/cache`, `available`
	//    AND header row 0 ALSO has `shared`, `buff/cache`, `available`, while `Swap:` is blank there)?
	//    In `free -h` (3 rows: header, Mem, Swap):
	//    - Under `shared`, row 0 has `"shared"` and row 1 (`Mem:`) has `"1.2Gi"`, while row 2 (`Swap:`) is spaces!
	//      So under `"shared"`, `is_space_all` is 1/3 (33%), NOT >= 85%! Thus `"shared"` is NOT swallowed into a gutter—its left and right rivers ARE 3/3 (100%) space, so `Swap:` gets sliced at those rivers and cleanly yields `"" -> null`!
	// 2. Single-space river (width == 1, `e - s == 1`):
	//    Could be a genuine 1-space column separator (like `ls -la`: `-rw-r--r-- 1 user group 4096 Dec 16 15:53 file`)
	//    OR an accidental vertical alignment of spaces inside prose sentences (`"the cat"`, `"one dog"` both having a space at col 3 when N=2)!
	//    Require edge alignment for 1-space gutters:
	//    - Left column has a sharp right edge at `s` (`tok_end_all[s]`), AND/OR
	//    - Right column has a sharp left edge at `e` (`tok_start_all[e]`) OR right-aligned sharp right edge further right!
	valid_spans := make([dynamic]Gutter_Span)
	for sp in raw_spans {
		width := sp.end - sp.start
		// Pick optimal cut point inside `[sp.start .. sp.end]`:
		// Prefer `c` with maximum `is_space_all[c]` and closest to left column end or right column start.
		best_cut := sp.start
		best_score := -1
		for c := sp.start; c < sp.end; c += 1 {
			score := is_space_all[c] * 10
			if c + 1 < max_w {
				score += tok_start_all[c + 1] * 4
			}
			score += tok_end_all[c] * 3
			if score > best_score {
				best_score = score
				best_cut = c
			}
		}

		if width >= 2 {
			// Verify that this 2+ space gutter isn't just trailing spaces beyond all but 0 rows
			active_right := count_rows_with_content_after(last_nonspace[:], sp.start)
			if active_right == 0 {
				continue
			}
			// Guard against trailing padding after a left-aligned column (`TTY` in `ps aux`: `"pts/4    S"` vs outlier `"pts/3  S"`)
			// creating a phantom gutter to the RIGHT of the column's tokens when ONLY the shifted outlier row has characters
			// inside the preceding characters and 0 other rows have a token between the previous gutter and this one!
			if is_outlier_induced_phantom_gutter(lines, valid_spans[:], sp, nrows) {
				continue
			}
			append(&valid_spans, Gutter_Span{start = sp.start, end = sp.end, cut = best_cut})
		} else {
			// Single-space gutter (`width == 1`, at `x = sp.start`):
			if row0_bridges_single_space(lines, sp.start) {
				continue
			}
			if is_comma_before_single_space(lines, first_nonspace[:], sp.start) {
				continue
			}
			if is_outlier_induced_phantom_gutter(lines, valid_spans[:], sp, nrows) {
				continue
			}
			left_edges := tok_end_all[sp.start]
			right_edges := sp.start + 1 < max_w ? tok_start_all[sp.start + 1] : 0
			active_rows := count_rows_spanning(first_nonspace[:], last_nonspace[:], sp.start)
			if active_rows < 2 {
				continue
			}
			if is_prose_tail_single_space(lines, valid_spans[:], sp.start, active_rows, nrows) {
				continue
			}
			// At a 1-space gutter, require actual token edges at `sp.start` or `sp.start+1` in >= 60% of active rows.
			if (left_edges * 5 >= active_rows * 3) || (right_edges * 5 >= active_rows * 3) {
				append(&valid_spans, Gutter_Span{start = sp.start, end = sp.end, cut = sp.start})
			}
		}
	}

	if len(valid_spans) == 0 {
		return nil, false
	}

	// Ensure shifted header's leading label column (e.g. `free -h`: `"Mem:"` / `"Swap:"` before `"total"`) has a cut!
	// Sometimes `"Mem:"` ends at col 4 and `"total"` starts at col 14, so `[4..14)` is ALREADY in `valid_spans` (100% spaces across all 3 rows!).
	// What if `"total"` is right-aligned and starts at col 9 while `"31Gi"` starts at col 10, so `[4..9)` is ALREADY 100% space? Still in `valid_spans`!
	// What if row 0's first header word slightly overlaps col 0's longest label by 1 char?
	if row0_is_shifted_header {
		ensure_shifted_header_first_cut(lines, first_nonspace[0], &valid_spans)
	}

	// Global prose rejection check:
	// If ALL gutters are width 1 (no 2+ space visual columns at all) AND lines look like natural language prose
	// (e.g. 2 lines that happened to align a single space between words while the rest of each line is a multi-word sentence), reject Grid so Shape 4 / fallback can inspect properly.
	if all_gutters_single_space(valid_spans[:]) && looks_like_unaligned_prose(lines, valid_spans[:]) {
		return nil, false
	}

	// Slice every row across `valid_spans`, snapping outlier rows that pierce a gutter to their nearest local whitespace!
	ncols := len(valid_spans) + 1
	rows := make([dynamic][dynamic]string)

	for r := 0; r < nrows; r += 1 {
		g := lines[r].runes
		cuts := make([dynamic]int, len(valid_spans))
		prev_cut := 0
		cum_shift := 0
		for sp, idx in valid_spans {
			next_limit := idx + 1 < len(valid_spans) ? valid_spans[idx + 1].start : len(g)
			c, new_shift := resolve_row_cut(g, sp, prev_cut, next_limit, cum_shift)
			cuts[idx] = c
			cum_shift = new_shift
			prev_cut = c
		}

		row := make([dynamic]string)
		col_start := 0
		for idx := 0; idx < len(cuts); idx += 1 {
			c := cuts[idx]
			s_idx := clamp_idx(col_start, len(g))
			e_idx := clamp_idx(c, len(g))
			cell := e_idx > s_idx ? runes_to_trimmed_string(g[s_idx:e_idx]) : ""
			append(&row, cell)
			col_start = c
		}
		last_s := clamp_idx(col_start, len(g))
		last_cell := last_s < len(g) ? runes_to_trimmed_string(g[last_s:]) : ""
		append(&row, last_cell)
		append(&rows, row)
	}

	// Post-process columns: drop any completely empty column across 100% of rows
	// FIRST check if row 0 is a header row that had 2+-space separated header spans matching the active body column count
	// (e.g. `ss -tuln`, where `Local Address:Port  Peer Address:PortProcess` overhangs the right-aligned body column gutters
	// and has an extra trailing `"Process"` label over an empty trailing column!).
	realign_overhanging_header_row(lines[0].grid, rows[:], ncols)

	clean_rows := drop_all_empty_columns(rows[:], ncols)
	if len(clean_rows) == 0 || len(clean_rows[0]) < 2 {
		return nil, false
	}

	force_hdr := has_underline_header || (row0_is_shifted_header && len(strings.trim_space(clean_rows[0][0])) == 0)
	// For shifted header with empty top-left cell (like `free -h`), name col 0 `"label"` (or `"name"`? `"c0"` or `"label"`?
	// Let's check: in `build_table_json`, an empty header cell defaults to `"c0"`, which also cleanly accepts `-k`!)
	return build_table_json(clean_rows[:], force_hdr), true
}

is_space_dash_underline :: proc(s: string) -> bool {
	trimmed := strings.trim_space(s)
	if len(trimmed) < 3 {
		return false
	}
	dashes := 0
	for i := 0; i < len(trimmed); i += 1 {
		ch := trimmed[i]
		if ch == '-' || ch == '=' {
			dashes += 1
		} else if ch != ' ' {
			return false
		}
	}
	return dashes >= 3
}

row0_looks_like_right_aligned_data :: proc(lines: []Line) -> bool {
	if len(lines) < 2 {
		return false
	}
	// If row 0's first token is a number or ends at the exact same right edge as row 1's first token, row 0 is right-aligned data (like `   1 root`, `1024 user`), NOT a shifted header!
	w0 := first_word_slice(lines[0].trimmed)
	if is_strict_int(w0) || is_strict_float(w0) || is_number_with_unit(w0) {
		return true
	}
	e0 := first_token_end_col(lines[0].runes)
	e1 := first_token_end_col(lines[1].runes)
	if e0 > 0 && e0 == e1 {
		return true
	}
	return false
}

count_rows_with_content_after :: proc(last_nonspace: []int, col: int) -> int {
	cnt := 0
	for ln_end in last_nonspace {
		if ln_end > col {
			cnt += 1
		}
	}
	return cnt
}

count_rows_spanning :: proc(first_ns: []int, last_ns: []int, col: int) -> int {
	cnt := 0
	for i := 0; i < len(first_ns); i += 1 {
		if first_ns[i] >= 0 && first_ns[i] < col && last_ns[i] > col {
			cnt += 1
		}
	}
	return cnt
}

// Detects when an outlier row shifting a wide column right (e.g. `ps aux` `TTY`: `"pts/4    S"` vs shifted `"  pts/3  S"`)
// splits a wide padding span into TWO adjacent gutters where <= 15% of rows (just the outlier!) have any characters in the slice
// between the previous gutter's resolved cut and `cand`!
// Contrast with a genuine sparse column (like `free -h` `"shared"`), where BOTH the header row AND `"Mem:"` (2/3 = 67% of rows)
// have characters in that column!
is_outlier_induced_phantom_gutter :: proc(
	lines: []Line,
	prev_spans: []Gutter_Span,
	cand: Gutter_Span,
	nrows: int,
) -> bool {
	if len(prev_spans) == 0 || nrows < 4 {
		return false
	}
	prev_sp := prev_spans[len(prev_spans) - 1]
	non_empty_between := 0
	for r := 0; r < nrows; r += 1 {
		g := lines[r].runes
		// Resolve where `prev_sp` actually cuts row `r`
		prev_prev := len(prev_spans) >= 2 ? prev_spans[len(prev_spans) - 2].cut : 0
		c_prev, sh := resolve_row_cut(g, prev_sp, prev_prev, cand.start, 0)
		c_curr, _ := resolve_row_cut(g, cand, c_prev, len(g), sh)
		s_i := clamp_idx(c_prev, len(g))
		e_i := clamp_idx(c_curr, len(g))
		if e_i > s_i && len(runes_to_trimmed_string(g[s_i:e_i])) > 0 {
			non_empty_between += 1
		}
	}
	// If <= 15% of rows (e.g. 0 rows, or 1 outlier row out of >= 6 rows) have ANY non-space characters between `prev_sp` and `cand`,
	// AND row 0 (potential header) is ALSO empty in that gap, then `cand` is just the trailing half of `prev_sp`'s padding!
	g0 := lines[0].runes
	p0_prev := len(prev_spans) >= 2 ? prev_spans[len(prev_spans) - 2].cut : 0
	c0_prev, sh0 := resolve_row_cut(g0, prev_sp, p0_prev, cand.start, 0)
	c0_curr, _ := resolve_row_cut(g0, cand, c0_prev, len(g0), sh0)
	row0_empty := true
	if clamp_idx(c0_curr, len(g0)) > clamp_idx(c0_prev, len(g0)) {
		row0_empty = len(runes_to_trimmed_string(g0[clamp_idx(c0_prev, len(g0)):clamp_idx(c0_curr, len(g0))])) == 0
	}

	if row0_empty && non_empty_between * 100 <= nrows * 18 {
		return true
	}
	return false
}

// Checks if a 1-space gap at `x` is merely the space between two words of a multi-word header (`"Mounted on"`, `"CONTAINER ID"`)
// while body rows have NO space or no token split there? Wait: `is_gutter_col[x]` is only true if >= 85% of rows ALSO have a space at `x`!
// What if `"Mounted on"` happens to sit above `"/mnt/my disk"`? No, body paths are `"/boot/efi"`, `"/"`, `"/home"` which are shorter than `"Mounted on"`,
// so `x` (the space inside `"Mounted on"`) has `is_space == 100%` because all short paths have already ended before `x`!
// THAT'S HUGE! Look at `df -h`:
// `Filesystem      Size  Used Avail Use% Mounted on`
// `/dev/nvme0n1p2  457G  120G  314G  28% /`
// `/dev/nvme0n1p1  511M  6.1M  505M   2% /boot/efi`
// At the space between `"Mounted"` and `"on"` (column 45):
// - Row 0 has `' '` (between `"Mounted"` and `"on"`).
// - Row 1 (`"/"`) ended at column 39, so column 45 is `' '` (beyond EOL)!
// - Row 2 (`"/boot/efi"`) ended at column 47, OR if all mountpoints are `"/"` and `"/home"` (len 5, ends at 43), column 45 is `' '` in 100% of rows!
// Without this check, `"Mounted on"` would get split into two columns `"Mounted"` (with `"/"`) and `"on"` (with `null` on every body row)!
row0_bridges_single_space :: proc(lines: []Line, x: int) -> bool {
	g0 := lines[0].runes
	if x <= 0 || x + 1 >= len(g0) {
		return false
	}
	// Check if row 0 has single space at x (`nonspace ' ' nonspace`)
	if g0[x] == ' ' && g0[x - 1] != ' ' && g0[x + 1] != ' ' {
		// Check how many body rows actually have ANY content starting at or after `x + 1` AND ending at or before `x`!
		body_has_two_tokens := 0
		body_after_only := 0
		for r := 1; r < len(lines); r += 1 {
			gr := lines[r].runes
			has_before_in_cell := x - 1 < len(gr) && gr[x - 1] != ' '
			has_after := false
			for k := x + 1; k < len(gr); k += 1 {
				if gr[k] != ' ' {
					has_after = true
					break
				}
			}
			if has_after {
				body_after_only += 1
			}
			if has_before_in_cell && has_after && (x >= len(gr) || gr[x] == ' ') {
				body_has_two_tokens += 1
			}
		}
		// If zero body rows have a second column after `x` (or no body row actually splits two tokens at `x`),
		// then `x` is inside a multi-word header like `"Mounted on"` or `"CONTAINER ID"`!
		if body_after_only == 0 || body_has_two_tokens == 0 {
			return true
		}
	}
	return false
}

// Rejects a single-space gap when it is actually a `, ` list/date separator inside a column
// (e.g. `-i, --ignore-case`, `-t, --tui, --synth`, `Dec 16, 2026`).
is_comma_before_single_space :: proc(lines: []Line, first_ns: []int, x: int) -> bool {
	if x <= 0 {
		return false
	}
	rows_with_left := 0
	comma_cnt := 0
	for r := 0; r < len(lines); r += 1 {
		if first_ns[r] >= 0 && first_ns[r] < x {
			rows_with_left += 1
			g := lines[r].runes
			if x - 1 < len(g) && g[x - 1] == ',' {
				comma_cnt += 1
			}
		}
	}
	return rows_with_left > 0 && comma_cnt * 2 >= rows_with_left
}

// Rejects a coincidental single-space alignment inside an already multi-word free-text/prose column
// (such as long CLI flag descriptions where 2+ lines happen to align a space near the end of the sentence).
is_prose_tail_single_space :: proc(
	lines: []Line,
	prev_spans: []Gutter_Span,
	x: int,
	active_rows: int,
	nrows: int,
) -> bool {
	prev_cut := len(prev_spans) > 0 ? prev_spans[len(prev_spans) - 1].end : 0
	non_empty := 0
	multi_word := 0
	typed_right := 0
	right_non_empty := 0

	for r := 0; r < nrows; r += 1 {
		g := lines[r].runes
		s_i := clamp_idx(prev_cut, len(g))
		e_i := clamp_idx(x, len(g))
		if e_i > s_i {
			cell := runes_to_trimmed_string(g[s_i:e_i])
			if len(cell) > 0 {
				non_empty += 1
				if count_word_gaps(cell) >= 2 {
					multi_word += 1
				}
			}
		}
		if x + 1 < len(g) {
			tail := runes_to_trimmed_string(g[x + 1:])
			if len(tail) > 0 {
				first_tok := first_word_slice(tail)
				right_non_empty += 1
				v := cast_scalar(first_tok, false)
				if is_numeric_or_bool(v) || looks_like_data_token(first_tok) {
					typed_right += 1
				}
			}
		}
	}

	if non_empty == 0 || multi_word * 2 < non_empty {
		return false
	}
	// Allow splitting after a multi-word left column ONLY when all rows span `x` and the right column is typed/data (`San Francisco Bay 200`).
	if active_rows == nrows && right_non_empty > 0 && typed_right * 2 >= right_non_empty {
		return false
	}
	return true
}

ensure_shifted_header_first_cut :: proc(lines: []Line, hdr_start: int, spans: ^[dynamic]Gutter_Span) {
	// Check if there is already a gutter span before or at `hdr_start`
	if len(spans) > 0 && spans[0].start <= hdr_start {
		return
	}
	// Find max end of first token in rows 1..N
	max_col0_end := 0
	for r := 1; r < len(lines); r += 1 {
		e := first_token_end_col(lines[r].runes)
		if e > max_col0_end && e <= hdr_start + 2 {
			max_col0_end = e
		}
	}
	if max_col0_end > 0 && max_col0_end <= hdr_start {
		sp := Gutter_Span{
			start = max_col0_end,
			end   = max(max_col0_end + 1, hdr_start),
			cut   = hdr_start,
		}
		inject_at(&spans^, 0, sp)
	}
}

// Resolves the exact cut column for a single row `g` (in visual runes) given nominal gutter `sp` and any cumulative horizontal shift `shift`
// carried over from an earlier wide cell on the same outlier row:
// - When `shift > 0`, shifts the target gutter window right by `shift` IF the unshifted cut would slice an empty cell (`c <= prev_cut + 1`)
//   or pierce non-space characters. Once a wide gutter absorbs the shift (`sp.end > shifted_start` with space inside `[sp.start..sp.end)`), `shift` decays back to 0!
resolve_row_cut :: proc(g: []rune, sp: Gutter_Span, prev_cut: int, next_limit: int, shift: int) -> (int, int) {
	eff_start := sp.start + shift
	eff_end := sp.end + shift
	eff_cut := sp.cut + shift

	// If `shift == 0`, use nominal gutter directly when it hits whitespace
	if shift == 0 {
		if sp.start >= len(g) {
			return len(g), 0
		}
		if sp.cut < len(g) && g[sp.cut] == ' ' {
			return sp.cut, 0
		}
		for c := sp.start; c < sp.end && c < len(g); c += 1 {
			if g[c] == ' ' {
				return c, 0
			}
		}
	} else {
		// Row was previously pushed right by `shift` chars!
		// First check if a wide nominal gutter ALREADY absorbed the shift (i.e. there is a token after `prev_cut` AND a space inside nominal `[sp.start .. sp.end)`):
		has_token_before_nominal := false
		for k := prev_cut; k < sp.end && k < len(g); k += 1 {
			if g[k] != ' ' {
				has_token_before_nominal = true
				break
			}
		}
		if has_token_before_nominal {
			for c := max(sp.start, prev_cut + 1); c < sp.end && c < len(g); c += 1 {
				if g[c] == ' ' && g[c - 1] != ' ' {
					return c, 0
				}
			}
			if sp.cut > prev_cut && sp.cut < len(g) && g[sp.cut] == ' ' {
				// Ensure we actually crossed at least 1 non-space token since `prev_cut`
				crossed := false
				for k := prev_cut; k < sp.cut; k += 1 {
					if g[k] != ' ' {
						crossed = true
						break
					}
				}
				if crossed {
					return sp.cut, 0
				}
			}
		}

		// Otherwise check the shifted window `[eff_start .. eff_end)`
		if eff_start >= len(g) {
			return len(g), shift
		}
		if eff_cut > prev_cut && eff_cut < len(g) && g[eff_cut] == ' ' {
			return eff_cut, max(0, eff_cut - (sp.end - 1))
		}
		for c := max(eff_start, prev_cut + 1); c < eff_end && c < len(g); c += 1 {
			if g[c] == ' ' {
				return c, max(0, c - (sp.end - 1))
			}
		}
	}

	// Outlier row pierces the target window with non-space characters!
	// Search outward up to 10 characters for the nearest local space (preferring right side first since wide numbers/names push right).
	base_end := eff_end
	base_start := eff_start
	max_delta := 10
	hard_right := min(len(g), next_limit + shift + 8)
	for delta := 1; delta <= max_delta; delta += 1 {
		rc := base_end - 1 + delta
		if rc > prev_cut && rc < hard_right && g[rc] == ' ' {
			new_shift := max(0, rc - (sp.end - 1))
			return rc, new_shift
		}
		lc := base_start - delta
		if lc > prev_cut && lc >= 0 && lc < len(g) && g[lc] == ' ' {
			// Ensure `[prev_cut .. lc)` isn't purely whitespace when shifting left
			has_tok := false
			for k := prev_cut; k < lc; k += 1 {
				if g[k] != ' ' {
					has_tok = true
					break
				}
			}
			if has_tok {
				return lc, 0
			}
		}
	}
	// Never bisect a single unbroken trailing word at the end of an outlier row (e.g. `"CASING:"` -> `"CA"` + `"SING:"`).
	if prev_cut < len(g) && is_single_unbroken_tail_token(g[prev_cut:]) {
		return len(g), max(0, len(g) - (sp.end - 1))
	}
	return clamp_idx(eff_cut, len(g)), shift
}

is_single_unbroken_tail_token :: proc(rs: []rune) -> bool {
	s := 0
	for s < len(rs) && rs[s] == ' ' {
		s += 1
	}
	if s >= len(rs) {
		return false
	}
	for i := s; i < len(rs); i += 1 {
		if rs[i] == ' ' {
			return false
		}
	}
	return true
}

clamp_idx :: proc(idx: int, n: int) -> int {
	if idx < 0 {
		return 0
	}
	if idx > n {
		return n
	}
	return idx
}

all_gutters_single_space :: proc(spans: []Gutter_Span) -> bool {
	for sp in spans {
		if sp.end - sp.start >= 2 {
			return false
		}
	}
	return true
}

// Guards against unaligned multi-word sentences or log templates where 1 or 2 single-space positions accidentally line up vertically
// while cells still contain 3+ space-separated words each across multiple columns.
looks_like_unaligned_prose :: proc(lines: []Line, spans: []Gutter_Span) -> bool {
	// First check: if lines share repeated constant boilerplate tokens at varying horizontal offsets (like unaligned template lines),
	// or if cells contain `=` (`k=v`), or if >= 2 columns have multi-word blobs across rows when all gutters were 1 space.
	multi_word_cells := 0
	total_cells := 0
	ncols := len(spans) + 1

	for ln in lines {
		g := ln.runes
		col_start := 0
		for idx := 0; idx < ncols; idx += 1 {
			c := idx < len(spans) ? spans[idx].cut : len(g)
			s_i := clamp_idx(col_start, len(g))
			e_i := clamp_idx(c, len(g))
			cell := e_i > s_i ? runes_to_trimmed_string(g[s_i:e_i]) : ""
			if len(cell) > 0 {
				total_cells += 1
				// Allow the LAST column to have multiple words (e.g. `COMMAND` in `ps`, `Mounted on`, or `file -> target` in `ls -la`)!
				// Only penalize non-last columns that still contain >= 2 internal spaces despite only 1-space gutters.
				if idx + 1 < ncols && count_word_gaps(cell) >= 2 {
					multi_word_cells += 1
				}
			}
			col_start = c
		}
	}

	if total_cells > 0 && multi_word_cells * 3 >= total_cells {
		return true
	}
	return false
}

// Fixes overhanging multi-word/shifted headers on right-aligned columns (such as `ss -tuln`):
// When row 0 sliced by body gutters produces messy double-space cells (`"Local Address:Port  Peer"`),
// re-slice the affected trailing header span on 2+ spaces (and strip a glued `"Process"` tail when the Process column has 0 body values).
realign_overhanging_header_row :: proc(hdr_grid: string, rows: [][dynamic]string, ncols: int) {
	if len(rows) < 2 || ncols < 2 {
		return
	}
	// Check if any cell in `rows[0]` still contains 2+ consecutive spaces (`"  "`) — a dead giveaway that a body gutter
	// missed the actual 2+-space gap between two header labels and sliced inside the next header label instead!
	has_internal_double_space := false
	first_bad_col := -1
	for col := 0; col < ncols; col += 1 {
		if strings.contains(rows[0][col], "  ") {
			has_internal_double_space = true
			first_bad_col = col
			break
		}
	}
	if !has_internal_double_space {
		return
	}

	// Reconstruct the combined header text from `first_bad_col` through `ncols - 1` and split on 2+ spaces
	rem_cols := ncols - first_bad_col
	// Find where `rows[0][first_bad_col]` starts in `hdr_grid`
	bad_text := rows[0][first_bad_col]
	start_pos := strings.index(hdr_grid, bad_text)
	if start_pos < 0 {
		return
	}
	tail_hdr := strings.trim_space(hdr_grid[start_pos:])
	hdr_parts := split_on_multi_spaces(tail_hdr)

	// Special case in `ss -tuln` (`Peer Address:PortProcess` glued with 0 spaces when Process column is omitted on non-`-p` invocations):
	// If the last header label ends with `PortProcess`, and `len(hdr_parts) == rem_cols`, strip the trailing `"Process"` suffix!
	if len(hdr_parts) == rem_cols && len(hdr_parts) > 0 {
		last_h := hdr_parts[len(hdr_parts) - 1]
		if strings.has_suffix(last_h, "PortProcess") {
			hdr_parts[len(hdr_parts) - 1] = last_h[:len(last_h) - len("Process")]
		}
		for idx := 0; idx < rem_cols; idx += 1 {
			rows[0][first_bad_col + idx] = hdr_parts[idx]
		}
	} else if len(hdr_parts) == rem_cols + 1 {
		// Trailing empty header column (e.g. `Peer Address:Port  Process` when `ss -tuln` printed 2 spaces before `Process` and 0 body rows have a Process value)
		for idx := 0; idx < rem_cols; idx += 1 {
			rows[0][first_bad_col + idx] = hdr_parts[idx]
		}
	}
}

split_on_multi_spaces :: proc(s: string) -> [dynamic]string {
	parts := make([dynamic]string)
	n := len(s)
	start := 0
	i := 0
	for i < n {
		if s[i] == ' ' && i + 1 < n && s[i + 1] == ' ' {
			seg := strings.trim_space(s[start:i])
			if len(seg) > 0 {
				append(&parts, seg)
			}
			for i < n && s[i] == ' ' {
				i += 1
			}
			start = i
		} else {
			i += 1
		}
	}
	if start < n {
		seg := strings.trim_space(s[start:])
		if len(seg) > 0 {
			append(&parts, seg)
		}
	}
	return parts
}

drop_all_empty_columns :: proc(rows: [][dynamic]string, ncols: int) -> [dynamic][dynamic]string {
	keep := make([dynamic]bool, ncols)
	kept_cnt := 0
	for col := 0; col < ncols; col += 1 {
		has_any := false
		for r := 0; r < len(rows); r += 1 {
			if col < len(rows[r]) && len(strings.trim_space(rows[r][col])) > 0 {
				has_any = true
				break
			}
		}
		keep[col] = has_any
		if has_any {
			kept_cnt += 1
		}
	}

	out := make([dynamic][dynamic]string)
	if kept_cnt == 0 {
		return out
	}
	for r := 0; r < len(rows); r += 1 {
		new_row := make([dynamic]string)
		for col := 0; col < ncols; col += 1 {
			if keep[col] {
				cell := col < len(rows[r]) ? rows[r][col] : ""
				append(&new_row, cell)
			}
		}
		append(&out, new_row)
	}
	return out
}
