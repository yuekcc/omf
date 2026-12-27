// omf-tui 的测试：命令行解析、终端工具、全屏布局、Markdown、输入区、补全、会话视图和 headless 入口。
// 跑 `odin test internal/omf-tui -collection:omf=internal -define:ODIN_TEST_TRACK_MEMORY=false`。
package omf_tui

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import "omf:omf"

test_home :: proc(prefix: string) -> string {
	temp, temp_error := os.temp_directory(context.allocator)
	if temp_error != nil {
		return ""
	}
	name := fmt.aprintf("{}-{}", prefix, time.time_to_unix_nano(time.now()))
	return filepath.join([]string{temp, name}, context.allocator) or_else ""
}

@(test)
test_render_clean :: proc(t: ^testing.T) {
	testing.expect_value(t, clean("plain\tline\n"), "plain\tline\n")
	testing.expect_value(t, clean("\x1b[31mred\x1b[0m\n"), "red\n")
	testing.expect_value(t, clean("\x1b]0;title\x07hi\x1b]0;t\x1b\\!"), "hi!")
	testing.expect_value(t, clean("\x1b(Bx\x00\x07y\r"), "xy")
	testing.expect_value(t, clean("\x1b[12"), "[12")
}

@(test)
test_parse_args :: proc(t: ^testing.T) {
	args, ok := parse_args([]string{"-p", "do it", "--model=m1", "--workdir", "/tmp/w"})
	testing.expect(t, ok)
	testing.expect(t, args.has_print_task)
	testing.expect_value(t, args.print_task, "do it")
	testing.expect_value(t, args.model, "m1")
	testing.expect_value(t, args.workdir, "/tmp/w")

	args, ok = parse_args([]string{"--resume", "abc", "task"})
	testing.expect(t, ok)
	testing.expect_value(t, args.resume, "abc")
	testing.expect(t, args.has_task)
	testing.expect_value(t, args.task, "task")

	args, ok = parse_args([]string{"-c", "--skills", "--version"})
	testing.expect(t, ok)
	testing.expect(t, args.cont)
	testing.expect(t, args.list_skills)
	testing.expect(t, args.show_version)

	_, missing_value := parse_args([]string{"--resume"})
	testing.expect(t, !missing_value)
	_, unknown := parse_args([]string{"--bogus"})
	testing.expect(t, !unknown)
	_, extra := parse_args([]string{"a", "b"})
	testing.expect(t, !extra)
}

@(test)
test_signal_handler_interrupts_active_agent :: proc(t: ^testing.T) {
	home := test_home("omf-tui-test")
	testing.expect(t, home != "")
	defer os.remove_all(home)
	agent := omf.agent_new(home, true)
	defer {
		intrinsics.atomic_store(&active_agent, nil)
		omf.agent_clear_interrupt(&agent)
	}
	intrinsics.atomic_store(&active_agent, &agent)
	on_sigint(0)
	testing.expect(t, omf.agent_interrupt_pending(&agent))
	omf.agent_clear_interrupt(&agent)
	testing.expect(t, !omf.agent_interrupt_pending(&agent))
}

@(test)
test_headless_resume_adds_task :: proc(t: ^testing.T) {
	home := test_home("omf-tui-test")
	testing.expect(t, home != "")
	defer os.remove_all(home)
	first := omf.agent_new(home, false)
	omf.ask(&first, "old")
	testing.expect(t, omf.save_transcript(&first, true))

	second := omf.agent_new(home, false)
	resumed := prepare_headless_task(&second, "new task")
	testing.expect(t, resumed)
	testing.expect_value(t, len(second.items), 2)
	data, read_error := os.read_entire_file(omf.transcript_path(&second), context.allocator)
	defer delete(data)
	testing.expect_value(t, read_error, os.Error(nil))
	text := string(data)
	testing.expect(t, strings.contains(text, "old"))
	testing.expect(t, strings.contains(text, "new task"))
}

@(test)
test_skills_banner :: proc(t: ^testing.T) {
	home := test_home("omf-tui-test")
	testing.expect(t, home != "")
	defer os.remove_all(home)
	skill_dir := filepath.join([]string{home, ".agents", "skills", "demo-skill"}, context.allocator) or_else ""
	testing.expect(t, os.make_directory_all(skill_dir, os.Permissions_Read_All + {.Write_User}) == nil)
	skill_file := filepath.join([]string{skill_dir, "SKILL.md"}, context.allocator) or_else ""
	testing.expect(
		t,
		os.write_entire_file_from_string(skill_file, "---\nname: demo-skill\ndescription: demo\n---\n") ==
		nil,
	)
	banner := skills_banner(home)
	testing.expect(t, strings.has_prefix(banner, "[Skills]\n  "))
	testing.expect(t, strings.contains(banner, "demo-skill"))
}

