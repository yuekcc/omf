// 通用小工具：时间、格式化、文件读写、UTF-8 修补。
//
// 内存约定：整个进程的生命周期很短，且 transcript 本来就要一直留在内存里，所以这里
// 一律用默认分配器（堆）分配、不逐个释放。每个进程退出时由操作系统回收。
package omf

import "core:crypto/hash"
import "core:crypto/sha3"
import "core:encoding/hex"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

// now_unix 返回 Unix 时间，单位秒。
@(private)
now_unix :: proc "contextless" () -> f64 {
	return f64(time.time_to_unix_nano(time.now())) / 1e9
}

// Local_Time 是本地时区的日期时间字段。
@(private)
Local_Time :: struct {
	year:   int,
	month:  int,
	day:    int,
	hour:   int,
	minute: int,
	second: int,
}

// local_stamp 按本地时区格式化时间。用平台上的线程安全接口，ACP 的工作线程也会调用它。
// layout 只认 %Y %m %d %H %M %S 和 %%，其余字符原样输出。
@(private)
local_stamp :: proc(layout: string, at_unix: f64) -> string {
	local, ok := local_time(at_unix)
	if !ok {
		return ""
	}
	builder := strings.builder_make()
	for i := 0; i < len(layout); i += 1 {
		if layout[i] != '%' || i + 1 >= len(layout) {
			strings.write_byte(&builder, layout[i])
			continue
		}
		i += 1
		switch layout[i] {
		case 'Y':
			fmt.sbprintf(&builder, "{:04d}", local.year)
		case 'm':
			fmt.sbprintf(&builder, "{:02d}", local.month)
		case 'd':
			fmt.sbprintf(&builder, "{:02d}", local.day)
		case 'H':
			fmt.sbprintf(&builder, "{:02d}", local.hour)
		case 'M':
			fmt.sbprintf(&builder, "{:02d}", local.minute)
		case 'S':
			fmt.sbprintf(&builder, "{:02d}", local.second)
		case '%':
			strings.write_byte(&builder, '%')
		case:
			strings.write_byte(&builder, layout[i])
		}
	}
	return strings.to_string(builder)
}

// format_commas 给整数加千位分隔符：1234567 -> "1,234,567"。
@(private)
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
		return digits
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

// round_1 保留一位小数。
@(private)
round_1 :: proc(value: f64) -> f64 {
	return f64(i64(value * 10 + 0.5)) / 10
}

// is_permission_error 报告错误是不是另一个进程短暂占用文件造成的。
// 只有 Windows 会出现这种情况：杀毒软件或编辑器打开着文件时，读写会被拒绝。
@(private)
is_permission_error :: proc(err: os.Error) -> bool {
	when ODIN_OS == .Windows {
		#partial switch e in err {
		case io.Error:
			return e == .Permission_Denied
		}
	}
	return false
}

// read_bytes 读整个文件；失败时返回 false，不返回部分内容。
// Windows 上被短暂占用时稍等再试，不把一次拒绝当成文件不存在或损坏。
@(private)
read_bytes :: proc(path: string) -> ([]byte, bool) {
	when ODIN_OS == .Windows {
		for attempt in 0 ..< 40 {
			data, err := os.read_entire_file(path, context.allocator)
			if err == nil {
				return data, true
			}
			if !is_permission_error(err) {
				return nil, false
			}
			time.sleep(5 * time.Millisecond if attempt < 20 else 20 * time.Millisecond)
		}
		return nil, false
	} else {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			return nil, false
		}
		return data, true
	}
}

// read_text 读整个文件，把非法 UTF-8 换成替换字符：工具输出常常不是合法 UTF-8，
// 而 transcript 必须能编码成合法 JSON 发出去。
@(private)
read_text :: proc(path: string) -> (string, bool) {
	data, ok := read_bytes(path)
	if !ok {
		return "", false
	}
	return repair_utf8(string(data)), true
}

