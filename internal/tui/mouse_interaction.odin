// 全屏鼠标交互：输入区定位/拖选、会话滚动条、文本选择、链接点击与折叠点击。
package tui

import "base:runtime"
import "core:strings"

Transcript_Mouse_Kind :: enum {
	other,
	handled,
	copy,
	link,
}

Transcript_Mouse_Result :: struct {
	kind: Transcript_Mouse_Kind,
	text: string,
	url:  string,
}

mouse_matches_frame :: proc(view: ^Conversation_View, current: Size, event: Mouse_Event) -> bool {
	return current.row == view.frame_size.row && current.col == view.frame_size.col &&
		event.row <= current.row && event.col <= current.col
}

place_prompt_cursor :: proc(editor: ^Editor_State, view: ^Conversation_View, size: Size, event: Mouse_Event) -> bool {
	if !mouse_matches_frame(view, size, event) {
		if event.kind == .left_release {
			editor.mouse_selecting = false
		}
		return false
	}
	width := max(size.col - 1, 0)
	#partial switch event.kind {
	case .left:
		row, has_row := prompt_frame_row_at(&view.prompt_frame, event.row)
		if !has_row {
			editor_clear_selection(editor)
			return false
		}
		text := editor_text(editor)
		if text != string(view.prompt_frame.text[:]) {
			return false
		}
		offset := prompt_row_offset_at(row, text, width, event.col - 1)
		editor_set_selection(editor, offset, offset, true)
		editor_reset_completion_track(editor)
		conv_clear_mouse_gesture(view)
		conv_clear_copied_notice(view)
		return true
	case .left_motion:
		if !editor.mouse_selecting || len(view.prompt_frame.rows) == 0 {
			return false
		}
		row := view.prompt_frame.rows[len(view.prompt_frame.rows) - 1]
		if event.row < view.prompt_frame.screen_row {
			row = view.prompt_frame.rows[0]
		} else if r, has_r := prompt_frame_row_at(&view.prompt_frame, event.row); has_r {
			row = r
		}
		text := editor_text(editor)
		if text != string(view.prompt_frame.text[:]) {
			return true
		}
		col_for_row := event.col - 1
		if event.row < view.prompt_frame.screen_row {
			col_for_row = 0
		} else if event.row >= view.prompt_frame.screen_row + len(view.prompt_frame.rows) {
			col_for_row = width
		}
		offset := prompt_row_offset_at(row, text, width, col_for_row)
		anchor := editor.edit.selection[1]
		editor_set_selection(editor, offset, anchor, true)
		return true
	case .left_release:
		if !editor.mouse_selecting {
			return false
		}
		editor.mouse_selecting = false
		if editor.edit.selection[0] == editor.edit.selection[1] {
			editor_clear_selection(editor)
		}
		return true
	}
	return false
}

handle_transcript_mouse :: proc(
	view: ^Conversation_View,
	painter: ^Fullscreen_Renderer,
	size: Size,
	event: Mouse_Event,
	allocator: runtime.Allocator,
) -> Transcript_Mouse_Result {
	result: Transcript_Mouse_Result
	if renderer_painted_rows(painter) != len(view.hit_rows) || renderer_needs_full_paint(painter) || !mouse_matches_frame(view, size, event) {
		conv_clear_mouse_gesture(view)
		result.kind = .handled
		return result
	}
	#partial switch event.kind {
	case .left:
		if conv_press_scrollbar(view, event.row, event.col) {
			result.kind = .handled
			return result
		}
	case .left_motion, .left_release:
		if _, has_grab := view.scrollbar_grab.?; has_grab {
			conv_drag_scrollbar(view, event.row)
			if event.kind == .left_release {
				view.scrollbar_grab = nil
			}
			result.kind = .handled
			return result
		}
	case .wheel_up, .wheel_down:
		conv_clear_mouse_gesture(view)
	case .ignored:
	}
	point := Selection_Point{row = event.row, col = event.col}
	#partial switch event.kind {
	case .left:
		conv_clear_copied_notice(view)
		if event.row == 0 || event.row > len(view.hit_rows) {
			result.kind = .other
			return result
		}
		view.mouse_gesture = nil
		hit, has_hit := view.hit_rows[event.row - 1].?
		if !has_hit {
			result.kind = .other
			return result
		}
		on_text := hit.selectable && event.col > hit.prefix && event.col <= hit.width
		_, has_tool := conv_tool_at_row(view, event.row)
		if !on_text && !has_tool {
			result.kind = .other
			return result
		}
		view.mouse_gesture = Selection_Gesture{
			anchor = point,
			anchor_visual = hit.visual,
			focus = point,
			selectable = on_text,
		}
	case .left_motion:
		if g, has_gesture := view.mouse_gesture.?; has_gesture {
			gesture := g
			selection_gesture_move(&gesture, point)
			view.mouse_gesture = gesture
		} else {
			result.kind = .other
			return result
		}
	case .left_release:
		gesture, has_gesture := view.mouse_gesture.?
		if !has_gesture {
			result.kind = .handled
			return result
		}
		view.mouse_gesture = nil
		selection_gesture_move(&gesture, point)
		if !gesture.moved {
			if url, has_link := link_url_at(view, event.row, event.col - 1); has_link {
				result.kind = .link
				result.url = strings.clone(url, allocator)
				return result
			}
			if id, has_tool := conv_tool_at_row(view, event.row); has_tool {
				conv_toggle_tool_expanded(view, id)
			}
		} else if selection, has_sel := selection_gesture_visual_range(gesture, view.hit_rows[:]); has_sel {
			if text, ok := transcript_copy_alloc(allocator, view, selection); ok {
				result.kind = .copy
				result.text = text
				return result
			}
		}
	case .wheel_up, .wheel_down:
		result.kind = .other
		return result
	case .ignored:
	}
	result.kind = .handled
	return result
}

cancel_transcript_gesture :: proc(view: Maybe(^Conversation_View)) -> bool {
	v, has_view := view.?
	if !has_view || v == nil {
		return false
	}
	if _, has_gesture := v.mouse_gesture.?; !has_gesture {
		return false
	}
	conv_clear_mouse_gesture(v)
	return true
}

navigate_with_mouse :: proc(view: ^Conversation_View, event: Mouse_Event) -> bool {
	#partial switch event.kind {
	case .wheel_up:
		conv_scroll_up(view, 3)
		return true
	case .wheel_down:
		conv_scroll_down(view, 3)
		return true
	case .left_motion, .left_release:
		return false
	case .left:
		if view.jump_latest_row > 0 && event.row == view.jump_latest_row {
			conv_follow_latest(view)
			return true
		}
		if view.pinned_header_rows > 0 && event.row <= view.pinned_header_rows {
			if row, has_row := view.pinned_hit_row.?; has_row {
				conv_jump_to_user_row(view, row)
				return true
			}
		}
		return false
	case .ignored:
		return false
	}
	return false
}
