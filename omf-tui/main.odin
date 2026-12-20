// 入口：解析参数、找或建会话、跑 headless 或交互模式。
// SDK 只提供 agent loop、session、skill；这里负责终端与命令行。
//
// 用法：
//   omf                                 交互模式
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
import "core:unicode"
import "core:unicode/utf8"
import lineedit "../lineedit"
import omf "../omf"

USAGE :: "usage: omf [-h] [--version] [--sessions] [--skills] [-p TASK] [--resume ID] \n" +
	"           [-c] [--model MODEL] [--api-base URL] [--workdir DIR] [task]"

HELP :: `commands:
  /quit            exit
  /status          turn and token counters
  /skills          list the skills this session is told about
  /transcript      show the transcript file path
  /help            this text
Any other argument that starts with /skill:<name> is sent as the message that asks for that skill. Anything else goes to the model.`

// --- 中断 ---

// active_agent 是当前会话；Ctrl-C 的处理程序从别的线程读它并置中断标志。
active_agent: ^omf.Agent

on_sigint :: proc "c" (_: i32) {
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
	task:            string,
	has_task:        bool,
	print_task:      string,
	has_print_task:  bool,
	resume:          string,
	has_resume:      bool,
	cont:            bool,
	model:           string,
	has_model:       bool,
	api_base:        string,
	has_api_base:    bool,
	workdir:         string,
	has_workdir:     bool,
	list_sessions:   bool,
	list_skills:     bool,
	show_version:    bool,
	show_help:       bool,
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
		case "-p", "--print":
			value, ok := option_value(argv, &index, attached, has_attached, argument)
			if !ok {
				return args, false
			}
			args.print_task = value
			args.has_print_task = true
		case "--resume":
			value, ok := option_value(argv, &index, attached, has_attached, argument)
			if !ok {
				return args, false
			}
			args.resume = value
			args.has_resume = true
		case "--model":
			value, ok := option_value(argv, &index, attached, has_attached, argument)
			if !ok {
				return args, false
			}
			args.model = value
			args.has_model = true
		case "--api-base":
			value, ok := option_value(argv, &index, attached, has_attached, argument)
			if !ok {
				return args, false
			}
			args.api_base = value
			args.has_api_base = true
		case "--workdir":
			value, ok := option_value(argv, &index, attached, has_attached, argument)
			if !ok {
				return args, false
			}
			args.workdir = value
			args.has_workdir = true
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
	return run_interactive(agent)
}

// Command_Info 是交互补全菜单的一项。
Command_Info :: struct {
	text:        string,
	description: string,
}

INTERACTIVE_COMMANDS := [?]Command_Info{
	{"/quit", "exit"},
	{"/exit", "exit"},
	{"/q", "exit"},
	{"/help", "show this help"},
	{"/status", "show turn and token counters"},
	{"/transcript", "show transcript path"},
	{"/skills", "list discovered skills"},
}

// Completer_State 保存会话开始时读到的 skill 命令，供 Tab 补全重复使用。
Completer_State :: struct {
	skills: [dynamic]Command_Info,
}

completer_state_init :: proc(state: ^Completer_State, cwd: string) {
	for skill in omf.skills_list(cwd) {
		description := skill.description
		if description == "" {
			description = "(no description)"
		}
		text, text_error := strings.concatenate({omf.SKILL_PREFIX, skill.name}, context.allocator)
		if text_error != nil {
			continue
		}
		desc, desc_error := strings.clone(description, context.allocator)
		if desc_error != nil {
			delete(text)
			continue
		}
		append(&state.skills, Command_Info{text = text, description = desc})
	}
}

completer_state_destroy :: proc(state: ^Completer_State) {
	for item in state.skills {
		delete(item.text)
		delete(item.description)
	}
	delete(state.skills)
}

append_completion :: proc(out: ^[dynamic]lineedit.Completion, command: Command_Info) {
	for item in out^ {
		if item.text == command.text {
			return
		}
	}
	text, text_error := strings.clone(command.text, context.allocator)
	if text_error != nil {
		return
	}
	desc, desc_error := strings.clone(command.description, context.allocator)
	if desc_error != nil {
		delete(text)
		return
	}
	append(out, lineedit.Completion{text = text, description = desc})
}

// fuzzy_score 按子序列模糊匹配候选文本，不区分大小写。
// 连续命中和词首命中加分，用来把更接近的候选排在前面。
fuzzy_score :: proc(text: string, query: string) -> (score: int, matched: bool) {
	if len(query) == 0 {
		return 0, true
	}
	qi := 0
	prev_matched := false
	prev_boundary := true
	for r in text {
		if qi >= len(query) {
			break
		}
		qr, qsize := utf8.decode_rune_in_string(query[qi:])
		if qsize <= 0 {
			break
		}
		if unicode.to_lower(r) == unicode.to_lower(qr) {
			score += 1
			if prev_matched {
				score += 4
			}
			if prev_boundary {
				score += 3
			}
			qi += qsize
			prev_matched = true
		} else {
			prev_matched = false
		}
		prev_boundary = r == '/' || r == ':' || r == '-' || r == '_' || r == ' '
	}
	return score, qi == len(query)
}

Scored_Command :: struct {
	command: Command_Info,
	score:   int,
}

collect_matches :: proc(
	matches: ^[dynamic]Scored_Command,
	commands: []Command_Info,
	token: string,
) {
	for command in commands {
		score, matched := fuzzy_score(command.text, token)
		if matched {
			append(matches, Scored_Command{command = command, score = score})
		}
	}
}

