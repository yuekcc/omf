// 有界的会话记录 ring、工具折叠、滚动锚点、置顶用户消息和搜索命中。
package tui

import "base:runtime"
import "core:strings"

CONV_DEFAULT_MAX_LINES :: 32_768
CONV_MAX_LINE_BYTES      :: 8192
CONV_MAX_TOOL_LINES      :: 512
CONV_COMPACT_TOOL_ROWS   :: 2

Fold_Row :: enum {
	always,
	output_title,
	body,
	hint,
	expanded_limit,
	diff_row,
	diff_columns,
	diff_hint,
	detail_body,
	detail_hint,
	markdown,
	table_block,
	user_panel,
}

Row_Measure :: struct {
	width:  int,
	limit:  int, // -1 表示无限制
	height: int,
}

Conv_Line :: struct {
	text:            string,
	tool_id:         string,
	fold:            Fold_Row,
	compact_rows:    int,
	preview_budget:  u8,
	foldable:        bool,
	diff_right:      string,
	diff_kind:       Diff_Kind,
	diff_emphasize:  bool,
	markdown_source: string,
	row_measure:     Maybe(Row_Measure),
	wrap_width:      int,
	wrap_rows:       int,
}

Pinned_User :: struct {
	text: string,
	row:  int,
}

Scroll_Row :: struct {
	id:  int,
	end: int,
}

Scrollbar :: struct {
	row:         int,
	col:         int,
	height:      int,
	thumb:       int,
	thumb_height: int,
	total:       int,
	page_end:    int,
}

scrollbar_init :: proc(row, col, height, total, page_end: int) -> (bar: Scrollbar, ok: bool) {
	if height < 2 || total <= height {
		return bar, false
	}
	thumb_height := min(height - 1, max(1, height * height / total))
	value := min(page_end - height, total - height)
	scale_to := height - thumb_height
	from := total - height
	thumb := int((i64(max(value, 0)) * i64(scale_to) + i64(from) / 2) / i64(from))
	return Scrollbar{
		row = row,
		col = col,
		height = height,
		thumb = thumb,
		thumb_height = thumb_height,
		total = total,
		page_end = page_end,
	}, true
}

scrollbar_contains :: proc(bar: Scrollbar, row, col: int) -> bool {
	return col == bar.col && row >= bar.row && row - bar.row < bar.height
}

Dialog_Frame :: struct {
	row:   int,
	col:   int,
	width: int,
}

Conversation_View :: struct {
	allocator:            runtime.Allocator,
	lines:                [dynamic]Conv_Line,
	first:                int,
	first_id:             int,
	max_lines_cap:        int,
	hit_rows:             [dynamic]Maybe(Selection_Row),
	link_spans:           [dynamic]Link_Span,
	prompt_frame:         Prompt_Frame,
	dialog_frame:         Maybe(Dialog_Frame),
	mouse_gesture:        Maybe(Selection_Gesture),
	scrollbar:            Maybe(Scrollbar),
	scrollbar_grab:       Maybe(int),
	scroll_rows:          [dynamic]Scroll_Row,
	copy_notice_until_ms: i64,
	notice_text:          [96]u8,
	notice_len:           int,
	popup_row:            int,
	popup_rows:           int,
	jump_latest_row:      int,
	pinned_hit_row:       Maybe(int),
	pinned_header_rows:   int,
	frame_size:           Size,
	pinned_users:         [dynamic]Pinned_User,
	pinned_head:          int,
	user_rows:            [dynamic]int,
	user_rows_head:       int,
	user_nav_row:         Maybe(int),
	search_hit_row:       Maybe(int),
	pending:              [dynamic]u8,
	pending_clipped:      bool,
	expanded_tools:       map[string]bool,
	tools_expanded:       bool,
	detail_expanded:      Maybe(bool),
	anchor:               Maybe(int),
	anchor_skip:          int,
	body_height:          int,
	visual_end:           int,
	frame_theme:          Theme,
	tool_layout_width:    int,
	tool_layout_end:      int,
	max_lines_cap_ready:  bool,
}

conv_init :: proc(allocator: runtime.Allocator) -> Conversation_View {
	v: Conversation_View
	v.allocator = allocator
	v.max_lines_cap = CONV_DEFAULT_MAX_LINES
	v.body_height = 1
	v.dialog_frame = nil
	v.mouse_gesture = nil
	v.scrollbar = nil
	v.scrollbar_grab = nil
	v.anchor = nil
	v.search_hit_row = nil
	v.user_nav_row = nil
	v.pinned_hit_row = nil
	v.detail_expanded = nil
	v.frame_theme = theme_init(.none)
	conv_line_init_buffers(&v)
	return v
}

conv_line_init_buffers :: proc(v: ^Conversation_View) {
	v.lines = make([dynamic]Conv_Line, 0, 64, v.allocator)
	v.hit_rows = make([dynamic]Maybe(Selection_Row), 0, 32, v.allocator)
	v.link_spans = make([dynamic]Link_Span, 0, 8, v.allocator)
	v.scroll_rows = make([dynamic]Scroll_Row, 0, 64, v.allocator)
	v.pinned_users = make([dynamic]Pinned_User, 0, 8, v.allocator)
	v.user_rows = make([dynamic]int, 0, 16, v.allocator)
	v.pending = make([dynamic]u8, 0, 128, v.allocator)
	prompt_frame_init(&v.prompt_frame, v.allocator)
	v.expanded_tools = make(map[string]bool, v.allocator)
}

