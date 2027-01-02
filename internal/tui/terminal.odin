// UTF-8/CJK 宽度计算、ANSI 裁剪与折行、终端尺寸和原始模式输入。
package tui

import "base:runtime"
import "core:encoding/base64"
import "core:os"
import "core:strings"
import "core:terminal"
import "core:unicode/utf8"

Size :: struct {
	row: int,
	col: int,
}

DEFAULT_SIZE :: Size{row = 24, col = 80}

Utf8_Step :: struct {
	cp:    rune,
	len:   int,
	valid: bool,
}

decode_utf8_step :: proc(text: string) -> Utf8_Step {
	if len(text) == 0 {
		return Utf8_Step{cp = 0, len = 0, valid = true}
	}
	b := text[0]
	if b < 0x80 {
		return Utf8_Step{cp = rune(b), len = 1, valid = true}
	}
	need := 0
	switch {
	case b >= 0xc2 && b <= 0xdf:
		need = 2
	case b >= 0xe0 && b <= 0xef:
		need = 3
	case b >= 0xf0 && b <= 0xf4:
		need = 4
	case:
		return Utf8_Step{cp = utf8.RUNE_ERROR, len = 1, valid = false}
	}
	if len(text) < need {
		// 截断的多字节序列：只吃掉已有的续字节。
		n := 1
		for n < len(text) && (text[n] & 0xc0) == 0x80 {
			n += 1
		}
		return Utf8_Step{cp = utf8.RUNE_ERROR, len = n, valid = false}
	}
	for i in 1 ..< need {
		if (text[i] & 0xc0) != 0x80 {
			return Utf8_Step{cp = utf8.RUNE_ERROR, len = i, valid = false}
		}
	}
	cp, size := utf8.decode_rune_in_string(text[:need])
	if cp == utf8.RUNE_ERROR && size != need {
		return Utf8_Step{cp = utf8.RUNE_ERROR, len = need, valid = false}
	}
	return Utf8_Step{cp = cp, len = need, valid = true}
}

codepoint_width :: proc(cp: rune) -> int {
	if cp == 0 {
		return 0
	}
	if (cp >= 0x0300 && cp <= 0x036F) ||
	   (cp >= 0x1AB0 && cp <= 0x1AFF) ||
	   (cp >= 0x1DC0 && cp <= 0x1DFF) ||
	   (cp >= 0x20D0 && cp <= 0x20FF) ||
	   (cp >= 0xFE20 && cp <= 0xFE2F) {
		return 0
	}
	if (cp >= 0x1100 && cp <= 0x115F) ||
	   cp == 0x2329 || cp == 0x232A ||
	   (cp >= 0x2E80 && cp <= 0xA4CF && cp != 0x303F) ||
	   (cp >= 0xAC00 && cp <= 0xD7A3) ||
	   (cp >= 0xF900 && cp <= 0xFAFF) ||
	   (cp >= 0xFE10 && cp <= 0xFE19) ||
	   (cp >= 0xFE30 && cp <= 0xFE6F) ||
	   (cp >= 0xFF00 && cp <= 0xFF60) ||
	   (cp >= 0xFFE0 && cp <= 0xFFE6) ||
	   (cp >= 0x1F300 && cp <= 0x1FAFF) ||
	   (cp >= 0x20000 && cp <= 0x3FFFD) {
		return 2
	}
	return 1
}

utf8_columns :: proc(text: string) -> int {
	cols := 0
	i := 0
	for i < len(text) {
		step := decode_utf8_step(text[i:])
		if step.len == 0 {
			break
		}
		cols += codepoint_width(step.cp)
		i += step.len
	}
	return cols
}

// 跳过从 text[index] == ESC 开始的 CSI/OSC 序列，返回下一个字节下标。
skip_escape_sequence :: proc(text: string, index: int) -> int {
	if index >= len(text) || text[index] != 0x1b {
		return index
	}
	if index + 1 >= len(text) {
		return len(text)
	}
	kind := text[index + 1]
	if kind == '[' {
		j := index + 2
		for j < len(text) && !(text[j] >= 0x40 && text[j] <= 0x7e) {
			j += 1
		}
		return j < len(text) ? j + 1 : len(text)
	}
	if kind == ']' {
		j := index + 2
		for j < len(text) {
			if text[j] == 0x07 {
				return j + 1
			}
			if text[j] == 0x1b && j + 1 < len(text) && text[j + 1] == '\\' {
				return j + 2
			}
			j += 1
		}
		return len(text)
	}
	return index + 2
}

