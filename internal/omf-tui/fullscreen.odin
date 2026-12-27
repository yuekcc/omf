// 全屏对话布局、逐行绘制、置顶头部、对话框覆盖层、滚动条和剪贴板提取。
package omf_tui

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:strings"

Dialog_Placement :: enum {
	centered,
	bottom_sheet,
}

Pending_Preview :: struct {
	key:    int,
	text:   string,
	number: int,
}

PENDING_MAX_VISIBLE :: 4

append_pending_preview :: proc(out: ^strings.Builder, preview: Pending_Preview, width: int) {
	prefix := fmt.aprintf("[queued {}] ", preview.number)
	used := append_clipped_text(out, prefix, width)
	_ = used
	append_clipped_text(out, preview.text, width - used)
}

Fullscreen_Layout :: struct {
	search_rows:       int,
	jump_latest_rows:  int,
	chrome_rows:       int,
	loader_rows:       int,
	rule_rows:         int,
	popup_rows:        int,
	queued_rows:       int,
	input_rows:        int,
	body_rows:         int,
}

fullscreen_chrome_layout :: proc(
	rows, width: int,
	header_rows: int,
	dialog_len, footer_len, popup_len, queued_len: int,
	has_search: bool,
	show_jump_latest: bool,
	prompt_rows: int,
	show_loader: bool,
) -> Fullscreen_Layout {
	layout: Fullscreen_Layout
	available_editor_rows := max(rows - (header_rows + 1), 0)
	input_rows := min(prompt_rows, available_editor_rows)
	chrome_budget := available_editor_rows - input_rows
	search_rows := (has_search && chrome_budget > 0 && width > 0 && dialog_len == 0) ? 1 : 0
	jump_latest_rows := (search_rows == 0 && show_jump_latest && chrome_budget > 0 && popup_len == 0 && width > 0 && dialog_len == 0) ? 1 : 0
	reserved_below_body := jump_latest_rows + search_rows
	chrome_available := chrome_budget - reserved_below_body
	footer_limit := rows < 12 ? 2 : 4
	chrome_rows := min(footer_len, min(chrome_available, footer_limit))
	loader_rows := (show_loader && rows >= 5 && chrome_available > chrome_rows) ? 1 : 0
	extra_rows := chrome_available - chrome_rows - loader_rows
	rule_rows := (rows >= 12 && width >= 4 && extra_rows > 0) ? 1 : 0
	popup_budget := extra_rows - rule_rows
	popup_rows := min(popup_len, popup_budget / 2)
	queued_rows := min(min(queued_len, PENDING_MAX_VISIBLE), popup_budget - popup_rows)
	available_body_rows := max(rows - (header_rows + input_rows + chrome_rows + loader_rows + popup_rows + queued_rows + rule_rows + reserved_below_body), 0)
	layout.search_rows = search_rows
	layout.jump_latest_rows = jump_latest_rows
	layout.chrome_rows = chrome_rows
	layout.loader_rows = loader_rows
	layout.rule_rows = rule_rows
	layout.popup_rows = popup_rows
	layout.queued_rows = queued_rows
	layout.input_rows = input_rows
	layout.body_rows = available_body_rows
	return layout
}

Transcript_Line :: struct {
	wrapped:      string,
	prefix:       int,
	added_gutter: int,
	selectable:   bool,
	kind:         Tool_Row_Kind,
	has_kind:     bool,
}

limit_wrapped_rows :: proc(wrapped: string, limit: int, has_limit: bool) -> string {
	if !has_limit || limit == max(int) {
		return wrapped
	}
	if limit <= 0 {
		return ""
	}
	lines_seen := 0
	i := 0
	for i < len(wrapped) {
		nl := strings.index_byte(wrapped[i:], '\n')
		if nl < 0 {
			return wrapped
		}
		lines_seen += 1
		if lines_seen == limit {
			return wrapped[:i + nl]
		}
		i += nl + 1
	}
	return wrapped
}

// 读取下一个可见字符，跳过字符前的 ANSI 序列。
transcript_prefix_glyph :: proc(text: string, index: ^int) -> (cp: rune, ok: bool) {
	for index^ < len(text) {
		if text[index^] == 0x1b {
			index^ = skip_escape_sequence(text, index^)
			continue
		}
		step := decode_utf8_step(text[index^:])
		if step.len == 0 || !step.valid {
			index^ += max(step.len, 1)
			return 0, false
		}
		index^ += step.len
		return step.cp, true
	}
	return 0, false
}