@(test)
test_terminal_width_and_wrap :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(context.temp_allocator)
	testing.expect_value(t, visible_width("\x1b[36mHello\x1b[0m 世界"), 10)
	plain := strip_ansi("\x1b[36mHello\x1b[0m 世界", a)
	testing.expect_value(t, plain, "Hello 世界")

	var_out: strings.Builder
	strings.builder_init_none(&var_out, a)
	_ = append_truncated_ansi(&var_out, "\x1b[36mHello\x1b[0m 世界", 8, "...")
	testing.expect_value(t, strings.to_string(var_out), "\x1b[36mHello\x1b[0m...")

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
		{"/skill:demo", "demo skill"},
	}
	ctx := Completion_Context{commands = extra, cwd = "."}
	editor_clear(&e)
	// "/de" 通过子序列模糊匹配到 /skill:demo。
	testing.expect(t, editor_insert(&e, "/de"))
	editor_refresh_completion(&e, ctx)
	testing.expect(t, autocomplete_is_open(&e.completion))
	testing.expect_value(t, len(e.completion.items), 1)
	testing.expect_value(t, e.completion.items[0].label, "/skill:demo")
	testing.expect(t, editor_complete_with_enter(&e, ctx))
	testing.expect_value(t, editor_text(&e), "/skill:demo ")

	// 精确命令时 Enter 不再拦截提交。
	editor_clear(&e)
	testing.expect(t, editor_insert(&e, "/help"))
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
		{"/skill:demo", "demo"},
		{"/skill:demo2", "demo2"},
	}
	ctx := Completion_Context{commands = extra, cwd = "."}
	testing.expect(t, editor_insert(&e, "/skill:de"))
	testing.expect(t, editor_complete_with_tab(&e, ctx))
	testing.expect_value(t, editor_text(&e), "/skill:demo")
	testing.expect(t, autocomplete_is_open(&e.completion))
	testing.expect_value(t, len(e.completion.items), 2)
	autocomplete_move_down(&e.completion)
	testing.expect(t, editor_complete_with_enter(&e, ctx))
	testing.expect_value(t, editor_text(&e), "/skill:demo2 ")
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
test_tool_card_bash_status :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(context.temp_allocator)
	th := theme_init(.none)
	header := format_tool_header_alloc(a, th, "bash", "ls -la", 60, .running)
	testing.expect(t, strings.contains(header, "Bash"))
	testing.expect(t, strings.contains(header, "ls -la"))
	testing.expect(t, strings.contains(header, "* "))

	ok_out := "file1\nfile2\n[exit 0, 0.1s]"
	summary, is_err := bash_result_status(ok_out, a)
	testing.expect_value(t, summary, "exit 0")
	testing.expect(t, !is_err)
	testing.expect_value(t, bash_result_body(ok_out), "file1\nfile2")

	err_out := "boom\n[exit 2, 0.3s]"
	summary, is_err = bash_result_status(err_out, a)
	testing.expect_value(t, summary, "exit 2")
	testing.expect(t, is_err)
	endline := format_tool_end_error_alloc(a, th, summary, 300)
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
	bytes4 := renderer_render_alloc(&r, frame2, Cursor{row = 2, col = 2}, 80, a)
	testing.expect(t, strings.contains(bytes4, "\x1b[H"))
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
	testing.expect(t, strings.contains(styled, "\x1b[7mFile\x1b[0m"))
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
	render_fullscreen_conversation(context.allocator, &painter, &view, &editor, loader, dialog, nil, footer, nil, th, nil, nil, .centered)
	testing.expect(t, renderer_painted_rows(&painter) > 0)
}

test_push_ui_event :: proc(app: ^App, kind: Ui_Event_Kind, name := "", command := "", args := "", text := "", summary := "", status := "") {
	ev := Ui_Event{kind = kind}
	if len(name) > 0 { ev.name = strings.clone(name, app.allocator) }
	if len(command) > 0 { ev.command = strings.clone(command, app.allocator) }
	if len(args) > 0 { ev.args = strings.clone(args, app.allocator) }
	if len(text) > 0 { ev.text = strings.clone(text, app.allocator) }
	if len(summary) > 0 { ev.summary = strings.clone(summary, app.allocator) }
	if len(status) > 0 { ev.status = strings.clone(status, app.allocator) }
	append(&app.pending_events, ev)
}

test_app_key :: proc(app: ^App, kind: Key_Kind, r: rune = 0, mods: Key_Mods = {}) {
	app_handle_key(app, Input_Key{kind = kind, r = r, mods = mods})
}

