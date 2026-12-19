package main

import "core:encoding/json"
import "core:testing"

// Helper to verify our emitted JSON parses cleanly with Odin's standard RFC 8259 JSON parser.
assert_valid_json :: proc(t: ^testing.T, s: string) -> json.Value {
	val, err := json.parse_string(s, json.DEFAULT_SPECIFICATION, true)
	testing.expectf(t, err == .None, "invalid JSON emitted (err=%v):\n%s", err, s)
	return val
}

@(test)
test_ansi_sanitization_and_crlf :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := "\r\n\x1b[1;32mNAME\x1b[0m\t\x1b[34mCOUNT\x1b[0m\tACTIVE\r\nalpha\t42\ttrue\r\nbeta\t7\tfalse\r\n\r\n"
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr, is_arr := parsed.(json.Array)
	testing.expect(t, is_arr && len(arr) == 2, "expected 2 rows")
	if is_arr && len(arr) == 2 {
		r0 := arr[0].(json.Object)
		testing.expect_value(t, r0["NAME"].(json.String), "alpha")
		testing.expect_value(t, i64(r0["COUNT"].(json.Integer)), i64(42))
		testing.expect_value(t, r0["ACTIVE"].(json.Boolean), true)
	}
}

@(test)
test_ip_addr_indented_stanza_and_coalescing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	// Include two `inet` entries on `lo` to verify repeated child keys coalesce into an array!
	input := `1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536 qdisc noqueue state UNKNOWN group default qlen 1000
    link/loopback 00:00:00:00:00:00 brd 00:00:00:00:00:00
    inet 127.0.0.1/8 scope host lo
       valid_lft forever preferred_lft forever
    inet 127.0.0.2/8 scope host secondary
       valid_lft forever preferred_lft forever
    inet6 ::1/128 scope host noprefixroute
       valid_lft forever preferred_lft forever
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr, is_arr := parsed.(json.Array)
	testing.expect(t, is_arr && len(arr) == 1, "expected 1 interface stanza")
	if is_arr && len(arr) == 1 {
		lo := arr[0].(json.Object)
		testing.expect_value(t, i64(lo["id"].(json.Integer)), i64(1))
		testing.expect_value(t, lo["name"].(json.String), "lo")
		testing.expect_value(t, i64(lo["mtu"].(json.Integer)), i64(65536))
		testing.expect_value(t, lo["qdisc"].(json.String), "noqueue")
		testing.expect_value(t, lo["state"].(json.String), "UNKNOWN")
		testing.expect_value(t, i64(lo["qlen"].(json.Integer)), i64(1000))

		tags := lo["tags"].(json.Array)
		testing.expect_value(t, len(tags), 3)
		testing.expect_value(t, tags[0].(json.String), "LOOPBACK")

		link := lo["link/loopback"].(json.Object)
		testing.expect_value(t, link["value"].(json.String), "00:00:00:00:00:00")
		testing.expect_value(t, link["brd"].(json.String), "00:00:00:00:00:00")

		inets := lo["inet"].(json.Array)
		testing.expect_value(t, len(inets), 2)
		inet0 := inets[0].(json.Object)
		testing.expect_value(t, inet0["value"].(json.String), "127.0.0.1/8")
		testing.expect_value(t, inet0["scope"].(json.String), "host")
		testing.expect_value(t, inet0["flag"].(json.String), "lo")
		testing.expect_value(t, inet0["valid_lft"].(json.String), "forever")

		inet6 := lo["inet6"].(json.Object)
		testing.expect_value(t, inet6["value"].(json.String), "::1/128")
		testing.expect_value(t, inet6["flag"].(json.String), "noprefixroute")
	}
}

@(test)
test_free_h_2d_grid_shifted_header_and_null_cells :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `               total        used        free      shared  buff/cache   available
Mem:            31Gi        12Gi       4.0Gi       316Mi        17Gi        19Gi
Swap:           15Gi          0B        15Gi
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 2)

	mem := arr[0].(json.Object)
	testing.expect_value(t, mem["c0"].(json.String), "Mem:")
	testing.expect_value(t, mem["total"].(json.String), "31Gi")
	testing.expect_value(t, mem["available"].(json.String), "19Gi")

	swap := arr[1].(json.Object)
	testing.expect_value(t, swap["c0"].(json.String), "Swap:")
	testing.expect_value(t, swap["total"].(json.String), "15Gi")
	testing.expect_value(t, swap["free"].(json.String), "15Gi")
	_, is_null_shared := swap["shared"].(json.Null)
	_, is_null_avail := swap["available"].(json.Null)
	testing.expect(t, is_null_shared, "expected Swap shared to be null")
	testing.expect(t, is_null_avail, "expected Swap available to be null")
}