// 识别 Markdown 列表标记或引用竖线，返回首行前缀、续行前缀和前缀列宽。
transcript_hanging_prefix :: proc(
	text: string,
	arena: runtime.Allocator,
) -> (prefix: string, continuation: string, cols: int, ok: bool) {
	i := 0
	glyph0, glyph0_ok := transcript_prefix_glyph(text, &i)
	if !glyph0_ok {
		return
	}
	repeat_prefix := false
	switch glyph0 {
	case '•', '☐', '☑':
		next, next_ok := transcript_prefix_glyph(text, &i)
		if !next_ok || next != ' ' {
			return
		}
	case '│', '┃':
		next, next_ok := transcript_prefix_glyph(text, &i)
		if !next_ok || next != ' ' {
			return
		}
		repeat_prefix = true
	case:
		if glyph0 < '0' || glyph0 > '9' {
			return
		}
		digits := 1
		for {
			if digits > 3 {
				return
			}
			next, next_ok := transcript_prefix_glyph(text, &i)
			if !next_ok {
				return
			}
			if next >= '0' && next <= '9' {
				digits += 1
				continue
			}
			if next != '.' {
				return
			}
			break
		}
		tail, tail_ok := transcript_prefix_glyph(text, &i)
		if !tail_ok || tail != ' ' {
			return
		}
	}
	prefix = text[:i]
	cols = visible_width(prefix)
	if cols <= 0 {
		return "", "", 0, false
	}
	if repeat_prefix {
		if strings.contains(prefix, "\x1b") {
			continuation = strings.concatenate({prefix, "\x1b[0m"}, arena)
		} else {
			continuation = prefix
		}
	} else {
		b: strings.Builder
		strings.builder_init_none(&b, arena)
		for _ in 0 ..< cols {
			strings.write_byte(&b, ' ')
		}
		continuation = strings.to_string(b)
	}
	return prefix, continuation, cols, true
}

// 普通文本按宽度折行；列表项和引用块保留悬挂缩进。
wrap_transcript_line :: proc(arena: runtime.Allocator, text: string, max_width: int) -> string {
	width := max(1, max_width)
	if visible_width(text) <= width {
		return wrap_ansi_alloc(text, width, arena)
	}
	prefix, continuation, cols, ok := transcript_hanging_prefix(text, arena)
	if !ok || width <= cols + 4 {
		return wrap_ansi_alloc(text, width, arena)
	}
	rest := text[len(prefix):]
	wrapped := wrap_ansi_alloc(rest, width - cols, arena)
	out: strings.Builder
	strings.builder_init_none(&out, arena)
	pos := 0
	first := true
	for {
		line, line_ok := next_line(wrapped, &pos)
		if !line_ok {
			break
		}
		if !first {
			strings.write_byte(&out, '\n')
		}
		strings.write_string(&out, first ? prefix : continuation)
		strings.write_string(&out, line)
		first = false
	}
	return strings.to_string(out)
}

format_transcript_line :: proc(
	arena: runtime.Allocator,
	view: ^Conversation_View,
	id: Maybe(int),
	text: string,
	width: int,
) -> Transcript_Line {
	gutter := width >= 3 ? 2 : 0
	line_id, has_id := id.?
	if has_id {
		if diff, is_diff := conv_diff_at(view, line_id); is_diff {
			return Transcript_Line{
				wrapped = diff_format_row(arena, view.frame_theme, diff, width),
				prefix = gutter,
				selectable = diff.kind != .columns,
				kind = .text,
				has_kind = true,
			}
		}
		if raw, is_table := conv_table_source_at(view, line_id); is_table {
			return Transcript_Line{
				wrapped = md_render_table_alloc(arena, view.frame_theme, raw, width),
				prefix = gutter,
				selectable = true,
			}
		}
		if raw, is_panel := conv_user_panel_source_at(view, line_id); is_panel {
			rendered := format_user_echo_alloc(arena, view.frame_theme, raw, width + 1)
			return Transcript_Line{
				wrapped = strings.trim_right(rendered, "\n"),
				prefix = gutter,
				selectable = true,
			}
		}
	}
	kind: Tool_Row_Kind
	has_kind := false
	if has_id {
		kind, has_kind = conv_tool_row_kind(view, line_id)
	}
	limit := 0
	has_limit := false
	if has_id {
		limit, has_limit = conv_tool_body_row_limit(view, line_id)
	}
	wrap_width := has_limit ? conv_tool_body_width(width) : max(1, width)
	limited: string
	if has_limit {
		limited = limit_wrapped_rows(wrap_ansi_alloc(text, wrap_width, arena), limit, has_limit)
	} else {
		limited = wrap_transcript_line(arena, text, wrap_width)
	}
	return Transcript_Line{
		wrapped = limited,
		prefix = has_limit ? gutter : 0,
		added_gutter = has_limit ? gutter : 0,
		selectable = !(has_kind && kind == .hint),
		kind = kind,
		has_kind = has_kind,
	}
}

