// 入口：解析参数、找或建会话、跑 headless 或交互模式。
// SDK 只提供 agent loop、session、skill；这里负责终端与命令行。
//
// 用法：
//   omf                                 交互模式（全屏 TUI）
//   omf -p "列出当前目录的文件"          单次任务，最终回复打到 stdout
//   omf --sessions                      列出会话
//   omf --skills                        列出本目录会被告知的 skills
//   omf -c                              继续本目录最近的会话
//   omf --resume <会话 id 前缀> -p "继续"
package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import omf "../omf"

USAGE :: "usage: omf [-h] [--version] [--sessions] [--skills] [-p TASK] [--resume ID] \n" +
	"           [-c] [--model MODEL] [--api-base URL] [--workdir DIR] [task]"

HELP :: `commands:
  /quit            exit
  /status          turn and token counters
  /skills          list the skills this session is told about
  /transcript      show the transcript file path
  /help            show this help`

// --- 中断 ---

// active_agent 是当前会话；Ctrl-C 的处理程序从别的线程读它并置中断标志。
active_agent: ^omf.Agent
sigint_flag: u32

on_sigint :: proc "contextless" (_: i32) {
	intrinsics.atomic_store(&sigint_flag, 1)
	agent := intrinsics.atomic_load(&active_agent)
	if agent != nil {
		omf.agent_request_interrupt(agent)
	}
}

// last_error_path 是崩溃时写诊断的位置；知道会话目录后就设上。
last_error_path: string

// omf_assertion_failure 在断言/越界失败时先留一份诊断，再按默认方式崩溃。
omf_assertion_failure :: proc(
	prefix: string,
	message: string,
	loc: runtime.Source_Code_Location,
) -> ! {
	text := fmt.aprintf("{}: {} ({}:{}:{})", prefix, message, loc.file_path, loc.line, loc.column)
	omf.warn(text)
	if last_error_path != "" {
		_ = os.write_entire_file(last_error_path, transmute([]byte)strings.concatenate({text, "\n"}))
	}
	runtime.default_assertion_failure_proc(prefix, message, loc)
}

// --- 参数 ---

Args :: struct {
	task:           string,
	has_task:       bool,
	print_task:     string,
	has_print_task: bool,
	resume:         string,
	has_resume:     bool,
	cont:           bool,
	model:          string,
	has_model:      bool,
	api_base:       string,
	has_api_base:   bool,
	workdir:        string,
	has_workdir:    bool,
	list_sessions:  bool,
	list_skills:    bool,
	show_version:   bool,
	show_help:      bool,
}

// option_value 取一个选项的值：`--name=value` 或 `--name value`。
option_value :: proc(
	argv: []string,
	index: ^int,
	attached: string,
	has_attached: bool,
	option: string,
) -> (string, bool) {
	if has_attached {
		return attached, true
	}
	if index^ + 1 >= len(argv) {
		omf.warn(fmt.aprintf("omf: {} needs a value", option))
		return "", false
	}
	index^ += 1
	return argv[index^], true
}

// parse_args 解析命令行参数；出错时返回 false（调用方退 2）。
parse_args :: proc(argv: []string) -> (Args, bool) {
	args := Args{}
	for index := 0; index < len(argv); index += 1 {
		argument := argv[index]
		attached := ""
		has_attached := false
		if strings.has_prefix(argument, "--") {
			if equals := strings.index(argument, "="); equals > 0 {
				attached = argument[equals + 1:]
				argument = argument[:equals]
				has_attached = true
			}
		}
		switch argument {
		case "-h", "--help":
			args.show_help = true
		case "--version":
			args.show_version = true
		case "--sessions":
			args.list_sessions = true
		case "--skills":
			args.list_skills = true
		case "-c", "--continue":
			args.cont = true
		case "-p", "--print", "--resume", "--model", "--api-base", "--workdir":
			value, ok := option_value(argv, &index, attached, has_attached, argument)
			if !ok {
				return args, false
			}
			switch argument {
			case "-p", "--print":
				args.print_task = value
				args.has_print_task = true
			case "--resume":
				args.resume = value
				args.has_resume = true
			case "--model":
				args.model = value
				args.has_model = true
			case "--api-base":
				args.api_base = value
				args.has_api_base = true
			case "--workdir":
				args.workdir = value
				args.has_workdir = true
			}
		case:
			if len(argument) > 0 && argument[0] == '-' && argument != "-" {
				omf.warn(fmt.aprintf("omf: unrecognized argument: {}", argument))
				return args, false
			}
			if args.has_task {
				omf.warn(fmt.aprintf("omf: unexpected argument: {}", argument))
				return args, false
			}
			args.task = argument
			args.has_task = true
		}
	}
	return args, true
}