// repair_utf8 把非法 UTF-8 字节换成 U+FFFD。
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
// Windows 上目标文件被另一个进程短暂打开时改名会失败，稍等再试。
@(private)
write_bytes_atomic :: proc(path: string, data: []byte) -> bool {
	tmp := strings.concatenate({path, ".tmp"})
	if err := os.write_entire_file(tmp, data); err != nil {
		return false
	}
	when ODIN_OS == .Windows {
		for _ in 0 ..< 40 {
			err := os.rename(tmp, path)
			if err == nil {
				return true
			}
			if !is_permission_error(err) {
				break
			}
			time.sleep(25 * time.Millisecond)
		}
		os.remove(tmp)
		return false
	} else {
		if err := os.rename(tmp, path); err != nil {
			os.remove(tmp)
			return false
		}
		return true
	}
}

// write_suffix_once 从 offset 处写入 data，并把文件截到新长度。
@(private)
write_suffix_once :: proc(path: string, offset: i64, data: []byte) -> (bool, os.Error) {
	file, open_error := os.open(path, {.Write})
	if open_error != nil {
		return false, open_error
	}
	defer os.close(file)
	if _, seek_error := os.seek(file, offset, .Start); seek_error != nil {
		return false, seek_error
	}
	written := 0
	for written < len(data) {
		count, write_error := os.write(file, data[written:])
		if write_error != nil {
			return false, write_error
		}
		written += count
	}
	if truncate_error := os.truncate(file, offset + i64(len(data))); truncate_error != nil {
		return false, truncate_error
	}
	return true, nil
}

// write_suffix_at 覆盖文件 offset 之后的内容并截断；Windows 上被占用时重试。
@(private)
write_suffix_at :: proc(path: string, offset: i64, data: []byte) -> bool {
	when ODIN_OS == .Windows {
		for attempt in 0 ..< 40 {
			ok, err := write_suffix_once(path, offset, data)
			if ok {
				return true
			}
			if !is_permission_error(err) {
				return false
			}
			time.sleep(5 * time.Millisecond if attempt < 20 else 20 * time.Millisecond)
		}
		return false
	}
	ok, _ := write_suffix_once(path, offset, data)
	return ok
}

// write_text 覆盖写一个文件。
@(private)
write_text :: proc(path: string, text: string) -> bool {
	return os.write_entire_file(path, transmute([]byte)text) == nil
}

// make_dirs 建目录，已存在也算成功。
@(private)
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
@(private)
file_size :: proc(path: string) -> (i64, bool) {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil {
		return 0, false
	}
	return info.size, true
}

// file_stat 返回文件字节数和修改时间；用来判断文件是否被别的进程改过。
@(private)
file_stat :: proc(path: string) -> (size: i64, mtime_ns: i64, ok: bool) {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil {
		return 0, 0, false
	}
	return info.size, time.to_unix_nanoseconds(info.modification_time), true
}

// join_path 拼接路径片段。
@(private)
join_path :: proc(parts: ..string) -> string {
	return filepath.join(parts, context.temp_allocator) or_else ""
}

// absolute_path 返回绝对路径；失败时原样返回。
@(private)
absolute_path :: proc(path: string) -> string {
	abs, err := filepath.abs(path, context.temp_allocator)
	if err != nil {
		return path
	}
	return abs
}

// sha3_hex 返回内容的 SHA3-256 十六进制摘要，用来判断 transcript 有没有被改过。
@(private)
sha3_hex :: proc(data: string) -> string {
	ctx: sha3.Context
	sha3.init_256(&ctx)
	sha3.update(&ctx, transmute([]byte)data)
	return sha3_digest_hex(&ctx)
}

// sha3_digest_hex 从 SHA3 上下文取出摘要，不改变上下文状态。
@(private)
sha3_digest_hex :: proc(ctx: ^sha3.Context) -> string {
	return sha3_digest_with_hex(ctx, "")
}