transcript_line_height :: proc(
	arena: runtime.Allocator,
	view: ^Conversation_View,
	id: Maybe(int),
	text: string,
	width: int,
	limit: int,
	has_limit: bool,
) -> int {
	if line_id, has_id := id.?; has_id {
		if diff, is_diff := conv_diff_at(view, line_id); is_diff {
			return diff_row_height(diff, width)
		}
		if raw, is_table := conv_table_source_at(view, line_id); is_table {
			rendered := md_render_table_alloc(arena, view.frame_theme, raw, width)
			return 1 + strings.count(rendered, "\n")
		}
		if raw, is_panel := conv_user_panel_source_at(view, line_id); is_panel {
			rendered := format_user_echo_alloc(arena, view.frame_theme, raw, width + 1)
			return 1 + strings.count(strings.trim_right(rendered, "\n"), "\n")
		}
	}
	wrap_width := has_limit ? conv_tool_body_width(width) : max(1, width)
	limited: string
	if has_limit {
		wrapped := wrap_ansi_alloc(text, wrap_width, arena)
		limited = limit_wrapped_rows(wrapped, limit, has_limit)
	} else {
		limited = wrap_transcript_line(arena, text, wrap_width)
	}
	return 1 + strings.count(limited, "\n")
}

layout_scrollbar :: proc(view: ^Conversation_View, width: int, body_start_row: int, body_rows: int, arena: runtime.Allocator) -> Maybe(Scrollbar) {
	clear(&view.scroll_rows)
	if width == 0 || body_rows == 0 {
		return nil
	}
	total := 0
	visible_end := 0
	page_end := conv_page_end(view)
	for id in view.first_id ..< conv_end(view) {
		text, ok := conv_line_at(view, id)
		if !ok {
			continue
		}
		limit, has_limit := conv_tool_body_row_limit(view, id)
		height, cached := conv_cached_row_height(view, id, width, limit, has_limit)
		if !cached {
			height = transcript_line_height(arena, view, id, text, width, limit, has_limit)
			conv_cache_row_height(view, id, width, limit, has_limit, height)
		}
		total += height
		append(&view.scroll_rows, Scroll_Row{id = id, end = total})
		if id < page_end {
			visible_end = total
			if id + 1 == page_end {
				visible_end -= min(view.anchor_skip, height - 1)
			}
		}
	}
	if len(view.pending) > 0 {
		total += transcript_line_height(arena, view, nil, string(view.pending[:]), width, 0, false)
	}
	view.visual_end = conv_is_following(view) ? total : visible_end
	bar, has_bar := scrollbar_init(body_start_row + 1, width + 1, body_rows, total, view.visual_end)
	return has_bar ? bar : nil
}

paint_scrollbar_row :: proc(allocator: runtime.Allocator, th: Theme, text: string, bar: Scrollbar, offset: int) -> string {
	on_thumb := offset >= bar.thumb && offset < bar.thumb + bar.thumb_height
	row: strings.Builder
	strings.builder_init_none(&row, allocator)
	strings.write_string(&row, text)
	pad := (bar.col - 1) - visible_width(text)
	for _ in 0 ..< pad {
		strings.write_byte(&row, ' ')
	}
	theme_paint(&row, th, on_thumb ? .accent : .border, on_thumb ? "┃" : "│")
	return strings.to_string(row)
}