conv_line_deinit :: proc(line: ^Conv_Line, allocator: runtime.Allocator) {
	if len(line.text) > 0 {
		delete(line.text, allocator)
	}
	if len(line.tool_id) > 0 {
		delete(line.tool_id, allocator)
	}
	if len(line.diff_right) > 0 {
		delete(line.diff_right, allocator)
	}
	if len(line.markdown_source) > 0 {
		delete(line.markdown_source, allocator)
	}
	line^ = {}
}

conv_clear :: proc(v: ^Conversation_View) {
	for &line in v.lines {
		conv_line_deinit(&line, v.allocator)
	}
	clear(&v.lines)
	clear(&v.hit_rows)
	clear_link_spans(v)
	prompt_frame_clear(&v.prompt_frame)
	v.dialog_frame = nil
	v.mouse_gesture = nil
	v.copy_notice_until_ms = 0
	v.notice_len = 0
	v.frame_size = {}
	v.popup_rows = 0
	v.jump_latest_row = 0
	v.pinned_hit_row = nil
	v.pinned_header_rows = 0
	v.first = 0
	v.first_id = 0
	v.tool_layout_end = 0
	v.anchor = nil
	v.anchor_skip = 0
	v.scrollbar = nil
	v.scrollbar_grab = nil
	clear(&v.scroll_rows)
	v.search_hit_row = nil
	v.user_nav_row = nil
	clear(&v.pending)
	v.pending_clipped = false
	for k in v.expanded_tools {
		delete(k, v.allocator)
	}
	clear(&v.expanded_tools)
	for i in v.pinned_head ..< len(v.pinned_users) {
		delete(v.pinned_users[i].text, v.allocator)
	}
	clear(&v.pinned_users)
	clear(&v.user_rows)
	v.pinned_head = 0
	v.user_rows_head = 0
}

conv_destroy :: proc(v: ^Conversation_View) {
	conv_clear(v)
	delete(v.lines)
	delete(v.hit_rows)
	delete(v.link_spans)
	delete(v.scroll_rows)
	delete(v.pinned_users)
	delete(v.user_rows)
	delete(v.pending)
	delete(v.expanded_tools)
	prompt_frame_destroy(&v.prompt_frame)
	v^ = {}
}

conv_line_slot :: proc(v: ^Conversation_View, id: int) -> int {
	if v.max_lines_cap <= 0 {
		return 0
	}
	return (v.first + (id - v.first_id)) % v.max_lines_cap
}

conv_line :: proc(v: ^Conversation_View, id: int) -> ^Conv_Line {
	return &v.lines[conv_line_slot(v, id)]
}

conv_end :: proc(v: ^Conversation_View) -> int {
	return v.first_id + len(v.lines)
}

// conv_normalize 把环形缓冲整理回从物理下标 0 开始的顺序。
@(private)
conv_normalize :: proc(v: ^Conversation_View) {
	if v.first == 0 {
		return
	}
	ordered := make([dynamic]Conv_Line, 0, len(v.lines), v.allocator)
	for id in v.first_id ..< conv_end(v) {
		append(&ordered, v.lines[conv_line_slot(v, id)])
	}
	delete(v.lines)
	v.lines = ordered
	v.first = 0
}

// conv_rewind 删掉 id 及其之后的行，供宿主重画流式输出块。
conv_rewind :: proc(v: ^Conversation_View, id: int) {
	target := max(id, v.first_id)
	if target >= conv_end(v) {
		return
	}
	conv_normalize(v)
	for conv_end(v) > target {
		last := len(v.lines) - 1
		conv_line_deinit(&v.lines[last], v.allocator)
		resize(&v.lines, last)
	}
	if hit, ok := v.search_hit_row.?; ok && hit >= conv_end(v) {
		v.search_hit_row = nil
	}
	if nav, ok := v.user_nav_row.?; ok && nav >= conv_end(v) {
		v.user_nav_row = nil
	}
	if anchor, ok := v.anchor.?; ok && anchor > target {
		v.anchor = target
	}
}

conv_page_end :: proc(v: ^Conversation_View) -> int {
	anchor, has_anchor := v.anchor.?
	base := has_anchor ? max(anchor, v.first_id) : conv_end(v)
	return min(base, conv_end(v))
}

conv_is_following :: proc(v: ^Conversation_View) -> bool {
	_, has_anchor := v.anchor.?
	return !has_anchor
}

conv_clear_mouse_gesture :: proc(v: ^Conversation_View) {
	v.mouse_gesture = nil
	v.scrollbar_grab = nil
}

conv_follow_latest :: proc(v: ^Conversation_View) {
	conv_clear_mouse_gesture(v)
	v.anchor = nil
	v.anchor_skip = 0
	v.user_nav_row = nil
}

conv_show_notice :: proc(v: ^Conversation_View, text: string, now_ms: i64) {
	v.notice_len = min(len(text), len(v.notice_text))
	for i in 0 ..< v.notice_len {
		v.notice_text[i] = text[i]
	}
	v.copy_notice_until_ms = now_ms + 1400
}

conv_show_copied_notice :: proc(v: ^Conversation_View, now_ms: i64) {
	conv_show_notice(v, "Copied", now_ms)
}

conv_notice_text :: proc(v: ^Conversation_View) -> string {
	return string(v.notice_text[:v.notice_len])
}

conv_clear_copied_notice :: proc(v: ^Conversation_View) {
	v.copy_notice_until_ms = 0
	v.notice_len = 0
}

conv_expire_copied_notice :: proc(v: ^Conversation_View, now_ms: i64) -> bool {
	if v.copy_notice_until_ms == 0 || now_ms < v.copy_notice_until_ms {
		return false
	}
	v.copy_notice_until_ms = 0
	v.notice_len = 0
	return true
}