// 忽略 ANSI 序列后的可见列宽。
visible_width :: proc(text: string) -> int {
	cols := 0
	i := 0
	for i < len(text) {
		if text[i] == 0x1b {
			i = skip_escape_sequence(text, i)
			continue
		}
		if text[i] == '\r' || text[i] == '\n' {
			i += 1
			continue
		}
		if text[i] == '\t' {
			cols += 4
			i += 1
			continue
		}
		step := decode_utf8_step(text[i:])
		if step.len == 0 {
			break
		}
		if step.cp >= 0x20 && step.cp != 0x7f {
			cols += codepoint_width(step.cp)
		}
		i += step.len
	}
	return cols
}

strip_ansi :: proc(text: string, allocator := context.allocator) -> string {
	b: strings.Builder
	strings.builder_init_none(&b, allocator)
	i := 0
	for i < len(text) {
		if text[i] == 0x1b {
			i = skip_escape_sequence(text, i)
			continue
		}
		strings.write_byte(&b, text[i])
		i += 1
	}
	return strings.to_string(b)
}

utf8_prefix_max_bytes :: proc(text: string, limit: int) -> string {
	end := min(len(text), limit)
	for end > 0 && end < len(text) && (text[end] & 0xc0) == 0x80 {
		end -= 1
	}
	return text[:end]
}

// 逐行遍历：从 pos 取下一行（不含换行），空串不产生行。
next_line :: proc(text: string, pos: ^int) -> (line: string, ok: bool) {
	if pos^ >= len(text) {
		return "", false
	}
	start := pos^
	if nl := strings.index_byte(text[start:], '\n'); nl >= 0 {
		pos^ = start + nl + 1
		return text[start:start + nl], true
	}
	pos^ = len(text)
	return text[start:], true
}

// 清理非法 UTF-8 和控制字符，保留换行与制表符。
safe_utf8_alloc :: proc(text: string, allocator := context.allocator) -> string {
	b: strings.Builder
	strings.builder_init_none(&b, allocator)
	index := 0
	for index < len(text) {
		step := decode_utf8_step(text[index:])
		if step.len == 0 {
			break
		}
		if !step.valid {
			strings.write_string(&b, "\xef\xbf\xbd")
			index += step.len
			continue
		}
		bytes := text[index : index + step.len]
		index += step.len
		if (step.cp < 0x20 && step.cp != '\n' && step.cp != '\t') || (step.cp >= 0x7f && step.cp <= 0x9f) {
			strings.write_byte(&b, '?')
		} else {
			strings.write_string(&b, bytes)
		}
	}
	return strings.to_string(b)
}

append_sanitized_text :: proc(b: ^strings.Builder, text: string) {
	start := 0
	for i in 0 ..< len(text) {
		byte := text[i]
		if (byte < 0x20 && byte != '\n' && byte != '\t') || byte == 0x7f {
			strings.write_string(b, text[start:i])
			strings.write_byte(b, '?')
			start = i + 1
		}
	}
	strings.write_string(b, text[start:])
}

// 单行明文展示：保留换行并缩进两格，其余控制字符换成 ?。
append_safe_terminal_bytes :: proc(b: ^strings.Builder, text: string) {
	for byte in transmute([]u8)text {
		if byte == '\n' {
			strings.write_string(b, "\n  ")
		} else if (byte < 0x20 && byte != '\t') || byte == 0x7f {
			strings.write_byte(b, '?')
		} else {
			strings.write_byte(b, byte)
		}
	}
}

// 追加单行裁剪预览，返回使用的列数。
append_clipped_text :: proc(b: ^strings.Builder, text: string, max_cols: int) -> int {
	index := 0
	columns := 0
	for index < len(text) && columns < max_cols {
		if text[index] == '\r' || text[index] == '\n' || text[index] == '\t' {
			break
		}
		step := decode_utf8_step(text[index:])
		if step.len == 0 {
			break
		}
		decoded := step.cp
		cp := decoded
		if decoded < 0x20 || (decoded >= 0x7f && decoded <= 0x9f) {
			cp = '?'
		}
		width := codepoint_width(cp)
		if columns + width > max_cols {
			break
		}
		if !step.valid {
			strings.write_string(b, "\xef\xbf\xbd")
		} else if cp == '?' && decoded != '?' {
			strings.write_byte(b, '?')
		} else {
			strings.write_string(b, text[index : index + step.len])
		}
		columns += width
		index += step.len
	}
	return columns
}

