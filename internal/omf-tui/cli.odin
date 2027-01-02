// CLI 实现：解析参数、找或建会话、跑 headless 或交互模式。
// SDK 只提供 agent loop、session、skill；这里负责终端与命令行。
package omf_tui

import "base:runtime"
import "core:flags"
import "core:fmt"
import "core:os"
import "core:strings"
import "omf:omf"

USAGE :: "usage: omf [-h] [--version] [--sessions] [--skills] [-p TASK] [--resume ID] \n" +
	"           [-c] [--model MODEL] [--api-base URL] [--workdir DIR] [task]"

HELP :: `commands:
  /quit            exit
  /status          turn and token counters
  /skills          list the skills this session is told about
  /transcript      show the transcript file path
  /help            show this help`

// --- 崩溃诊断 ---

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

// Raw_Args 是 core:flags 解析用的结构：单值选项用 [dynamic]string 承接，len > 0 表示命令行给过它。
Raw_Args :: struct {
	task:          [dynamic]string `args:"pos=0"`,
	print_task:    [dynamic]string `args:"name=print,short=p"`,
	resume:        [dynamic]string,
	cont:          bool            `args:"name=continue,short=c"`,
	model:         [dynamic]string,
	api_base:      [dynamic]string,
	workdir:       [dynamic]string,
	list_sessions: bool            `args:"name=sessions"`,
	list_skills:   bool            `args:"name=skills"`,
	show_version:  bool            `args:"name=version"`,
}

// last_value 取单值选项的最后一个赋值；没有给过这个选项时返回 false。
last_value :: proc(values: [dynamic]string) -> (string, bool) {
	if len(values) == 0 {
		return "", false
	}
	return values[len(values) - 1], true
}

// parse_args 用 core:flags 的 Unix 风格解析命令行参数；出错时返回 false（调用方退 2）。
parse_args :: proc(argv: []string) -> (Args, bool) {
	raw: Raw_Args
	parse_error := flags.parse(&raw, argv, .Unix)
	defer {
		delete(raw.task)
		delete(raw.print_task)
		delete(raw.resume)
		delete(raw.model)
		delete(raw.api_base)
		delete(raw.workdir)
	}
	if parse_error != nil {
		#partial switch error in parse_error {
		case flags.Help_Request:
			return Args{show_help = true}, true
		case flags.Parse_Error:
			omf.warn(fmt.aprintf("omf: {}", error.message))
		case flags.Validation_Error:
			omf.warn(fmt.aprintf("omf: {}", error.message))
		case flags.Open_File_Error:
			omf.warn("omf: cannot open a file given on the command line")
		}
		return Args{}, false
	}
	args := Args {
		cont          = raw.cont,
		list_sessions = raw.list_sessions,
		list_skills   = raw.list_skills,
		show_version  = raw.show_version,
	}
	args.task, args.has_task = last_value(raw.task)
	args.print_task, args.has_print_task = last_value(raw.print_task)
	args.resume, args.has_resume = last_value(raw.resume)
	args.model, args.has_model = last_value(raw.model)
	args.api_base, args.has_api_base = last_value(raw.api_base)
	args.workdir, args.has_workdir = last_value(raw.workdir)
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
	set_active_agent(agent)
	defer set_active_agent(nil)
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

run_cli :: proc(argv: []string) -> int {
	context.assertion_failure_proc = omf_assertion_failure
	install_interrupt_handler()
	return run(argv)
}
