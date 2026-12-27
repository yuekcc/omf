// thinking 块的展示：折叠提示、token 估算、预览上限和逐行着色。
package omf_tui

import "base:runtime"
import "core:fmt"
import "core:strings"
import "omf:tui"

THINKING_PREVIEW_BYTES :: 16 * 1024

is_single_line_thinking :: proc(text: string) -> bool {
	return strings.index_any(text, "\r\n") < 0
}

format_thinking_delta_alloc :: proc(allocator: runtime.Allocator, th: tui.Theme, delta: string) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	safe := tui.safe_utf8_alloc(delta, allocator)
	defer delete(safe, allocator)
	pos := 0
	first := true
	for {
		line, ok := tui.next_line_allow_empty(safe, &pos)
		if !ok {
			break
		}
		if !first {
			strings.write_byte(&out, '\n')
		}
		styled := tui.markdown_inline_with_base_alloc(allocator, th, line, .thinking)
		strings.write_string(&out, styled)
		delete(styled, allocator)
		first = false
	}
	return strings.to_string(out)
}

conv_append_thinking :: proc(v: ^tui.Conversation_View, th: tui.Theme, raw_text: string, truncated: bool) {
	if len(v.pending) > 0 {
		tui.conv_flush(v)
	}
	text := strings.trim(raw_text, " \t\r\n")
	compact := !truncated && is_single_line_thinking(text)
	fold := compact ? tui.Fold_Row.always : tui.Fold_Row.detail_body
	if compact {
		label := format_thinking_delta_alloc(v.allocator, th, "· reasoning")
		tui.conv_append_line(v, label, "", .always)
		delete(label, v.allocator)
	}
	pos := 0
	clipped := truncated
	max_lines := 128
	for _ in 0 ..< max_lines {
		line, ok := tui.next_line_allow_empty(text, &pos)
		if !ok {
			break
		}
		line = strings.trim_right(line, "\r")
		prefix := tui.utf8_prefix_max_bytes(line, tui.CONV_MAX_LINE_BYTES - 64)
		styled := format_thinking_delta_alloc(v.allocator, th, prefix)
		tui.conv_append_line(v, styled, "", fold)
		delete(styled, v.allocator)
		if len(prefix) < len(line) {
			clipped = true
		}
	}
	if clipped || pos < len(text) {
		tui.conv_append_line(v, "· reasoning preview limit reached", "", fold)
	}
	if !compact {
		hint := fmt.aprintf("▸ Thought (~{} tok · Ctrl+O to expand)", max(1, len(text) / 4), allocator = v.allocator)
		styled_hint := format_thinking_delta_alloc(v.allocator, th, hint)
		tui.conv_append_line(v, styled_hint, "", .detail_hint)
		delete(styled_hint, v.allocator)
		delete(hint, v.allocator)
	}
}