@(test)
test_ls_la_spaces_in_filenames_and_keys_drop :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `-rw-rw-r-- 1 alice staff    82 Dec 16 15:47 main.odin
-rw-rw-r-- 1 alice staff 29374 Dec 16 15:53 my notes file.md
drwxrwxr-x 3 alice staff  4096 Dec 16 15:53 src dir
`
	keys := []string{"perm", "_", "user", "_", "size", "_", "_", "_", "name"}
	out := normalize_text_to_json(input, keys)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 3)

	r1 := arr[1].(json.Object)
	testing.expect_value(t, len(r1), 4)
	testing.expect_value(t, r1["perm"].(json.String), "-rw-rw-r--")
	testing.expect_value(t, r1["user"].(json.String), "alice")
	testing.expect_value(t, i64(r1["size"].(json.Integer)), i64(29374))
	testing.expect_value(t, r1["name"].(json.String), "my notes file.md")
}

@(test)
test_partial_prefix_keys :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `10 20 30 40
50 60 70 80
`
	keys := []string{"first", "second"}
	out := normalize_text_to_json(input, keys)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	r0 := arr[0].(json.Object)
	testing.expect_value(t, i64(r0["first"].(json.Integer)), i64(10))
	testing.expect_value(t, i64(r0["second"].(json.Integer)), i64(20))
	testing.expect_value(t, i64(r0["c2"].(json.Integer)), i64(30))
	testing.expect_value(t, i64(r0["c3"].(json.Integer)), i64(40))
}

@(test)
test_compiler_prefix_skeleton_with_colons_in_message :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `main.c:42:10: error: expected ';' before ':' token
util.c:108:3: warning: unused label 'done:' in function
parser.c:7:15: error: invalid type 'std::string'
`
	out := normalize_text_to_json(input, []string{"file", "line", "col", "level", "msg"})
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 3)

	r0 := arr[0].(json.Object)
	testing.expect_value(t, r0["file"].(json.String), "main.c")
	testing.expect_value(t, i64(r0["line"].(json.Integer)), i64(42))
	testing.expect_value(t, i64(r0["col"].(json.Integer)), i64(10))
	testing.expect_value(t, r0["level"].(json.String), "error")
	testing.expect_value(t, r0["msg"].(json.String), "expected ';' before ':' token")

	r2 := arr[2].(json.Object)
	testing.expect_value(t, r2["msg"].(json.String), "invalid type 'std::string'")
}

@(test)
test_etc_passwd_strict_colon_delimiter :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `root:x:0:0:root:/root:/bin/bash
daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin
nobody:x:65534:65534:Kernel Overflow User:/:/usr/sbin/nologin
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 3)
	r2 := arr[2].(json.Object)
	testing.expect_value(t, r2["c0"].(json.String), "nobody")
	testing.expect_value(t, i64(r2["c2"].(json.Integer)), i64(65534))
	testing.expect_value(t, r2["c4"].(json.String), "Kernel Overflow User")
	testing.expect_value(t, r2["c6"].(json.String), "/usr/sbin/nologin")
}

@(test)
test_ping_reply_template_and_kv_fallback :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `64 bytes from 1.1.1.1: icmp_seq=1 ttl=57 time=11.4 ms
64 bytes from 1.1.1.1: icmp_seq=2 ttl=57 time=10.9 ms
64 bytes from 1.1.1.1: icmp_seq=3 ttl=57 time=11.2 ms
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 3)
	r0 := arr[0].(json.Object)
	testing.expect_value(t, i64(r0["c0"].(json.Integer)), i64(64))
	testing.expect_value(t, r0["from"].(json.String), "1.1.1.1")
	testing.expect_value(t, i64(r0["icmp_seq"].(json.Integer)), i64(1))
	testing.expect_value(t, i64(r0["ttl"].(json.Integer)), i64(57))
	testing.expect_value(t, f64(r0["time"].(json.Float)), f64(11.4))
}

