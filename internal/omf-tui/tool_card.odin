// 工具执行状态行、结果摘要和 diff 行的紧凑格式。
package omf_tui

import "base:runtime"
import "core:fmt"
import "core:strings"

Tool_Status :: enum {
	running,
	ok,
	err,
}

tool_display_name :: proc(tool_name: string) -> string {
	switch tool_name {
	case "bash":
		return "Bash"
	case "read":
		return "Read"
	case "edit":
		return "Edit"
	case "write":
		return "Write"
	case "grep":
		return "Grep"
	case "find":
		return "Find"
	case "ls":
		return "List"
	case:
		return tool_name
	}
}

format_tool_header_alloc :: proc(
	allocator: runtime.Allocator,
	th: Theme,
	tool_name: string,
	arg_summary: string,
	cols: int,
	status: Tool_Status,
) -> string {
	max_cols := max(cols, 8) - 1
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	strings.write_byte(&out, '\n')
	dot_role: Role = .accent
	dot_glyph := "● "
	if th.mode == .none {
		switch status {
		case .running:
			dot_glyph = "* "
		case .ok:
			dot_glyph = "+ "
		case .err:
			dot_glyph = "! "
		}
	}
	switch status {
	case .running:
		dot_role = .accent
	case .ok:
		dot_role = .tool_ok
	case .err:
		dot_role = .tool_err
	}
	theme_paint(&out, th, dot_role, dot_glyph)
	theme_open(&out, th, .tool_header)
	label := tool_display_name(tool_name)
	name_budget := max_cols - (visible_width(strings.to_string(out)) + 2)
	append_clipped_text(&out, label, name_budget)
	theme_close(&out, th)

	if len(arg_summary) > 0 {
		arg_budget := max_cols - (visible_width(strings.to_string(out)) + 2)
		if arg_budget >= 4 {
			safe_arg: strings.Builder
			strings.builder_init_none(&safe_arg, allocator)
			defer strings.builder_destroy(&safe_arg)
			append_clipped_text(&safe_arg, arg_summary, arg_budget)
			if len(safe_arg.buf) > 0 {
				strings.write_byte(&out, ' ')
				theme_open(&out, th, .tool_hint)
				strings.write_string(&out, strings.to_string(safe_arg))
				theme_close(&out, th)
			}
		}
	}
	strings.write_byte(&out, '\n')
	return strings.to_string(out)
}

format_tool_body_line_alloc :: proc(allocator: runtime.Allocator, th: Theme, text: string) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	theme_paint(&out, th, .border, "│ ")
	append_sanitized_text(&out, text)
	strings.write_byte(&out, '\n')
	return strings.to_string(out)
}

format_tool_end_ok_alloc :: proc(allocator: runtime.Allocator, th: Theme, summary: string, duration_ms: u64) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	theme_paint(&out, th, .border, "╰─ ")
	theme_paint(&out, th, .tool_ok, "✓")
	if len(summary) > 0 {
		strings.write_byte(&out, ' ')
		theme_open(&out, th, .muted)
		append_sanitized_text(&out, summary)
		theme_close(&out, th)
	}
	dur := format_duration_ms(allocator, duration_ms)
	defer if len(dur) > 0 {
		delete(dur, allocator)
	}
	if len(dur) > 0 {
		theme_open(&out, th, .muted)
		strings.write_string(&out, len(summary) > 0 ? " · " : " ")
		strings.write_string(&out, dur)
		theme_close(&out, th)
	}
	strings.write_byte(&out, '\n')
	return strings.to_string(out)
}

format_tool_end_error_alloc :: proc(allocator: runtime.Allocator, th: Theme, err_text: string, duration_ms: u64) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	theme_paint(&out, th, .border, "╰─ ")
	theme_open(&out, th, .tool_err)
	strings.write_string(&out, "✗ ")
	append_sanitized_text(&out, err_text)
	theme_close(&out, th)
	dur := format_duration_ms(allocator, duration_ms)
	defer if len(dur) > 0 {
		delete(dur, allocator)
	}
	if len(dur) > 0 {
		theme_open(&out, th, .muted)
		strings.write_string(&out, " · ")
		strings.write_string(&out, dur)
		theme_close(&out, th)
	}
	strings.write_byte(&out, '\n')
	return strings.to_string(out)
}

format_duration_ms :: proc(allocator: runtime.Allocator, duration_ms: u64) -> string {
	if duration_ms == 0 {
		return ""
	}
	if duration_ms < 1000 {
		return fmt.aprintf("{}ms", duration_ms, allocator = allocator)
	}
	tenths := duration_ms / 100
	return fmt.aprintf("{}.{}s", tenths / 10, tenths % 10, allocator = allocator)
}

format_diff_line_alloc :: proc(allocator: runtime.Allocator, th: Theme, line: string) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	theme_paint(&out, th, .border, "│ ")
	role: Role = .muted
	if strings.has_prefix(line, "+") {
		role = .diff_add
	} else if strings.has_prefix(line, "-") {
		role = .diff_del
	} else if strings.has_prefix(line, "@@") {
		role = .diff_hunk
	}
	theme_open(&out, th, role)
	append_sanitized_text(&out, line)
	theme_close(&out, th)
	strings.write_byte(&out, '\n')
	return strings.to_string(out)
}

// 解析 omf bash 结果末尾的状态行（[exit N, Xs] 或 [killed after Ns timeout]）。
bash_result_status :: proc(text: string, allocator := context.allocator) -> (summary: string, is_error: bool) {
	trimmed := strings.trim_right(text, "\r\n")
	line_start := strings.last_index_byte(trimmed, '\n') + 1
	last := trimmed[line_start:]
	if strings.has_prefix(last, "[exit ") {
		// 找到 ", " 或 "]"
		rest := last[len("[exit "):]
		if close := strings.index_byte(rest, ']'); close >= 0 {
			inside := rest[:close]
			comma := strings.index_byte(inside, ',')
			code_text := comma >= 0 ? inside[:comma] : inside
			code_text = strings.trim(code_text, " ")
			code, parse_ok := parse_int_text(code_text)
			if parse_ok {
				if code == 0 {
					return strings.clone("exit 0", allocator), false
				}
				return fmt.aprintf("exit {}", code, allocator = allocator), true
			}
		}
	}
	if strings.has_prefix(last, "[killed after ") {
		return strings.clone("timeout", allocator), true
	}
	return strings.clone("", allocator), false
}

parse_int_text :: proc(text: string) -> (value: int, ok: bool) {
	if len(text) == 0 {
		return 0, false
	}
	negative := false
	i := 0
	if text[0] == '-' {
		negative = true
		i = 1
	}
	if i >= len(text) {
		return 0, false
	}
	result := 0
	for ; i < len(text); i += 1 {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		result = result * 10 + int(c - '0')
	}
	return (negative ? -result : result), true
}

// 去掉 bash 结果末尾的状态行，返回剩余正文。
bash_result_body :: proc(text: string) -> string {
	trimmed := strings.trim_right(text, "\r\n")
	line_start := strings.last_index_byte(trimmed, '\n') + 1
	last := trimmed[line_start:]
	if strings.has_prefix(last, "[exit ") || strings.has_prefix(last, "[killed after ") {
		if line_start == 0 {
			return ""
		}
		return strings.trim_right(trimmed[:line_start], "\r\n")
	}
	return text
}

count_lines_text :: proc(text: string) -> int {
	trimmed := strings.trim_right(text, "\r\n")
	if len(trimmed) == 0 {
		return 0
	}
	return strings.count(trimmed, "\n") + 1
}
