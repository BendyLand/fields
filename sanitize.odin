package main

import "core:strings"
import "core:unicode/utf8"

Line :: struct {
	raw:      string, // ANSI-stripped, CRLF-stripped raw line (tabs preserved for TSV detection)
	grid:     string, // Tab-expanded version of raw (trailing spaces trimmed)
	runes:    []rune, // Visual UTF-8 rune slice of `grid` so multi-byte box-drawing glyphs (`├─`, `└─`) count as 1 column per rune
	trimmed:  string, // Trimmed content
	indent:   int,    // Leading visual indent width in spaces
	is_blank: bool,
}

Sanitized_Input :: struct {
	all_lines:       [dynamic]Line, // Trimmed leading/trailing blank lines, internal blank lines preserved
	non_blank_lines: [dynamic]Line, // Only non-blank lines
	has_blank_sep:   bool,          // True if at least one internal blank line separates non-blank lines
	indent_varies:   bool,          // True if non-blank lines have > 1 distinct indent depth
	min_indent:      int,
	max_indent:      int,
}

// Strips ANSI CSI, OSC, and 2-byte ESC sequences, plus standalone CR in overstrike/progress output.
strip_ansi :: proc(input: string) -> string {
	b := strings.builder_make_len_cap(0, len(input))
	i := 0
	n := len(input)
	for i < n {
		ch := input[i]
		if ch == 0x1b {
			if i + 1 < n {
				next := input[i + 1]
				if next == '[' {
					// CSI sequence: ESC [ parameter bytes (0x30-0x3F)* intermediate (0x20-0x2F)* final (0x40-0x7E)
					i += 2
					for i < n && (input[i] < 0x40 || input[i] > 0x7e) {
						i += 1
					}
					if i < n {
						i += 1 // consume final byte
					}
					continue
				} else if next == ']' {
					// OSC sequence: ESC ] ... BEL (0x07) or ESC \
					i += 2
					for i < n {
						if input[i] == 0x07 {
							i += 1
							break
						}
						if input[i] == 0x1b && i + 1 < n && input[i + 1] == '\\' {
							i += 2
							break
						}
						i += 1
					}
					continue
				} else if next == '(' || next == ')' || next == '*' || next == '+' {
					// Charset designation: ESC ( X
					i += 3
					continue
				} else {
					// Two-byte escape sequence
					i += 2
					continue
				}
			} else {
				i += 1
				continue
			}
		} else if ch == '\b' {
			// Backspace overstrike (e.g., man pages `X\bX` or `_ \bX`): drop previous byte if non-newline
			if len(b.buf) > 0 && b.buf[len(b.buf) - 1] != '\n' {
				pop(&b.buf)
			}
			i += 1
			continue
		}
		strings.write_byte(&b, ch)
		i += 1
	}
	return strings.to_string(b)
}

expand_tabs :: proc(s: string, tab_width: int = 8) -> string {
	has_tab := false
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\t' {
			has_tab = true
			break
		}
	}
	if !has_tab {
		return strings.trim_right(s, " \r")
	}

	b := strings.builder_make_len_cap(0, len(s) + 16)
	col := 0
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch == '\t' {
			spaces := tab_width - (col % tab_width)
			for _ in 0 ..< spaces {
				strings.write_byte(&b, ' ')
			}
			col += spaces
		} else {
			strings.write_byte(&b, ch)
			// Count UTF-8 continuation bytes as 0 columns for basic visual alignment
			if (ch & 0xc0) != 0x80 {
				col += 1
			}
		}
	}
	return strings.trim_right(strings.to_string(b), " \r")
}

compute_indent :: proc(runes: []rune) -> int {
	count := 0
	for r in runes {
		if r == ' ' {
			count += 1
		} else {
			break
		}
	}
	return count
}

runes_to_trimmed_string :: proc(rs: []rune) -> string {
	s := 0
	for s < len(rs) && rs[s] == ' ' {
		s += 1
	}
	e := len(rs)
	for e > s && rs[e - 1] == ' ' {
		e -= 1
	}
	if s >= e {
		return ""
	}
	return utf8.runes_to_string(rs[s:e])
}

sanitize_input :: proc(raw_input: string) -> Sanitized_Input {
	clean := strip_ansi(raw_input)

	temp_lines := make([dynamic]Line)
	start := 0
	for i := 0; i <= len(clean); i += 1 {
		if i == len(clean) || clean[i] == '\n' {
			seg := clean[start:i]
			if len(seg) > 0 && seg[len(seg) - 1] == '\r' {
				seg = seg[:len(seg) - 1]
			}
			// Handle standalone \r inside line (terminal progress overwrite: keep text after last \r)
			if cr_idx := strings.last_index_byte(seg, '\r'); cr_idx >= 0 {
				seg = seg[cr_idx + 1:]
			}

			raw_trimmed_right := strings.trim_right(seg, " ")
			grid := expand_tabs(raw_trimmed_right)
			runes := utf8.string_to_runes(grid)
			trimmed := strings.trim_space(seg)
			is_blank := len(trimmed) == 0
			indent := is_blank ? 0 : compute_indent(runes)

			append(
				&temp_lines,
				Line{
					raw      = raw_trimmed_right,
					grid     = grid,
					runes    = runes,
					trimmed  = trimmed,
					indent   = indent,
					is_blank = is_blank,
				},
			)
			start = i + 1
		}
	}

	// Trim leading and trailing blank lines
	first := 0
	for first < len(temp_lines) && temp_lines[first].is_blank {
		first += 1
	}
	last := len(temp_lines) - 1
	for last >= first && temp_lines[last].is_blank {
		last -= 1
	}

	res := Sanitized_Input{
		all_lines       = make([dynamic]Line),
		non_blank_lines = make([dynamic]Line),
		min_indent      = 1_000_000,
		max_indent      = 0,
	}

	if first > last {
		res.min_indent = 0
		return res
	}

	prev_was_blank := false
	for idx := first; idx <= last; idx += 1 {
		ln := temp_lines[idx]
		if ln.is_blank {
			if !prev_was_blank {
				append(&res.all_lines, ln)
				res.has_blank_sep = true
			}
			prev_was_blank = true
		} else {
			prev_was_blank = false
			append(&res.all_lines, ln)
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
