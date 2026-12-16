package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

CLI_Options :: struct {
	keys:      [dynamic]string,
	show_help: bool,
	err_msg:   string,
}

parse_cli_args :: proc(args: []string) -> CLI_Options {
	opts := CLI_Options{
		keys = make([dynamic]string),
	}

	i := 1
	for i < len(args) {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts
		} else if arg == "-k" || arg == "--keys" {
			if i + 1 >= len(args) {
				opts.err_msg = fmt.aprintf("error: %s requires a comma-separated key list", arg)
				return opts
			}
			parse_keys_list(args[i + 1], &opts.keys)
			i += 2
		} else if strings.has_prefix(arg, "-k=") {
			parse_keys_list(arg[3:], &opts.keys)
			i += 1
		} else if strings.has_prefix(arg, "--keys=") {
			parse_keys_list(arg[7:], &opts.keys)
			i += 1
		} else if strings.has_prefix(arg, "-k") && len(arg) > 2 {
			parse_keys_list(arg[2:], &opts.keys)
			i += 1
		} else {
			opts.err_msg = fmt.aprintf("error: unknown argument '%s' (try --help)", arg)
			return opts
		}
	}
	return opts
}

parse_keys_list :: proc(spec: string, out: ^[dynamic]string) {
	parts := strings.split(spec, ",")
	for p in parts {
		append(out, strings.trim_space(p))
	}
}

print_usage :: proc() {
	fmt.println("fields - convert arbitrary plaintext CLI/log output into structured JSON")
	fmt.println("")
	fmt.println("Usage:")
	fmt.println("  <command> | fields [-k key1,key2,...]")
	fmt.println("")
	fmt.println("Reads a homogeneous slice of plaintext from stdin, infers its structural shape")
	fmt.println("(indented stanzas, delimiters/prefix skeletons, 2D aligned columns, or key=value")
	fmt.println("templates), casts scalar types, and emits JSON to stdout.")
	fmt.println("")
	fmt.println("Options:")
	fmt.println("  -k, --keys <list>  Comma-separated field names (partial prefixes keep remaining")
	fmt.println("                     keys as cN; use '_' to omit unwanted columns)")
	fmt.println("  -h, --help         Show this help message")
	fmt.println("")
	fmt.println("Examples:")
	fmt.println("  free -h | fields")
	fmt.println("  ip addr | fields")
	fmt.println("  ls -la | sed '1d' | fields -k _,_,_,_,size,_,_,_,name")
}

// Core 4-stage pipeline:
// 1. Sanitize (strip ANSI, normalize CRLF/tabs, trim blank edges)
// 2. Pick 1 of 4 shapes in strict order:
//    a) Indented / Stanza Tree
//    b) Consistent Delimiter / Prefix Skeleton
//    c) 2D Spatial Grid
//    d) Token-Template + key=value Fallback
// 3. Scalar Casting (bool, int64, float64, null, string)
// 4. Apply `-k` (partial prefix naming & `_` column dropping) and emit JSON
normalize_text_to_json_value :: proc(raw_input: string, keys: []string = nil) -> Json_Value {
	san := sanitize_input(raw_input)
	if len(san.non_blank_lines) == 0 {
		return make_json_array()
	}

	result: Json_Value
	matched := false

	// Shape 1: Indented / Stanza Tree
	if !matched {
		if val, ok := try_parse_stanza(&san); ok {
			result = val
			matched = true
		}
	}

	// Shape 2: Consistent Delimiter / Prefix Skeleton
	if !matched {
		if val, ok := try_parse_delimiter(&san); ok {
			result = val
			matched = true
		}
	}

	// Shape 3: 2D Spatial Grid
	if !matched {
		if val, ok := try_parse_grid(&san); ok {
			result = val
			matched = true
		}
	}

	// Shape 4: Token-Template + key=value Fallback
	if !matched {
		result = parse_template_or_fallback(&san)
	}

	if len(keys) > 0 {
		result = apply_keys_to_value(result, keys)
	}
	return result
}

normalize_text_to_json :: proc(raw_input: string, keys: []string = nil, pretty: bool = true) -> string {
	val := normalize_text_to_json_value(raw_input, keys)
	b := strings.builder_make()
	write_json(&b, val, 0, pretty)
	return strings.to_string(b)
}

read_all_stdin :: proc() -> (string, bool) {
	buf := strings.builder_make()
	chunk: [8192]byte
	for {
		n, err := os.read(os.stdin, chunk[:])
		if n > 0 {
			strings.write_bytes(&buf, chunk[:n])
		}
		if err != nil || n == 0 {
			break
		}
	}
	return strings.to_string(buf), true
}

stdin_is_tty :: proc() -> bool {
	return bool(posix.isatty(posix.STDIN_FILENO))
}

main :: proc() {
	opts := parse_cli_args(os.args)
	if len(opts.err_msg) > 0 {
		fmt.eprintln(opts.err_msg)
		os.exit(1)
	}
	if opts.show_help {
		print_usage()
		return
	}

	no_args := len(os.args) <= 1
	if no_args && stdin_is_tty() {
		print_usage()
		return
	}

	input, ok := read_all_stdin()
	if !ok {
		fmt.eprintln("error: failed to read stdin")
		os.exit(1)
	}
	if no_args && len(strings.trim_space(input)) == 0 {
		print_usage()
		return
	}

	out := normalize_text_to_json(input, opts.keys[:], true)
	fmt.println(out)
}