@(test)
test_csv_with_quotes_and_commas :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `id,name,price,in_stock
1,"Widget, Large",19.99,true
2,"Gadget, Small",5.50,false
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 2)
	r0 := arr[0].(json.Object)
	testing.expect_value(t, i64(r0["id"].(json.Integer)), i64(1))
	testing.expect_value(t, r0["name"].(json.String), "Widget, Large")
	testing.expect_value(t, f64(r0["price"].(json.Float)), f64(19.99))
	testing.expect_value(t, r0["in_stock"].(json.Boolean), true)
}

@(test)
test_outlier_row_snapping_in_2d_grid :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	// 6 data rows + 1 header = 7 rows; 1 outlier username pierces the gutter at cols 8..10 (`6/7 >= 85.7%` space density)
	input := `USER       PID  STAT  CMD
root         1  Ss    /sbin/init
alice      102  S     bash
bob        103  R+    top
very_long_user 104 S  python3 app.py
charlie    105  S     vim
dave       106  I     kworker
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 6)
	if len(arr) == 6 {
		outlier := arr[3].(json.Object)
		testing.expect_value(t, outlier["USER"].(json.String), "very_long_user")
		testing.expect_value(t, i64(outlier["PID"].(json.Integer)), i64(104))
		testing.expect_value(t, outlier["STAT"].(json.String), "S")
		testing.expect_value(t, outlier["CMD"].(json.String), "python3 app.py")
	}
}

@(test)
test_ping_rtt_slash_paired_summary :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := "rtt min/avg/max/mdev = 10.912/11.168/11.401/0.201 ms\n"
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	obj := parsed.(json.Object)
	testing.expect_value(t, f64(obj["min"].(json.Float)), f64(10.912))
	testing.expect_value(t, f64(obj["avg"].(json.Float)), f64(11.168))
	testing.expect_value(t, f64(obj["max"].(json.Float)), f64(11.401))
	testing.expect_value(t, f64(obj["mdev"].(json.Float)), f64(0.201))
	testing.expect_value(t, obj["unit"].(json.String), "ms")
}

@(test)
test_pipe_markdown_box_table :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `| Service | Port | Healthy |
|---------|------|---------|
| api     | 8080 | true    |
| db      | 5432 | false   |
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 2)
	r0 := arr[0].(json.Object)
	testing.expect_value(t, r0["Service"].(json.String), "api")
	testing.expect_value(t, i64(r0["Port"].(json.Integer)), i64(8080))
	testing.expect_value(t, r0["Healthy"].(json.Boolean), true)
}

@(test)
test_lspci_indented_key_value_stanzas :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `00:02.0 VGA compatible controller: Intel Corporation Device 9a49
	Subsystem: Lenovo Device 22c9
	Flags: bus master, fast devsel, latency 0
	Kernel driver in use: i915
	Kernel modules: i915

00:14.0 USB controller: Intel Corporation Tiger Lake-LP USB 3.2
	Subsystem: Lenovo Device 22c9
	Kernel driver in use: xhci_hcd
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 2)
	s0 := arr[0].(json.Object)
	testing.expect_value(t, s0["Subsystem"].(json.String), "Lenovo Device 22c9")
	testing.expect_value(t, s0["Kernel driver in use"].(json.String), "i915")
}

