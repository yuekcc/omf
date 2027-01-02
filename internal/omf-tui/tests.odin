// omf-tui 的测试：命令行解析、渲染清洗、headless 入口、中断处理、skills 横幅和交互界面流程。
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
import "omf:tui"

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

	args, ok = parse_args([]string{"--help"})
	testing.expect(t, ok)
	testing.expect(t, args.show_help)

	_, empty_value := parse_args([]string{"-p", ""})
	testing.expect(t, !empty_value)

	args, ok = parse_args([]string{"--model", "a", "--model", "b"})
	testing.expect(t, ok)
	testing.expect_value(t, args.model, "b")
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

test_app_key :: proc(app: ^App, kind: tui.Key_Kind, r: rune = 0, mods: tui.Key_Mods = {}) {
	app_handle_key(app, tui.Input_Key{kind = kind, r = r, mods = mods})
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
	app.theme = tui.theme_init(.ansi16)
	app_append_banner(app, resumed)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, app.allocator, app.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	saved_temp := context.temp_allocator
	defer context.temp_allocator = saved_temp
	context.temp_allocator = mem.dynamic_arena_allocator(&arena)
	app_render(app)
	mem.dynamic_arena_reset(&arena)
	testing.expect(t, tui.conv_end(&app.view) > 0)

	// 输入 "/he" 弹出命令提示，Enter 先接受建议，再 Enter 打开 /help 对话框。
	test_app_key(app, .rune, '/')
	test_app_key(app, .rune, 'h')
	test_app_key(app, .rune, 'e')
	app_render(app)
	mem.dynamic_arena_reset(&arena)
	testing.expect(t, tui.autocomplete_is_open(&app.editor.completion))
	testing.expect_value(t, tui.editor_text(&app.editor), "/he")
	cand, has_cand := tui.autocomplete_selected_item(&app.editor.completion)
	testing.expect(t, has_cand && cand.label == "/help")

	test_app_key(app, .enter)
	app_render(app)
	mem.dynamic_arena_reset(&arena)
	testing.expect_value(t, tui.editor_text(&app.editor), "/help ")

	for _ in 0 ..< 6 {
		test_app_key(app, .backspace)
	}
	testing.expect_value(t, tui.editor_text(&app.editor), "")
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
	testing.expect(t, tui.search_count(&app.search) > 0)
	_, has_hit := app.view.search_hit_row.?
	testing.expect(t, has_hit)
	test_app_key(app, .escape)
	testing.expect(t, !app.search_active)

	// 模拟 worker 事件流：工具调用 + 回复 + 结束。
	app.turn_active = true
	app.turn_started_ms = tui.now_ms()
	test_push_ui_event(app, .tool_start, name = "bash", command = "echo hi")
	test_push_ui_event(app, .tool_end, name = "bash", text = "hi\n[exit 0, 0.0s]")
	test_push_ui_event(app, .reply_delta, text = "## Work")
	test_push_ui_event(app, .reply_delta, text = "ing")
	app_pump_events(app)
	mem.dynamic_arena_reset(&arena)
	test_push_ui_event(app, .reply, text = "## Working")
	test_push_ui_event(app, .reply, text = "**all done**")
	test_push_ui_event(app, .turn_done, status = omf.STATUS_DONE, summary = "**all done**")
	app_pump_events(app)
	mem.dynamic_arena_reset(&arena)
	testing.expect(t, !app.turn_active)
	app_render(app)
	mem.dynamic_arena_reset(&arena)

	found_tool := false
	found_done := false
	working_lines := 0
	for id in app.view.first_id ..< tui.conv_end(&app.view) {
		if line, ok := tui.conv_line_at(&app.view, id); ok {
			if strings.contains(line, "Bash") && strings.contains(line, "echo hi") {
				found_tool = true
			}
			if strings.contains(line, "all done") {
				found_done = true
			}
			if strings.contains(line, "Working") {
				working_lines += 1
			}
		}
	}
	testing.expect(t, found_tool)
	testing.expect(t, found_done)
	testing.expect_value(t, working_lines, 1)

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
	for id in app.view.first_id ..< tui.conv_end(&app.view) {
		if line, ok := tui.conv_line_at(&app.view, id); ok {
			if strings.contains(line, "error") {
				found_error = true
			}
		}
	}
	testing.expect(t, found_error)
}

