// tui 的测试：终端工具、全屏布局、Markdown、输入区、补全、会话视图。
// 跑 `odin test internal/tui`，只用 core/base 和 vendor:commonmark。
package tui

import "core:strings"
import "core:testing"

@(test)
test_terminal_width_and_wrap :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(context.temp_allocator)
	testing.expect_value(t, visible_width("\x1b[36mHello\x1b[0m 世界"), 10)
	plain := strip_ansi("\x1b[36mHello\x1b[0m 世界", a)
	testing.expect_value(t, plain, "Hello 世界")

	var_out: strings.Builder
	strings.builder_init_none(&var_out, a)
	used := append_truncated_ansi(&var_out, "\x1b[36mHello\x1b[0m 世界", 8, "...")
	testing.expect_value(t, strings.to_string(var_out), "\x1b[36mHello\x1b[0m...")
	testing.expect_value(t, used, 8)

	// 宽字符放不下剩余列时补空格，不丢列宽。
	strings.builder_reset(&var_out)
	used = append_truncated_ansi(&var_out, "abcdef界", 7, "")
	testing.expect_value(t, strings.to_string(var_out), "abcdef ")
	testing.expect_value(t, used, 7)
	// 省略号比整行还宽时改为直接裁剪。
	strings.builder_reset(&var_out)
	used = append_truncated_ansi(&var_out, "abcdefgh", 2, "...")
	testing.expect_value(t, strings.to_string(var_out), "ab")
	testing.expect_value(t, used, 2)
	// 提前遇到换行时返回实际输出的列宽。
	strings.builder_reset(&var_out)
	used = append_truncated_ansi(&var_out, "ab\ncd", 10, "...")
	testing.expect_value(t, strings.to_string(var_out), "ab")
	testing.expect_value(t, used, 2)

	wrapped := wrap_ansi_alloc("alpha \x1b[33mbeta gammas\x1b[0m", 10, a)
	testing.expect_value(t, wrapped, "alpha\n\x1b[33mbeta\x1b[0m\n\x1b[33mgammas\x1b[0m")
	cjk := wrap_ansi_alloc("中文日本語", 4, a)
	testing.expect_value(t, cjk, "中文\n日本\n語")
}

@(test)
test_theme_paint_modes :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(context.temp_allocator)
	b: strings.Builder
	strings.builder_init_none(&b, a)
	theme_paint(&b, theme_init(.ansi16), .accent, "ok")
	testing.expect_value(t, strings.to_string(b), "\x1b[36mok\x1b[0m")
	strings.builder_reset(&b)
	theme_paint(&b, theme_init(.ansi256), .accent, "ok")
	testing.expect_value(t, strings.to_string(b), "\x1b[38;5;81mok\x1b[0m")
	strings.builder_reset(&b)
	theme_paint(&b, theme_init(.truecolor), .accent, "ok")
	testing.expect_value(t, strings.to_string(b), "\x1b[38;2;103;212;242mok\x1b[0m")
	strings.builder_reset(&b)
	theme_paint(&b, theme_init(.none), .accent, "ok")
	testing.expect_value(t, strings.to_string(b), "ok")
}

@(test)
test_prompt_layout_wraps_wide_glyphs :: proc(t: ^testing.T) {
	a := context.allocator
	layout := prompt_layout_build(context.temp_allocator, "abc界\n\nZ\n", 3, 6)
	testing.expect_value(t, len(layout.rows), 5)
	testing.expect_value(t, layout.cursor_row, 1)
	testing.expect_value(t, layout.cursor_col, 2)
	testing.expect_value(t, layout.rows[1].start, 3)
	testing.expect_value(t, layout.rows[1].end, 6)
	testing.expect_value(t, layout.rows[2].start, 7)
	testing.expect_value(t, layout.rows[2].end, 7)
	testing.expect_value(t, prompt_row_offset_at(layout.rows[2], "abc界\n\nZ\n", 6, 5), 7)
	_ = a

	layout2 := prompt_layout_build(context.temp_allocator, "abcd\n", 4, 6)
	testing.expect_value(t, len(layout2.rows), 2)
	testing.expect_value(t, layout2.cursor_row, 0)
	testing.expect_value(t, layout2.cursor_col, 6)
}

