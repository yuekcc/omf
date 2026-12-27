// 全屏输入区：基于 core:text/edit 的文本编辑原语，外加历史、补全和鼠标选区。
package omf_tui

import "base:runtime"
import "core:fmt"
import "core:strings"
import edit "core:text/edit"

MAX_PROMPT_BYTES :: 64 * 1024
SELECTION_KEY_HINT :: ""

Editor_Display :: struct {
	text:   string,
	cursor: int,
}

Editor_State :: struct {
	allocator:       runtime.Allocator,
	builder:         strings.Builder,
	edit:            edit.State,
	history:         [dynamic]string,
	history_idx:     Maybe(int),
	draft:           Maybe(string),
	completion:      Autocomplete_Popup,
	completion_hint: Maybe(string),
	mouse_selecting: bool,
	rendered_cursor_row: int,
}

editor_init :: proc(e: ^Editor_State, allocator: runtime.Allocator) {
	e.allocator = allocator
	strings.builder_init_none(&e.builder, allocator)
	edit.init(&e.edit, allocator, allocator)
	edit.setup_once(&e.edit, &e.builder)
	e.history = make([dynamic]string, 0, 32, allocator)
	e.history_idx = nil
	e.draft = nil
	e.completion = autocomplete_init(allocator)
	e.completion_hint = nil
	e.mouse_selecting = false
	e.rendered_cursor_row = 0
}

editor_destroy :: proc(e: ^Editor_State) {
	if draft, has := e.draft.?; has {
		delete(draft, e.allocator)
	}
	for item in e.history {
		delete(item, e.allocator)
	}
	delete(e.history)
	if hint, has := e.completion_hint.?; has {
		delete(hint, e.allocator)
	}
	autocomplete_destroy(&e.completion)
	edit.destroy(&e.edit)
	strings.builder_destroy(&e.builder)
	e^ = {}
}

editor_text :: proc(e: ^Editor_State) -> string {
	return strings.to_string(e.builder)
}

editor_cursor :: proc(e: ^Editor_State) -> int {
	return e.edit.selection[0]
}

editor_display_text_alloc :: proc(e: ^Editor_State, allocator: runtime.Allocator, width: int) -> Editor_Display {
	_ = allocator
	_ = width
	return Editor_Display{text = editor_text(e), cursor = editor_cursor(e)}
}

editor_selected_range :: proc(e: ^Editor_State) -> (start, end: int, ok: bool) {
	if !edit.has_selection(&e.edit) {
		return 0, 0, false
	}
	lo, hi := edit.sorted_selection(&e.edit)
	return lo, hi, true
}

editor_selected_text :: proc(e: ^Editor_State) -> (text: string, ok: bool) {
	lo, hi, has := editor_selected_range(e)
	if !has {
		return "", false
	}
	buf := editor_text(e)
	return buf[lo:hi], true
}

editor_clear_selection :: proc(e: ^Editor_State) {
	e.edit.selection[1] = e.edit.selection[0]
	e.mouse_selecting = false
}

editor_set_selection :: proc(e: ^Editor_State, caret: int, anchor: int, mouse_selecting := false) {
	length := len(editor_text(e))
	c := clamp(caret, 0, length)
	a := clamp(anchor, 0, length)
	// 对齐到 UTF-8 字符边界。
	for c > 0 && c < length && (editor_text(e)[c] & 0xc0) == 0x80 {
		c -= 1
	}
	for a > 0 && a < length && (editor_text(e)[a] & 0xc0) == 0x80 {
		a -= 1
	}
	e.edit.selection = {c, a}
	e.edit.moved_vertically = false
	e.mouse_selecting = mouse_selecting
}

editor_history_detach :: proc(e: ^Editor_State) {
	e.history_idx = nil
	if draft, has := e.draft.?; has {
		delete(draft, e.allocator)
		e.draft = nil
	}
}

editor_reset_completion_track :: proc(e: ^Editor_State) {
	if hint, has := e.completion_hint.?; has {
		delete(hint, e.allocator)
		e.completion_hint = nil
	}
}

