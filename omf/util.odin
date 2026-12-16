// 通用小工具：时间、格式化、文件读写、UTF-8 修补。
//
// 内存约定：整个进程的生命周期很短，且 transcript 本来就要一直留在内存里，所以这里
// 一律用默认分配器（堆）分配、不逐个释放。每个进程退出时由操作系统回收。
package main

import "core:c/libc"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

// now_unix 返回 Unix 时间，单位秒，对应 Python 的 time.time()。
now_unix :: proc "contextless" () -> f64 {
	return f64(time.time_to_unix_nano(time.now())) / 1e9
}

// local_stamp 按本地时区格式化时间，对应 Python 的 time.strftime()。
// C 库的 localtime 不是线程安全的，这个程序是单线程的。
local_stamp :: proc(layout: string, at_unix: f64) -> string {
	seconds := libc.time_t(i64(at_unix))
	broken_down := libc.localtime(&seconds)
	if broken_down == nil {
		return ""
	}
	buf: [64]u8
	layout_c := strings.clone_to_cstring(layout, context.temp_allocator)
	written := libc.strftime(
		cast([^]libc.char)&buf[0],
		libc.size_t(len(buf)),
		layout_c,
		broken_down,
	)
	if written == 0 {
		return ""
	}
	return strings.clone(string(buf[:int(written)]))
}

// format_commas 给整数加千位分隔符：1234567 -> "1,234,567"。
format_commas :: proc(value: i64) -> string {
	digits := fmt.aprintf("{}", value)
	if len(digits) == 0 {
		return ""
	}
	negative := digits[0] == '-'
	start := 0
	if negative {
		start = 1
	}
	digit_count := len(digits) - start
	comma_count := (digit_count - 1) / 3
	if comma_count <= 0 {
		return strings.clone(string(digits))
	}
	builder := strings.builder_make_len_cap(0, len(digits) + comma_count)
	if negative {
		strings.write_byte(&builder, '-')
	}
	for i in start ..< len(digits) {
		if i > start && (len(digits) - i) % 3 == 0 {
			strings.write_byte(&builder, ',')
		}
		strings.write_byte(&builder, digits[i])
	}
	return strings.to_string(builder)
}

// round_1 保留一位小数，对应 Python 的 round(x, 1)。
round_1 :: proc(value: f64) -> f64 {
	return f64(i64(value * 10 + 0.5)) / 10
}

// read_bytes 读整个文件；失败时返回 false，不返回部分内容。
read_bytes :: proc(path: string) -> ([]byte, bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return nil, false
	}
	return data, true
}

// read_text 读整个文件，把非法 UTF-8 换成替换字符：工具输出常常不是合法 UTF-8，
// 而 transcript 必须能编码成合法 JSON 发出去。
read_text :: proc(path: string) -> (string, bool) {
	data, ok := read_bytes(path)
	if !ok {
		return "", false
	}
	return repair_utf8(string(data)), true
}

// repair_utf8 把非法 UTF-8 字节换成 U+FFFD，对应 Python 的 errors="replace"。
repair_utf8 :: proc(text: string) -> string {
	if utf8.valid_string(text) {
		return text
	}
	builder := strings.builder_make_len_cap(0, len(text))
	for r in text {
		strings.write_rune(&builder, r)
	}
	return strings.to_string(builder)
}

// write_bytes_atomic 先写临时文件再改名，让读的一方永远看不到半截文件。
write_bytes_atomic :: proc(path: string, data: []byte) -> bool {
	tmp := strings.concatenate({path, ".tmp"})
	if err := os.write_entire_file(tmp, data); err != nil {
		return false
	}
	if err := os.rename(tmp, path); err != nil {
		os.remove(tmp)
		return false
	}
	return true
}

// write_text 覆盖写一个文件。
write_text :: proc(path: string, text: string) -> bool {
	return os.write_entire_file(path, transmute([]byte)text) == nil
}

// copy_file 覆盖复制一个文件。
copy_file :: proc(from, to: string) -> bool {
	data, ok := read_bytes(from)
	if !ok {
		return false
	}
	return os.write_entire_file(to, data) == nil
}

// file_exists 报告有没有这个普通文件。
file_exists :: proc(path: string) -> bool {
	return os.is_file(path)
}

// dir_exists 报告有没有这个目录。
dir_exists :: proc(path: string) -> bool {
	return os.is_directory(path)
}

// make_dirs 建目录，已存在也算成功。
make_dirs :: proc(path: string) -> bool {
	if path == "" {
		return false
	}
	if os.is_directory(path) {
		return true
	}
	return os.make_directory_all(path) == nil
}

// file_size 返回文件字节数；读不到时返回 false。
file_size :: proc(path: string) -> (i64, bool) {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil {
		return 0, false
	}
	return info.size, true
}

// join_path 拼接路径片段。
join_path :: proc(parts: ..string) -> string {
	return filepath.join(parts, context.temp_allocator) or_else ""
}

// absolute_path 返回绝对路径；失败时原样返回。
absolute_path :: proc(path: string) -> string {
	abs, err := filepath.abs(path, context.temp_allocator)
	if err != nil {
		return path
	}
	return abs
}

// sha256_hex 返回内容的 SHA-256 十六进制摘要，用来判断 transcript 有没有被改过。
sha256_hex :: proc(data: string) -> string {
	digest := hash.hash_string(.SHA256, data, context.temp_allocator)
	encoded, err := hex.encode(digest, context.temp_allocator)
	if err != nil {
		return ""
	}
	return string(encoded)
}