@(test)
test_flat_summary_kv_block :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `Architecture:            x86_64
CPU(s):                  16
Thread(s) per core:      2
Virtualization:          VT-x
BogoMIPS:                4838.40
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	obj := parsed.(json.Object)
	testing.expect_value(t, obj["Architecture"].(json.String), "x86_64")
	testing.expect_value(t, i64(obj["CPU(s)"].(json.Integer)), i64(16))
	testing.expect_value(t, f64(obj["BogoMIPS"].(json.Float)), f64(4838.4))
}

@(test)
test_zero_padded_and_quoted_scalars_preserved :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := "code\tnum\tquoted_num\n007\t42\t\"42\"\n010\t-5\t\"true\"\n"
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 2)
	r0 := arr[0].(json.Object)
	testing.expect_value(t, r0["code"].(json.String), "007")
	testing.expect_value(t, i64(r0["num"].(json.Integer)), i64(42))
	testing.expect_value(t, r0["quoted_num"].(json.String), "42")
}

@(test)
test_kv_log_lines_variable_length :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `level=info msg="listening on socket" port=8080 tls=true
level=warn msg="slow request" port=8080 latency_ms=142.5 retries=2
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 2)
	r0 := arr[0].(json.Object)
	testing.expect_value(t, r0["level"].(json.String), "info")
	testing.expect_value(t, r0["msg"].(json.String), "listening on socket")
	testing.expect_value(t, i64(r0["port"].(json.Integer)), i64(8080))
	testing.expect_value(t, r0["tls"].(json.Boolean), true)

	r1 := arr[1].(json.Object)
	testing.expect_value(t, f64(r1["latency_ms"].(json.Float)), f64(142.5))
	testing.expect_value(t, i64(r1["retries"].(json.Integer)), i64(2))
}

@(test)
test_empty_and_blank_input :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	out := normalize_text_to_json("   \n\t\r\n  ")
	parsed := assert_valid_json(t, out)
	arr, is_arr := parsed.(json.Array)
	testing.expect(t, is_arr && len(arr) == 0, "expected empty JSON array []")
}

@(test)
test_ss_tuln_ipv4_ipv6_colons_and_overhanging_headers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `Netid State  Recv-Q Send-Q Local Address:Port  Peer Address:PortProcess
udp   UNCONN 0      0      127.0.0.53%lo:53         0.0.0.0:*
tcp   LISTEN 0      4096         0.0.0.0:22         0.0.0.0:*
tcp   LISTEN 0      4096            [::]:22            [::]:*
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 3)
	r0 := arr[0].(json.Object)
	testing.expect_value(t, r0["Netid"].(json.String), "udp")
	testing.expect_value(t, r0["State"].(json.String), "UNCONN")
	testing.expect_value(t, i64(r0["Recv-Q"].(json.Integer)), i64(0))
	testing.expect_value(t, r0["Local Address:Port"].(json.String), "127.0.0.53%lo:53")
	testing.expect_value(t, r0["Peer Address:Port"].(json.String), "0.0.0.0:*")

	r2 := arr[2].(json.Object)
	testing.expect_value(t, i64(r2["Send-Q"].(json.Integer)), i64(4096))
	testing.expect_value(t, r2["Local Address:Port"].(json.String), "[::]:22")
	testing.expect_value(t, r2["Peer Address:Port"].(json.String), "[::]:*")
}

@(test)
test_ip_addr_multi_interface_and_multiple_flags :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `2: enp4s0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq_codel state UP group default qlen 1000
    link/ether f0:2f:74:d2:6f:f6 brd ff:ff:ff:ff:ff:ff
    inet 192.168.1.193/24 brd 192.168.1.255 scope global dynamic noprefixroute enp4s0
       valid_lft 55637sec preferred_lft 55637sec
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 1)
	iface := arr[0].(json.Object)
	testing.expect_value(t, i64(iface["id"].(json.Integer)), i64(2))
	testing.expect_value(t, iface["name"].(json.String), "enp4s0")
	inet := iface["inet"].(json.Object)
	testing.expect_value(t, inet["value"].(json.String), "192.168.1.193/24")
	testing.expect_value(t, inet["brd"].(json.String), "192.168.1.255")
	testing.expect_value(t, inet["scope"].(json.String), "global")
	flags := inet["flag"].(json.Array)
	testing.expect_value(t, len(flags), 3)
	testing.expect_value(t, flags[0].(json.String), "dynamic")
	testing.expect_value(t, flags[1].(json.String), "noprefixroute")
	testing.expect_value(t, flags[2].(json.String), "enp4s0")
}