editor_replace_buffer :: proc(e: ^Editor_State, text: string) {
	strings.builder_reset(&e.builder)
	strings.write_string(&e.builder, text)
	e.edit.selection = {len(text), len(text)}
	e.edit.moved_vertically = false
	edit.undo_clear(&e.edit, &e.edit.undo)
	edit.undo_clear(&e.edit, &e.edit.redo)
}

editor_clear :: proc(e: ^Editor_State) {
	editor_replace_buffer(e, "")
	e.mouse_selecting = false
	autocomplete_clear(&e.completion)
	editor_reset_completion_track(e)
	editor_history_detach(e)
}

editor_insert :: proc(e: ^Editor_State, bytes: string) -> bool {
	if len(bytes) == 0 {
		return true
	}
	if len(editor_text(e)) + len(bytes) > MAX_PROMPT_BYTES {
		return false
	}
	edit.update_time(&e.edit)
	edit.input_text(&e.edit, bytes)
	editor_history_detach(e)
	e.mouse_selecting = false
	editor_reset_completion_track(e)
	return true
}

editor_insert_rune :: proc(e: ^Editor_State, r: rune) -> bool {
	buf, size := encode_rune_temp(r)
	return editor_insert(e, string(buf[:size]))
}

encode_rune_temp :: proc(r: rune) -> ([4]u8, int) {
	buf: [4]u8
	size := 0
	code := u32(r)
	if code <= 0x7f {
		buf[0] = u8(code)
		size = 1
	} else if code <= 0x7ff {
		buf[0] = u8(0xc0 | (code >> 6))
		buf[1] = u8(0x80 | (code & 0x3f))
		size = 2
	} else if code <= 0xffff {
		buf[0] = u8(0xe0 | (code >> 12))
		buf[1] = u8(0x80 | ((code >> 6) & 0x3f))
		buf[2] = u8(0x80 | (code & 0x3f))
		size = 3
	} else {
		buf[0] = u8(0xf0 | (code >> 18))
		buf[1] = u8(0x80 | ((code >> 12) & 0x3f))
		buf[2] = u8(0x80 | ((code >> 6) & 0x3f))
		buf[3] = u8(0x80 | (code & 0x3f))
		size = 4
	}
	return buf, size
}

editor_insert_newline :: proc(e: ^Editor_State) {
	edit.update_time(&e.edit)
	edit.new_line(&e.edit)
	editor_history_detach(e)
	editor_reset_completion_track(e)
}

editor_backspace :: proc(e: ^Editor_State) {
	if editor_cursor(e) == 0 && !edit.has_selection(&e.edit) {
		return
	}
	edit.update_time(&e.edit)
	edit.perform_command(&e.edit, .Backspace)
	editor_history_detach(e)
	e.mouse_selecting = false
	editor_reset_completion_track(e)
}

editor_delete :: proc(e: ^Editor_State) {
	if editor_cursor(e) >= len(editor_text(e)) && !edit.has_selection(&e.edit) {
		return
	}
	edit.update_time(&e.edit)
	edit.perform_command(&e.edit, .Delete)
	editor_history_detach(e)
	e.mouse_selecting = false
	editor_reset_completion_track(e)
}

editor_delete_selection :: proc(e: ^Editor_State) -> bool {
	if !edit.has_selection(&e.edit) {
		return false
	}
	edit.update_time(&e.edit)
	edit.selection_delete(&e.edit)
	editor_history_detach(e)
	e.mouse_selecting = false
	editor_reset_completion_track(e)
	return true
}

editor_move_left :: proc(e: ^Editor_State) {
	e.mouse_selecting = false
	edit.perform_command(&e.edit, .Left)
	editor_reset_completion_track(e)
}

editor_move_right :: proc(e: ^Editor_State) {
	e.mouse_selecting = false
	edit.perform_command(&e.edit, .Right)
	editor_reset_completion_track(e)
}

editor_move_word_left :: proc(e: ^Editor_State) {
	e.mouse_selecting = false
	edit.perform_command(&e.edit, .Word_Left)
	editor_reset_completion_track(e)
}

editor_move_word_right :: proc(e: ^Editor_State) {
	e.mouse_selecting = false
	edit.perform_command(&e.edit, .Word_Right)
	editor_reset_completion_track(e)
}