conv_record_pinned_user :: proc(v: ^Conversation_View, text: string, row: int) {
	first_line := text
	if nl := strings.index_byte(text, '\n'); nl >= 0 {
		first_line = text[:nl]
	}
	clipped: strings.Builder
	strings.builder_init_none(&clipped, v.allocator)
	append_clipped_text(&clipped, first_line, 256)
	preview := safe_utf8_alloc(strings.to_string(clipped), v.allocator)
	strings.builder_destroy(&clipped)
	append(&v.pinned_users, Pinned_User{text = preview, row = row})
}

conv_drop_expired_user_entries :: proc(v: ^Conversation_View) {
	for v.pinned_head < len(v.pinned_users) && v.pinned_users[v.pinned_head].row < v.first_id {
		delete(v.pinned_users[v.pinned_head].text, v.allocator)
		v.pinned_head += 1
	}
	if v.pinned_head > 64 && v.pinned_head * 2 >= len(v.pinned_users) {
		live := len(v.pinned_users) - v.pinned_head
		copy(v.pinned_users[:live], v.pinned_users[v.pinned_head:])
		resize(&v.pinned_users, live)
		v.pinned_head = 0
	}
	for v.user_rows_head < len(v.user_rows) && v.user_rows[v.user_rows_head] < v.first_id {
		v.user_rows_head += 1
	}
	if v.user_rows_head > 64 && v.user_rows_head * 2 >= len(v.user_rows) {
		live := len(v.user_rows) - v.user_rows_head
		copy(v.user_rows[:live], v.user_rows[v.user_rows_head:])
		resize(&v.user_rows, live)
		v.user_rows_head = 0
	}
}

conv_append_line :: proc(v: ^Conversation_View, text: string, tool_id: string, fold: Fold_Row) {
	owned := strings.clone(text, v.allocator)
	tool_owned := ""
	if len(tool_id) > 0 {
		tool_owned = strings.clone(tool_id, v.allocator)
	}
	line := Conv_Line{text = owned, tool_id = tool_owned, fold = fold, row_measure = nil}
	if len(v.lines) >= v.max_lines_cap {
		conv_clear_mouse_gesture(v)
		conv_line_deinit(&v.lines[v.first], v.allocator)
		v.lines[v.first] = line
		v.first = (v.first + 1) % v.max_lines_cap
		v.first_id += 1
		conv_drop_expired_user_entries(v)
		if hit, ok := v.search_hit_row.?; ok && hit < v.first_id {
			v.search_hit_row = nil
		}
		if nav, ok := v.user_nav_row.?; ok && nav < v.first_id {
			v.user_nav_row = nil
		}
	} else {
		append(&v.lines, line)
	}
}

conv_append_pending :: proc(v: ^Conversation_View, text: string) {
	if v.pending_clipped {
		return
	}
	remaining := (CONV_MAX_LINE_BYTES - 3) - len(v.pending)
	prefix := utf8_prefix_max_bytes(text, max(remaining, 0))
	prefix_len := len(prefix)
	if prefix_len > 0 {
		append(&v.pending, ..transmute([]u8)prefix)
	}
	if prefix_len < len(text) {
		for b in transmute([]u8)string("…") {
			append(&v.pending, b)
		}
		v.pending_clipped = true
	}
}

conv_flush_line :: proc(v: ^Conversation_View, tool_id: string) {
	conv_append_line(v, string(v.pending[:]), tool_id, .always)
	clear(&v.pending)
	v.pending_clipped = false
}

conv_flush :: proc(v: ^Conversation_View) {
	conv_flush_line(v, "")
}

conv_append_text :: proc(v: ^Conversation_View, text: string) {
	rest := text
	for {
		nl := strings.index_byte(rest, '\n')
		if nl < 0 {
			break
		}
		line := strings.trim_right(rest[:nl], "\r")
		conv_append_pending(v, line)
		conv_flush(v)
		rest = rest[nl + 1:]
	}
	conv_append_pending(v, rest)
}

// conv_append_markdown_text 把渲染好的 Markdown 文本按行追加为 .markdown 行，让链接可点击。
conv_append_markdown_text :: proc(v: ^Conversation_View, text: string) {
	if len(v.pending) > 0 {
		conv_flush(v)
	}
	rest := text
	for {
		line := rest
		has_more := false
		if nl := strings.index_byte(rest, '\n'); nl >= 0 {
			line = rest[:nl]
			rest = rest[nl + 1:]
			has_more = true
		}
		line = strings.trim_right(line, "\r")
		if len(line) > CONV_MAX_LINE_BYTES - 3 {
			prefix := utf8_prefix_max_bytes(line, CONV_MAX_LINE_BYTES - 3)
			clipped := strings.concatenate({prefix, "…"}, v.allocator)
			conv_append_line(v, clipped, "", .markdown)
			delete(clipped, v.allocator)
		} else {
			conv_append_line(v, line, "", .markdown)
		}
		if !has_more {
			break
		}
	}
}

conv_append_tool_text :: proc(v: ^Conversation_View, text: string, id: string) {
	rest := text
	if len(v.pending) > 0 && (len(rest) == 0 || rest[0] != '\n') {
		conv_flush(v)
	}
	for {
		nl := strings.index_byte(rest, '\n')
		if nl < 0 {
			break
		}
		line := strings.trim_right(rest[:nl], "\r")
		conv_append_pending(v, line)
		conv_flush_line(v, len(line) == 0 ? "" : id)
		rest = rest[nl + 1:]
	}
	if len(rest) > 0 {
		conv_append_pending(v, rest)
		conv_flush_line(v, id)
	}
}