top_visible_line_id :: proc(arena: runtime.Allocator, view: ^Conversation_View, width: int, body_rows: int) -> (top_id: Maybe(int)) {
	used_rows := 0
	id := conv_page_end(view)
	pending := conv_is_following(view) && len(view.pending) > 0
	for used_rows < body_rows && (pending || id > view.first_id) {
		line_id: Maybe(int)
		text: string
		if pending {
			text = string(view.pending[:])
			pending = false
		} else {
			id -= 1
			line_id = id
			t, ok := conv_line_at(view, id)
			if !ok {
				continue
			}
			text = t
		}
		limit := 0
		has_limit := false
		if lid, has_lid := line_id.?; has_lid {
			limit, has_limit = conv_tool_body_row_limit(view, lid)
		}
		height := transcript_line_height(arena, view, line_id, text, width, limit, has_limit)
		skip := 0
		if lid, has_lid := line_id.?; has_lid && lid + 1 == conv_page_end(view) {
			skip = min(view.anchor_skip, height - 1)
		}
		if used_rows + height - skip > body_rows {
			break
		}
		used_rows += height - skip
		if _, has_lid := line_id.?; has_lid {
			top_id = line_id
		}
	}
	return top_id
}

// --- 行组合与覆盖层 ---

append_pinned_user_row :: proc(rows_out: ^[dynamic]string, th: Theme, text: string, width: int, allocator: runtime.Allocator) {
	row: strings.Builder
	strings.builder_init_none(&row, allocator)
	theme_open(&row, th, .user_panel)
	strings.write_string(&row, text)
	for _ in 0 ..< width - visible_width(text) {
		strings.write_byte(&row, ' ')
	}
	theme_close(&row, th)
	append(rows_out, strings.to_string(row))
}

append_fullscreen_row :: proc(rows_out: ^[dynamic]string, line: string, width: int, allocator: runtime.Allocator) {
	row: strings.Builder
	strings.builder_init_none(&row, allocator)
	append_truncated_ansi(&row, line, width, "")
	append(rows_out, strings.to_string(row))
}

append_tool_panel_row :: proc(rows_out: ^[dynamic]string, th: Theme, text: string, width: int, kind: Tool_Row_Kind, allocator: runtime.Allocator) -> int {
	clipped: strings.Builder
	strings.builder_init_none(&clipped, allocator)
	append_truncated_ansi(&clipped, text, width, "")
	row: strings.Builder
	strings.builder_init_none(&row, allocator)
	theme_open(&row, th, .tool_panel)
	if kind == .hint {
		theme_open(&row, th, .tool_hint)
	}
	if kind == .output_title {
		theme_open(&row, th, .tool_output)
	}
	clipped_text := strings.to_string(clipped)
	pos := 0
	for pos < len(clipped_text) {
		if clipped_text[pos] == 0x1b {
			end := skip_escape_sequence(clipped_text, pos)
			seq := clipped_text[pos:end]
			strings.write_string(&row, seq)
			if seq == "\x1b[0m" || seq == "\x1b[m" {
				theme_open(&row, th, .tool_panel)
			}
			pos = end
		} else {
			strings.write_byte(&row, clipped_text[pos])
			pos += 1
		}
	}
	content_width := visible_width(clipped_text)
	for _ in 0 ..< width - content_width {
		strings.write_byte(&row, ' ')
	}
	theme_close(&row, th)
	append(rows_out, strings.to_string(row))
	return content_width
}

copied_notice_row :: proc(allocator: runtime.Allocator, th: Theme, base: string, width: int, label: string) -> string {
	row: strings.Builder
	strings.builder_init_none(&row, allocator)
	label_col := width - len(label)
	used := append_truncated_ansi(&row, base, max(label_col - 1, 0), "")
	for _ in 0 ..< label_col - used {
		strings.write_byte(&row, ' ')
	}
	theme_paint(&row, th, .tool_output, label)
	return strings.to_string(row)
}

append_rule_line :: proc(out: ^strings.Builder, th: Theme, cols: int) -> int {
	rule_w := max(4, cols - 1)
	theme_open(out, th, .border)
	for _ in 0 ..< rule_w {
		strings.write_string(out, "─")
	}
	theme_close(out, th)
	return rule_w
}

dim_row_alloc :: proc(allocator: runtime.Allocator, th: Theme, bg_row: string, width: int) -> string {
	if width == 0 || len(bg_row) == 0 {
		return ""
	}
	plain := strip_ansi(bg_row, allocator)
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	theme_open(&out, th, .muted)
	append_clipped_text(&out, plain, width)
	theme_close(&out, th)
	return strings.to_string(out)
}