editor_move_home :: proc(e: ^Editor_State) {
	e.mouse_selecting = false
	edit.perform_command(&e.edit, .Hard_Line_Start)
	editor_reset_completion_track(e)
}

editor_move_end :: proc(e: ^Editor_State) {
	e.mouse_selecting = false
	edit.perform_command(&e.edit, .Hard_Line_End)
	editor_reset_completion_track(e)
}

editor_select_all :: proc(e: ^Editor_State) {
	edit.perform_command(&e.edit, .Select_All)
}

editor_kill_to_line_start :: proc(e: ^Editor_State) {
	if editor_delete_selection(e) {
		return
	}
	text := editor_text(e)
	cursor := editor_cursor(e)
	line_start := strings.last_index_byte(text[:cursor], '\n') + 1
	if cursor > line_start {
		edit.update_time(&e.edit)
		edit.remove(&e.edit, line_start, cursor)
		e.edit.selection = {line_start, line_start}
		editor_history_detach(e)
	}
}

editor_kill_to_line_end :: proc(e: ^Editor_State) {
	if editor_delete_selection(e) {
		return
	}
	text := editor_text(e)
	cursor := editor_cursor(e)
	rest := text[cursor:]
	line_end := cursor + (strings.index_byte(rest, '\n') >= 0 ? strings.index_byte(rest, '\n') : len(rest))
	if line_end > cursor {
		edit.update_time(&e.edit)
		edit.remove(&e.edit, cursor, line_end)
		e.edit.selection = {cursor, cursor}
		editor_history_detach(e)
	}
}

editor_kill_word_back :: proc(e: ^Editor_State) {
	if editor_delete_selection(e) {
		return
	}
	edit.update_time(&e.edit)
	edit.perform_command(&e.edit, .Delete_Word_Left)
	editor_history_detach(e)
}

editor_history_prev :: proc(e: ^Editor_State) -> bool {
	if len(e.history) == 0 {
		return false
	}
	idx, has_idx := e.history_idx.?
	next_idx := 0
	if has_idx {
		if idx <= 0 {
			return true
		}
		next_idx = idx - 1
	} else {
		if draft, has_draft := e.draft.?; has_draft {
			delete(draft, e.allocator)
		}
		e.draft = strings.clone(editor_text(e), e.allocator)
		next_idx = len(e.history) - 1
	}
	editor_replace_buffer(e, e.history[next_idx])
	e.history_idx = next_idx
	return true
}

editor_history_next :: proc(e: ^Editor_State) -> bool {
	idx, has_idx := e.history_idx.?
	if !has_idx {
		return false
	}
	if idx + 1 < len(e.history) {
		editor_replace_buffer(e, e.history[idx + 1])
		e.history_idx = idx + 1
		return true
	}
	if draft, has_draft := e.draft.?; has_draft {
		editor_replace_buffer(e, draft)
		delete(draft, e.allocator)
		e.draft = nil
	} else {
		editor_replace_buffer(e, "")
	}
	e.history_idx = nil
	return true
}

editor_history_push :: proc(e: ^Editor_State, text: string) {
	if len(text) == 0 {
		return
	}
	if len(e.history) > 0 && e.history[len(e.history) - 1] == text {
		return
	}
	if len(e.history) >= 200 {
		delete(e.history[0], e.allocator)
		ordered_remove(&e.history, 0)
	}
	append(&e.history, strings.clone(text, e.allocator))
}

editor_move_up :: proc(e: ^Editor_State, width: int) -> bool {
	text := editor_text(e)
	cursor := editor_cursor(e)
	layout := prompt_layout_build(context.temp_allocator, text, cursor, width)
	defer prompt_layout_destroy(&layout)
	if layout.cursor_row > 0 {
		col := prompt_row_cursor_col(layout.rows[layout.cursor_row], text, width, cursor)
		prev_row := layout.rows[layout.cursor_row - 1]
		offset := prompt_row_offset_at(prev_row, text, width, col)
		editor_set_selection(e, offset, offset)
		return true
	}
	return editor_history_prev(e)
}