@(test)
test_xrandr_mixed_indentation_and_mode_tables :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `Screen 0: minimum 16 x 16, current 5200 x 1080, maximum 32767 x 32767
DP-3 connected 1920x1080+3280+0 (normal left inverted right x axis y axis) 530mm x 300mm
   1920x1080    119.93*+
   1440x1080    119.92
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 2)
	s0 := arr[0].(json.Object)
	testing.expect_value(t, s0["name"].(json.String), "Screen 0")
	testing.expect_value(t, s0["current"].(json.String), "5200 x 1080")

	dp := arr[1].(json.Object)
	testing.expect_value(t, dp["name"].(json.String), "DP-3")
	testing.expect_value(t, dp["connected"].(json.String), "1920x1080+3280+0")
	modes := dp["rows"].(json.Array)
	testing.expect_value(t, len(modes), 2)
	m1 := modes[1].(json.Object)
	testing.expect_value(t, m1["c0"].(json.String), "1440x1080")
	testing.expect_value(t, f64(m1["c1"].(json.Float)), f64(119.92))
}

@(test)
test_lsblk_utf8_box_drawing_and_wrapped_mountpoints :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `NAME        MAJ:MIN RM   SIZE RO TYPE MOUNTPOINTS
sda           8:0    0   3.6T  0 disk 
├─sda1        8:1    0   128M  0 part 
└─sda2        8:2    0   3.6T  0 part /mnt/hdd1
zram0       251:0    0    16G  0 disk [SWAP]
nvme0n1     259:0    0 476.9G  0 disk 
├─nvme0n1p1 259:1    0  1022M  0 part /boot/efi
├─nvme0n1p2 259:2    0     4G  0 part /recovery
├─nvme0n1p3 259:3    0  60.2G  0 part /
└─nvme0n1p5 259:4    0 403.1G  0 part /var/lib/flatpak
                                      /nix
                                      /home
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 11)
	if len(arr) == 11 {
		r0 := arr[0].(json.Object)
		testing.expect_value(t, r0["NAME"].(json.String), "sda")
		testing.expect_value(t, r0["MAJ:MIN"].(json.String), "8:0")
		testing.expect_value(t, i64(r0["RM"].(json.Integer)), i64(0))
		testing.expect_value(t, r0["SIZE"].(json.String), "3.6T")
		_, is_null_mp := r0["MOUNTPOINTS"].(json.Null)
		testing.expect(t, is_null_mp, "expected sda MOUNTPOINTS to be null")

		r2 := arr[2].(json.Object)
		testing.expect_value(t, r2["NAME"].(json.String), "└─sda2")
		testing.expect_value(t, r2["MAJ:MIN"].(json.String), "8:2")
		testing.expect_value(t, r2["TYPE"].(json.String), "part")
		testing.expect_value(t, r2["MOUNTPOINTS"].(json.String), "/mnt/hdd1")

		r8 := arr[8].(json.Object)
		testing.expect_value(t, r8["NAME"].(json.String), "└─nvme0n1p5")
		testing.expect_value(t, r8["MOUNTPOINTS"].(json.String), "/var/lib/flatpak")

		r9 := arr[9].(json.Object)
		_, is_null_name := r9["NAME"].(json.Null)
		testing.expect(t, is_null_name, "expected continuation row NAME to be null")
		testing.expect_value(t, r9["MOUNTPOINTS"].(json.String), "/nix")
	}
}