@(test)
test_tool_display_name_and_bash_result :: proc(t: ^testing.T) {
	a := context.temp_allocator
	defer free_all(context.temp_allocator)
	testing.expect_value(t, tool_display_name("bash"), "Bash")
	testing.expect_value(t, tool_display_name("read"), "Read")
	testing.expect_value(t, tool_display_name("other"), "other")

	ok_out := "file1\nfile2\n[exit 0, 0.1s]"
	summary, is_err := bash_result_status(ok_out, a)
	testing.expect_value(t, summary, "exit 0")
	testing.expect(t, !is_err)
	testing.expect_value(t, bash_result_body(ok_out), "file1\nfile2")

	err_out := "boom\n[exit 2, 0.3s]"
	summary, is_err = bash_result_status(err_out, a)
	testing.expect_value(t, summary, "exit 2")
	testing.expect(t, is_err)

	timeout_out := "partial\n[killed after 3s timeout]"
	summary, is_err = bash_result_status(timeout_out, a)
	testing.expect_value(t, summary, "timeout")
	testing.expect(t, is_err)
	testing.expect_value(t, bash_result_body(timeout_out), "partial")
}

// 目标：headless 续会话时先采纳离线编辑，再保存新任务。
@(test)
test_headless_resume_keeps_offline_edit :: proc(t: ^testing.T) {
	home := test_home("omf-tui-edited")
	testing.expect(t, home != "")
	defer os.remove_all(home)
	first := omf.agent_new(home, false)
	omf.ask(&first, "old")
	testing.expect(t, omf.save_transcript(&first, true))

	edited := `{"items":[{"type":"message","role":"developer","content":[{"type":"input_text","text":"edited offline"}]}]}`
	testing.expect(t, os.write_entire_file_from_string(omf.transcript_path(&first), edited) == nil)

	second := omf.agent_new(home, false)
	testing.expect(t, prepare_headless_task(&second, "new task"))
	data, read_error := os.read_entire_file(omf.transcript_path(&second), context.allocator)
	defer delete(data)
	testing.expect_value(t, read_error, os.Error(nil))
	text := string(data)
	testing.expect(t, strings.contains(text, "edited offline"))
	testing.expect(t, strings.contains(text, "new task"))
	testing.expect(t, !strings.contains(text, "old"))
}

// 目标：回合出错或中断时，只显示到一半的流式文字被丢掉，不留在会话视图里。
@(test)
test_app_discards_partial_stream_on_error :: proc(t: ^testing.T) {
	home := test_home("omf-tui-partial")
	testing.expect(t, home != "")
	defer os.remove_all(home)
	agent := omf.agent_new(home, true)
	app := new(App)
	defer free(app)
	app_init(app, &agent)
	defer app_destroy(app)
	app.painter.dry_run = true
	app.theme = tui.theme_init(.ansi16)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, app.allocator, app.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	saved_temp := context.temp_allocator
	defer context.temp_allocator = saved_temp
	context.temp_allocator = mem.dynamic_arena_allocator(&arena)

	app.turn_active = true
	app.turn_started_ms = tui.now_ms()
	test_push_ui_event(app, .reply_delta, text = "half written")
	app_pump_events(app)
	mem.dynamic_arena_reset(&arena)
	test_push_ui_event(app, .turn_done, status = omf.STATUS_ERROR, summary = "stream broke")
	app_pump_events(app)
	mem.dynamic_arena_reset(&arena)

	found_partial := false
	found_error := false
	for id in app.view.first_id ..< tui.conv_end(&app.view) {
		if line, ok := tui.conv_line_at(&app.view, id); ok {
			if strings.contains(line, "half written") {
				found_partial = true
			}
			if strings.contains(line, "stream broke") {
				found_error = true
			}
		}
	}
	testing.expect(t, !found_partial)
	testing.expect(t, found_error)
}