conv_update_tool_header :: proc(v: ^Conversation_View, id: string, new_text: string) -> bool {
	clean := strings.trim(new_text, "\r\n")
	if len(clean) == 0 || len(id) == 0 || len(v.lines) == 0 {
		return false
	}
	match_slot := -1
	offset := len(v.lines)
	for offset > 0 {
		offset -= 1
		slot := (v.first + offset) % v.max_lines_cap
		line := &v.lines[slot]
		if line.fold == .always && len(line.tool_id) > 0 && line.tool_id == id {
			match_slot = slot
		}
	}
	if match_slot < 0 {
		return false
	}
	owned := strings.clone(clean, v.allocator)
	delete(v.lines[match_slot].text, v.allocator)
	v.lines[match_slot].text = owned
	v.lines[match_slot].row_measure = nil
	v.lines[match_slot].wrap_width = 0
	v.lines[match_slot].wrap_rows = 0
	return true
}

conv_append_tool_body :: proc(v: ^Conversation_View, text: string, id: string) {
	conv_append_tool_body_folded(v, text, id, CONV_COMPACT_TOOL_ROWS, true)
}

conv_append_tool_body_folded :: proc(v: ^Conversation_View, text: string, id: string, preview_rows: int, show_output_title: bool) {
	if len(v.pending) > 0 {
		conv_flush(v)
	}
	if show_output_title {
		conv_append_line(v, "Output", id, .output_title)
	}
	if len(text) == 0 {
		return
	}
	budget := u8(min(preview_rows, 255))
	trimmed := strings.trim_right(text, "\r\n")
	pos := 0
	count := 0
	truncated := false
	for {
		line, ok := next_line_allow_empty(trimmed, &pos)
		if !ok {
			break
		}
		count += 1
		if count > CONV_MAX_TOOL_LINES {
			truncated = true
			break
		}
		raw := strings.trim_right(line, "\r")
		prefix := utf8_prefix_max_bytes(raw, CONV_MAX_LINE_BYTES)
		safe := safe_utf8_alloc(prefix, v.allocator)
		if len(prefix) < len(raw) {
			truncated = true
		}
		conv_append_line(v, safe, id, .body)
		delete(safe, v.allocator)
		slot := conv_line_slot(v, conv_end(v) - 1)
		v.lines[slot].preview_budget = budget
	}
	if truncated {
		conv_append_line(v, "│ … output preview limit reached", id, .expanded_limit)
	}
	conv_append_line(v, "", id, .hint)
}

conv_append_tool_diff :: proc(v: ^Conversation_View, text: string, id: string) {
	if len(text) == 0 {
		return
	}
	rows, truncated := diff_parse(v.allocator, text, DIFF_MAX_ROWS)
	defer delete(rows, v.allocator)
	if len(rows) == 0 && !truncated {
		return
	}
	if len(v.pending) > 0 {
		conv_flush(v)
	}
	conv_append_line(v, "Diff", id, .output_title)
	conv_append_line(v, "", id, .diff_columns)
	for row in rows {
		left := diff_safe_line(v.allocator, row.left)
		conv_append_line(v, left, id, .diff_row)
		delete(left, v.allocator)
		line := &v.lines[conv_line_slot(v, conv_end(v) - 1)]
		if row.has_right {
			right := diff_safe_line(v.allocator, row.right)
			if len(right) > 0 {
				line.diff_right = right
			} else {
				delete(right, v.allocator)
			}
		}
		line.diff_kind = row.kind
		line.diff_emphasize = row.emphasize
	}
	if truncated {
		conv_append_line(v, "… diff truncated", id, .diff_row)
	}
	conv_append_line(v, "", id, .diff_hint)
}

conv_append_markdown_line :: proc(v: ^Conversation_View, styled: string, raw: string) {
	if len(v.pending) > 0 {
		conv_flush(v)
	}
	if len(styled) > CONV_MAX_LINE_BYTES - 3 || len(raw) > CONV_MAX_LINE_BYTES {
		conv_append_text(v, styled)
		conv_flush(v)
		return
	}
	source := ""
	if raw != styled {
		source = safe_utf8_alloc(strings.trim_right(raw, "\r"), v.allocator)
	}
	conv_append_line(v, styled, "", .markdown)
	line := &v.lines[conv_line_slot(v, conv_end(v) - 1)]
	if len(source) > 0 {
		line.markdown_source = source
	}
}

conv_markdown_at :: proc(v: ^Conversation_View, id: int) -> (source: string, ok: bool) {
	if id < v.first_id || id >= conv_end(v) {
		return "", false
	}
	line := conv_line(v, id)
	if len(line.markdown_source) > 0 {
		return line.markdown_source, true
	}
	if line.fold == .markdown {
		return line.text, true
	}
	return "", false
}

conv_append_markdown_table :: proc(v: ^Conversation_View, raw_source: string) {
	if len(v.pending) > 0 {
		conv_flush(v)
	}
	owned := safe_utf8_alloc(raw_source, v.allocator)
	conv_append_line(v, "", "", .table_block)
	line := &v.lines[conv_line_slot(v, conv_end(v) - 1)]
	line.markdown_source = owned
}

conv_tool_body_width :: proc(width: int) -> int {
	return max(1, width - 2)
}