@(test)
test_grep_rn_odin_double_colon_procs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `delimiter.odin:8:try_parse_delimiter :: proc(inp: ^Sanitized_Input) -> (Json_Value, bool) {
delimiter.odin:47:try_pipe_table :: proc(lines: []Line) -> (Json_Value, bool) {
json.odin:40:obj_get :: proc(obj: ^Json_Object, key: string) -> (^Json_Value, bool) {
`
	out := normalize_text_to_json(input, []string{"file", "line", "text"})
	parsed := assert_valid_json(t, out)

	arr := parsed.(json.Array)
	testing.expect_value(t, len(arr), 3)
	if len(arr) == 3 {
		r2 := arr[2].(json.Object)
		testing.expect_value(t, r2["file"].(json.String), "json.odin")
		testing.expect_value(t, i64(r2["line"].(json.Integer)), i64(40))
		testing.expect_value(t, r2["text"].(json.String), "obj_get :: proc(obj: ^Json_Object, key: string) -> (^Json_Value, bool) {")
	}
}

@(test)
test_cli_help_stanzas_and_subtables :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `Usage:
  regenx [flags] <pattern> <path|->      Search file, directory, or stdin for pattern
  regenx [-t | --tui] [<path>|-]         Launch interactive synthesizer TUI
  regenx -p <str> [-x <str>]             Synthesize regex from examples

Search Flags:
  -i, --ignore-case         Case-insensitive matching
  -v, --invert-match        Select non-matching lines
  -n, --line-number         Prefix output lines with line numbers
  -c, --count               Print only a count of matching lines
  -l, --files-with-matches  Print only the paths of files with matches
  -o, --only-matching       Print only the matched parts of a line
  -j, --threads <num>       Number of search worker threads (default: auto)
      --no-recursive        Do not descend into nested directories
      --no-color            Disable ANSI color highlighting

Synthesizer Flags:
  -t, --tui, --synth        Force interactive TUI mode
  -p, --pos <str>           Positive example to match (repeatable)
  -x, --neg <str>           Negative example to reject (repeatable)
  -u, --unanchored          Synthesize unanchored substring patterns

General:
  -                         Read target text from standard input (stdin)
  -h, --help                Show this help message and exit
  --                        End of command flags
`
	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr, is_arr := parsed.(json.Array)
	testing.expect(t, is_arr && len(arr) == 4, "expected 4 top-level help sections")
	if !is_arr || len(arr) != 4 {
		return
	}

	// 1. Usage section
	usage := arr[0].(json.Object)
	testing.expect_value(t, usage["name"].(json.String), "Usage")
	usage_rows := usage["rows"].(json.Array)
	testing.expect_value(t, len(usage_rows), 3)
	if len(usage_rows) == 3 {
		u0 := usage_rows[0].(json.Object)
		testing.expect_value(t, u0["c0"].(json.String), "regenx")
		testing.expect_value(t, u0["c1"].(json.String), "[flags] <pattern> <path|->")
		testing.expect_value(t, u0["c2"].(json.String), "Search file, directory, or stdin for pattern")
	}

	// 2. Search Flags section (including deeper-indented long-only `--no-recursive` and `--no-color`)
	sflags := arr[1].(json.Object)
	testing.expect_value(t, sflags["name"].(json.String), "Search Flags")
	sf_rows := sflags["rows"].(json.Array)
	testing.expect_value(t, len(sf_rows), 9)
	if len(sf_rows) == 9 {
		sf0 := sf_rows[0].(json.Object)
		testing.expect_value(t, sf0["c0"].(json.String), "-i, --ignore-case")
		testing.expect_value(t, sf0["c1"].(json.String), "Case-insensitive matching")

		sf4 := sf_rows[4].(json.Object)
		testing.expect_value(t, sf4["c0"].(json.String), "-l, --files-with-matches")
		testing.expect_value(t, sf4["c1"].(json.String), "Print only the paths of files with matches")

		sf6 := sf_rows[6].(json.Object)
		testing.expect_value(t, sf6["c0"].(json.String), "-j, --threads <num>")
		testing.expect_value(t, sf6["c1"].(json.String), "Number of search worker threads (default: auto)")

		sf7 := sf_rows[7].(json.Object)
		testing.expect_value(t, sf7["c0"].(json.String), "--no-recursive")
		testing.expect_value(t, sf7["c1"].(json.String), "Do not descend into nested directories")

		sf8 := sf_rows[8].(json.Object)
		testing.expect_value(t, sf8["c0"].(json.String), "--no-color")
		testing.expect_value(t, sf8["c1"].(json.String), "Disable ANSI color highlighting")
	}

	// 3. Synthesizer Flags section
	syn := arr[2].(json.Object)
	testing.expect_value(t, syn["name"].(json.String), "Synthesizer Flags")
	syn_rows := syn["rows"].(json.Array)
	testing.expect_value(t, len(syn_rows), 4)
	if len(syn_rows) == 4 {
		sy0 := syn_rows[0].(json.Object)
		testing.expect_value(t, sy0["c0"].(json.String), "-t, --tui, --synth")
		testing.expect_value(t, sy0["c1"].(json.String), "Force interactive TUI mode")
	}

	// 4. General section (ensuring `-` followed by column padding isn't treated as a bullet list)
	gen := arr[3].(json.Object)
	testing.expect_value(t, gen["name"].(json.String), "General")
	gen_rows := gen["rows"].(json.Array)
	testing.expect_value(t, len(gen_rows), 3)
	if len(gen_rows) == 3 {
		g0 := gen_rows[0].(json.Object)
		testing.expect_value(t, g0["c0"].(json.String), "-")
		testing.expect_value(t, g0["c1"].(json.String), "Read target text from standard input (stdin)")
		g1 := gen_rows[1].(json.Object)
		testing.expect_value(t, g1["c0"].(json.String), "-h, --help")
		testing.expect_value(t, g1["c1"].(json.String), "Show this help message and exit")
	}
}

