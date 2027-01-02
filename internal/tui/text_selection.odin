// 全屏文本选择的单元格范围、反色高亮与剪贴板提取。
package tui

import "base:runtime"
import "core:strings"

Selection_Point :: struct {
	row: int,
	col: int,
}

Selection_Row :: struct {
	id:            Maybe(int),
	visual:        int,
	wrap_from_end: int,
	prefix:        int,
	width:         int,
	selectable:    bool,
	link_first:    int,
	link_count:    int,
	fingerprint:   u64,
}

Selection_Columns :: struct {
	start: int,
	end:   int,
}

Selection_Gesture :: struct {
	anchor:         Selection_Point,
	focus:          Selection_Point,
	selectable:     bool,
	moved:          bool,
	anchor_visual:  int,
	next_scroll_ms: i64,
	scrolling:      bool,
}

Selection_Range :: struct {
	first: Selection_Point,
	last:  Selection_Point,
}

selection_range_init :: proc(anchor, focus: Selection_Point) -> (r: Selection_Range, ok: bool) {
	if anchor == focus {
		return r, false
	}
	if anchor.row < focus.row || (anchor.row == focus.row && anchor.col < focus.col) {
		return Selection_Range{first = anchor, last = focus}, true
	}
	return Selection_Range{first = focus, last = anchor}, true
}

selection_range_columns :: proc(r: Selection_Range, row: int, hit: Selection_Row) -> (cols: Selection_Columns, ok: bool) {
	if !hit.selectable || row < r.first.row || row > r.last.row {
		return cols, false
	}
	start := row == r.first.row ? max(r.first.col - 1, hit.prefix) : hit.prefix
	end := row == r.last.row ? min(r.last.col, hit.width) : hit.width
	if start < end {
		return Selection_Columns{start = start, end = end}, true
	}
	return cols, false
}

selection_gesture_visual_range :: proc(g: Selection_Gesture, hits: []Maybe(Selection_Row)) -> (r: Selection_Range, ok: bool) {
	if !g.selectable || g.anchor_visual == 0 {
		return r, false
	}
	focus: Selection_Point
	has_focus := false
	for maybe_hit, index in hits {
		row := index + 1
		hit, has_hit := maybe_hit.?
		if !has_hit {
			continue
		}
		focus = Selection_Point{
			row = hit.visual,
			col = g.focus.row < row ? 1 : (g.focus.row > row ? hit.width + 1 : g.focus.col),
		}
		has_focus = true
		if row >= g.focus.row {
			break
		}
	}
	if !has_focus {
		return r, false
	}
	return selection_range_init(Selection_Point{row = g.anchor_visual, col = g.anchor.col}, focus)
}

selection_gesture_move :: proc(g: ^Selection_Gesture, focus: Selection_Point) {
	g.moved = g.moved || g.anchor != focus
	g.focus = focus
}

selection_gesture_same_rows :: proc(previous, current: []Maybe(Selection_Row)) -> bool {
	if len(previous) != len(current) {
		return false
	}
	for i in 0 ..< len(previous) {
		a, a_ok := previous[i].?
		b, b_ok := current[i].?
		if !a_ok || !b_ok {
			if a_ok != b_ok {
				return false
			}
			continue
		}
		if a.id != b.id || a.wrap_from_end != b.wrap_from_end || a.prefix != b.prefix ||
		   a.width != b.width || a.selectable != b.selectable || a.fingerprint != b.fingerprint {
			return false
		}
	}
	return true
}

Selection_Chunk :: struct {
	bytes:    string,
	start:    int,
	end:      int,
	is_escape: bool,
}

selection_cells_next :: proc(text: string, offset: ^int, col: ^int, glyph_start: ^int) -> (chunk: Selection_Chunk, ok: bool) {
	if offset^ >= len(text) {
		return chunk, false
	}
	start := offset^
	if text[start] == 0x1b {
		offset^ = skip_escape_sequence(text, start)
		return Selection_Chunk{bytes = text[start:offset^], start = col^, end = col^, is_escape = true}, true
	}
	step := decode_utf8_step(text[start:])
	offset^ = start + max(step.len, 1)
	width := 1
	if step.cp == '\t' {
		width = 4
	} else {
		width = codepoint_width(step.cp)
	}
	if width > 0 {
		glyph_start^ = col^
	}
	col^ += width
	return Selection_Chunk{bytes = text[start:offset^], start = glyph_start^, end = col^}, true
}

selection_append_cells :: proc(out: ^strings.Builder, text: string, cols: Selection_Columns) {
	offset := 0
	col := 0
	glyph_start := 0
	for {
		chunk, ok := selection_cells_next(text, &offset, &col, &glyph_start)
		if !ok {
			break
		}
		if !chunk.is_escape && chunk.start < cols.end && chunk.end > cols.start {
			strings.write_string(out, chunk.bytes)
		}
	}
}

selection_highlight_alloc :: proc(allocator: runtime.Allocator, text: string, cols: Selection_Columns) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	offset := 0
	col := 0
	glyph_start := 0
	active := false
	for {
		chunk, ok := selection_cells_next(text, &offset, &col, &glyph_start)
		if !ok {
			break
		}
		if chunk.is_escape {
			strings.write_string(&out, chunk.bytes)
			// 内容里的 SGR reset 会关掉反显，需要补回来。
			if active && len(chunk.bytes) >= 3 && strings.has_prefix(chunk.bytes, "\x1b[") && strings.has_suffix(chunk.bytes, "m") {
				strings.write_string(&out, "\x1b[7m")
			}
			continue
		}
		selected_cell := chunk.start < cols.end && chunk.end > cols.start
		if active != selected_cell {
			strings.write_string(&out, selected_cell ? "\x1b[7m" : "\x1b[27m")
			active = selected_cell
		}
		strings.write_string(&out, chunk.bytes)
	}
	if active {
		strings.write_string(&out, "\x1b[27m")
	}
	return strings.to_string(out)
}
