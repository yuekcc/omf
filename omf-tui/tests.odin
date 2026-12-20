// omf-tui 的测试：命令行解析、终端渲染、Ctrl-C 处理、headless 入口。
// 跑 `odin test omf-tui -define:ODIN_TEST_TRACK_MEMORY=false`。
package main

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import lineedit "../lineedit"
import omf "../omf"

// test_home 返回一个本次测试专属的临时目录路径；调用方负责清理。
test_home :: proc(prefix: string) -> string {
	temp, temp_error := os.temp_directory(context.allocator)
	if temp_error != nil {
		return ""
	}
	name := fmt.aprintf("{}-{}", prefix, time.time_to_unix_nano(time.now()))
	return filepath.join([]string{temp, name}, context.allocator) or_else ""
}

// 目标：clean 去掉终端控制序列和其余控制字符，保留换行与制表符。
@(test)
test_render_clean :: proc(t: ^testing.T) {
	testing.expect_value(t, clean("plain\tline\n"), "plain\tline\n")
	testing.expect_value(t, clean("\x1b[31mred\x1b[0m\n"), "red\n")
	testing.expect_value(t, clean("\x1b]0;title\x07hi\x1b]0;t\x1b\\!"), "hi!")
	testing.expect_value(t, clean("\x1b(Bx\x00\x07y\r"), "xy")
	// 不完整的 CSI 不吞掉后面的普通字符。
	testing.expect_value(t, clean("\x1b[12"), "[12")
}

// 目标：parse_args 认得 -p、位置参数、--name=value 和 --name value，拒绝未知选项和多余参数。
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

// 目标：Ctrl-C 的处理程序会给当前会话置上中断标志。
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
	testing.expect(t, !omf.agent_interrupt_pending(&agent))
	on_sigint(0)
	testing.expect(t, omf.agent_interrupt_pending(&agent))
	omf.agent_clear_interrupt(&agent)
	testing.expect(t, !omf.agent_interrupt_pending(&agent))
}

reset_completions :: proc(out: ^[dynamic]lineedit.Completion) {
	for item in out^ {
		delete(item.text)
		delete(item.description)
	}
	clear(out)
}

// 目标：命令补全只在整行是一个命令时触发：/ 前缀给内置命令，skill: 前缀给 skill 名称。
@(test)
test_command_complete :: proc(t: ^testing.T) {
	state := Completer_State{}
	defer completer_state_destroy(&state)
	demo_text, demo_text_error := strings.clone("/skill:demo", context.allocator)
	demo_desc, demo_desc_error := strings.clone("demo skill", context.allocator)
	testing.expect(t, demo_text_error == nil && demo_desc_error == nil)
	append(&state.skills, Command_Info{text = demo_text, description = demo_desc})

	out := make([dynamic]lineedit.Completion)
	defer {
		reset_completions(&out)
		delete(out)
	}

	command_complete(&state, "/", 1, &out)
	testing.expect_value(t, len(out), len(INTERACTIVE_COMMANDS) + 1)
	testing.expect_value(t, out[len(INTERACTIVE_COMMANDS)].text, "/skill:demo")

	reset_completions(&out)
	command_complete(&state, "/s", 2, &out)
	testing.expect_value(t, len(out), 4)
	testing.expect_value(t, out[0].text, "/status")
	testing.expect_value(t, out[1].text, "/skills")
	testing.expect_value(t, out[2].text, "/skill:demo")
	testing.expect_value(t, out[3].text, "/transcript")

	// / 开头也模糊匹配 skill:名称。
	reset_completions(&out)
	command_complete(&state, "/de", 3, &out)
	testing.expect_value(t, len(out), 1)
	testing.expect_value(t, out[0].text, "/skill:demo")

	// 不带 / 的输入不补全。
	reset_completions(&out)
	command_complete(&state, "sk", 2, &out)
	testing.expect_value(t, len(out), 0)

	reset_completions(&out)
	command_complete(&state, "skill:de", 8, &out)
	testing.expect_value(t, len(out), 0)

	// / 开头模糊匹配：不连续、跳字符也能命中。
	reset_completions(&out)
	command_complete(&state, "/sk:do", 6, &out)
	testing.expect_value(t, len(out), 1)
	testing.expect_value(t, out[0].text, "/skill:demo")
	testing.expect_value(t, out[0].description, "demo skill")

	reset_completions(&out)
	command_complete(&state, "/help arg", 9, &out)
	testing.expect_value(t, len(out), 0)

	reset_completions(&out)
	command_complete(&state, "plain", 5, &out)
	testing.expect_value(t, len(out), 0)
}

