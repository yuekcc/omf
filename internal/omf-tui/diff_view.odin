// 只读的编辑 diff 布局：相邻删除/新增行配对，宽屏并排、窄屏上下排列。
package omf_tui

import "base:runtime"
import "core:strings"

DIFF_COMPACT_ROWS  :: 9
DIFF_MIN_SPLIT     :: 70
DIFF_MAX_ROWS      :: 512

Diff_Kind :: enum {
	text,
	hunk,
	columns,
	change,
}

Diff_Row :: struct {
	left:      string,
	right:     string,
	has_right: bool,
	kind:      Diff_Kind,
	emphasize: bool,
}

diff_row_height :: proc(row: Diff_Row, width: int) -> int {
	if row.kind == .change && width < DIFF_MIN_SPLIT && len(row.left) > 0 && row.has_right {
		return 2
	}
	return 1
}

diff_advance_run :: proc(lines: []string, index: ^int, marker: u8) -> int {
	count := 0
	for index^ < len(lines) {
		line := lines[index^]
		if len(line) == 0 || line[0] != marker {
			break
		}
		if marker == '-' && strings.has_prefix(line, "--- ") {
			break
		}
		if marker == '+' && strings.has_prefix(line, "+++ ") {
			break
		}
		index^ += 1
		count += 1
	}
	return count
}

diff_parse :: proc(allocator: runtime.Allocator, text: string, limit: int) -> (rows: []Diff_Row, truncated: bool) {
	trimmed := strings.trim_right(text, "\r\n")
	lines, _ := strings.split(trimmed, "\n", context.temp_allocator)
	out := make([dynamic]Diff_Row, 0, 16, allocator)
	start := 0
	if len(lines) > 0 && strings.has_prefix(lines[0], "--- ") {
		if len(lines) > 2 && strings.has_prefix(lines[1], "+++ ") && strings.has_prefix(lines[2], "@@ ") {
			start = 2
		}
	}
	i := start
	for i < len(lines) {
		if len(out) == limit {
			truncated = true
			break
		}
		line := strings.trim_right(lines[i], "\r")
		if line == "... (diff truncated)" {
			truncated = true
			break
		}
		if strings.has_prefix(line, "diff --git ") || strings.has_prefix(line, "--- ") || strings.has_prefix(line, "+++ ") {
			append(&out, Diff_Row{left = line, kind = .hunk})
			i += 1
		} else if strings.has_prefix(line, "index ") || strings.has_prefix(line, "new file mode ") || strings.has_prefix(line, "deleted file mode ") {
			append(&out, Diff_Row{left = line, kind = .text})
			i += 1
		} else if len(line) > 0 && line[0] == '-' {
			removed_start := i
			i += 1
			old_count := 1 + diff_advance_run(lines, &i, '-')
			added_start := i
			new_count := diff_advance_run(lines, &i, '+')
			group_rows := max(old_count, new_count)
			take := min(group_rows, limit - len(out))
			for index in 0 ..< take {
				left := ""
				if index == 0 {
					left = line
				} else if index < old_count {
					left = strings.trim_right(lines[removed_start + index], "\r")
				}
				right := ""
				has_right := false
				if index < new_count {
					right = strings.trim_right(lines[added_start + index], "\r")
					has_right = true
				}
				append(&out, Diff_Row{
					left = left,
					right = right,
					has_right = has_right,
					kind = .change,
					emphasize = old_count == 1 && new_count == 1,
				})
			}
			if take < group_rows {
				truncated = true
				break
			}
		} else if len(line) > 0 && line[0] == '+' {
			append(&out, Diff_Row{left = "", right = line, has_right = true, kind = .change})
			i += 1
		} else {
			kind := Diff_Kind.text
			if strings.has_prefix(line, "@@") || line == " ..." {
				kind = .hunk
			}
			append(&out, Diff_Row{left = line, kind = kind})
			i += 1
		}
	}
	return out[:], truncated
}

Diff_Span :: struct {
	start: int,
	end:   int,
}

