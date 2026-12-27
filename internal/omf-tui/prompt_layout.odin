// 全屏输入区的可视行布局；绘制和鼠标命中测试共用同一套单元格宽度。
package omf_tui

import "base:runtime"
import "core:strings"

prompt_prefix_width :: proc(width: int) -> int {
	return width >= 3 ? 2 : 0
}

Prompt_Cell :: struct {
	len:         int,
	width:       int,
	replacement: bool,
}

prompt_cell_read :: proc(text: string, available: int) -> Prompt_Cell {
	if len(text) == 0 {
		return Prompt_Cell{}
	}
	step := decode_utf8_step(text)
	cp := step.cp
	if !step.valid {
		// 与 zpi 一致：按首个字节的长度前进，但显示为替换字符。
		n := max(step.len, 1)
		if text[0] == '\t' {
			return Prompt_Cell{len = 1, width = min(4, available), replacement = false}
		}
		return Prompt_Cell{len = n, width = min(1, available), replacement = true}
	}
	if cp == '\t' {
		return Prompt_Cell{len = 1, width = min(4, available), replacement = false}
	}
	width := codepoint_width(cp)
	if cp < 0x20 || (cp >= 0x7f && cp <= 0x9f) || width > available {
		return Prompt_Cell{len = step.len, width = min(1, available), replacement = true}
	}
	return Prompt_Cell{len = step.len, width = width, replacement = false}
}

Prompt_Row :: struct {
	start: int,
	end:   int,
}

prompt_row_offset_at :: proc(row: Prompt_Row, text: string, width: int, col: int) -> int {
	prefix := prompt_prefix_width(width)
	if col < prefix {
		return row.start
	}
	cell_col := prefix
	offset := row.start
	for offset < row.end {
		cell := prompt_cell_read(text[offset:row.end], width - prefix)
		if col < cell_col + cell.width {
			return offset
		}
		cell_col += cell.width
		offset += cell.len
	}
	return row.end
}

prompt_row_cursor_col :: proc(row: Prompt_Row, text: string, width: int, cursor: int) -> int {
	prefix := prompt_prefix_width(width)
	col := prefix
	offset := row.start
	for offset < cursor && offset < row.end {
		cell := prompt_cell_read(text[offset:row.end], width - prefix)
		col += cell.width
		offset += cell.len
	}
	return col
}

prompt_row_append_text :: proc(out: ^strings.Builder, row: Prompt_Row, text: string, width: int) {
	prompt_row_append_text_selected(out, row, text, width, 0, 0, false)
}

prompt_row_append_text_selected :: proc(
	out: ^strings.Builder,
	row: Prompt_Row,
	text: string,
	width: int,
	sel_start: int,
	sel_end: int,
	use_sgr: bool,
) {
	available := width - prompt_prefix_width(width)
	if available <= 0 {
		return
	}
	has_sel := use_sgr && sel_end > sel_start
	in_sel := false
	offset := row.start
	for offset < row.end {
		want_sel := has_sel && offset >= sel_start && offset < sel_end
		if want_sel != in_sel {
			strings.write_string(out, want_sel ? "\x1b[7m" : "\x1b[27m")
			in_sel = want_sel
		}
		cell := prompt_cell_read(text[offset:row.end], available)
		if cell.replacement {
			strings.write_byte(out, '?')
		} else if text[offset] == '\t' {
			for _ in 0 ..< cell.width {
				strings.write_byte(out, ' ')
			}
		} else {
			strings.write_string(out, text[offset : offset + cell.len])
		}
		offset += max(cell.len, 1)
	}
	if in_sel {
		strings.write_string(out, "\x1b[27m")
	}
}

Prompt_Layout :: struct {
	rows:       [dynamic]Prompt_Row,
	cursor_row: int,
	cursor_col: int,
}

prompt_layout_destroy :: proc(layout: ^Prompt_Layout) {
	delete(layout.rows)
	layout.rows = nil
}

prompt_layout_build :: proc(allocator: runtime.Allocator, text: string, cursor: int, width: int) -> Prompt_Layout {
	layout: Prompt_Layout
	layout.rows = make([dynamic]Prompt_Row, 0, 4, allocator)
	available := width - prompt_prefix_width(width)
	start := 0
	offset := 0
	used := 0
	for offset < len(text) {
		if text[offset] == '\n' {
			append(&layout.rows, Prompt_Row{start = start, end = offset})
			offset += 1
			start = offset
			used = 0
			continue
		}
		cell := prompt_cell_read(text[offset:], available)
		if used + cell.width > available {
			append(&layout.rows, Prompt_Row{start = start, end = offset})
			start = offset
			used = 0
		}
		used += cell.width
		offset += max(cell.len, 1)
	}
	append(&layout.rows, Prompt_Row{start = start, end = len(text)})
	// 软折行边界属于续行；硬换行占两个可视行之间的一个字节。
	for row, index in layout.rows {
		if row.start > cursor {
			break
		}
		layout.cursor_row = index
	}
	layout.cursor_col = prompt_row_cursor_col(layout.rows[layout.cursor_row], text, width, cursor)
	return layout
}

prompt_layout_first_visible :: proc(layout: Prompt_Layout, previous: int, count: int) -> int {
	lo := layout.cursor_row - (count - 1 > 0 ? count - 1 : 0)
	hi := min(layout.cursor_row, max(len(layout.rows) - count, 0))
	if previous < lo {
		return lo
	}
	if previous > hi {
		return hi
	}
	return previous
}

Prompt_Frame :: struct {
	rows:          [dynamic]Prompt_Row,
	text:          [dynamic]u8,
	screen_row:    int,
	first_visible: int,
}

prompt_frame_init :: proc(frame: ^Prompt_Frame, allocator: runtime.Allocator) {
	frame.rows = make([dynamic]Prompt_Row, 0, 4, allocator)
	frame.text = make([dynamic]u8, 0, 64, allocator)
}

prompt_frame_clear :: proc(frame: ^Prompt_Frame) {
	clear(&frame.rows)
	clear(&frame.text)
	frame.screen_row = 0
	frame.first_visible = 0
}

prompt_frame_destroy :: proc(frame: ^Prompt_Frame) {
	delete(frame.rows)
	delete(frame.text)
	frame.rows = nil
	frame.text = nil
}

prompt_frame_row_at :: proc(frame: ^Prompt_Frame, screen_row: int) -> (row: Prompt_Row, ok: bool) {
	if screen_row < frame.screen_row {
		return row, false
	}
	index := screen_row - frame.screen_row
	if index >= len(frame.rows) {
		return row, false
	}
	return frame.rows[index], true
}
