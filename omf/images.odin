// 消息里的图片：消息中点名的本地图片文件（拖进终端的、带引号的、手打的）会变成 input_image part。
//
// 图片以 data: URL 内联，part 留在 transcript.json 里，所以模型也能自己加一张：
// 编辑 transcript，把 {"type":"input_image","image_url":"data:image/png;base64,…","detail":"auto"}
// 放进某条 user message 的 content。MIME 按字节嗅探：真的不是图片的文件会被整条请求拒掉。
package omf

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:path/filepath"
import "core:strings"

// Found_Image 是一张读成功、可以直接放进消息的图片。
@(private)
Found_Image :: struct {
	path: string,
	part: json.Value,
}

// Candidate 是消息里看起来像图片路径的一段文字。
@(private)
Candidate :: struct {
	raw:           string,
	shell_escaped: bool,
}

@(private)
IMAGE_EXTENSIONS := [?]string{".png", ".jpeg", ".jpg", ".gif", ".webp"}

@(private)
CH_SPACE    :: ' '
@(private)
CH_TAB      :: 9
@(private)
CH_NEWLINE  :: 10
@(private)
CH_RETURN   :: 13
@(private)
CH_VTAB     :: 11
@(private)
CH_FORMFEED :: 12
@(private)
CH_BACKSLASH :: 92 // '\'

// NARROW_NO_BREAK_SPACE 与 NARROW_NB_SPACE 是 macOS 截图名里出现的两种窄空格（U+00A0、U+202F）。
// 写成字节数组是为了不在源码里放不可见字符。
@(private)
NARROW_NO_BREAK_SPACE := [2]u8{0xc2, 0xa0}
@(private)
NARROW_NB_SPACE       := [3]u8{0xe2, 0x80, 0xaf}

@(private)
is_space_char :: proc(ch: u8) -> bool {
	switch ch {
	case CH_SPACE, CH_TAB, CH_NEWLINE, CH_RETURN, CH_VTAB, CH_FORMFEED:
		return true
	}
	return false
}

// narrow_space_length 报告这个位置是不是窄空格，返回字节数，不是就返回 0。
// 它们不是 shell 会切分的那种空格，所以算在路径里。
@(private)
narrow_space_length :: proc(text: string, index: int) -> int {
	if index + len(NARROW_NO_BREAK_SPACE) <= len(text) {
		matched := true
		for byte_value, i in NARROW_NO_BREAK_SPACE {
			if text[index + i] != byte_value {
				matched = false
				break
			}
		}
		if matched {
			return len(NARROW_NO_BREAK_SPACE)
		}
	}
	if index + len(NARROW_NB_SPACE) <= len(text) {
		matched := true
		for byte_value, i in NARROW_NB_SPACE {
			if text[index + i] != byte_value {
				matched = false
				break
			}
		}
		if matched {
			return len(NARROW_NB_SPACE)
		}
	}
	return 0
}

@(private)
is_terminator :: proc(ch: u8) -> bool {
	switch ch {
	case ',', '.', ';', ':', ')', '!', '?':
		return true
	}
	return is_space_char(ch)
}

// image_extension_at_end 报告这段文字是否以图片扩展名结尾（大小写不敏感）。
@(private)
image_extension_at_end :: proc(text: string) -> bool {
	for extension in IMAGE_EXTENSIONS {
		if len(text) <= len(extension) {
			continue
		}
		if strings.equal_fold(text[len(text) - len(extension):], extension) {
			return true
		}
	}
	return false
}

// longest_image_prefix 在无引号的词里找出正则会匹配到的那个前缀：
// 最靠右的一个"以图片扩展名结尾、后面紧跟结束符或文本末尾"的前缀。
// 调用方已经确认过词后面是结束符或文本末尾。
@(private)
longest_image_prefix :: proc(token: string) -> string {
	if image_extension_at_end(token) {
		return token
	}
	// 从右往左找结束符：贪婪匹配会回溯到最右边那个可行位置。
	for index := len(token) - 1; index > 0; index -= 1 {
		if !is_terminator(token[index]) {
			continue
		}
		head := token[:index]
		if image_extension_at_end(head) {
			return head
		}
	}
	return ""
}