editor_move_down :: proc(e: ^Editor_State, width: int) -> bool {
	text := editor_text(e)
	cursor := editor_cursor(e)
	layout := prompt_layout_build(context.temp_allocator, text, cursor, width)
	defer prompt_layout_destroy(&layout)
	if layout.cursor_row + 1 < len(layout.rows) {
		col := prompt_row_cursor_col(layout.rows[layout.cursor_row], text, width, cursor)
		next_row := layout.rows[layout.cursor_row + 1]
		offset := prompt_row_offset_at(next_row, text, width, col)
		editor_set_selection(e, offset, offset)
		return true
	}
	return editor_history_next(e)
}

editor_has_trailing_continuation :: proc(e: ^Editor_State) -> bool {
	text := editor_text(e)
	end := len(text)
	if editor_cursor(e) != end || end == 0 || text[end - 1] != '\\' {
		return false
	}
	return true
}

// --- 补全 ---

editor_refresh_completion :: proc(e: ^Editor_State, ctx: Completion_Context) {
	if _, has_history := e.history_idx.?; has_history {
		autocomplete_clear(&e.completion)
		return
	}
	autocomplete_refresh(&e.completion, editor_text(e), editor_cursor(e), ctx)
}

editor_apply_completion :: proc(e: ^Editor_State, ctx: Completion_Context, cand: Candidate) {
	e.mouse_selecting = false
	start := min(e.completion.token_start, len(editor_text(e)))
	end := min(e.completion.token_end, len(editor_text(e)))
	if end < start {
		return
	}
	is_command := e.completion.kind == .command
	label := strings.clone(cand.label, context.temp_allocator)
	e.edit.selection = {end, start}
	edit.update_time(&e.edit)
	edit.input_text(&e.edit, label)
	editor_history_detach(e)
	editor_reset_completion_track(e)
	if is_command && editor_cursor(e) == len(editor_text(e)) {
		_ = editor_insert(e, " ")
		autocomplete_clear(&e.completion)
	} else if !is_command && cand.is_dir {
		autocomplete_refresh(&e.completion, editor_text(e), editor_cursor(e), ctx)
	} else {
		autocomplete_clear(&e.completion)
	}
}

editor_complete_with_tab :: proc(e: ^Editor_State, ctx: Completion_Context) -> bool {
	autocomplete_refresh(&e.completion, editor_text(e), editor_cursor(e), ctx)
	if len(e.completion.items) == 0 {
		return false
	}
	e.completion.dismissed = false
	if e.completion.user_navigated || len(e.completion.items) == 1 {
		cand, ok := autocomplete_selected_item(&e.completion)
		if ok {
			editor_apply_completion(e, ctx, cand)
		}
		return true
	}
	prefix_len := autocomplete_common_prefix_len(&e.completion)
	token_len := e.completion.token_end - e.completion.token_start
	if prefix_len > token_len {
		start := e.completion.token_start
		common := e.completion.items[0].label[:prefix_len]
		e.edit.selection = {start + token_len, start}
		edit.update_time(&e.edit)
		edit.input_text(&e.edit, common)
		editor_history_detach(e)
		autocomplete_refresh(&e.completion, editor_text(e), editor_cursor(e), ctx)
	} else {
		autocomplete_move_down(&e.completion)
	}
	return true
}

editor_complete_with_enter :: proc(e: ^Editor_State, ctx: Completion_Context) -> bool {
	cand, has := autocomplete_selected_item(&e.completion)
	if !has {
		return false
	}
	if e.completion.kind == .command && editor_cursor(e) == len(editor_text(e)) {
		exact_match := cand.label == editor_text(e)
		editor_apply_completion(e, ctx, cand)
		return !exact_match
	}
	if e.completion.kind == .path && e.completion.user_navigated {
		editor_apply_completion(e, ctx, cand)
		return true
	}
	return false
}

// 测试/调试用：返回当前补全提示的文本。
editor_completion_info :: proc(e: ^Editor_State) -> string {
	cand, ok := autocomplete_selected_item(&e.completion)
	if !ok {
		return ""
	}
	return fmt.aprintf("{} ({})", cand.label, cand.description)
}