// sort_matches 按分数从高到低稳定排序，同分保留候选原顺序。
sort_matches :: proc(matches: []Scored_Command) {
	for i in 1 ..< len(matches) {
		item := matches[i]
		j := i - 1
		for j >= 0 && matches[j].score < item.score {
			matches[j + 1] = matches[j]
			j -= 1
		}
		matches[j + 1] = item
	}
}

// command_complete 只补全整行就是一个命令的情况；带空格参数后不再补全。
// 只认 / 开头的输入：去掉斜杠后模糊匹配内置命令和 /skill:名称；
// 单独的 / 查询为空，会列出所有候选。
command_complete :: proc(
	ctx: rawptr,
	line: string,
	cursor: int,
	out: ^[dynamic]lineedit.Completion,
) {
	_ = cursor
	state := cast(^Completer_State)ctx
	token := strings.trim_left_space(line)
	if len(token) == 0 || token[0] != '/' {
		return
	}
	for i in 0 ..< len(token) {
		switch token[i] {
		case ' ', '\t', '\n', '\r':
			return
		}
	}
	matches := make([dynamic]Scored_Command)
	defer delete(matches)
	query := token[1:]
	collect_matches(&matches, INTERACTIVE_COMMANDS[:], query)
	collect_matches(&matches, state.skills[:], query)
	sort_matches(matches[:])
	for item in matches {
		append_completion(out, item.command)
	}
}

// interactive_command 处理 /开头的内置命令；返回是否已处理以及是否退出。
interactive_command :: proc(agent: ^omf.Agent, text: string) -> (handled: bool, quit: bool) {
	switch text {
	case "/quit", "/exit", "/q":
		return true, true
	case "/help":
		fmt.println(HELP)
	case "/status":
		fmt.println(omf.status_line(agent))
	case "/transcript":
		fmt.println(omf.transcript_path(agent))
	case "/skills":
		fmt.println(strings.trim_right(describe_skills(omf.agent_workdir(agent)), "\n"))
	case:
		return false, false
	}
	return true, false
}

// run_interactive 是交互模式：一行一条消息，/开头的命令由本程序处理。
run_interactive :: proc(agent: ^omf.Agent) -> int {
	when ODIN_OS == .Windows {
		// Ctrl-C 要靠控制台事件送来；没有控制台时先绑一个。
		if !ensure_console() {
			omf.warn("[omf] no console is available; Ctrl-C cannot reach this process")
		}
	}
	resumed := omf.start(agent)
	renderer := new(Renderer)
	renderer^ = stdout_renderer()
	omf.agent_on_event(agent, renderer_event, renderer)
	renderer_banner(renderer, agent, resumed)

	editor: lineedit.Line_Editor
	if !lineedit.line_editor_init_file(&editor, os.stdin, os.stdout) {
		omf.warn("[omf] failed to initialize line editor")
		return 1
	}
	defer lineedit.line_editor_destroy(&editor)
	stdin_tty := os.is_tty(os.stdin)

	completer := Completer_State{}
	completer_state_init(&completer, omf.agent_workdir(agent))
	defer completer_state_destroy(&completer)
	editor.config.completer = lineedit.Completer{ctx = &completer, complete = command_complete}

	// 交互模式的循环长度由人决定，这是它本来就要一直转的那种循环。
	for {
		if stdin_tty {
			// 每行读完都会离开 raw，让回合运行期间的 Ctrl-C 仍然是 SIGINT。
			_ = lineedit.line_editor_enter_raw(&editor)
		} else {
			fmt.fprint(os.stdout, "> ")
		}
		line, status := lineedit.line_editor_read_line(&editor, "> ")
		lineedit.line_editor_leave_raw(&editor)
		switch status {
		case .Cancel:
			// 在提示符上按 Ctrl-C：清掉这一行，不结束会话。
			continue
		case .Eof:
			if omf.agent_interrupt_pending(agent) {
				omf.agent_clear_interrupt(agent)
				fmt.println()
				continue
			}
			fmt.println()
			return 0
		case .Error:
			fmt.println()
			return 1
		case .Ok:
		}
		// 读阻塞时按的 Ctrl-C 只清掉提示符上的一行，不能把接下来这条消息当成中断。
		if omf.agent_interrupt_pending(agent) {
			omf.agent_clear_interrupt(agent)
		}
		text := strings.trim_space(line)
		delete(line)
		if len(text) == 0 {
			continue
		}
		handled, quit := interactive_command(agent, text)
		if quit {
			return 0
		}
		if !handled {
			message := text
			if expanded, ok := omf.expand_skill(omf.agent_workdir(agent), text); ok {
				message = expanded
			}
			result := omf.submit(agent, message)
			switch result.status {
			case omf.STATUS_INTERRUPT:
				omf.interrupted(agent)
				omf.agent_clear_interrupt(agent)
				omf.notify(agent, "[interrupted]")
			case omf.STATUS_ERROR:
				omf.agent_observe(agent, omf.Agent_Event{kind = .Error, text = result.summary})
			case omf.STATUS_DONE, omf.STATUS_REPLIED:
				if len(strings.trim_space(result.summary)) > 0 {
					omf.agent_observe(agent, omf.Agent_Event{kind = .Reply, text = result.summary})
				}
			case:
				if len(strings.trim_space(result.summary)) > 0 {
					omf.agent_observe(
						agent,
						omf.Agent_Event{kind = .Notice, text = fmt.aprintf("[harness] {}", result.summary)},
					)
				}
			}
		}
	}
}

main :: proc() {
	context.assertion_failure_proc = omf_assertion_failure
	install_interrupt_handler()
	code := run(os.args[1:])
	os.exit(code)
}