// sha3_digest_with_hex 在上下文已有内容后面接上 suffix，再取出摘要，不改变原上下文。
@(private)
sha3_digest_with_hex :: proc(ctx: ^sha3.Context, suffix: string) -> string {
	copy: sha3.Context
	sha3.clone(&copy, ctx)
	if len(suffix) > 0 {
		sha3.update(&copy, transmute([]byte)suffix)
	}
	digest: [sha3.DIGEST_SIZE_256]byte
	sha3.final(&copy, digest[:])
	encoded, err := hex.encode(digest[:], context.allocator)
	if err != nil {
		return ""
	}
	return string(encoded)
}

// sha256_hex 只用于识别旧版本 meta.json 里保存的 SHA-256 摘要。
@(private)
sha256_hex :: proc(data: string) -> string {
	digest := hash.hash_string(.SHA256, data, context.temp_allocator)
	encoded, err := hex.encode(digest, context.allocator)
	if err != nil {
		return ""
	}
	return string(encoded)
}

// is_blank 报告字符串是否只有空白。
@(private)
is_blank :: proc(text: string) -> bool {
	return len(strings.trim_space(text)) == 0
}

// equal_path 比较两个已经规范化的路径，大小写规则跟随平台。
@(private)
equal_path :: proc(a, b: string) -> bool {
	when ODIN_OS == .Windows {
		return strings.equal_fold(a, b)
	}
	return a == b
}

// utf8_continuation 报告这个字节是不是 UTF-8 字符的续字节（10xxxxxx）。
@(private)
utf8_continuation :: proc(b: byte) -> bool {
	return b & 0xc0 == 0x80
}

// utf8_cut_end 把结尾切点收回到字符开头：不会把一个 UTF-8 字符切成两半。
@(private)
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
@(private)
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
@(private)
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
@(private)
user_home :: proc() -> (string, bool) {
	home, err := os.user_home_dir(context.temp_allocator)
	if err != nil {
		return "", false
	}
	return home, true
}

// append_text 往文件末尾追加内容，不存在就建。
@(private)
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

// git_root 从 cwd 向上找仓库根（有 .git 的那一级，worktree 的 .git 文件也算）。
@(private)
git_root :: proc(cwd: string) -> (string, bool) {
	dir := absolute_path(cwd)
	for {
		if os.exists(join_path(dir, ".git")) {
			return dir, true
		}
		parent := filepath.dir(dir)
		if equal_path(parent, dir) {
			break
		}
		dir = parent
	}
	return "", false
}

// display_path 把路径分隔符统一成 `/`，用于提示词里的 cwd 和 skill 位置。
@(private)
display_path :: proc(path: string) -> string {
	out, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	return out
}

// escape_xml 转义 XML 文本里的保留字符，用于 <available_skills> 的字段。
@(private)
escape_xml :: proc(text: string) -> string {
	out := text
	out, _ = strings.replace_all(out, "&", "&amp;", context.temp_allocator)
	out, _ = strings.replace_all(out, "<", "&lt;", context.temp_allocator)
	out, _ = strings.replace_all(out, ">", "&gt;", context.temp_allocator)
	out, _ = strings.replace_all(out, "\"", "&quot;", context.temp_allocator)
	out, _ = strings.replace_all(out, "'", "&apos;", context.temp_allocator)
	return out
}

// round_3 保留三位小数。
@(private)
round_3 :: proc(value: f64) -> f64 {
	return f64(i64(value * 1000 + 0.5)) / 1000
}

// zero_pad 把整数补前导零到 width 位。
@(private)
zero_pad :: proc(value: int, width: int) -> string {
	assert(width > 0 && width <= 24, "zero_pad 的宽度要在 1..24 之间")
	digits := fmt.aprintf("{}", value)
	if len(digits) >= width {
		return digits
	}
	builder := strings.builder_make_len_cap(0, width)
	for _ in 0 ..< width - len(digits) {
		strings.write_byte(&builder, '0')
	}
	strings.write_string(&builder, string(digits))
	return strings.to_string(builder)
}