// is_blank 报告字符串是否只有空白，对应 Python 的 str.strip() 判空。
is_blank :: proc(text: string) -> bool {
	return len(strings.trim_space(text)) == 0
}

// equal_fold 比较两个路径名，Windows 上大小写不敏感。
equal_fold :: proc(a, b: string) -> bool {
	return strings.equal_fold(a, b)
}

// equal_path 比较两个已经规范化的路径，大小写规则跟随平台。
equal_path :: proc(a, b: string) -> bool {
	when ODIN_OS == .Windows {
		return strings.equal_fold(a, b)
	}
	return a == b
}

// filepath_base 返回路径的最后一段。
filepath_base :: proc(path: string) -> string {
	return filepath.base(path)
}

// env_or 读环境变量，没有就返回默认值。
env_or :: proc(key: string, fallback: string) -> string {
	value := os.get_env(key, context.temp_allocator)
	if value == "" {
		return fallback
	}
	return strings.clone(value)
}

// stdin_read_all 读完标准输入，用来支持 `task == "-"`。
stdin_read_all :: proc() -> string {
	data, err := os.read_entire_file_from_file(os.stdin, context.allocator)
	if err != nil {
		return ""
	}
	return repair_utf8(string(data))
}

// utf8_continuation 报告这个字节是不是 UTF-8 字符的续字节（10xxxxxx）。
utf8_continuation :: proc(b: byte) -> bool {
	return b & 0xc0 == 0x80
}

// utf8_cut_end 把结尾切点收回到字符开头：不会把一个 UTF-8 字符切成两半。
utf8_cut_end :: proc(text: string, index: int) -> int {
	if index >= len(text) {
		return len(text)
	}
	if index < 0 {
		return 0
	}
	i := index
	for i > 0 && utf8_continuation(text[i]) {
		i -= 1
	}
	return i
}

// utf8_cut_start 把开头切点移到下一个字符开头。
utf8_cut_start :: proc(text: string, index: int) -> int {
	if index < 0 {
		return 0
	}
	if index >= len(text) {
		return len(text)
	}
	i := index
	for i < len(text) && utf8_continuation(text[i]) {
		i += 1
	}
	return i
}

// truncate_middle 保留长文本的头和尾，中间换成一句说明；完整内容留在磁盘上。
truncate_middle :: proc(text: string, limit: int, full_path: string) -> string {
	if limit <= 0 || len(text) <= limit {
		return text
	}
	half := limit / 2
	head_end := utf8_cut_end(text, half)
	tail_start := utf8_cut_start(text, len(text) - (limit - half))
	note := fmt.aprintf(
		"\n…[{} chars omitted; full output: {}]…\n",
		tail_start - head_end,
		full_path,
	)
	head := text[:head_end]
	tail := text[tail_start:]
	return strings.concatenate({head, note, tail})
}

// warn 把一行提示写到 stderr。写日志失败之类不该让 agent 停下。
warn :: proc(args: ..any) {
	fmt.fprintln(os.stderr, ..args)
}

// user_home 返回 home 目录；拿不到就返回 false。
user_home :: proc() -> (string, bool) {
	home, err := os.user_home_dir(context.temp_allocator)
	if err != nil {
		return "", false
	}
	return home, true
}

// path_exists 报告路径（文件或目录）是否存在。
path_exists :: proc(path: string) -> bool {
	return os.exists(path)
}

// append_text 往文件末尾追加内容，不存在就建。
append_text :: proc(path: string, text: string) -> bool {
	file, open_error := os.open(path, {.Create, .Write, .Append})
	if open_error != nil {
		return false
	}
	defer os.close(file)
	if _, write_error := os.write_string(file, text); write_error != nil {
		return false
	}
	return true
}

// display_path 把路径分隔符统一成 `/`，用于提示词里的 cwd 和 skill 位置。
display_path :: proc(path: string) -> string {
	out, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	return out
}

// escape_xml 转义 XML 文本里的保留字符，用于 <available_skills> 的字段。
escape_xml :: proc(text: string) -> string {
	out := text
	out, _ = strings.replace_all(out, "&", "&amp;", context.temp_allocator)
	out, _ = strings.replace_all(out, "<", "&lt;", context.temp_allocator)
	out, _ = strings.replace_all(out, ">", "&gt;", context.temp_allocator)
	out, _ = strings.replace_all(out, "\"", "&quot;", context.temp_allocator)
	out, _ = strings.replace_all(out, "'", "&apos;", context.temp_allocator)
	return out
}

// round_3 保留三位小数，对应 Python 的 round(x, 3)。
round_3 :: proc(value: f64) -> f64 {
	return f64(i64(value * 1000 + 0.5)) / 1000
}

// zero_pad 把整数补前导零到 width 位，对应 Python 的 f"{n:03d}"。
zero_pad :: proc(value: int, width: int) -> string {
	assert(width > 0 && width <= 24, "zero_pad 的宽度要在 1..24 之间")
	digits := fmt.aprintf("{}", value)
	if len(digits) >= width {
		return strings.clone(string(digits))
	}
	builder := strings.builder_make_len_cap(0, width)
	for _ in 0 ..< width - len(digits) {
		strings.write_byte(&builder, '0')
	}
	strings.write_string(&builder, string(digits))
	return strings.to_string(builder)
}