append_plain_column_slice :: proc(out: ^strings.Builder, allocator: runtime.Allocator, plain: string, start_col, end_col: int) -> int {
	if end_col <= start_col {
		return 0
	}
	target_w := end_col - start_col
	col := 0
	emitted := 0
	i := 0
	for i < len(plain) && col < end_col {
		step := decode_utf8_step(plain[i:])
		step_len := max(step.len, 1)
		next_i := i + step_len
		w := codepoint_width(step.cp)
		next_col := col + w
		if w == 0 {
			if col > start_col && col <= end_col {
				strings.write_string(out, plain[i:next_i])
			}
		} else if next_col <= start_col {
		} else if col < start_col && next_col > start_col {
			overlap := min(next_col, end_col) - start_col
			for _ in 0 ..< overlap {
				strings.write_byte(out, ' ')
			}
			emitted += overlap
		} else if next_col > end_col {
			break
		} else {
			if step.valid {
				strings.write_string(out, plain[i:next_i])
			} else {
				strings.write_string(out, "\xef\xbf\xbd")
			}
			emitted += w
		}
		col = next_col
		i = next_i
	}
	_ = target_w
	return emitted
}

composite_overlay_row_alloc :: proc(
	allocator: runtime.Allocator,
	th: Theme,
	bg_row, fg_row: string,
	left_col, modal_w, width: int,
) -> string {
	if width == 0 {
		return ""
	}
	plain_bg := strip_ansi(bg_row, allocator)
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	clamped_left := min(left_col, width)
	if clamped_left > 0 {
		theme_open(&out, th, .muted)
		used_left := append_plain_column_slice(&out, allocator, plain_bg, 0, clamped_left)
		for _ in 0 ..< clamped_left - used_left {
			strings.write_byte(&out, ' ')
		}
		theme_close(&out, th)
	}
	avail_modal := min(modal_w, max(width - clamped_left, 0))
	used_modal := append_truncated_ansi(&out, fg_row, avail_modal, "")
	if th.mode != .none {
		strings.write_string(&out, "\x1b[0m")
	}
	for _ in 0 ..< avail_modal - used_modal {
		strings.write_byte(&out, ' ')
	}
	right_start := clamped_left + avail_modal
	if right_start < width && len(plain_bg) > 0 {
		right_tmp: strings.Builder
		strings.builder_init_none(&right_tmp, allocator)
		used_right := append_plain_column_slice(&right_tmp, allocator, plain_bg, right_start, width)
		if used_right > 0 {
			theme_open(&out, th, .muted)
			strings.write_string(&out, strings.to_string(right_tmp))
			theme_close(&out, th)
		}
	}
	return strings.to_string(out)
}

// --- 会话记录剪贴板提取 ---

transcript_copy_alloc :: proc(allocator: runtime.Allocator, view: ^Conversation_View, range: Selection_Range) -> (text: string, ok: bool) {
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	rows := view.scroll_rows[:]
	first := conv_scroll_index(view, range.first.row)
	start := 1
	if first > 0 && first - 1 < len(rows) {
		start = rows[first - 1].end + 1
	}
	have_line := false
	for row in rows[first:] {
		if start > range.last.row {
			break
		}
		id := row.id
		if id < view.first_id || id >= conv_end(view) {
			return "", false
		}
		line_text, line_ok := conv_line_at(view, id)
		if !line_ok {
			return "", false
		}
		width := max(view.frame_size.col - 1, 0)
		formatted := format_transcript_line(context.temp_allocator, view, id, line_text, width)
		if formatted.selectable {
			parts := split_wrapped_rows(formatted.wrapped, context.temp_allocator)
			row_num := start
			for part in parts {
				if row_num >= range.first.row && row_num <= range.last.row {
					last_col := min(width, visible_width(part) + formatted.added_gutter)
					hit := Selection_Row{id = id, prefix = formatted.prefix, width = last_col, selectable = true}
					if cols, has_cols := selection_range_columns(range, row_num, hit); has_cols {
						selected: strings.Builder
						strings.builder_init_none(&selected, allocator)
						cols_for_text := Selection_Columns{
							start = cols.start - formatted.added_gutter,
							end = cols.end - formatted.added_gutter,
						}
						selection_append_cells(&selected, part, cols_for_text)
						selected_text := strings.to_string(selected)
						if len(selected_text) > 0 {
							if have_line {
								strings.write_byte(&out, '\n')
							}
							strings.write_string(&out, selected_text)
							have_line = true
						}
					}
				}
				row_num += 1
			}
		}
		start = row.end + 1
	}
	result := strings.to_string(out)
	if len(strings.trim(result, "\n")) == 0 {
		return "", false
	}
	return result, true
}