@(test)
test_editor_editing_history_and_completion :: proc(t: ^testing.T) {
	a := context.allocator
	e: Editor_State
	editor_init(&e, a)
	defer editor_destroy(&e)

	testing.expect(t, editor_insert(&e, "你好"))
	testing.expect(t, editor_insert(&e, "!"))
	testing.expect_value(t, editor_text(&e), "你好!")
	testing.expect_value(t, editor_cursor(&e), 7)
	editor_move_left(&e)
	editor_move_left(&e)
	testing.expect_value(t, editor_cursor(&e), 3)
	editor_backspace(&e)
	testing.expect_value(t, editor_text(&e), "好!")
	editor_delete(&e)
	testing.expect_value(t, editor_text(&e), "!")

	editor_history_push(&e, "first")
	editor_history_push(&e, "second")
	testing.expect(t, editor_history_prev(&e))
	testing.expect_value(t, editor_text(&e), "second")
	testing.expect(t, editor_history_prev(&e))
	testing.expect_value(t, editor_text(&e), "first")
	testing.expect(t, editor_history_next(&e))
	testing.expect_value(t, editor_text(&e), "second")
	testing.expect(t, editor_history_next(&e))
	testing.expect_value(t, editor_text(&e), "!")

	extra := []Command_Entry{
		{"/cmd:demo", "demo command"},
	}
	ctx := Completion_Context{commands = extra, cwd = "."}
	editor_clear(&e)
	// "/de" 通过子序列模糊匹配到 /cmd:demo。
	testing.expect(t, editor_insert(&e, "/de"))
	editor_refresh_completion(&e, ctx)
	testing.expect(t, autocomplete_is_open(&e.completion))
	testing.expect_value(t, len(e.completion.items), 1)
	testing.expect_value(t, e.completion.items[0].label, "/cmd:demo")
	testing.expect(t, editor_complete_with_enter(&e, ctx))
	testing.expect_value(t, editor_text(&e), "/cmd:demo ")

	// 精确命令时 Enter 不再拦截提交。
	editor_clear(&e)
	testing.expect(t, editor_insert(&e, "/cmd:demo"))
	editor_refresh_completion(&e, ctx)
	testing.expect(t, !editor_complete_with_enter(&e, ctx))
}

@(test)
test_completion_common_prefix_and_parts :: proc(t: ^testing.T) {
	a := context.allocator
	e: Editor_State
	editor_init(&e, a)
	defer editor_destroy(&e)
	extra := []Command_Entry{
		{"/cmd:demo", "demo"},
		{"/cmd:demo2", "demo2"},
	}
	ctx := Completion_Context{commands = extra, cwd = "."}
	testing.expect(t, editor_insert(&e, "/cmd:de"))
	testing.expect(t, editor_complete_with_tab(&e, ctx))
	testing.expect_value(t, editor_text(&e), "/cmd:demo")
	testing.expect(t, autocomplete_is_open(&e.completion))
	testing.expect_value(t, len(e.completion.items), 2)
	autocomplete_move_down(&e.completion)
	testing.expect(t, editor_complete_with_enter(&e, ctx))
	testing.expect_value(t, editor_text(&e), "/cmd:demo2 ")
}


@(test)
test_user_echo_panel_ownership :: proc(t: ^testing.T) {
	a := context.allocator
	for mode in ([?]Color_Mode{.none, .ansi16, .truecolor}) {
		th := theme_init(mode)
		for text in ([?]string{"hi", "a\tb", "较长的输入 wrap"}) {
			echo := format_user_echo_alloc(a, th, text, 40)
			testing.expect(t, len(echo) > 0)
			testing.expect(t, !strings.contains(echo, "▌"))
			delete(echo, a)
		}
	}
}