@(test)
test_app_full_ui_flow :: proc(t: ^testing.T) {
	home := test_home("omf-tui-app-test")
	testing.expect(t, home != "")
	defer os.remove_all(home)
	agent := omf.agent_new(home, true)
	config_path := filepath.join([]string{home, "config.json"}, context.temp_allocator) or_else ""
	testing.expect(t, os.write_entire_file_from_string(config_path, `{"api_base":"http://127.0.0.1:1/v1","request_timeout_s":1}`) == nil)
	resumed := omf.start(&agent)
	app := new(App)
	defer free(app)
	app_init(app, &agent)
	defer app_destroy(app)
	app.painter.dry_run = true
	app.theme = theme_init(.ansi16)
	app_append_banner(app, resumed)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, app.allocator, app.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	saved_temp := context.temp_allocator
	defer context.temp_allocator = saved_temp
	context.temp_allocator = mem.dynamic_arena_allocator(&arena)
	app_render(app)
	mem.dynamic_arena_reset(&arena)
	testing.expect(t, conv_end(&app.view) > 0)

	// 输入 "/he" 弹出命令提示，Enter 先接受建议，再 Enter 打开 /help 对话框。
	test_app_key(app, .rune, '/')
	test_app_key(app, .rune, 'h')
	test_app_key(app, .rune, 'e')
	app_render(app)
	mem.dynamic_arena_reset(&arena)
	testing.expect(t, autocomplete_is_open(&app.editor.completion))
	testing.expect_value(t, editor_text(&app.editor), "/he")
	cand, has_cand := autocomplete_selected_item(&app.editor.completion)
	testing.expect(t, has_cand && cand.label == "/help")

	test_app_key(app, .enter)
	app_render(app)
	mem.dynamic_arena_reset(&arena)
	testing.expect_value(t, editor_text(&app.editor), "/help ")

	for _ in 0 ..< 6 {
		test_app_key(app, .backspace)
	}
	testing.expect_value(t, editor_text(&app.editor), "")
	test_app_key(app, .rune, '/')
	test_app_key(app, .rune, 'h')
	test_app_key(app, .rune, 'e')
	test_app_key(app, .rune, 'l')
	test_app_key(app, .rune, 'p')
	test_app_key(app, .enter)
	testing.expect(t, app.dialog != nil)
	app_render(app)
	mem.dynamic_arena_reset(&arena)
	_, dialog_open := app.view.dialog_frame.?
	testing.expect(t, dialog_open)
	test_app_key(app, .escape)
	testing.expect(t, app.dialog == nil)

	// Ctrl-F 打开搜索，输入查询并跳到命中。
	test_app_key(app, .rune, 'f', {.ctrl})
	testing.expect(t, app.search_active)
	test_app_key(app, .rune, 'o')
	test_app_key(app, .rune, 'm')
	test_app_key(app, .rune, 'f')
	app_render(app)
	mem.dynamic_arena_reset(&arena)
	testing.expect(t, search_count(&app.search) > 0)
	_, has_hit := app.view.search_hit_row.?
	testing.expect(t, has_hit)
	test_app_key(app, .escape)
	testing.expect(t, !app.search_active)

	// 模拟 worker 事件流：工具调用 + 回复 + 结束。
	app.turn_active = true
	app.turn_started_ms = now_ms()
	test_push_ui_event(app, .tool_start, name = "bash", command = "echo hi")
	test_push_ui_event(app, .tool_end, name = "bash", text = "hi\n[exit 0, 0.0s]")
	test_push_ui_event(app, .reply, text = "## Working")
	test_push_ui_event(app, .turn_done, status = omf.STATUS_DONE, summary = "**all done**")
	app_pump_events(app)
	mem.dynamic_arena_reset(&arena)
	testing.expect(t, !app.turn_active)
	app_render(app)
	mem.dynamic_arena_reset(&arena)

	found_tool := false
	found_done := false
	for id in app.view.first_id ..< conv_end(&app.view) {
		if line, ok := conv_line_at(&app.view, id); ok {
			if strings.contains(line, "Bash") && strings.contains(line, "echo hi") {
				found_tool = true
			}
			if strings.contains(line, "all done") {
				found_done = true
			}
		}
	}
	testing.expect(t, found_tool)
	testing.expect(t, found_done)

	// 真实 worker 线程提交普通消息：使用不可达端点，应立即返回错误并恢复界面。
	test_app_key(app, .rune, 'h')
	test_app_key(app, .rune, 'i')
	test_app_key(app, .enter)
	testing.expect(t, app.turn_active)
	deadline := time.tick_now()
	for app.turn_active && time.duration_seconds(time.tick_since(deadline)) < 5 {
		app_pump_events(app)
		time.sleep(10 * time.Millisecond)
		mem.dynamic_arena_reset(&arena)
	}
	testing.expect(t, !app.turn_active)
	app_render(app)
	mem.dynamic_arena_reset(&arena)
	found_error := false
	for id in app.view.first_id ..< conv_end(&app.view) {
		if line, ok := conv_line_at(&app.view, id); ok {
			if strings.contains(line, "error") {
				found_error = true
			}
		}
	}
	testing.expect(t, found_error)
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
	render_fullscreen_conversation(a, &painter, &view, &editor, "", nil, nil, []string{"footer"}, nil, th, nil, nil, .centered)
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
