// omf 工具的展示名和 bash 结果格式：把 SDK 的工具名和状态行转成界面文本。
package omf_tui

import "core:fmt"
import "core:strings"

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