// conv_links_allowed_at 报告这一行是不是模型回复里的 Markdown，只有它的链接能点击。
conv_links_allowed_at :: proc(v: ^Conversation_View, id: int) -> bool {
	if id < v.first_id || id >= conv_end(v) {
		return false
	}
	fold := conv_line(v, id).fold
	return fold == .markdown || fold == .table_block
}

conv_detail_expanded :: proc(v: ^Conversation_View) -> bool {
	if val, ok := v.detail_expanded.?; ok {
		return val
	}
	return v.tools_expanded
}

conv_line_expanded :: proc(v: ^Conversation_View, line: ^Conv_Line) -> bool {
	if len(line.tool_id) == 0 {
		return v.tools_expanded
	}
	if val, ok := v.expanded_tools[line.tool_id]; ok {
		return val
	}
	return v.tools_expanded
}

conv_layout_tools :: proc(v: ^Conversation_View, width: int) {
	start := width == v.tool_layout_width ? max(v.first_id, v.tool_layout_end) : v.first_id
	in_body := false
	remaining := CONV_COMPACT_TOOL_ROWS
	overflow := false
	diff_remaining := DIFF_COMPACT_ROWS
	diff_overflow := false
	for id in start ..< conv_end(v) {
		line := conv_line(v, id)
		switch line.fold {
		case .always, .output_title, .detail_body, .detail_hint, .markdown, .table_block, .user_panel:
		case .body:
			if !in_body {
				remaining = int(line.preview_budget)
				overflow = false
				in_body = true
			}
			line.compact_rows = 0
			if remaining == 0 {
				overflow = true
				continue
			}
			row_count := line.wrap_rows
			if line.wrap_width != width {
				wrapped := wrap_ansi_alloc(line.text, conv_tool_body_width(width), v.allocator)
				row_count = strings.count(wrapped, "\n") + 1
				delete(wrapped, v.allocator)
				line.wrap_width = width
				line.wrap_rows = row_count
			}
			line.compact_rows = min(remaining, row_count)
			remaining -= line.compact_rows
			if row_count > line.compact_rows {
				overflow = true
			}
		case .expanded_limit:
			overflow = true
		case .hint:
			line.foldable = overflow
			remaining = CONV_COMPACT_TOOL_ROWS
			overflow = false
			in_body = false
		case .diff_columns:
			diff_remaining = DIFF_COMPACT_ROWS
			diff_overflow = false
		case .diff_row:
			height := diff_row_height(conv_diff_row_of(line), width)
			line.compact_rows = 0
			if !diff_overflow && height <= diff_remaining {
				line.compact_rows = height
				diff_remaining -= height
			} else {
				diff_overflow = true
			}
		case .diff_hint:
			line.foldable = diff_overflow
		}
	}
	v.tool_layout_width = width
	v.tool_layout_end = conv_end(v)
}

conv_diff_row_of :: proc(line: ^Conv_Line) -> Diff_Row {
	return Diff_Row{
		left = line.text,
		right = line.diff_right,
		has_right = len(line.diff_right) > 0,
		kind = line.diff_kind,
		emphasize = line.diff_emphasize,
	}
}

conv_toggle_tool_expanded :: proc(v: ^Conversation_View, id: string) {
	v.mouse_gesture = nil
	if _, ok := v.expanded_tools[id]; ok {
		deleted_key, _ := delete_key(&v.expanded_tools, id)
		if len(deleted_key) > 0 {
			delete(deleted_key, v.allocator)
		}
		return
	}
	if len(id) == 0 {
		return
	}
	owned := strings.clone(id, v.allocator)
	v.expanded_tools[owned] = !v.tools_expanded
}

conv_clear_tool_overrides :: proc(v: ^Conversation_View) {
	for k in v.expanded_tools {
		delete(k, v.allocator)
	}
	clear(&v.expanded_tools)
}

conv_set_tools_expanded :: proc(v: ^Conversation_View, enabled: bool) {
	v.mouse_gesture = nil
	v.tools_expanded = enabled
	v.detail_expanded = enabled
	conv_clear_tool_overrides(v)
}

conv_append_user_message :: proc(v: ^Conversation_View, text: string) {
	if len(v.pending) > 0 {
		conv_flush(v)
	}
	conv_append_line(v, "", "", .user_panel)
	line := &v.lines[conv_line_slot(v, conv_end(v) - 1)]
	line.markdown_source = strings.clone(text, v.allocator)
	row := conv_end(v) - 1
	if row >= v.first_id {
		conv_record_pinned_user(v, text, row)
		append(&v.user_rows, row)
	}
}

conv_cached_row_height :: proc(v: ^Conversation_View, id: int, width: int, limit: int, has_limit: bool) -> (height: int, ok: bool) {
	line := conv_line(v, id)
	measure, has_measure := line.row_measure.?
	if !has_measure || measure.width != width || (has_limit ? measure.limit : -1) != (has_limit ? limit : -1) {
		return 0, false
	}
	return measure.height, true
}

conv_cache_row_height :: proc(v: ^Conversation_View, id: int, width: int, limit: int, has_limit: bool, height: int) {
	line := conv_line(v, id)
	line.row_measure = Row_Measure{width = width, limit = has_limit ? limit : -1, height = height}
}

conv_pinned_user_for_page :: proc(v: ^Conversation_View) -> (user: Pinned_User, ok: bool) {
	page_end := conv_page_end(v)
	// pinned_users 按 row 升序排列。
	pinned := v.pinned_users[v.pinned_head:]
	first := 0
	limit := len(pinned)
	for first < limit {
		mid := first + (limit - first) / 2
		if pinned[mid].row < page_end {
			first = mid + 1
		} else {
			limit = mid
		}
	}
	if first == 0 {
		return user, false
	}
	return pinned[first - 1], true
}