@(test)
test_markdown_rendering_uses_commonmark :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(context.temp_allocator)
	th := theme_init(.ansi16)
	text := "## Overview ##\n\n- Use **Zig** *fast* `0.17` [docs](https://ziglang.org)\n- [x] done\n\n```zig\nconst x: u32 = 42; // hi\n```"
	styled := markdown_render_alloc(context.temp_allocator, th, text, 80, false)
	plain := strip_ansi(styled, a)
	testing.expect(t, strings.contains(plain, "Overview"))
	testing.expect(t, !strings.contains(plain, "##"))
	testing.expect(t, strings.contains(plain, "• Use Zig fast 0.17 docs https://ziglang.org"))
	testing.expect(t, strings.contains(plain, "☑ done"))
	testing.expect(t, strings.contains(styled, "\x1b[36m"))
	testing.expect(t, strings.contains(plain, "const x: u32 = 42; // hi"))
	testing.expect(t, strings.contains(styled, "\x1b[35mconst\x1b[0m"))

	// 表格扩展
	table_src := "| Name | Num |\n| :--- | ---: |\n| 中文 | 7 |"
	table := md_render_table_alloc(a, th, table_src, 32)
	table_plain := strip_ansi(table, a)
	testing.expect(t, strings.contains(table_plain, "┌"))
	testing.expect(t, strings.contains(table_plain, "Name"))
	testing.expect(t, strings.contains(table_plain, "中文"))
	testing.expect(t, strings.contains(table_plain, "7"))

	wrapped := markdown_render_alloc(a, th, "one two three four five six seven", 12, true)
	for line in strings.split(wrapped, "\n", a) {
		testing.expect(t, visible_width(line) <= 12)
	}
}

@(test)
test_tool_card_formatting :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(context.temp_allocator)
	th := theme_init(.none)
	header := format_tool_header_alloc(a, th, "Bash", "ls -la", 60, .running)
	testing.expect(t, strings.contains(header, "Bash"))
	testing.expect(t, strings.contains(header, "ls -la"))
	testing.expect(t, strings.contains(header, "* "))

	endline := format_tool_end_error_alloc(a, th, "exit 2", 300)
	testing.expect(t, strings.contains(endline, "✗"))
	testing.expect(t, strings.contains(endline, "exit 2"))
}

@(test)
test_fullscreen_renderer_diff_and_repaint :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(context.temp_allocator)
	r := renderer_init(a)
	defer renderer_destroy(&r)
	testing.expect(t, renderer_needs_full_paint(&r))

	frame1 := []string{"header", "body", "footer"}
	bytes1 := renderer_render_alloc(&r, frame1, Cursor{row = 2, col = 2}, 80, a)
	testing.expect(t, strings.contains(bytes1, "\x1b[H"))
	testing.expect(t, strings.contains(bytes1, "\x1b[1;1Hheader\x1b[0m\x1b[K"))
	testing.expect(t, strings.contains(bytes1, "\x1b[3;3H"))
	testing.expect(t, !renderer_needs_full_paint(&r))
	testing.expect_value(t, renderer_painted_rows(&r), 3)

	frame2 := []string{"header", "BODY!", "footer"}
	bytes2 := renderer_render_alloc(&r, frame2, Cursor{row = 2, col = 2}, 80, a)
	testing.expect_value(t, strings.count(bytes2, "\x1b[2;1H"), 1)
	testing.expect(t, !strings.contains(bytes2, "header"))

	bytes3 := renderer_render_alloc(&r, frame2, Cursor{row = 2, col = 2}, 80, a)
	testing.expect_value(t, len(bytes3), 0)

	renderer_invalidate(&r)
	testing.expect(t, renderer_needs_full_paint(&r))
	short_frame := []string{"header", "footer"}
	bytes4 := renderer_render_alloc(&r, short_frame, Cursor{row = 2, col = 2}, 80, a)
	testing.expect(t, strings.contains(bytes4, "\x1b[2J\x1b[H"))
	testing.expect(t, strings.contains(bytes4, "header"))
}

