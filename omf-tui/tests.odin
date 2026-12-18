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
	resumed := prepare_headless_task(&second, "new task", true)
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
