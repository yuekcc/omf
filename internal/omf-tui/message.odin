// 用户消息面板和思考块的消息展示辅助。
package omf_tui

import "base:runtime"
import "core:fmt"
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

THINKING_PREVIEW_BYTES :: 16 * 1024
FOLDED_THINKING_HINT :: "· reasoning folded (Ctrl+O to expand)"

is_single_line_thinking :: proc(text: string) -> bool {
	return strings.index_any(text, "\r\n") < 0
}

thinking_prefix :: proc(text: string, limit: int) -> string {
	return utf8_prefix_max_bytes(text, limit)
}

format_thinking_delta_alloc :: proc(allocator: runtime.Allocator, th: Theme, delta: string) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	safe := safe_utf8_alloc(delta, allocator)
	defer delete(safe, allocator)
	pos := 0
	first := true
	for {
		line, ok := next_line_allow_empty(safe, &pos)
		if !ok {
			break
		}
		if !first {
			strings.write_byte(&out, '\n')
		}
		styled := markdown_inline_with_base_alloc(allocator, th, line, .thinking)
		strings.write_string(&out, styled)
		delete(styled, allocator)
		first = false
	}
	return strings.to_string(out)
}

format_thinking_block_alloc :: proc(
	allocator: runtime.Allocator,
	th: Theme,
	raw_text: string,
	truncated: bool,
	expanded: bool,
) -> string {
	text := strings.trim(raw_text, " \t\r\n")
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	if !expanded && (truncated || !is_single_line_thinking(text)) {
		est_tok := max(1, len(text) / 4)
		hint := fmt.aprintf("▸ Thought (~{} tok · Ctrl+O for future replies)", est_tok, allocator = allocator)
		theme_paint(&out, th, .thinking, hint)
		delete(hint, allocator)
	} else {
		theme_paint(&out, th, .thinking, "· reasoning")
		strings.write_byte(&out, '\n')
		body := format_thinking_delta_alloc(allocator, th, text)
		strings.write_string(&out, body)
		if truncated {
			strings.write_string(&out, "\n· reasoning preview limit reached")
		}
	}
	strings.write_byte(&out, '\n')
	return strings.to_string(out)
}