@(test)
test_conversation_view_fold_scroll_and_search :: proc(t: ^testing.T) {
	a := context.allocator
	view := conv_init(a)
	defer conv_destroy(&view)
	th := theme_init(.none)
	conv_append_text(&view, "alpha request\n")
	conv_append_tool_text(&view, "\n● Read foo.zig\n", "call-1")
	conv_append_tool_body_folded(&view, "one\ntwo\nthree\nfour\nfive", "call-1", 2, true)
	conv_append_tool_text(&view, "╰─ ✓ 5 lines\n", "call-1")
	conv_append_text(&view, "alpha final answer\n")
	conv_flush(&view)
	conv_layout_tools(&view, 80)

	// 折叠时只显示两行预览。
	text0, ok0 := conv_line_at(&view, 0)
	testing.expect(t, ok0 && text0 == "alpha request")
	// 折叠时只显示两行预览，其余 body 行不可见。
	body_ids := make([dynamic]int, 0, 8, a)
	defer delete(body_ids)
	hint_id := -1
	for id in view.first_id ..< conv_end(&view) {
		fold := conv_line(&view, id).fold
		if fold == .body {
			append(&body_ids, id)
		} else if fold == .hint {
			hint_id = id
		}
	}
	testing.expect_value(t, len(body_ids), 5)
	_, b0 := conv_line_at(&view, body_ids[0])
	_, b1 := conv_line_at(&view, body_ids[1])
	_, b2 := conv_line_at(&view, body_ids[2])
	testing.expect(t, b0 && b1 && !b2)
	hint_text, hint_ok := conv_line_at(&view, hint_id)
	testing.expect(t, hint_ok && strings.contains(hint_text, "click to show more"))
	conv_set_tools_expanded(&view, true)
	_, b2_expanded := conv_line_at(&view, body_ids[2])
	testing.expect(t, b2_expanded)

	// 搜索只命中可见行。
	matches := make([dynamic]int, 0, 8, a)
	defer delete(matches)
	conv_collect_matches(&view, "alpha", &matches)
	testing.expect_value(t, len(matches), 2)
	conv_collect_matches(&view, "final", &matches)
	testing.expect_value(t, len(matches), 1)
	first_final := matches[0]
	testing.expect(t, conv_jump_to_search_row(&view, first_final))
	_ = th
}

@(test)
test_search_state_and_highlight :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(context.temp_allocator)
	idx, ok := search_find_bytes("Hello World", "world")
	testing.expect(t, ok)
	testing.expect_value(t, idx, 6)
	_, ok2 := search_find_bytes("abc", "ABC")
	testing.expect(t, ok2)
	_, ok3 := search_find_bytes("Ärger", "ärger")
	testing.expect(t, !ok3)
	_, ok4 := search_find_bytes("Ärger", "Ärger")
	testing.expect(t, ok4)

	th := theme_init(.ansi16)
	styled := search_highlight_alloc(a, th, "\x1b[36mRead File\x1b[0m done", "file")
	testing.expect_value(t, styled, "\x1b[36mRead \x1b[7mFile\x1b[27m\x1b[0m done")
	across := search_highlight_alloc(a, th, "\x1b[36mRead File\x1b[0m done", "Read File done")
	testing.expect_value(t, across, "\x1b[36m\x1b[7mRead File\x1b[0m\x1b[7m done\x1b[27m")
	plain := search_highlight_alloc(a, theme_init(.none), "\x1b[36mRead File\x1b[0m done", "file")
	testing.expect_value(t, plain, "\x1b[36mRead File\x1b[0m done")
}

@(test)
test_dialog_fits_narrow_terminal :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(a)
	spec := Dialog_Spec{title = "/help", lines = []string{"one line of help text"}, hint = DIALOG_HINT}
	testing.expect_value(t, len(dialog_render_lines(a, theme_init(.none), spec, 2)), 0)
	testing.expect_value(t, len(dialog_render_lines(a, theme_init(.none), spec, 5)), 0)
	for cols in 6 ..= 60 {
		lines := dialog_render_lines(a, theme_init(.none), spec, cols)
		testing.expect_value(t, len(lines), 3)
		for line in lines {
			testing.expect(t, visible_width(line) <= cols)
		}
	}
}