// 目标：续上 headless 会话时，新任务会作为新消息接上去，而不是被丢掉。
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
	testing.expect_value(t, read_error, os.Error(nil))
	text := string(data)
	testing.expect(t, strings.contains(text, "old"))
	testing.expect(t, strings.contains(text, "new task"))
}

// 目标：交互会话开头的 skills 清单列出找到的 skill 名称。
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

// Completion_Term 是补全测试用的最小终端，只记录输出。
Completion_Term :: struct {
	written: [dynamic]u8,
}

completion_term_transport :: proc(term: ^Completion_Term) -> lineedit.Transport {
	return lineedit.Transport {
		ctx = term,
		read = completion_term_read,
		write = completion_term_write,
		size = completion_term_size,
		enter_raw = completion_term_enter_raw,
		leave_raw = completion_term_leave_raw,
	}
}

completion_term_read :: proc(
	ctx: rawptr,
	buf: []u8,
	timeout_ms: int,
) -> (n: int, timed_out: bool, eof: bool) {
	_, _, _ = ctx, buf, timeout_ms
	return 0, false, true
}

completion_term_write :: proc(ctx: rawptr, data: []u8) -> bool {
	term := cast(^Completion_Term)ctx
	append(&term.written, ..data)
	return true
}

completion_term_size :: proc(ctx: rawptr) -> (cols, rows: int) {
	_ = ctx
	return 80, 24
}

completion_term_enter_raw :: proc(ctx: rawptr) -> bool {
	_ = ctx
	return true
}

completion_term_leave_raw :: proc(ctx: rawptr) -> bool {
	_ = ctx
	return true
}

// 目标：在真实的 lineedit 编辑循环里，/skill:xxx 补全能把整段 token 换成候选。
@(test)
test_skill_completion_with_lineedit :: proc(t: ^testing.T) {
	state := Completer_State{}
	defer completer_state_destroy(&state)
	demo_text, demo_text_error := strings.clone("/skill:demo", context.allocator)
	demo_desc, demo_desc_error := strings.clone("demo skill", context.allocator)
	testing.expect(t, demo_text_error == nil && demo_desc_error == nil)
	append(&state.skills, Command_Info{text = demo_text, description = demo_desc})

	term := Completion_Term{}
	le: lineedit.Line_Editor
	testing.expect(t, lineedit.line_editor_init_transport(&le, completion_term_transport(&term)))
	defer {
		lineedit.line_editor_destroy(&le)
		delete(term.written)
	}
	le.config.completer = lineedit.Completer{ctx = &state, complete = command_complete}
	testing.expect(t, lineedit.line_editor_begin(&le, "> "))

	data := "/sk:do\t"
	_, status := lineedit.line_editor_feed(&le, transmute([]u8)data)
	testing.expect_value(t, status, lineedit.Feed_Status.Continue)

	enter := "\r"
	line, submit_status := lineedit.line_editor_feed(&le, transmute([]u8)enter)
	testing.expect_value(t, submit_status, lineedit.Feed_Status.Submitted)
	testing.expect_value(t, line, "/skill:demo")
	delete(line)
}