// stdin_read_all 读完标准输入，用来支持 `task == "-"`。
stdin_read_all :: proc() -> string {
	data, err := os.read_entire_file_from_file(os.stdin, context.allocator)
	if err != nil {
		return ""
	}
	return omf.repair_utf8(string(data))
}

// --- 运行 ---

run :: proc(argv: []string) -> int {
	args, parse_ok := parse_args(argv)
	if !parse_ok {
		omf.warn(USAGE)
		return 2
	}
	if args.show_help {
		fmt.println(USAGE)
		return 0
	}
	if args.show_version {
		fmt.println(omf.VERSION)
		return 0
	}
	cwd, cwd_error := os.get_working_directory(context.temp_allocator)
	if cwd_error != nil {
		omf.warn("[omf] cannot read the working directory")
		return 1
	}
	if args.list_skills {
		target := cwd
		if args.has_workdir {
			target = args.workdir
		}
		fmt.println(strings.trim_right(describe_skills(target), "\n"))
		return 0
	}
	if args.list_sessions {
		for session in omf.session_list() {
			fmt.println(fmt.aprintf("{}  {}  {} turns", session.id, session.cwd, session.turns))
		}
		return 0
	}

	dir := ""
	have_dir := false
	if args.has_resume || args.cont {
		if args.has_resume {
			found, ok := omf.session_find(args.resume)
			if !ok {
				omf.warn(
					fmt.aprintf(
						"no single session matches \"{}\" (see --sessions)",
						args.resume,
					),
				)
				return 2
			}
			dir = found
			have_dir = true
		} else if found, ok := omf.session_latest(cwd); ok {
			dir = found
			have_dir = true
		} else {
			omf.warn("no earlier session in this directory; starting a new one")
		}
		if have_dir && (args.has_model || args.has_api_base || args.has_workdir) {
			omf.warn(
				"model, api_base and workdir apply to new sessions only; the session keeps its own settings",
			)
		}
	}

	// 任务：-p 优先，其次位置参数；"-" 表示从标准输入读。
	task := args.task
	has_task := args.has_task
	if args.has_print_task {
		task = args.print_task
		has_task = true
	}
	if has_task && strings.trim_space(task) == "-" {
		task = stdin_read_all()
	}

	if !have_dir {
		created, created_ok := omf.session_create(cwd, !has_task)
		if !created_ok {
			return 1
		}
		dir = created
		// 命令行覆盖只写进新会话：老会话保留它自己的设置。
		overrides := omf.Config_Overrides {
			model        = args.model,
			has_model    = args.has_model,
			api_base     = args.api_base,
			has_api_base = args.has_api_base,
			workdir      = args.workdir,
			has_workdir  = args.has_workdir,
		}
		if !omf.session_apply_overrides(dir, overrides) {
			return 1
		}
	}

	last_error_path = omf.session_error_path(dir)
	agent := new(omf.Agent)
	agent^ = omf.agent_new(dir, !has_task)
	intrinsics.atomic_store(&active_agent, agent)
	defer intrinsics.atomic_store(&active_agent, nil)
	if has_task {
		task_text := strings.concatenate({task, "\n"})
		if !omf.session_write_task(dir, task_text) {
			return 1
		}
		renderer := new(Renderer)
		renderer^ = stderr_renderer()
		omf.agent_on_event(agent, renderer_event, renderer)
		code := run_headless(agent, task)
		summary := omf.agent_finish_summary(agent)
		if len(summary) > 0 {
			if code == 0 {
				fmt.println(clean(summary))
			} else {
				fmt.fprintln(os.stderr, clean(summary))
			}
		}
		return code
	}
	return app_run(agent)
}

main :: proc() {
	context.assertion_failure_proc = omf_assertion_failure
	install_interrupt_handler()
	code := run(os.args[1:])
	os.exit(code)
}
