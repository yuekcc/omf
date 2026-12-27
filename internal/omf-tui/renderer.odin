// 全屏备用屏的行差分绘制器。每帧提供已经裁剪到终端宽度的行；
// 与上一帧比较后只重写变化的行，并在行尾清掉残留内容。
package omf_tui

import "base:runtime"
import "core:strings"

SYNC_BEGIN :: "\x1b[?2026h"
SYNC_END   :: "\x1b[?2026l"

Cursor :: struct {
	row: int,
	col: int,
}

Fullscreen_Renderer :: struct {
	allocator:           runtime.Allocator,
	synchronized_output: bool,
	rows:                [dynamic]string,
	painted:             bool,
	cols:                int,
	has_cursor:          bool,
	cursor:              Cursor,
	dry_run:             bool,
}

renderer_init :: proc(allocator := context.allocator) -> Fullscreen_Renderer {
	return Fullscreen_Renderer{
		allocator = allocator,
		synchronized_output = true,
	}
}

renderer_destroy :: proc(r: ^Fullscreen_Renderer) {
	renderer_drop_rows(r)
	delete(r.rows)
	r.rows = nil
}

renderer_drop_rows :: proc(r: ^Fullscreen_Renderer) {
	for row in r.rows {
		delete(row, r.allocator)
	}
	clear(&r.rows)
}

renderer_invalidate :: proc(r: ^Fullscreen_Renderer) {
	renderer_drop_rows(r)
	r.painted = false
	r.has_cursor = false
}

renderer_needs_full_paint :: proc(r: ^Fullscreen_Renderer) -> bool {
	return !r.painted
}

renderer_painted_rows :: proc(r: ^Fullscreen_Renderer) -> int {
	return r.painted ? len(r.rows) : 0
}

paint_row :: proc(out: ^strings.Builder, index: int, row: string) {
	strings.write_string(out, "\x1b[")
	strings.write_int(out, index + 1)
	strings.write_string(out, ";1H")
	if len(row) > 0 {
		strings.write_string(out, row)
	}
	strings.write_string(out, "\x1b[0m\x1b[K")
}

renderer_store :: proc(r: ^Fullscreen_Renderer, frame: []string, cursor: Maybe(Cursor), cols: int) {
	reusable := r.painted && len(r.rows) == len(frame)
	if !reusable {
		renderer_drop_rows(r)
	}
	reserve(&r.rows, len(frame))
	for row, index in frame {
		if reusable && r.rows[index] == row {
			continue
		}
		owned := strings.clone(row, r.allocator)
		if reusable {
			delete(r.rows[index], r.allocator)
			r.rows[index] = owned
		} else {
			append(&r.rows, owned)
		}
	}
	r.painted = true
	r.cols = cols
	r.has_cursor = cursor != nil
	if c, ok := cursor.?; ok {
		r.cursor = c
	}
}

// 返回本帧需要写出的字节；帧和光标都没变化时返回空串。
renderer_render_alloc :: proc(
	r: ^Fullscreen_Renderer,
	frame: []string,
	cursor: Maybe(Cursor),
	cols_raw: int,
	allocator: runtime.Allocator,
) -> string {
	cols := max(cols_raw, 4)
	out: strings.Builder
	strings.builder_init_none(&out, allocator)

	relayout := !r.painted || len(frame) != len(r.rows) || cols != r.cols
	changed := false
	if !relayout {
		for row, index in frame {
			if row != r.rows[index] {
				changed = true
				break
			}
		}
	}
	same_cursor := (cursor == nil && !r.has_cursor) || (cursor != nil && r.has_cursor && cursor.? == r.cursor)
	if !relayout && !changed && same_cursor {
		return strings.to_string(out)
	}

	if r.synchronized_output {
		strings.write_string(&out, SYNC_BEGIN)
	}
	if relayout {
		strings.write_string(&out, "\x1b[H")
		for row, index in frame {
			paint_row(&out, index, row)
		}
		if r.painted && len(r.rows) > len(frame) {
			strings.write_string(&out, "\x1b[")
			strings.write_int(&out, len(frame) + 1)
			strings.write_string(&out, ";1H\x1b[J")
		}
	} else {
		for row, index in frame {
			if row == r.rows[index] {
				continue
			}
			paint_row(&out, index, row)
		}
	}
	if c, ok := cursor.?; ok {
		strings.write_string(&out, "\x1b[")
		strings.write_int(&out, c.row + 1)
		strings.write_byte(&out, ';')
		strings.write_int(&out, c.col + 1)
		strings.write_byte(&out, 'H')
	} else {
		strings.write_string(&out, "\x1b[0m")
	}
	if r.synchronized_output {
		strings.write_string(&out, SYNC_END)
	}
	renderer_store(r, frame, cursor, cols)
	return strings.to_string(out)
}

renderer_render :: proc(r: ^Fullscreen_Renderer, frame: []string, cursor: Maybe(Cursor), cols: int) -> bool {
	bytes := renderer_render_alloc(r, frame, cursor, cols, context.temp_allocator)
	if r.dry_run || len(bytes) == 0 {
		return true
	}
	return write_stdout(bytes)
}