conv_jump_to_user_row :: proc(v: ^Conversation_View, row: int) {
	v.mouse_gesture = nil
	if row < v.first_id || row >= conv_end(v) {
		return
	}
	if row + 1 == conv_page_end(v) && row > v.first_id {
		v.anchor = row
	} else {
		v.anchor = row + 1
	}
	v.anchor_skip = 0
}

conv_user_row_before :: proc(v: ^Conversation_View, before: int) -> (row: int, ok: bool) {
	rows := v.user_rows[v.user_rows_head:]
	if len(rows) == 0 {
		return 0, false
	}
	first := 0
	limit := len(rows)
	for first < limit {
		mid := first + (limit - first) / 2
		if rows[mid] < before {
			first = mid + 1
		} else {
			limit = mid
		}
	}
	if first == 0 {
		return 0, false
	}
	return rows[first - 1], true
}

conv_user_row_at_or_after :: proc(v: ^Conversation_View, after: int) -> (row: int, ok: bool) {
	rows := v.user_rows[v.user_rows_head:]
	if len(rows) == 0 {
		return 0, false
	}
	first := 0
	limit := len(rows)
	for first < limit {
		mid := first + (limit - first) / 2
		if rows[mid] < after {
			first = mid + 1
		} else {
			limit = mid
		}
	}
	if first >= len(rows) {
		return 0, false
	}
	return rows[first], true
}

conv_jump_to_previous_user_message :: proc(v: ^Conversation_View) -> bool {
	page := conv_page_end(v)
	reference := page
	if _, has_anchor := v.anchor.?; has_anchor {
		nav, has_nav := v.user_nav_row.?
		reference = min(has_nav ? nav : page, page)
	}
	target, ok := conv_user_row_before(v, reference)
	if !ok {
		return false
	}
	v.user_nav_row = target
	conv_jump_to_user_row(v, target)
	return true
}

conv_jump_to_next_user_message :: proc(v: ^Conversation_View) -> bool {
	rows := v.user_rows[v.user_rows_head:]
	if len(rows) == 0 {
		return false
	}
	newest := rows[len(rows) - 1]
	if _, has_anchor := v.anchor.?; !has_anchor {
		return false
	}
	current, has_current := v.user_nav_row.?
	if !has_current {
		target, ok := conv_user_row_at_or_after(v, conv_page_end(v))
		if !ok {
			conv_follow_latest(v)
			return true
		}
		v.user_nav_row = target
		if target == newest {
			conv_follow_latest(v)
			return true
		}
		conv_jump_to_user_row(v, target)
		return true
	}
	target, ok := conv_user_row_at_or_after(v, current + 1)
	if !ok {
		conv_follow_latest(v)
		return true
	}
	if target == newest {
		conv_follow_latest(v)
		return true
	}
	v.user_nav_row = target
	conv_jump_to_user_row(v, target)
	return true
}

conv_line_at :: proc(v: ^Conversation_View, id: int) -> (text: string, ok: bool) {
	if id < v.first_id || id >= conv_end(v) {
		return "", false
	}
	line := conv_line(v, id)
	switch line.fold {
	case .always, .output_title, .markdown, .table_block, .user_panel:
		return line.text, true
	case .body:
		if line.compact_rows > 0 || conv_line_expanded(v, line) {
			return line.text, true
		}
		return "", false
	case .expanded_limit:
		if conv_line_expanded(v, line) {
			return line.text, true
		}
		return "", false
	case .detail_body:
		if conv_detail_expanded(v) {
			return line.text, true
		}
		return "", false
	case .detail_hint:
		if conv_detail_expanded(v) {
			return "", false
		}
		return line.text, true
	case .diff_row:
		if line.compact_rows > 0 || conv_line_expanded(v, line) {
			return line.text, true
		}
		return "", false
	case .diff_columns:
		if v.tool_layout_width >= DIFF_MIN_SPLIT {
			return line.text, true
		}
		return "", false
	case .diff_hint:
		if !line.foldable {
			return "", false
		}
		if conv_line_expanded(v, line) {
			return "│ (click to collapse diff)", true
		}
		return fold_hint_diff, true
	case .hint:
		if !line.foldable {
			return "", false
		}
		if conv_line_expanded(v, line) {
			return "│ (click to collapse)", true
		}
		return "│ (click to show more)", true
	}
	return "", false
}

conv_table_source_at :: proc(v: ^Conversation_View, id: int) -> (source: string, ok: bool) {
	if id < v.first_id || id >= conv_end(v) {
		return "", false
	}
	line := conv_line(v, id)
	if line.fold != .table_block {
		return "", false
	}
	return line.markdown_source, true
}

conv_user_panel_source_at :: proc(v: ^Conversation_View, id: int) -> (source: string, ok: bool) {
	if id < v.first_id || id >= conv_end(v) {
		return "", false
	}
	line := conv_line(v, id)
	if line.fold != .user_panel {
		return "", false
	}
	return line.markdown_source, true
}

conv_tool_body_row_limit :: proc(v: ^Conversation_View, id: int) -> (limit: int, has_limit: bool) {
	if id < v.first_id || id >= conv_end(v) {
		return 0, false
	}
	line := conv_line(v, id)
	if line.fold != .body {
		return 0, false
	}
	if conv_line_expanded(v, line) {
		return max(int), true
	}
	return line.compact_rows, true
}

Tool_Row_Kind :: enum {
	text,
	output_title,
	hint,
}