// collect_candidates 扫出消息里所有可能是图片路径的片段。
@(private)
collect_candidates :: proc(text: string) -> [dynamic]Candidate {
	candidates := make([dynamic]Candidate, 0, 2)
	index := 0
	for index < len(text) {
		ch := text[index]
		if ch == '\'' || ch == '"' {
			// 引号里：到下一个同样的引号为止。
			end := index + 1
			for end < len(text) && text[end] != ch {
				end += 1
			}
			if end < len(text) {
				if end > index + 1 {
					content := text[index + 1:end]
					if image_extension_at_end(content) {
						append(&candidates, Candidate{raw = content, shell_escaped = false})
					}
				}
				index = end + 1
				continue
			}
			index += 1
			continue
		}
		if is_space_char(ch) {
			index += 1
			continue
		}
		start := index
		for index < len(text) {
			current := text[index]
			if current == CH_BACKSLASH && index + 1 < len(text) {
				index += 2
				continue
			}
			if current == '\'' || current == '"' {
				break
			}
			if is_space_char(current) {
				break
			}
			if width := narrow_space_length(text, index); width > 0 {
				index += width
				continue
			}
			index += 1
		}
		token := text[start:index]
		at_text_end := index == len(text)
		followed_by_terminator := at_text_end || is_terminator(text[index])
		if !followed_by_terminator {
			continue
		}
		prefix := longest_image_prefix(token)
		if len(prefix) > 0 {
			append(&candidates, Candidate{raw = prefix, shell_escaped = true})
		}
	}
	return candidates
}

// expand_tilde 把开头的 ~ 换成 home 目录。
@(private)
expand_tilde :: proc(raw: string) -> string {
	if !strings.has_prefix(raw, "~") {
		return raw
	}
	home, ok := user_home()
	if !ok {
		return raw
	}
	return strings.concatenate({home, raw[1:]})
}

// swap_space_before_ampm 把 "…AM.png" 前面那个空格换成窄空格（或反过来）：
// 手打或复制来的 "… 11.27.37 AM.png" 也要能找到 macOS 写下的文件。
@(private)
swap_space_before_ampm :: proc(path: string, to_narrow: bool) -> (string, bool) {
	index := 0
	for index < len(path) {
		width := 0
		if path[index] == CH_SPACE {
			width = 1
		} else {
			width = narrow_space_length(path, index)
		}
		if width == 0 {
			index += 1
			continue
		}
		rest := path[index + width:]
		is_ampm := strings.has_prefix(rest, "AM.") || strings.has_prefix(rest, "PM.")
		if is_ampm && is_word_tail(rest[3:]) {
			replacement := " "
			if to_narrow {
				replacement = string(NARROW_NB_SPACE[:])
			}
			return strings.concatenate({path[:index], replacement, rest}), true
		}
		index += width
	}
	return path, false
}