@(test)
test_cli_flags_slice_with_long_only_options :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	// Even when >= 50% of rows are deeper-indented long-only flags, a headerless flag slice stays a flat 2-column table.
	input := `  -i, --ignore-case         Case-insensitive matching
  -j, --threads <num>       Number of search worker threads (default: auto)
      --no-recursive        Do not descend into nested directories
      --no-color            Disable ANSI color highlighting
      --no-mmap             Disable memory-mapped file reads
`
	out := normalize_text_to_json(input, []string{"flag", "desc"})
	parsed := assert_valid_json(t, out)

	arr, is_arr := parsed.(json.Array)
	testing.expect(t, is_arr && len(arr) == 5, "expected 5 flag rows")
	if is_arr && len(arr) == 5 {
		r1 := arr[1].(json.Object)
		testing.expect_value(t, r1["flag"].(json.String), "-j, --threads <num>")
		testing.expect_value(t, r1["desc"].(json.String), "Number of search worker threads (default: auto)")

		r4 := arr[4].(json.Object)
		testing.expect_value(t, r4["flag"].(json.String), "--no-mmap")
		testing.expect_value(t, r4["desc"].(json.String), "Disable memory-mapped file reads")
	}
}

@(test)
test_single_space_indented_section_bullet_lists :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	input := `Available options:
CASING:
 - upper
 - lower
 - title
 - sponge
 - snake
 - camel
 - kebab
ENCODING:
 - rot13
 - base64_encode
 - base64_decode
 - md5
 - html_encode
 - html_decode
 - html_encode_all
 - url_encode
 - url_decode
 - url_entity_encode
 - url_entities_decode
 - sha1
 - sha256
 - sha512
FORMAT:
 - add_slashes
 - remove_slashes
 - format_json
 - format_sql
 - format_css
 - format_xml
 - minify_json
 - minify_sql
 - minify_css
 - minify_xml
TEXT UTILS:
 - defang
 - refang
 - deburr
 - shuffle
 - sum
 - count
 - collapse
 - dedup
 - sort
 - trim
 - natural_sort
 - reverse
 - lorem_ipsum
 - md_quote
 - replace_smart_quotes
CONVERSION:
 - ascii_to_hex
 - hex_to_ascii
 - yaml_to_json
 - json_to_yaml
 - date_to_timestamp
 - date_to_utc
 - binary_to_decimal
 - decimal_to_binary
 - json_to_query_string
 - query_strong_to_json
 - decimal_to_hex
 - hex_to_decimal
 - json_to_csv
 - csv_to_json
 - hex_to_rgb
 - fish_path_hex_conv`

	out := normalize_text_to_json(input)
	parsed := assert_valid_json(t, out)

	arr, is_arr := parsed.(json.Array)
	testing.expect(t, is_arr && len(arr) == 6, "expected 6 top-level section objects")
	if !is_arr || len(arr) != 6 {
		return
	}

	hdr := arr[0].(json.Object)
	testing.expect_value(t, hdr["name"].(json.String), "Available options")

	casing := arr[1].(json.Object)
	testing.expect_value(t, casing["name"].(json.String), "CASING")
	casing_items := casing["items"].(json.Array)
	testing.expect_value(t, len(casing_items), 7)
	testing.expect_value(t, casing_items[0].(json.String), "upper")
	testing.expect_value(t, casing_items[6].(json.String), "kebab")

	encoding := arr[2].(json.Object)
	testing.expect_value(t, encoding["name"].(json.String), "ENCODING")
	enc_items := encoding["items"].(json.Array)
	testing.expect_value(t, len(enc_items), 14)
	testing.expect_value(t, enc_items[0].(json.String), "rot13")
	testing.expect_value(t, enc_items[13].(json.String), "sha512")

	format_sec := arr[3].(json.Object)
	testing.expect_value(t, format_sec["name"].(json.String), "FORMAT")
	fmt_items := format_sec["items"].(json.Array)
	testing.expect_value(t, len(fmt_items), 10)

	text_utils := arr[4].(json.Object)
	testing.expect_value(t, text_utils["name"].(json.String), "TEXT UTILS")
	tu_items := text_utils["items"].(json.Array)
	testing.expect_value(t, len(tu_items), 15)
	testing.expect_value(t, tu_items[0].(json.String), "defang")
	testing.expect_value(t, tu_items[14].(json.String), "replace_smart_quotes")

	conv := arr[5].(json.Object)
	testing.expect_value(t, conv["name"].(json.String), "CONVERSION")
	conv_items := conv["items"].(json.Array)
	testing.expect_value(t, len(conv_items), 16)
	testing.expect_value(t, conv_items[0].(json.String), "ascii_to_hex")
	testing.expect_value(t, conv_items[15].(json.String), "fish_path_hex_conv")
}