conv_tool_row_kind :: proc(v: ^Conversation_View, id: int) -> (kind: Tool_Row_Kind, ok: bool) {
	if id < v.first_id || id >= conv_end(v) {
		return .text, false
	}
	line := conv_line(v, id)
	if len(line.tool_id) == 0 {
		return .text, false
	}
	#partial switch line.fold {
	case .output_title:
		return .output_title, true
	case .hint, .diff_hint:
		return .hint, true
	case:
		return .text, true
	}
}

conv_diff_at :: proc(v: ^Conversation_View, id: int) -> (row: Diff_Row, ok: bool) {
	if id < v.first_id || id >= conv_end(v) {
		return row, false
	}
	line := conv_line(v, id)
	if line.fold == .diff_columns {
		return diff_columns_row(), true
	}
	if line.fold != .diff_row || (line.compact_rows == 0 && !conv_line_expanded(v, line)) {
		return row, false
	}
	return conv_diff_row_of(line), true
}

conv_tool_at_row :: proc(v: ^Conversation_View, row: int) -> (id: string, ok: bool) {
	if row <= 0 || row > len(v.hit_rows) {
		return "", false
	}
	hit, has_hit := v.hit_rows[row - 1].?
	if !has_hit {
		return "", false
	}
	line_id, has_id := hit.id.?
	if !has_id || line_id < v.first_id || line_id >= conv_end(v) {
		return "", false
	}
	tool_id := conv_line(v, line_id).tool_id
	if len(tool_id) == 0 {
		return "", false
	}
	return tool_id, true
}

conv_collect_matches :: proc(v: ^Conversation_View, query: string, out: ^[dynamic]int) {
	clear(out)
	if len(query) == 0 {
		return
	}
	id := v.first_id
	for id < conv_end(v) && len(out) < SEARCH_MAX_MATCHES {
		if text, ok := conv_line_at(v, id); ok {
			if diff, has_diff := conv_diff_at(v, id); has_diff {
				formatted := diff_format_row(v.allocator, theme_init(.none), diff, v.tool_layout_width)
				defer delete(formatted, v.allocator)
				pos := 0
				for {
					line, line_ok := next_line(formatted, &pos)
					if !line_ok {
						break
					}
					if _, found := search_find_bytes(line, query); found {
						append(out, id)
						break
					}
				}
			} else if panel_source, has_panel := conv_user_panel_source_at(v, id); has_panel {
				pos := 0
				for {
					line, line_ok := next_line(panel_source, &pos)
					if !line_ok {
						break
					}
					if _, found := search_find_bytes(line, query); found {
						append(out, id)
						break
					}
				}
			} else if source, has_table := conv_table_source_at(v, id); has_table {
				pos := 0
				for {
					line, line_ok := next_line(source, &pos)
					if !line_ok {
						break
					}
					if _, found := search_find_bytes(line, query); found {
						append(out, id)
						break
					}
				}
			} else {
				plain := search_plain_text_alloc(v.allocator, text)
				found := false
				if _, has := search_find_bytes(plain, query); has {
					found = true
				}
				delete(plain, v.allocator)
				if found {
					append(out, id)
				}
			}
		}
		id += 1
	}
}

conv_jump_to_search_row :: proc(v: ^Conversation_View, row: int) -> bool {
	v.mouse_gesture = nil
	if row < v.first_id || row >= conv_end(v) {
		if hit, ok := v.search_hit_row.?; ok && hit == row {
			v.search_hit_row = nil
		}
		return false
	}
	v.search_hit_row = row
	v.anchor = min(row + 1, conv_end(v))
	v.anchor_skip = 0
	visible := 0
	id := conv_end(v)
	for id > v.first_id && visible < v.body_height {
		id -= 1
		if _, ok := conv_line_at(v, id); ok {
			visible += 1
		}
	}
	if id <= row {
		conv_follow_latest(v)
	}
	return true
}

conv_scroll_index :: proc(v: ^Conversation_View, target_end: int) -> int {
	low := 0
	high := len(v.scroll_rows)
	for low < high {
		mid := low + (high - low) / 2
		if v.scroll_rows[mid].end < target_end {
			low = mid + 1
		} else {
			high = mid
		}
	}
	return low
}

conv_seek_visual_end :: proc(v: ^Conversation_View, target_end: int) {
	low := conv_scroll_index(v, target_end)
	if low < len(v.scroll_rows) {
		target := v.scroll_rows[low]
		v.anchor = target.id + 1
		v.anchor_skip = target.end - target_end
		v.user_nav_row = nil
	}
}

conv_press_scrollbar :: proc(v: ^Conversation_View, row, col: int) -> bool {
	v.scrollbar_grab = nil
	bar, has_bar := v.scrollbar.?
	if !has_bar || !scrollbar_contains(bar, row, col) {
		return false
	}
	v.mouse_gesture = nil
	conv_clear_copied_notice(v)
	offset := row - bar.row
	if offset >= bar.thumb && offset < bar.thumb + bar.thumb_height {
		v.scrollbar_grab = offset - bar.thumb
	} else {
		v.scrollbar_grab = bar.thumb_height / 2
		conv_drag_scrollbar(v, row)
	}
	return true
}

