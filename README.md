# fields

`fields` is a zero-dependency Unix filter written in Odin that converts homogeneous slices of plaintext CLI or log output from `stdin` into structured JSON on `stdout`—without per-command parsers or regex flags.

## Build

```sh
odin build . -out:fields -o:speed
```

Run tests:

```sh
odin test .
```

## Usage

```text
<command> | fields [-k key1,key2,...]
```

Running `fields` with no arguments and no `stdin` prints the help summary.

### Options

- `-k, --keys <list>`: Optional comma-separated field names for flat records.
  - **Partial prefix naming:** `-k perm,links` renames the first two fields and leaves remaining columns as `c2..cN`.
  - **Drop columns with `_`:** `-k _,_,_,_,size,_,_,_,name` omits `_` columns from the emitted JSON objects.
- `-h, --help`: Show usage information.

## Examples

```sh
# 2D aligned tables (handles shifted headers, multi-word headers, UTF-8 trees, and sparse null cells)
free -h | fields
df -h | fields
lsblk | fields

# Headerless slices with column naming and dropping
ls -la | sed '1d' | fields -k _,_,_,_,size,_,_,_,name

# Indented stanzas and nested trees
ip addr | fields

# Key-value property dumps and blank-line stanzas
lscpu | fields
cat /proc/cpuinfo | fields

# Compiler / grep diagnostics and log templates
grep -rn "proc" *.odin | fields -k file,line,code
ping -c 3 127.0.0.1 | sed -n '2,4p' | fields
```

Works directly with `jq`, Nushell (`| from json`), DuckDB, or any JSON consumer.

## How It Works

1. **Sanitize:** Strips ANSI escape sequences and backspace overstrikes, normalizes line endings, preserves raw tabs for TSV detection, and builds a visual UTF-8 rune grid for alignment math.
2. **Shape Inference (tested in order of strictness):**
   - **Indented / Stanza Tree:** Groups parent/child lines by visual indent depth or blank-line stanzas, extracting `<A,B,C>` tag lists, `key=val` attributes, `Key: Value` pairs, and alternating `key literal` runs while coalescing repeated child keys into arrays.
   - **Consistent Delimiter / Prefix Skeleton:** Splits zero-variance `\t`, `|`, `,`, or `:` delimiters outside quotes/brackets, flat `Key: Value` summary blocks, and `<file>:<line>(:<col>)?:` diagnostic prefixes.
   - **2D Spatial Grid:** Slices vertical whitespace rivers ($\ge 85\%$ space density) anchored by token start/end edges, snapping outlier rows to local whitespace, turning blank cells into `null`, and promoting header rows automatically.
   - **Token-Template + `key=value` Fallback:** Lifts inline `k=v` pairs, drops zero-variance boilerplate words across rows, and emits varying slots as positional fields.
3. **Scalar Casting:** Casts leaf values to `bool`, `int64`, `float64`, `null` (empty grid cells), or `string`.