@(test)
test_mouse_and_decoder :: proc(t: ^testing.T) {
	ev, ok := mouse_event_parse('M', "<0;10;20")
	testing.expect(t, ok)
	testing.expect_value(t, ev.kind, Mouse_Kind.left)
	testing.expect_value(t, ev.row, 20)
	testing.expect_value(t, ev.col, 10)
	wheel, ok2 := mouse_event_parse('M', "<64;5;6")
	testing.expect(t, ok2)
	testing.expect_value(t, wheel.kind, Mouse_Kind.wheel_up)

	d := decoder_make(context.temp_allocator)
	defer decoder_destroy(&d)
	// legacy: Ctrl-C、方向键、bracketed paste
	decoder_feed_bytes(&d, transmute([]u8)string("\x03\x1b[A\x1b[200~hi\nthere\x1b[201~"))
	testing.expect_value(t, len(d.events), 3)
	testing.expect_value(t, d.events[0].key.kind, Key_Kind.rune)
	testing.expect(t, .ctrl in d.events[0].key.mods)
	testing.expect_value(t, d.events[1].key.kind, Key_Kind.up)
	testing.expect_value(t, d.events[2].kind, Input_Event_Kind.paste)
	testing.expect_value(t, d.events[2].paste_text, "hi\nthere")
	input_events_free(&d)

	// lone ESC 通过超时落地
	decoder_feed_bytes(&d, transmute([]u8)string("\x1b"))
	decoder_timeout(&d)
	testing.expect_value(t, len(d.events), 1)
	testing.expect_value(t, d.events[0].key.kind, Key_Kind.escape)
	input_events_free(&d)

	// Alt+Enter 和 Shift+Enter 保留各自的修饰键；锁键位不改变结果。
	decoder_feed_bytes(&d, transmute([]u8)string("\x1b[13;3u\x1b[13;2u\x1b[27;3;13~\x1b[65;65u"))
	testing.expect_value(t, len(d.events), 4)
	testing.expect(t, d.events[0].key.kind == .enter && .alt in d.events[0].key.mods && !(.shift in d.events[0].key.mods))
	testing.expect(t, d.events[1].key.kind == .enter && .shift in d.events[1].key.mods && !(.alt in d.events[1].key.mods))
	testing.expect(t, d.events[2].key.kind == .enter && .alt in d.events[2].key.mods && !(.shift in d.events[2].key.mods))
	testing.expect(t, d.events[3].key.kind == .rune && d.events[3].key.r == 'A')
	input_events_free(&d)

	// 粘贴里被超时截断的转义序列整体丢弃。
	decoder_feed_bytes(&d, transmute([]u8)string("\x1b[200~hi\x1b[20"))
	decoder_timeout(&d)
	testing.expect_value(t, len(d.events), 1)
	testing.expect_value(t, d.events[0].kind, Input_Event_Kind.paste)
	testing.expect_value(t, d.events[0].paste_text, "hi")
	input_events_free(&d)
}

@(test)
test_render_fullscreen_frame_to_fake_terminal :: proc(t: ^testing.T) {
	// 用备用屏绘制路径走一遍整帧构建；dry_run 不写 stdout。
	defer free_all(context.temp_allocator)
	view := conv_init(context.allocator)
	defer conv_destroy(&view)
	editor: Editor_State
	editor_init(&editor, context.allocator)
	defer editor_destroy(&editor)
	painter := renderer_init(context.allocator)
	painter.dry_run = true
	defer renderer_destroy(&painter)
	th := theme_init(.none)
	conv_append_text(&view, "hello\n")
	testing.expect(t, editor_insert(&editor, "draft"))
	loader := ""
	dialog := []string{"╭─ Help ─╮", "│ hi   │", "╰───────╯"}
	footer := []string{"", "footer top", "footer bottom", ""}
	render_fullscreen_conversation(context.allocator, &painter, &view, &editor, loader, dialog, nil, footer, nil, th, nil, nil)
	testing.expect(t, renderer_painted_rows(&painter) > 0)
}