conv_drag_scrollbar :: proc(v: ^Conversation_View, row: int) -> bool {
	grab, has_grab := v.scrollbar_grab.?
	bar, has_bar := v.scrollbar.?
	if !has_grab || !has_bar {
		return false
	}
	travel := bar.height - bar.thumb_height
	offset := max(row - bar.row, 0)
	thumb := offset >= bar.height - 1 ? travel : min(travel, max(offset - min(grab, bar.thumb_height - 1), 0))
	if thumb == bar.thumb && (thumb != travel || conv_is_following(v)) {
		return true
	}
	if thumb == travel {
		conv_follow_latest(v)
		v.scrollbar_grab = grab
		return true
	}
	travel_den := max(travel, 1)
	target_end := bar.height + int((i64(thumb) * i64(bar.total - bar.height) + i64(travel_den) / 2) / i64(travel_den))
	conv_seek_visual_end(v, target_end)
	return true
}

conv_scroll_selection :: proc(v: ^Conversation_View, now: i64) -> bool {
	bar, has_bar := v.scrollbar.?
	if !has_bar {
		return false
	}
	gesture, has_gesture := v.mouse_gesture.?
	if !has_gesture || !gesture.moved || !gesture.selectable || gesture.scrolling || now < gesture.next_scroll_ms {
		return false
	}
	bottom := bar.row + bar.height - 1
	row := gesture.focus.row
	horizontal := false
	if row == gesture.anchor.row && row > 0 && row <= len(v.hit_rows) {
		if hit, ok := v.hit_rows[row - 1].?; ok {
			horizontal = hit.visual == gesture.anchor_visual
		}
	}
	if horizontal || (row > bar.row && row < bottom) {
		gesture.next_scroll_ms = 0
		v.mouse_gesture = gesture
		return false
	}
	if gesture.next_scroll_ms == 0 {
		gesture.next_scroll_ms = now + 150
		v.mouse_gesture = gesture
		return false
	}
	down := row >= bottom
	distance := down ? row - bottom : bar.row - row
	step := min(4, 1 + distance)
	target := down ? min(bar.total, bar.page_end + step) : max(bar.height, bar.page_end - step)
	if target == bar.page_end || (!down && bar.page_end <= bar.height) {
		v.mouse_gesture = gesture
		return false
	}
	if target == bar.total || len(v.scroll_rows) == 0 || target > v.scroll_rows[len(v.scroll_rows) - 1].end {
		if conv_is_following(v) {
			return false
		}
		v.anchor = nil
		v.anchor_skip = 0
		v.user_nav_row = nil
	} else {
		conv_seek_visual_end(v, target)
	}
	gesture.next_scroll_ms = now + 75
	gesture.scrolling = true
	v.mouse_gesture = gesture
	return true
}

conv_is_at_top :: proc(v: ^Conversation_View) -> bool {
	if len(v.scroll_rows) > 0 {
		last_end := v.scroll_rows[len(v.scroll_rows) - 1].end
		total := max(v.visual_end, last_end)
		current_end := conv_is_following(v) ? total : v.visual_end
		return current_end <= max(1, v.body_height)
	}
	oldest := v.first_id
	visible := 0
	for oldest < conv_end(v) && visible < v.body_height {
		if _, ok := conv_line_at(v, oldest); ok {
			visible += 1
		}
		oldest += 1
	}
	return conv_page_end(v) <= oldest
}

conv_scroll_up :: proc(v: ^Conversation_View, amount: int) {
	conv_clear_mouse_gesture(v)
	if len(v.scroll_rows) > 0 {
		last_end := v.scroll_rows[len(v.scroll_rows) - 1].end
		total := max(v.visual_end, last_end)
		current_end := conv_is_following(v) ? total : v.visual_end
		min_end := min(total, max(1, v.body_height))
		target := max(min_end, current_end - amount)
		if target < current_end {
			conv_seek_visual_end(v, target)
			v.visual_end = target
		}
		return
	}
	oldest := v.first_id
	visible := 0
	for oldest < conv_end(v) && visible < v.body_height {
		if _, ok := conv_line_at(v, oldest); ok {
			visible += 1
		}
		oldest += 1
	}
	next := conv_page_end(v)
	remaining := amount
	for next > oldest && remaining > 0 {
		next -= 1
		if _, ok := conv_line_at(v, next); ok {
			remaining -= 1
		}
	}
	if next < conv_page_end(v) {
		v.anchor = next
		v.anchor_skip = 0
	}
}

conv_scroll_down :: proc(v: ^Conversation_View, amount: int) {
	conv_clear_mouse_gesture(v)
	if _, has_anchor := v.anchor.?; !has_anchor {
		return
	}
	if len(v.scroll_rows) > 0 {
		last_end := v.scroll_rows[len(v.scroll_rows) - 1].end
		total := max(v.visual_end, last_end)
		target := v.visual_end + amount
		if target >= total {
			v.anchor = nil
			v.anchor_skip = 0
			v.visual_end = total
		} else {
			conv_seek_visual_end(v, target)
			v.visual_end = target
		}
		return
	}
	next := conv_page_end(v)
	remaining := amount
	for next < conv_end(v) && remaining > 0 {
		next += 1
		if _, ok := conv_line_at(v, next); ok {
			remaining -= 1
		}
	}
	if next >= conv_end(v) {
		v.anchor = nil
	} else {
		v.anchor = next
	}
	v.anchor_skip = 0
}

// next_line 的变体：空串产生一行空行，供逐行工具输出/思考文本使用。
next_line_allow_empty :: proc(text: string, pos: ^int) -> (line: string, ok: bool) {
	if pos^ > len(text) {
		return "", false
	}
	if pos^ == len(text) {
		return "", false
	}
	start := pos^
	if nl := strings.index_byte(text[start:], '\n'); nl >= 0 {
		pos^ = start + nl + 1
		return text[start : start + nl], true
	}
	pos^ = len(text)
	return text[start:], true
}