// --- 全屏帧绘制 ---

render_fullscreen_conversation :: proc(
	allocator: runtime.Allocator,
	painter: ^Fullscreen_Renderer,
	view: ^Conversation_View,
	editor: ^Editor_State,
	loader: string,
	dialog: []string,
	popup: []string,
	footer: []string,
	queued: []Pending_Preview,
	th: Theme,
	search_line: Maybe(string),
	search_query: Maybe(string),
	dialog_placement: Dialog_Placement,
) {
	a := context.temp_allocator
	_ = allocator
	size := term_size()
	rows := max(1, size.row)
	width := max(0, size.col - 1)
	view.frame_theme = th
	if size.row != view.frame_size.row || size.col != view.frame_size.col {
		conv_clear_copied_notice(view)
		conv_clear_mouse_gesture(view)
	}
	conv_layout_tools(view, width)
	display := editor_display_text_alloc(editor, a, width)
	editor_text := display.text
	prompt := prompt_layout_build(a, editor_text, display.cursor, width)
	defer prompt_layout_destroy(&prompt)
	prompt_rows := len(prompt.rows)
	header_rows := rows >= 3 ? 1 : 0
	show_loader := len(loader) > 0
	layout := fullscreen_chrome_layout(rows, width, header_rows, len(dialog), len(footer), len(popup), len(queued), search_line != nil, !conv_is_following(view), prompt_rows, show_loader)

	search_rows := layout.search_rows
	jump_latest_rows := layout.jump_latest_rows
	chrome_rows := layout.chrome_rows
	loader_rows := layout.loader_rows
	rule_rows := layout.rule_rows
	popup_rows := layout.popup_rows
	queued_rows := layout.queued_rows
	body_rows := layout.body_rows
	input_rows := layout.input_rows
	notice_label := conv_notice_text(view)
	prefix_width := prompt_prefix_width(width)
	show_notice := view.copy_notice_until_ms != 0 && len(notice_label) > 0 && width >= len(notice_label) && len(dialog) == 0
	notice_on_rule := show_notice && rule_rows > 0
	notice_on_editor := show_notice && !notice_on_rule && prompt_rows == 1 && width >= prefix_width + len(notice_label) + 2

	view.body_height = max(1, body_rows)
	view.pinned_hit_row = nil
	view.pinned_header_rows = 0
	view.jump_latest_row = (len(dialog) == 0 && jump_latest_rows > 0 && width > 0) ? header_rows + body_rows + 1 : 0
	hit_rows := make([]Maybe(Selection_Row), rows, a)

	rows_out := make([dynamic]string, 0, rows, a)
	if header_rows > 0 {
		append_fullscreen_row(&rows_out, "Conversation · PgUp / PgDn / End", width, a)
	}

	Body_Line :: struct {
		text: string,
		hit:  Selection_Row,
		kind: Tool_Row_Kind,
		has_kind: bool,
	}
	body := make([dynamic]Body_Line, 0, body_rows, a)
	body_start_row := len(rows_out)
	scrollbar: Maybe(Scrollbar) = nil
	if len(dialog) == 0 {
		scrollbar = layout_scrollbar(view, width, body_start_row, body_rows, a)
	}
	if _, has_bar := scrollbar.?; !has_bar {
		view.scrollbar_grab = nil
	}
	{
		id := conv_page_end(view)
		pending := conv_is_following(view) && len(view.pending) > 0
		for len(body) < body_rows && (pending || id > view.first_id) {
			line_id: Maybe(int)
			text: string
			if pending {
				text = string(view.pending[:])
				pending = false
			} else {
				id -= 1
				line_id = id
				t, ok := conv_line_at(view, id)
				if !ok {
					continue
				}
				text = t
			}
			formatted := format_transcript_line(a, view, line_id, text, width)
			skip := 0
			if lid, has_lid := line_id.?; has_lid && lid + 1 == conv_page_end(view) {
				skip = view.anchor_skip
			}
			wrapped_lines := split_wrapped_rows(formatted.wrapped, a)
			if skip >= len(wrapped_lines) {
				continue
			}
			visible_rows := len(wrapped_lines) - skip
			if visible_rows <= 0 {
				continue
			}
			wrap_from_end := skip
			for li := visible_rows - 1; li >= 0 && len(body) < body_rows; li -= 1 {
				wrapped_line := wrapped_lines[li]
				rendered := wrapped_line
				if formatted.added_gutter != 0 {
					tool_line: strings.Builder
					strings.builder_init_none(&tool_line, a)
					theme_paint(&tool_line, th, .border, "│ ")
					strings.write_string(&tool_line, wrapped_line)
					rendered = strings.to_string(tool_line)
				}
				if query, has_query := search_query.?; has_query && len(query) > 0 {
					if _, has_lid := line_id.?; has_lid {
						rendered = search_highlight_alloc(a, th, rendered, query)
					}
				}
				append(&body, Body_Line{
					text = rendered,
					hit = Selection_Row{
						id = line_id,
						wrap_from_end = wrap_from_end,
						prefix = formatted.prefix,
						selectable = formatted.selectable,
					},
					kind = formatted.kind,
					has_kind = formatted.has_kind,
				})
				wrap_from_end += 1
			}
		}
		index := len(body)
		for index > 0 {
			index -= 1
			line := body[index]
			row := len(rows_out)
			if line.has_kind {
				line.hit.width = append_tool_panel_row(&rows_out, th, line.text, width, line.kind, a)
			} else {
				append_fullscreen_row(&rows_out, line.text, width, a)
				line.hit.width = visible_width(rows_out[row])
			}
			line.hit.visual = max(view.visual_end - index, 0)
			line.hit.fingerprint = hash.fnv64a(transmute([]u8)rows_out[row], 0)
			if len(dialog) == 0 {
				hit_rows[row] = line.hit
			}
		}
		for _ in len(body) ..< body_rows {
			append(&rows_out, "")
		}
	}
	dialog_frame: Maybe(Dialog_Frame) = nil
	if len(dialog) > 0 && body_rows > 0 {
		shown_dialog_rows := min(len(dialog), body_rows)
		modal_w := 0
		for line in dialog[:shown_dialog_rows] {
			modal_w = max(modal_w, visible_width(line))
		}
		modal_w = min(modal_w, width)
		top_offset := 0
		switch dialog_placement {
		case .centered:
			top_offset = max(body_rows - shown_dialog_rows, 0) / 2
		case .bottom_sheet:
			top_offset = max(body_rows - shown_dialog_rows, 0)
		}
		left_col := max(width - modal_w, 0) / 2
		if shown_dialog_rows == len(dialog) {
			dialog_frame = Dialog_Frame{row = body_start_row + top_offset + 1, col = left_col + 1, width = modal_w}
		}
		for r in 0 ..< body_rows {
			row_idx := body_start_row + r
			if r >= top_offset && r < top_offset + shown_dialog_rows {
				rows_out[row_idx] = composite_overlay_row_alloc(a, th, rows_out[row_idx], dialog[r - top_offset], left_col, modal_w, width)
			} else if dialog_placement == .centered {
				rows_out[row_idx] = dim_row_alloc(a, th, rows_out[row_idx], width)
			}
		}
	}
	if gesture, has_gesture := view.mouse_gesture.?; has_gesture {
		same_size := size.row == view.frame_size.row && size.col == view.frame_size.col
		if !same_size || (!gesture.scrolling && !selection_gesture_same_rows(view.hit_rows[:], hit_rows)) {
			view.mouse_gesture = nil
		} else if sel, has_sel := selection_gesture_visual_range(gesture, hit_rows); has_sel {
			for maybe_hit, row_index in hit_rows {
				hit, has_hit := maybe_hit.?
				if !has_hit {
					continue
				}
				if cols, has_cols := selection_range_columns(sel, row_index + 1, hit); has_cols {
					rows_out[row_index] = selection_highlight_alloc(a, rows_out[row_index], cols)
				}
			}
		}
	}
	if bar, has_bar := scrollbar.?; has_bar {
		for offset in 0 ..< body_rows {
			rows_out[body_start_row + offset] = paint_scrollbar_row(a, th, rows_out[body_start_row + offset], bar, offset)
		}
	}
	if search_rows > 0 {
		if line, has_line := search_line.?; has_line {
			append_fullscreen_row(&rows_out, line, width, a)
		}
	}
	if search_rows == 0 && jump_latest_rows > 0 && width > 0 {
		button: strings.Builder
		strings.builder_init_none(&button, a)
		theme_paint(&button, th, .accent, "[↓ Jump to latest (End)]")
		append_fullscreen_row(&rows_out, strings.to_string(button), width, a)
	}
	if loader_rows > 0 {
		append_fullscreen_row(&rows_out, loader, width, a)
	}
	for preview in queued[:min(queued_rows, len(queued))] {
		var_line: strings.Builder
		strings.builder_init_none(&var_line, a)
		theme_open(&var_line, th, .muted)
		append_pending_preview(&var_line, preview, width)
		theme_close(&var_line, th)
		append(&rows_out, strings.to_string(var_line))
	}
	view.popup_row = len(rows_out) + 1
	view.popup_rows = popup_rows
	for p in 0 ..< min(popup_rows, len(popup)) {
		append_fullscreen_row(&rows_out, popup[p], width, a)
	}
	if rule_rows > 0 {
		rule: strings.Builder
		strings.builder_init_none(&rule, a)
		_ = append_rule_line(&rule, th, size.col)
		if notice_on_rule {
			append(&rows_out, copied_notice_row(a, th, strings.to_string(rule), width, notice_label))
		} else {
			append(&rows_out, strings.to_string(rule))
		}
	}
	editor_row := len(rows_out)
	first_visible := prompt_layout_first_visible(prompt, view.prompt_frame.first_visible, input_rows)
	if input_rows > 0 {
		for offset in 0 ..< input_rows {
			idx := first_visible + offset
			if idx >= len(prompt.rows) {
				append(&rows_out, "")
				continue
			}
			row := prompt.rows[idx]
			line: strings.Builder
			strings.builder_init_none(&line, a)
			if prefix_width > 0 {
				if idx != 0 {
					strings.write_string(&line, "  ")
				} else {
					theme_paint(&line, th, .accent, "> ")
				}
			}
			if sel_start, sel_end, has_sel := editor_selected_range(editor); has_sel {
				prompt_row_append_text_selected(&line, row, editor_text, width, sel_start, sel_end, th.mode != .none)
			} else {
				prompt_row_append_text(&line, row, editor_text, width)
			}
			if idx == first_visible && notice_on_editor {
				append_fullscreen_row(&rows_out, copied_notice_row(a, th, strings.to_string(line), width, notice_label), width, a)
			} else {
				append_fullscreen_row(&rows_out, strings.to_string(line), width, a)
			}
		}
	}
	if len(footer) > 0 && chrome_rows > 0 {
		start_index := 0
		if chrome_rows < len(footer) {
			start_index = len(footer) - chrome_rows
		}
		for index in start_index ..< min(start_index + chrome_rows, len(footer)) {
			append_fullscreen_row(&rows_out, footer[index], width, a)
		}
	}
	// 行不足时补空行，超出时裁剪到终端行数。
	for len(rows_out) < rows {
		append(&rows_out, "")
	}
	if len(rows_out) > rows {
		resize(&rows_out, rows)
	}
	cursor := Cursor{
		row = editor_row + prompt.cursor_row - first_visible,
		col = prompt.cursor_col,
	}
	if len(dialog) > 0 {
		renderer_render(painter, rows_out[:], nil, size.col)
	} else {
		renderer_render(painter, rows_out[:], cursor, size.col)
	}
	clear(&view.hit_rows)
	for r in hit_rows {
		append(&view.hit_rows, r)
	}
	view.frame_size = size
	if gesture, has_gesture := view.mouse_gesture.?; has_gesture {
		gesture.scrolling = false
		view.mouse_gesture = gesture
	}
	view.scrollbar = scrollbar
	view.dialog_frame = dialog_frame
	// 保存输入区命中帧，供鼠标点击/拖选使用。
	prompt_frame_clear(&view.prompt_frame)
	clickable_prompt := len(dialog) == 0 && search_line == nil
	if clickable_prompt {
		for idx in first_visible ..< min(first_visible + input_rows, len(prompt.rows)) {
			append(&view.prompt_frame.rows, prompt.rows[idx])
		}
		append(&view.prompt_frame.text, editor_text)
	}
	view.prompt_frame.first_visible = first_visible
	if clickable_prompt {
		view.prompt_frame.screen_row = editor_row + 1
	}
}

split_wrapped_rows :: proc(wrapped: string, a: runtime.Allocator) -> []string {
	lines := make([dynamic]string, 0, 4, a)
	if len(wrapped) == 0 {
		append(&lines, "")
		return lines[:]
	}
	pos := 0
	for {
		line, ok := next_line(wrapped, &pos)
		if !ok {
			break
		}
		append(&lines, line)
	}
	if len(lines) == 0 {
		append(&lines, "")
	}
	return lines[:]
}