// 保留 ANSI 的裁剪：超过 max_cols 时截断并补 ellipsis，返回实际输出的列宽。
append_truncated_ansi :: proc(b: ^strings.Builder, text: string, max_cols: int, ellipsis: string) -> int {
	if max_cols <= 0 {
		return 0
	}
	total := visible_width(text)
	if total <= max_cols {
		columns := 0
		i := 0
		for i < len(text) {
			if text[i] == 0x1b {
				next := skip_escape_sequence(text, i)
				strings.write_string(b, text[i:next])
				i = next
			} else if text[i] == '\r' || text[i] == '\n' {
				break
			} else if text[i] == '\t' {
				strings.write_string(b, "    ")
				columns += 4
				i += 1
			} else if text[i] < 0x20 || text[i] == 0x7f {
				strings.write_byte(b, '?')
				columns += 1
				i += 1
			} else {
				step := decode_utf8_step(text[i:])
				if !step.valid {
					strings.write_string(b, "\xef\xbf\xbd")
					columns += 1
				} else {
					strings.write_string(b, text[i : i + step.len])
					columns += codepoint_width(step.cp)
				}
				i += max(step.len, 1)
			}
		}
		return columns
	}
	ell_cols := visible_width(ellipsis)
	use_ellipsis := ell_cols > 0 && ell_cols <= max_cols
	budget := use_ellipsis ? max_cols - ell_cols : max_cols
	cols := 0
	i := 0
	active_sgr := false
	for i < len(text) {
		if text[i] == 0x1b {
			next := skip_escape_sequence(text, i)
			seq := text[i:next]
			strings.write_string(b, seq)
			if len(seq) >= 3 && seq[1] == '[' && seq[len(seq) - 1] == 'm' {
				active_sgr = !(seq == "\x1b[0m" || seq == "\x1b[m")
			}
			i = next
			continue
		}
		if text[i] == '\r' || text[i] == '\n' {
			break
		}
		if text[i] == '\t' {
			if cols + 4 > budget {
				break
			}
			strings.write_string(b, "    ")
			cols += 4
			i += 1
			continue
		}
		step := decode_utf8_step(text[i:])
		if step.len == 0 {
			break
		}
		decoded := step.cp
		cp := decoded
		if decoded < 0x20 || (decoded >= 0x7f && decoded <= 0x9f) {
			cp = '?'
		}
		w := codepoint_width(cp)
		if cols + w > budget {
			break
		}
		if !step.valid {
			strings.write_string(b, "\xef\xbf\xbd")
		} else if cp == '?' && decoded != '?' {
			strings.write_byte(b, '?')
		} else {
			strings.write_string(b, text[i : i + step.len])
		}
		cols += w
		i += step.len
	}
	for cols < budget {
		strings.write_byte(b, ' ')
		cols += 1
	}
	if use_ellipsis {
		strings.write_string(b, ellipsis)
		cols += ell_cols
	}
	if active_sgr {
		strings.write_string(b, "\x1b[0m")
	}
	return cols
}

wrap_ansi_alloc :: proc(text: string, max_cols_raw: int, allocator := context.allocator) -> string {
	return wrap_ansi(text, max_cols_raw, true, allocator)
}

wrap_ansi_columns_alloc :: proc(text: string, max_cols: int, allocator := context.allocator) -> string {
	return wrap_ansi(text, max_cols, false, allocator)
}