// 目标：skill: 有多个候选时，第一次 Tab 只弹菜单并保持公共前缀，第二次 Tab 选中第一个。
@(test)
test_skill_completion_menu_with_lineedit :: proc(t: ^testing.T) {
	state := Completer_State{}
	defer completer_state_destroy(&state)
	for name in ([?]string{"demo", "demo2"}) {
		text, text_error := strings.concatenate({"/skill:", name}, context.allocator)
		desc, desc_error := strings.clone("demo skill", context.allocator)
		testing.expect(t, text_error == nil && desc_error == nil)
		append(&state.skills, Command_Info{text = text, description = desc})
	}

	term := Completion_Term{}
	le: lineedit.Line_Editor
	testing.expect(t, lineedit.line_editor_init_transport(&le, completion_term_transport(&term)))
	defer {
		lineedit.line_editor_destroy(&le)
		delete(term.written)
	}
	le.config.completer = lineedit.Completer{ctx = &state, complete = command_complete}
	testing.expect(t, lineedit.line_editor_begin(&le, "> "))

	data := "/skill:\t"
	_, status := lineedit.line_editor_feed(&le, transmute([]u8)data)
	testing.expect_value(t, status, lineedit.Feed_Status.Continue)

	tab := "\t"
	_, status = lineedit.line_editor_feed(&le, transmute([]u8)tab)
	testing.expect_value(t, status, lineedit.Feed_Status.Continue)

	enter := "\r"
	line, submit_status := lineedit.line_editor_feed(&le, transmute([]u8)enter)
	testing.expect_value(t, submit_status, lineedit.Feed_Status.Submitted)
	testing.expect_value(t, line, "/skill:demo")
	delete(line)
}

// 目标：/ 开头的模糊输入能直接补全 /skill:名称。
@(test)
test_slash_fuzzy_completes_skill :: proc(t: ^testing.T) {
	state := Completer_State{}
	defer completer_state_destroy(&state)
	demo_text, demo_text_error := strings.clone("/skill:demo", context.allocator)
	demo_desc, demo_desc_error := strings.clone("demo skill", context.allocator)
	testing.expect(t, demo_text_error == nil && demo_desc_error == nil)
	append(&state.skills, Command_Info{text = demo_text, description = demo_desc})

	term := Completion_Term{}
	le: lineedit.Line_Editor
	testing.expect(t, lineedit.line_editor_init_transport(&le, completion_term_transport(&term)))
	defer {
		lineedit.line_editor_destroy(&le)
		delete(term.written)
	}
	le.config.completer = lineedit.Completer{ctx = &state, complete = command_complete}
	testing.expect(t, lineedit.line_editor_begin(&le, "> "))

	data := "/de\t"
	_, status := lineedit.line_editor_feed(&le, transmute([]u8)data)
	testing.expect_value(t, status, lineedit.Feed_Status.Continue)

	enter := "\r"
	line, submit_status := lineedit.line_editor_feed(&le, transmute([]u8)enter)
	testing.expect_value(t, submit_status, lineedit.Feed_Status.Submitted)
	testing.expect_value(t, line, "/skill:demo")
	delete(line)
}

// 目标：/ 的 Tab 菜单同时列出内置命令和 /skill:名称，连续 Tab 可以选中 skill 项。
@(test)
test_slash_menu_selects_skill_with_lineedit :: proc(t: ^testing.T) {
	state := Completer_State{}
	defer completer_state_destroy(&state)
	demo_text, demo_text_error := strings.clone("/skill:demo", context.allocator)
	demo_desc, demo_desc_error := strings.clone("demo skill", context.allocator)
	testing.expect(t, demo_text_error == nil && demo_desc_error == nil)
	append(&state.skills, Command_Info{text = demo_text, description = demo_desc})

	term := Completion_Term{}
	le: lineedit.Line_Editor
	testing.expect(t, lineedit.line_editor_init_transport(&le, completion_term_transport(&term)))
	defer {
		lineedit.line_editor_destroy(&le)
		delete(term.written)
	}
	le.config.completer = lineedit.Completer{ctx = &state, complete = command_complete}
	testing.expect(t, lineedit.line_editor_begin(&le, "> "))

	data := "/\t"
	_, status := lineedit.line_editor_feed(&le, transmute([]u8)data)
	testing.expect_value(t, status, lineedit.Feed_Status.Continue)

	tab := "\t"
	for _ in 0 ..< len(INTERACTIVE_COMMANDS) + 1 {
		_, status = lineedit.line_editor_feed(&le, transmute([]u8)tab)
		testing.expect_value(t, status, lineedit.Feed_Status.Continue)
	}

	enter := "\r"
	line, submit_status := lineedit.line_editor_feed(&le, transmute([]u8)enter)
	testing.expect_value(t, submit_status, lineedit.Feed_Status.Submitted)
	testing.expect_value(t, line, "/skill:demo")
	delete(line)
}
