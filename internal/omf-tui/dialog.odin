// 可滚动的内联对话框（/help 等）：在主屏幕视口内绘制带边框的卡片。
package omf_tui

import "base:runtime"
import "core:strings"

Dialog_Spec :: struct {
	title: string,
	lines: []string,
	hint:  string,
}

DialogRange :: struct {
	start: int,
	end:   int,
}

dialog_visible_range :: proc(total: int, page_size_raw: int, offset: int) -> DialogRange {
	page_size := max(1, page_size_raw)
	start := min(offset, max(total - page_size, 0))
	return DialogRange{start = start, end = min(total, start + page_size)}
}

dialog_is_scroll_key :: proc(key: u8) -> bool {
	return key == 'j' || key == 'k' || key == ' ' || key == '[' || key == ']'
}

dialog_scroll_offset :: proc(current, total, page_size_raw: int, key: u8) -> int {
	page_size := max(1, page_size_raw)
	max_offset := max(total - page_size, 0)
	switch key {
	case 'j':
		return min(max_offset, current + 1)
	case ']', ' ':
		return min(max_offset, current + page_size)
	case 'k':
		return max(0, current - 1)
	case '[':
		return max(0, current - page_size)
	}
	return current
}

DIALOG_HINT :: "↑/↓ scroll · PgUp/PgDn page · Esc close"

DIALOG_HELP_LINES := [?]string{
	"Enter a task to start a turn. /quit leaves.",
	"Type / for command hints; Tab completes; Enter accepts a suggestion.",
	"Up/Down navigate lines or history; Ctrl-P/Ctrl-N jump between your messages.",
	"Fullscreen: Ctrl-F or /search searches the transcript (not available).",
	"Ctrl-O toggles expanded tool output and thinking.",
	"Ctrl-C interrupts the active turn or clears the prompt; Ctrl-D exits on empty line.",
	"Alt+Up / Alt+Down jump between your messages when the prompt is empty.",
	"PgUp / PgDn / End scroll the conversation; End jumps to the latest output.",
	"Commands: /help /status /transcript /skills /quit",
}

dialog_render_lines :: proc(allocator: runtime.Allocator, th: Theme, spec: Dialog_Spec, cols_raw: int) -> []string {
	max_cols := max(12, cols_raw - 1)
	content_w := visible_width(spec.title) + 4
	if len(spec.hint) > 0 {
		content_w = max(content_w, visible_width(spec.hint) + 4)
	}
	for line in spec.lines {
		content_w = max(content_w, visible_width(line))
	}
	inner_w := min(content_w, min(max_cols - 4, 72))
	if inner_w < 1 {
		inner_w = 1
	}
	box_w := inner_w + 4

	out := make([dynamic]string, 0, len(spec.lines) + 2, allocator)

	// 顶边：╭─ 标题 ───╮
	{
		row: strings.Builder
		strings.builder_init_none(&row, allocator)
		theme_paint(&row, th, .border, "╭─ ")
		theme_open(&row, th, .panel_title)
		title_w := append_clipped_text(&row, spec.title, inner_w)
		theme_close(&row, th)
		rem := box_w - (3 + title_w + 1)
		if rem > 0 {
			theme_open(&row, th, .border)
			strings.write_byte(&row, ' ')
			for _ in 1 ..< rem {
				strings.write_string(&row, "─")
			}
			strings.write_string(&row, "╮")
			theme_close(&row, th)
		}
		append(&out, strings.to_string(row))
	}

	// 内容行：│ <文本> │
	for line in spec.lines {
		row: strings.Builder
		strings.builder_init_none(&row, allocator)
		theme_paint(&row, th, .border, "│ ")
		used := 0
		if th.mode != .none {
			gap := strings.index(line, "  ")
			if gap > 0 && gap <= 16 {
				desc_start := gap
				for desc_start < len(line) && line[desc_start] == ' ' {
					desc_start += 1
				}
				theme_open(&row, th, .accent)
				key_w := append_clipped_text(&row, line[:gap], inner_w)
				theme_close(&row, th)
				gap_w := append_clipped_text(&row, line[gap:desc_start], inner_w - key_w)
				theme_open(&row, th, .panel_value)
				desc_w := append_clipped_text(&row, line[desc_start:], inner_w - (key_w + gap_w))
				theme_close(&row, th)
				used = key_w + gap_w + desc_w
			} else {
				theme_open(&row, th, .panel_value)
				used = append_clipped_text(&row, line, inner_w)
				theme_close(&row, th)
			}
		} else {
			used = append_clipped_text(&row, line, inner_w)
		}
		for _ in 0 ..< inner_w - used {
			strings.write_byte(&row, ' ')
		}
		theme_paint(&row, th, .border, " │")
		append(&out, strings.to_string(row))
	}

	// 底边：╰─── 提示 ─╯
	{
		row: strings.Builder
		strings.builder_init_none(&row, allocator)
		hint_w := min(visible_width(spec.hint), max(inner_w - 1, 0))
		overhead := hint_w > 0 ? 5 : 2
		dashes := max(box_w - (hint_w + overhead), 0)
		theme_open(&row, th, .border)
		strings.write_string(&row, "╰")
		for _ in 0 ..< dashes {
			strings.write_string(&row, "─")
		}
		theme_close(&row, th)
		if hint_w > 0 {
			strings.write_byte(&row, ' ')
			theme_open(&row, th, .muted)
			actual_hint_w := append_clipped_text(&row, spec.hint, hint_w)
			theme_close(&row, th)
			if actual_hint_w < hint_w {
				theme_open(&row, th, .border)
				for _ in 0 ..< hint_w - actual_hint_w {
					strings.write_string(&row, "─")
				}
				theme_close(&row, th)
			}
			theme_paint(&row, th, .border, " ─╯")
		} else {
			theme_paint(&row, th, .border, "╯")
		}
		append(&out, strings.to_string(row))
	}
	return out[:]
}