@(test)
test_unindented_section_bullet_lists_and_right_aligned_table_guard :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	// 1. Flat unindented bullets beneath `Section:` headers still group into section stanzas.
	flat_bullets := `CASING:
- upper
- lower
ENCODING:
- rot13
- md5
`
	out1 := normalize_text_to_json(flat_bullets)
	parsed1 := assert_valid_json(t, out1)
	arr1, is_arr1 := parsed1.(json.Array)
	testing.expect(t, is_arr1 && len(arr1) == 2, "expected 2 section objects")
	if is_arr1 && len(arr1) == 2 {
		s0 := arr1[0].(json.Object)
		testing.expect_value(t, s0["name"].(json.String), "CASING")
		testing.expect_value(t, len(s0["items"].(json.Array)), 2)
	}

	// 2. Right-aligned leading column across multiple indents stays a 2D table rather than an indent tree.
	right_aligned := `  PID  USER    CMD
    1  root    init
   42  daemon  dbus
 1024  alice   bash
12345  bob     zsh
`
	out2 := normalize_text_to_json(right_aligned)
	parsed2 := assert_valid_json(t, out2)
	arr2, is_arr2 := parsed2.(json.Array)
	testing.expect(t, is_arr2 && len(arr2) == 4, "expected 4 table rows")
	if is_arr2 && len(arr2) == 4 {
		r0 := arr2[0].(json.Object)
		testing.expect_value(t, i64(r0["PID"].(json.Integer)), i64(1))
		testing.expect_value(t, r0["USER"].(json.String), "root")
		r3 := arr2[3].(json.Object)
		testing.expect_value(t, i64(r3["PID"].(json.Integer)), i64(12345))
		testing.expect_value(t, r3["CMD"].(json.String), "zsh")
	}
}