@(test)
test_markdown_block_spacing_and_hanging_wrap :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(context.temp_allocator)
	th := theme_init(.none)

	spaced := markdown_render_alloc(a, th, "第一段\n\n第二段\n\n- 列表项\n- 另一项", 80, false)
	plain := strip_ansi(spaced, a)
	testing.expect(t, strings.contains(plain, "第一段\n\n第二段"))
	testing.expect(t, strings.contains(plain, "第二段\n\n• 列表项"))
	testing.expect(t, strings.contains(plain, "• 列表项\n• 另一项"))

	wrapped := wrap_transcript_line(a, "• 一二三四五六七八九十一二三四五六", 16)
	for line in strings.split(wrapped, "\n", a) {
		testing.expect(t, visible_width(line) <= 16)
	}
	testing.expect(t, strings.has_prefix(wrapped, "• "))
	testing.expect(t, strings.contains(wrapped, "\n  "))

	quoted := wrap_transcript_line(a, "│ 一二三四五六七八九十一二三四五六", 16)
	for line in strings.split(quoted, "\n", a) {
		testing.expect(t, visible_width(line) <= 16)
		testing.expect(t, strings.has_prefix(line, "│ "))
	}
}

@(test)
test_fullscreen_markdown_keeps_all_wrapped_rows :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(context.temp_allocator)
	th := theme_init(.none)
	view := conv_init(a)
	defer conv_destroy(&view)
	editor: Editor_State
	editor_init(&editor, a)
	defer editor_destroy(&editor)
	painter := renderer_init(a)
	defer renderer_destroy(&painter)
	painter.dry_run = true

	long := strings.concatenate({"alpha ", strings.repeat("word ", 30, a), "omega"}, a)
	rendered := markdown_render_alloc(a, th, long, 80, false)
	conv_append_text(&view, rendered)
	conv_append_text(&view, "\n")
	render_fullscreen_conversation(a, &painter, &view, &editor, "", nil, nil, []string{"footer"}, nil, th, nil, nil)
	found_alpha := false
	found_omega := false
	for row in painter.rows {
		plain := strip_ansi(row, a)
		if strings.contains(plain, "alpha") {
			found_alpha = true
		}
		if strings.contains(plain, "omega") {
			found_omega = true
		}
	}
	testing.expect(t, found_alpha)
	testing.expect(t, found_omega)
}

@(test)
test_user_panel_rerenders_at_current_width :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(a)
	view := conv_init(a)
	defer conv_destroy(&view)
	view.frame_theme = theme_init(.ansi16)
	conv_append_user_message(&view, "看看 readme.md 写了什么？这是一段足够长的用户输入，用来观察面板在不同宽度下重新折行和铺满整行。")
	conv_append_text(&view, "\n")
	id := view.first_id
	text, ok := conv_line_at(&view, id)
	testing.expect(t, ok)

	for width in ([?]int{40, 100}) {
		formatted := format_transcript_line(a, &view, id, text, width)
		rows := split_wrapped_rows(formatted.wrapped, a)
		testing.expect_value(t, len(rows), transcript_line_height(a, &view, id, text, width, 0, false))
		for row in rows {
			testing.expect_value(t, visible_width(row), width)
		}
	}
	testing.expect(t, transcript_line_height(a, &view, id, text, 40, 0, false) > transcript_line_height(a, &view, id, text, 100, 0, false))
	testing.expect(t, len(view.pinned_users) == 1)
	testing.expect_value(t, len(view.user_rows), 1)
}

@(test)
test_pinned_users_and_user_rows_evict_with_ring :: proc(t: ^testing.T) {
	a := context.allocator
	view := conv_init(a)
	defer conv_destroy(&view)
	view.max_lines_cap = 4
	for _ in 0 ..< 10 {
		conv_append_user_message(&view, "message")
	}
	pinned := view.pinned_users[view.pinned_head:]
	testing.expect_value(t, len(pinned), 4)
	for user in pinned {
		testing.expect(t, user.row >= view.first_id)
	}
	rows := view.user_rows[view.user_rows_head:]
	testing.expect_value(t, len(rows), 4)
	for row in rows {
		testing.expect(t, row >= view.first_id)
	}
	row, ok := conv_user_row_before(&view, view.first_id + 2)
	testing.expect(t, ok && row >= view.first_id)
}