diff_content_offset :: proc(line: string) -> int {
	if len(line) == 0 {
		return 0
	}
	i := 1
	for i < len(line) && line[i] == ' ' {
		i += 1
	}
	digits := i
	for i < len(line) && is_ascii_digit(line[i]) {
		i += 1
	}
	if i > digits && i < len(line) && line[i] == ' ' {
		return i + 1
	}
	return 1
}

diff_changed_spans :: proc(old_line, new_line: string) -> (old_span: Diff_Span, new_span: Diff_Span) {
	old_start := diff_content_offset(old_line)
	new_start := diff_content_offset(new_line)
	left := old_line[old_start:]
	right := new_line[new_start:]
	prefix := 0
	for prefix < min(len(left), len(right)) && left[prefix] == right[prefix] {
		prefix += 1
	}
	for prefix > 0 && prefix < len(left) && (left[prefix] & 0xc0) == 0x80 {
		prefix -= 1
	}
	suffix := 0
	limit := min(len(left), len(right)) - prefix
	for suffix < limit && left[len(left) - 1 - suffix] == right[len(right) - 1 - suffix] {
		suffix += 1
	}
	for suffix > 0 && (left[len(left) - suffix] & 0xc0) == 0x80 {
		suffix -= 1
	}
	old_span = Diff_Span{start = old_start + prefix, end = len(old_line) - suffix}
	new_span = Diff_Span{start = new_start + prefix, end = len(new_line) - suffix}
	return
}

diff_append_cell :: proc(
	out: ^strings.Builder,
	th: Theme,
	text: string,
	role: Role,
	emph_role: Maybe(Role),
	span: Maybe(Diff_Span),
	width: int,
	pad: bool,
) {
	styled: strings.Builder
	strings.builder_init_none(&styled, context.temp_allocator)
	theme_open(&styled, th, role)
	if sp, has_span := span.?; has_span {
		if sp.start < sp.end && th.mode != .none {
			strings.write_string(&styled, text[:sp.start])
			if emph, has_emph := emph_role.?; has_emph && (th.mode == .truecolor || th.mode == .ansi256) {
				theme_close(&styled, th)
				theme_paint(&styled, th, emph, text[sp.start:sp.end])
				theme_open(&styled, th, role)
			} else {
				strings.write_string(&styled, "\x1b[7m")
				strings.write_string(&styled, text[sp.start:sp.end])
				strings.write_string(&styled, "\x1b[27m")
			}
			strings.write_string(&styled, text[sp.end:])
		} else {
			strings.write_string(&styled, text)
		}
	} else {
		strings.write_string(&styled, text)
	}
	theme_close(&styled, th)
	used := append_truncated_ansi(out, strings.to_string(styled), width, "…")
	if pad {
		for _ in 0 ..< width - used {
			strings.write_byte(out, ' ')
		}
	}
}