wrap_ansi :: proc(text: string, max_cols_raw: int, word_breaks: bool, allocator: runtime.Allocator) -> string {
	max_cols := max(1, max_cols_raw)
	if visible_width(text) <= max_cols && utf8.valid_string(text) {
		return strings.clone(text, allocator)
	}
	b: strings.Builder
	strings.builder_init_none(&b, allocator)
	active_sgr: strings.Builder
	strings.builder_init_none(&active_sgr, allocator)
	defer strings.builder_destroy(&active_sgr)
	break_sgr: strings.Builder
	strings.builder_init_none(&break_sgr, allocator)
	defer strings.builder_destroy(&break_sgr)

	line_cols := 0
	line_start_out := 0
	break_out_idx := -1
	break_in_idx := -1
	active_link := ""
	break_link := ""

	i := 0
	for i < len(text) {
		if text[i] == 0x1b {
			next := skip_escape_sequence(text, i)
			seq := text[i:next]
			strings.write_string(&b, seq)
			if len(seq) >= 3 && seq[1] == '[' && seq[len(seq) - 1] == 'm' {
				if seq == "\x1b[0m" || seq == "\x1b[m" {
					strings.builder_reset(&active_sgr)
				} else {
					strings.builder_reset(&active_sgr)
					strings.write_string(&active_sgr, seq)
				}
			}
			if _, is_marker, is_open := parse_link_marker(seq); is_marker {
				if is_open {
					active_link = seq
				} else {
					active_link = ""
				}
			}
			i = next
			continue
		}
		if text[i] == '\r' {
			i += 1
			continue
		}
		if text[i] == '\n' {
			if len(active_link) > 0 {
				strings.write_string(&b, LINK_MARKER_CLOSE)
			}
			if len(strings.to_string(active_sgr)) > 0 {
				strings.write_string(&b, "\x1b[0m")
			}
			strings.write_byte(&b, '\n')
			if len(strings.to_string(active_sgr)) > 0 {
				strings.write_string(&b, strings.to_string(active_sgr))
			}
			if len(active_link) > 0 {
				strings.write_string(&b, active_link)
			}
			line_cols = 0
			line_start_out = len(b.buf)
			break_out_idx = -1
			break_in_idx = -1
			break_link = ""
			i += 1
			continue
		}
		utf8_step := decode_utf8_step(text[i:])
		step := max(utf8_step.len, 1)
		decoded := utf8_step.cp
		cp := decoded
		if decoded < 0x20 || (decoded >= 0x7f && decoded <= 0x9f) {
			cp = '?'
		}
		w := 1
		if text[i] == '\t' {
			w = 4
		} else {
			w = codepoint_width(cp)
		}

		if line_cols > 0 && line_cols + w > max_cols {
			if break_out_idx >= 0 {
				if break_out_idx > line_start_out && break_in_idx >= 0 {
					resize(&b.buf, break_out_idx)
					if len(break_link) > 0 {
						strings.write_string(&b, LINK_MARKER_CLOSE)
					}
					if len(strings.to_string(break_sgr)) > 0 {
						strings.write_string(&b, "\x1b[0m")
					}
					strings.write_byte(&b, '\n')
					if len(strings.to_string(break_sgr)) > 0 {
						strings.write_string(&b, strings.to_string(break_sgr))
					}
					if len(break_link) > 0 {
						strings.write_string(&b, break_link)
					}
					strings.builder_reset(&active_sgr)
					strings.write_string(&active_sgr, strings.to_string(break_sgr))
					active_link = break_link
					i = break_in_idx
					line_cols = 0
					line_start_out = len(b.buf)
					break_out_idx = -1
					break_in_idx = -1
					break_link = ""
					continue
				}
			}
			if len(active_link) > 0 {
				strings.write_string(&b, LINK_MARKER_CLOSE)
			}
			if len(strings.to_string(active_sgr)) > 0 {
				strings.write_string(&b, "\x1b[0m")
			}
			strings.write_byte(&b, '\n')
			if len(strings.to_string(active_sgr)) > 0 {
				strings.write_string(&b, strings.to_string(active_sgr))
			}
			if len(active_link) > 0 {
				strings.write_string(&b, active_link)
			}
			line_cols = 0
			line_start_out = len(b.buf)
			break_out_idx = -1
			break_in_idx = -1
			break_link = ""
			continue
		}

		if word_breaks && text[i] == ' ' && step == 1 {
			break_out_idx = len(b.buf)
			break_in_idx = i + 1
			strings.builder_reset(&break_sgr)
			strings.write_string(&break_sgr, strings.to_string(active_sgr))
			break_link = active_link
		}

		if text[i] == '\t' {
			strings.write_string(&b, "    ")
		} else if !utf8_step.valid {
			strings.write_string(&b, "\xef\xbf\xbd")
		} else if cp == '?' && decoded != '?' {
			strings.write_byte(&b, '?')
		} else {
			strings.write_string(&b, text[i : i + step])
		}
		line_cols += w
		i += step
	}
	return strings.to_string(b)
}

advance_by_columns :: proc(line: string, target_cols: int) -> int {
	cols := 0
	i := 0
	for i < len(line) && cols < target_cols {
		step := decode_utf8_step(line[i:])
		if step.len == 0 {
			break
		}
		w := codepoint_width(step.cp)
		if cols + w > target_cols {
			break
		}
		cols += w
		i += step.len
	}
	return i
}

// --- 终端尺寸与输出 ---

term_size :: proc() -> Size {
	width, height, ok := terminal.get_terminal_size()
	if !ok || width <= 0 || height <= 0 {
		return DEFAULT_SIZE
	}
	return Size{row = height, col = width}
}

write_all :: proc(file: ^os.File, data: []u8) -> bool {
	written := 0
	for written < len(data) {
		n, err := os.write(file, data[written:])
		if err != nil || n <= 0 {
			return false
		}
		written += n
	}
	return true
}

write_stdout :: proc(data: string) -> bool {
	return write_all(os.stdout, transmute([]u8)data)
}

// 通过 OSC 52 把文本送到终端剪贴板，限制在 100 KiB 以内。
write_osc52_clipboard :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > 100 * 1024 {
		return false
	}
	encoded, encode_err := base64.encode(transmute([]u8)text, allocator = context.temp_allocator)
	if encode_err != nil {
		return false
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(encoded) + 16, context.temp_allocator)
	strings.write_string(&b, "\x1b]52;c;")
	strings.write_string(&b, encoded)
	strings.write_byte(&b, 0x07)
	return write_stdout(strings.to_string(b))
}