@(test)
test_transcript_selection_highlight_and_copy :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(a)
	view := conv_init(context.allocator)
	defer conv_destroy(&view)
	editor: Editor_State
	editor_init(&editor, context.allocator)
	defer editor_destroy(&editor)
	painter := renderer_init(context.allocator)
	painter.dry_run = true
	defer renderer_destroy(&painter)
	th := theme_init(.none)
	conv_append_text(&view, "hello world this is selectable text\n")
	conv_flush(&view)
	conv_append_text(&view, "second line here\n")
	conv_flush(&view)
	footer := []string{"", "footer"}
	render_fullscreen_conversation(context.allocator, &painter, &view, &editor, "", nil, nil, footer, nil, th, nil, nil)
	size := view.frame_size
	row := 0
	for maybe_hit, index in view.hit_rows {
		if hit, ok := maybe_hit.?; ok && hit.selectable && hit.width > 0 && hit.visual == 1 {
			row = index + 1
			break
		}
	}
	testing.expect(t, row > 0)
	press := handle_transcript_mouse(&view, &painter, size, Mouse_Event{row = row, col = 3, kind = .left}, a)
	testing.expect_value(t, press.kind, Transcript_Mouse_Kind.handled)
	render_fullscreen_conversation(context.allocator, &painter, &view, &editor, "", nil, nil, footer, nil, th, nil, nil)
	motion := handle_transcript_mouse(&view, &painter, size, Mouse_Event{row = row, col = 10, kind = .left_motion}, a)
	testing.expect_value(t, motion.kind, Transcript_Mouse_Kind.handled)
	render_fullscreen_conversation(context.allocator, &painter, &view, &editor, "", nil, nil, footer, nil, th, nil, nil)
	highlighted := false
	for painted in painter.rows {
		if strings.contains(painted, "\x1b[7mllo worl\x1b[27m") {
			highlighted = true
		}
	}
	testing.expect(t, highlighted)
	release := handle_transcript_mouse(&view, &painter, size, Mouse_Event{row = row, col = 10, kind = .left_release}, a)
	testing.expect_value(t, release.kind, Transcript_Mouse_Kind.copy)
	testing.expect_value(t, release.text, "llo worl")
}

@(test)
test_markdown_link_style_is_browser_link_colour :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(a)
	b: strings.Builder
	strings.builder_init_none(&b, a)
	theme_paint(&b, theme_init(.truecolor), .md_link, "link")
	testing.expect_value(t, strings.to_string(b), "\x1b[4;38;2;0;150;175mlink\x1b[0m")
	strings.builder_reset(&b)
	theme_paint(&b, theme_init(.ansi256), .md_link, "link")
	testing.expect_value(t, strings.to_string(b), "\x1b[4;38;5;38mlink\x1b[0m")
}

@(test)
test_web_link_validation_and_extraction :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(a)
	testing.expect(t, web_url_valid("https://example.com/a?b=c"))
	testing.expect(t, web_url_valid("http://127.0.0.1:8080/"))
	testing.expect(t, !web_url_valid("http://"))
	testing.expect(t, !web_url_valid("ftp://example.com"))
	testing.expect(t, !web_url_valid("javascript:alert(1)"))
	testing.expect(t, !web_url_valid("https://example.com/a b"))
	too_long := strings.concatenate({"https://example.com/", strings.repeat("x", LINK_MAX_URL_BYTES)}, a)
	testing.expect(t, !web_url_valid(too_long))

	row: strings.Builder
	strings.builder_init_none(&row, a)
	strings.write_string(&row, "前 ")
	write_link_open(&row, "https://example.com/x")
	strings.write_string(&row, "标签")
	write_link_close(&row)
	strings.write_string(&row, " 尾")
	carry := ""
	spans := make([dynamic]Link_Span, 0, 4, context.allocator)
	defer {
		for span in spans {
			delete(span.url, context.allocator)
		}
		delete(spans)
	}
	clean, first, count := extract_row_links(strings.to_string(row), &carry, true, a, context.allocator, &spans)
	testing.expect_value(t, clean, "前 标签 尾")
	testing.expect_value(t, count, 1)
	testing.expect_value(t, first, 0)
	// “前”占两列，空格一列，标签两个汉字共四列：从第 3 列到第 7 列。
	testing.expect_value(t, spans[0].start, 3)
	testing.expect_value(t, spans[0].end, 7)
	testing.expect_value(t, spans[0].url, "https://example.com/x")

	// 折行后每一行都自带链接标记，各自能解析出链接。
	long := strings.concatenate({"alpha ", "", ""}, a)
	long_row: strings.Builder
	strings.builder_init_none(&long_row, a)
	strings.write_string(&long_row, long)
	write_link_open(&long_row, "https://example.com/wrap")
	strings.write_string(&long_row, "one two three four five")
	write_link_close(&long_row)
	wrapped := wrap_ansi_alloc(strings.to_string(long_row), 12, a)
	carry = ""
	pos := 0
	linked_rows := 0
	for {
		line, ok := next_line(wrapped, &pos)
		if !ok {
			break
		}
		row_clean, _, row_count := extract_row_links(line, &carry, true, a, context.allocator, &spans)
		testing.expect(t, !strings.contains(row_clean, LINK_MARKER_PREFIX))
		if row_count > 0 {
			linked_rows += 1
		}
	}
	testing.expect(t, linked_rows >= 2)
}