diff_format_row :: proc(allocator: runtime.Allocator, th: Theme, row: Diff_Row, width: int) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	old_span, new_span: Diff_Span
	has_spans := row.emphasize && row.has_right
	if has_spans {
		old_span, new_span = diff_changed_spans(row.left, row.right)
	}
	gutter := width >= 3 ? 2 : 0
	use_tint := row.kind == .change && (th.mode == .truecolor || th.mode == .ansi256)
	if width >= DIFF_MIN_SPLIT && (row.kind == .columns || row.kind == .change) {
		left_width := (width - 5) / 2
		right_width := width - 5 - left_width
		red := use_tint && len(row.left) > 0 ? theme_spec(th, .diff_del_tinted) : theme_spec(th, .diff_del)
		green := use_tint && len(row.right) > 0 ? theme_spec(th, .diff_add_tinted) : theme_spec(th, .diff_add)
		_ = red
		_ = green
		red_role := use_tint && len(row.left) > 0 ? Role.diff_del_tinted : Role.diff_del
		green_role := use_tint && len(row.right) > 0 ? Role.diff_add_tinted : Role.diff_add
		theme_paint(&out, th, .border, "│ ")
		old_emph := use_tint ? Maybe(Role)(Role.diff_del_emph) : nil
		new_emph := use_tint ? Maybe(Role)(Role.diff_add_emph) : nil
		old_span_opt := has_spans ? Maybe(Diff_Span)(old_span) : nil
		new_span_opt := has_spans ? Maybe(Diff_Span)(new_span) : nil
		diff_append_cell(&out, th, row.left, red_role, old_emph, old_span_opt, left_width, true)
		theme_paint(&out, th, .border, " │ ")
		diff_append_cell(&out, th, row.right, green_role, new_emph, new_span_opt, right_width, false)
	} else if row.kind == .change {
		if len(row.left) > 0 {
			if width >= 3 {
				theme_paint(&out, th, .border, "│ ")
			}
			role := use_tint ? Role.diff_del_tinted : Role.diff_del
			emph := use_tint ? Maybe(Role)(Role.diff_del_emph) : nil
			span_opt := has_spans ? Maybe(Diff_Span)(old_span) : nil
			diff_append_cell(&out, th, row.left, role, emph, span_opt, width - gutter, false)
		}
		if row.has_right {
			if len(row.left) > 0 {
				strings.write_byte(&out, '\n')
			}
			if width >= 3 {
				theme_paint(&out, th, .border, "│ ")
			}
			role := use_tint ? Role.diff_add_tinted : Role.diff_add
			emph := use_tint ? Maybe(Role)(Role.diff_add_emph) : nil
			span_opt := has_spans ? Maybe(Diff_Span)(new_span) : nil
			diff_append_cell(&out, th, row.right, role, emph, span_opt, width - gutter, false)
		}
	} else {
		if width >= 3 {
			theme_paint(&out, th, .border, "│ ")
		}
		role: Role = row.kind == .hunk ? .diff_hunk : .muted
		diff_append_cell(&out, th, row.left, role, nil, nil, width - gutter, false)
	}
	return strings.to_string(out)
}

diff_columns_row :: proc() -> Diff_Row {
	return Diff_Row{left = "− Before", right = "+ After", has_right = true, kind = .columns}
}

diff_safe_line :: proc(allocator: runtime.Allocator, text: string) -> string {
	end := min(len(text), 8192)
	for end > 0 && end < len(text) && (text[end] & 0xc0) == 0x80 {
		end -= 1
	}
	clean := safe_utf8_alloc(text[:end], allocator)
	if end == len(text) {
		return clean
	}
	return strings.concatenate({clean, "…"}, allocator)
}

diff_format_preview :: proc(allocator: runtime.Allocator, th: Theme, text: string, width: int, limit: int, expanded: bool) -> string {
	rows, truncated := diff_parse(allocator, text, DIFF_MAX_ROWS)
	defer delete(rows, allocator)
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	if len(rows) == 0 && !truncated {
		return strings.to_string(out)
	}
	diff_append_cell(&out, th, "Diff", .tool_output, nil, nil, width, false)
	strings.write_byte(&out, '\n')
	if width >= DIFF_MIN_SPLIT {
		header := diff_format_row(allocator, th, diff_columns_row(), width)
		strings.write_string(&out, header)
		strings.write_byte(&out, '\n')
	}
	remaining := limit
	for row in rows {
		h := diff_row_height(row, width)
		if h > remaining {
			hint := expanded ? "│ … diff preview limit reached" : "│ … Ctrl+O to expand future diffs"
			diff_append_cell(&out, th, hint, .tool_hint, nil, nil, width, false)
			strings.write_byte(&out, '\n')
			return strings.to_string(out)
		}
		remaining -= h
		left := diff_safe_line(allocator, row.left)
		safe := row
		safe.left = left
		if row.has_right {
			safe.right = diff_safe_line(allocator, row.right)
		}
		formatted := diff_format_row(allocator, th, safe, width)
		strings.write_string(&out, formatted)
		strings.write_byte(&out, '\n')
	}
	if truncated {
		diff_append_cell(&out, th, "│ … diff truncated", .tool_hint, nil, nil, width, false)
		strings.write_byte(&out, '\n')
	}
	return strings.to_string(out)
}