// is_word_tail 报告剩下的部分是否都是正则里 \w 能吃的字符。
@(private)
is_word_tail :: proc(text: string) -> bool {
	if len(text) == 0 {
		return false
	}
	for ch in text {
		is_word := ch == '_' || (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z') ||
			(ch >= 'A' && ch <= 'Z') || ch >= 0x80
		if !is_word {
			return false
		}
	}
	return true
}

// unescape_all 去掉所有反斜杠转义（"a\ b.png" -> "a b.png"）。
@(private)
unescape_all :: proc(raw: string) -> string {
	builder := strings.builder_make_len_cap(0, len(raw))
	index := 0
	for index < len(raw) {
		if raw[index] == CH_BACKSLASH && index + 1 < len(raw) {
			strings.write_byte(&builder, raw[index + 1])
			index += 2
			continue
		}
		strings.write_byte(&builder, raw[index])
		index += 1
	}
	return strings.to_string(builder)
}

// unescape_spaces 只去掉空格前的反斜杠：Windows 路径里的反斜杠是分隔符，得留着。
@(private)
unescape_spaces :: proc(raw: string) -> string {
	builder := strings.builder_make_len_cap(0, len(raw))
	index := 0
	for index < len(raw) {
		if raw[index] == CH_BACKSLASH && index + 1 < len(raw) && raw[index + 1] == CH_SPACE {
			strings.write_byte(&builder, CH_SPACE)
			index += 2
			continue
		}
		strings.write_byte(&builder, raw[index])
		index += 1
	}
	return strings.to_string(builder)
}

// existing_path 把一个候选片段落到真实文件上，找不到就返回 false。
@(private)
existing_path :: proc(raw: string, working_dir: string) -> (string, bool) {
	path := expand_tilde(raw)
	if !filepath.is_abs(path) {
		path = join_path(working_dir, path)
	}
	if file_exists(path) {
		return path, true
	}
	if other, swapped := swap_space_before_ampm(path, true); swapped && file_exists(other) {
		return other, true
	}
	if other, swapped := swap_space_before_ampm(path, false); swapped && file_exists(other) {
		return other, true
	}
	return "", false
}

// image_file 解析一个候选片段；反斜杠可能既是转义又是 Windows 分隔符，所以两种读法都试。
@(private)
image_file :: proc(candidate: Candidate, working_dir: string) -> (string, bool) {
	if path, ok := existing_path(candidate.raw, working_dir); ok {
		return path, true
	}
	if !candidate.shell_escaped {
		return "", false
	}
	for unescaped in ([?]string{unescape_all(candidate.raw), unescape_spaces(candidate.raw)}) {
		if unescaped == candidate.raw {
			continue
		}
		if path, ok := existing_path(unescaped, working_dir); ok {
			return path, true
		}
	}
	return "", false
}

// image_mime 按开头几个字节判断图片类型；不是这四种就返回空串。
@(private)
image_mime :: proc(data: []byte) -> string {
	if len(data) >= 12 && string(data[0:4]) == "RIFF" && string(data[8:12]) == "WEBP" {
		return "image/webp"
	}
	png_signature := [?]u8{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a}
	if len(data) >= len(png_signature) {
		matched := true
		for byte_value, i in png_signature {
			if data[i] != byte_value {
				matched = false
				break
			}
		}
		if matched {
			return "image/png"
		}
	}
	if len(data) >= 3 && data[0] == 0xff && data[1] == 0xd8 && data[2] == 0xff {
		return "image/jpeg"
	}
	if len(data) >= 6 && (string(data[:6]) == "GIF87a" || string(data[:6]) == "GIF89a") {
		return "image/gif"
	}
	return ""
}

// image_part 把图片字节做成 input_image part；不是图片时返回 false。
@(private)
image_part :: proc(data: []byte) -> (json.Value, bool) {
	mime := image_mime(data)
	if mime == "" {
		return nil, false
	}
	encoded, encode_error := base64.encode(data, allocator = context.allocator)
	if encode_error != nil {
		return nil, false
	}
	part := new_object(3)
	part["type"] = json.String("input_image")
	part["image_url"] = json.String(strings.concatenate({"data:", mime, ";base64,", encoded}))
	part["detail"] = json.String("auto")
	return object_value(part), true
}

// find_images 找出消息里点名的图片。返回读成功的图片，以及每一张没能附上的原因。
@(private)
find_images :: proc(
	text: string,
	working_dir: string,
	max_bytes: int,
) -> (
	found: []Found_Image,
	problems: []string,
) {
	images := make([dynamic]Found_Image, 0, 2)
	notes := make([dynamic]string, 0, 2)
	seen := make(map[string]bool, 4)
	for candidate in collect_candidates(text) {
		path, ok := image_file(candidate, working_dir)
		if !ok || seen[path] {
			continue
		}
		seen[path] = true
		if size, size_ok := file_size(path); size_ok && size > i64(max_bytes) {
			append(&notes, fmt.aprintf("{} was not attached (too large)", path))
			continue
		}
		data, read_ok := read_bytes(path)
		if !read_ok {
			append(&notes, fmt.aprintf("{} was not attached (cannot be read)", path))
			continue
		}
		if len(data) > max_bytes {
			append(&notes, fmt.aprintf("{} was not attached (too large)", path))
			continue
		}
		part, is_image := image_part(data)
		if !is_image {
			append(&notes, fmt.aprintf("{} was not attached (not a valid image)", path))
			continue
		}
		append(&images, Found_Image{path = path, part = part})
	}
	return images[:], notes[:]
}