@(test)
test_markdown_link_click_returns_url :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(a)
	view := conv_init(context.allocator)
	defer conv_destroy(&view)
	editor: Editor_State
	editor_init(&editor, context.allocator)
	defer editor_destroy(&editor)
	painter := renderer_init(context.allocator)
	painter.dry_run = true
	defer renderer_destroy(&painter)
	th := theme_init(.none)
	render := markdown_render_alloc(
		context.allocator,
		th,
		"see [example](https://example.test/page) now",
		79,
		false,
	)
	defer delete(render, context.allocator)
	conv_append_line(&view, render, "", .markdown)
	conv_flush(&view)
	footer := []string{"", "footer"}
	render_fullscreen_conversation(context.allocator, &painter, &view, &editor, "", nil, nil, footer, nil, th, nil, nil)
	size := view.frame_size
	row := 0
	var_span := Link_Span{}
	for maybe_hit, index in view.hit_rows {
		if hit, ok := maybe_hit.?; ok && hit.link_count > 0 {
			row = index + 1
			var_span = view.link_spans[hit.link_first]
			break
		}
	}
	testing.expect(t, row > 0)
	for painted in painter.rows {
		testing.expect(t, !strings.contains(painted, LINK_MARKER_PREFIX))
	}
	col := var_span.start + 1
	press := handle_transcript_mouse(&view, &painter, size, Mouse_Event{row = row, col = col, kind = .left}, a)
	testing.expect_value(t, press.kind, Transcript_Mouse_Kind.handled)
	release := handle_transcript_mouse(&view, &painter, size, Mouse_Event{row = row, col = col, kind = .left_release}, a)
	testing.expect_value(t, release.kind, Transcript_Mouse_Kind.link)
	testing.expect_value(t, release.url, "https://example.test/page")

	// 点在链接左边的普通文字上，不产生链接。
	render_fullscreen_conversation(context.allocator, &painter, &view, &editor, "", nil, nil, footer, nil, th, nil, nil)
	plain_col := 1
	press = handle_transcript_mouse(&view, &painter, size, Mouse_Event{row = row, col = plain_col, kind = .left}, a)
	testing.expect_value(t, press.kind, Transcript_Mouse_Kind.handled)
	release = handle_transcript_mouse(&view, &painter, size, Mouse_Event{row = row, col = plain_col, kind = .left_release}, a)
	testing.expect_value(t, release.kind, Transcript_Mouse_Kind.handled)
}

@(test)
test_markdown_table_rows_without_outer_pipes :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(a)
	th := theme_init(.none)
	source := "Name | Num\n:--- | ---:\n中文 | 7\nplain | 8"
	table := md_render_table_alloc(a, th, source, 40)
	plain := strip_ansi(table, a)
	testing.expect(t, strings.contains(plain, "Name"))
	testing.expect(t, strings.contains(plain, "中文"))
	testing.expect(t, strings.contains(plain, "plain"))
	testing.expect(t, strings.contains(plain, "8"))
}
