// 用户消息面板的展示辅助。
package tui

import "base:runtime"
import "core:strings"

style_user_markdown_alloc :: proc(allocator: runtime.Allocator, th: Theme, text: string, cols: int) -> string {
	return markdown_render_alloc(allocator, th, text, cols, true)
}

append_panel_padding :: proc(out: ^strings.Builder, th: Theme, width: int) {
	theme_open(out, th, .user_panel)
	for _ in 0 ..< width {
		strings.write_byte(out, ' ')
	}
	theme_close(out, th)
	strings.write_byte(out, '\n')
}

// 把用户输入渲染成整行宽度的语义面板；着色时上下各留一行内边距。
format_user_echo_alloc :: proc(allocator: runtime.Allocator, th: Theme, text: string, terminal_cols: int) -> string {
	safe := safe_utf8_alloc(text, allocator)
	defer delete(safe, allocator)
	width := max(1, terminal_cols - 1)
	if th.mode == .none || width < 4 {
		plain: strings.Builder
		strings.builder_init_none(&plain, allocator)
		strings.write_string(&plain, "> ")
		append_safe_terminal_bytes(&plain, safe)
		return strings.to_string(plain)
	}
	expanded, expanded_owned := strings.replace_all(safe, "\t", "    ", allocator)
	if expanded_owned {
		defer delete(expanded, allocator)
	}
	wrapped := style_user_markdown_alloc(allocator, th, expanded, width - 2)
	if len(wrapped) > 0 {
		defer delete(wrapped, allocator)
	}
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	append_panel_padding(&out, th, width)
	pos := 0
	first := true
	for {
		line, ok := next_line(wrapped, &pos)
		if !ok {
			break
		}
		if !first {
			strings.write_byte(&out, '\n')
		}
		theme_open(&out, th, .user_panel)
		strings.write_byte(&out, ' ')
		// Markdown 片段以 SGR 0 收尾，会清掉面板底色，需要重新打开。
		rest := line
		for {
			idx := strings.index(rest, "\x1b[0m")
			if idx < 0 {
				break
			}
			end := idx + len("\x1b[0m")
			strings.write_string(&out, rest[:end])
			theme_open(&out, th, .user_panel)
			rest = rest[end:]
		}
		strings.write_string(&out, rest)
		used := visible_width(line)
		for _ in 0 ..< max(width - (used + 1), 0) {
			strings.write_byte(&out, ' ')
		}
		theme_close(&out, th)
		first = false
	}
	strings.write_byte(&out, '\n')
	append_panel_padding(&out, th, width)
	return strings.to_string(out)
}
