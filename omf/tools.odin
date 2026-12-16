// 工具集：一个 bash 调用，在会话的 workdir 里跑一条命令。
//
// 输出直接写进 log/outputs/t{轮次}_c{序号}.txt，transcript 里只放大头和大尾；
// 命令超时会被杀掉。POSIX 上杀掉的是整个进程组（os 的 process_kill），
// Windows 上只能杀 shell，子进程可能残留 —— 与 freehand-mini 的限制一样。
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

// BASH_DESCRIPTION 是 bash 工具给模型的说明。
BASH_DESCRIPTION :: "Run a bash command (bash -lc) in the workdir from config.json. Returns combined stdout+stderr and the exit code; the process group is killed after timeout_s seconds (default from config.json). For a job that should keep running, start it detached and log to a file: nohup CMD > LOG 2>&1 & then read LOG later."

// BASH_PARAMETERS 是 bash 工具参数的 JSON Schema，原样写进 system prompt 的 Tools 段。
BASH_PARAMETERS :: `{"type":"object","properties":{"command":{"type":"string"},"timeout_s":{"type":"integer","description":"seconds before the command is killed"}},"required":["command"],"additionalProperties":false}`

// TOOLS_JSON 是发给模型的工具定义，和 freehand-mini 的 tools.py 一致。
TOOLS_JSON :: `[{"type":"function","name":"bash","description":"` + BASH_DESCRIPTION + `","parameters":` + BASH_PARAMETERS + `}]`

// tool_prompt_section 是 system prompt 的 `## Tools` 内容，形状与 ap --print-system-prompt 一样：
// 每个工具一段 `### 名称`、说明、`Parameter JSON Schema: ...`。
tool_prompt_section :: proc() -> string {
	return fmt.aprintf(
		"\n### bash\n{}\nParameter JSON Schema: {}\n",
		BASH_DESCRIPTION,
		BASH_PARAMETERS,
	)
}

// tools_array 解析工具定义；解析失败说明源码里的 JSON 写坏了。
tools_array :: proc() -> json.Array {
	value, err := json.parse_string(TOOLS_JSON, .JSON5, true)
	if err != nil {
		panic("TOOLS_JSON is not valid JSON")
	}
	array, ok := array_of(value)
	if !ok {
		panic("TOOLS_JSON must be a JSON array")
	}
	return array
}

// REQUIRED_ARGS_BASH 是 bash 必须带的参数。
REQUIRED_ARGS_BASH := [?]string{"command"}

// required_arguments 返回一个工具必须带的参数。
required_arguments :: proc(name: string) -> []string {
	if name == "bash" {
		return REQUIRED_ARGS_BASH[:]
	}
	return nil
}

// invalid_arguments 说明这次调用为什么不能照原样执行；参数没问题时返回 false。
invalid_arguments :: proc(name: string, args: json.Value) -> (reason: string, invalid: bool) {
	object, is_object := object_of(args)
	if !is_object {
		return fmt.aprintf("{}: arguments must be a JSON object; nothing was run", name), true
	}
	missing := make([dynamic]string, 0, 2)
	for key in required_arguments(name) {
		value, present := obj_get(object, key)
		if !present {
			append(&missing, key)
			continue
		}
		if _, is_text := string_of(value); !is_text {
			append(&missing, key)
		}
	}
	if len(missing) > 0 {
		return fmt.aprintf(
			"{}: missing or invalid argument(s) {}; nothing was run",
			name,
			strings.join(missing[:], ", "),
		), true
	}
	if timeout, present := obj_get(object, "timeout_s"); present {
		_, is_number := float_of(timeout)
		if !is_number {
			if text, is_text := string_of(timeout); is_text && all_digits(strings.trim_space(text)) {
				return "", false
			}
			return "bash: timeout_s must be a number of seconds; nothing was run", true
		}
	}
	return "", false
}

// all_digits 判断字符串非空且全是十进制数字，对应 Python 的 str.isdigit()。
all_digits :: proc(text: string) -> bool {
	if len(text) == 0 {
		return false
	}
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' {
			return false
		}
	}
	return true
}

// timeout_from 取这次调用的超时秒数：参数优先，否则用 config.json 里的。
timeout_from :: proc(args: json.Object, fallback: int) -> (seconds: int, ok: bool) {
	value, present := obj_get(args, "timeout_s")
	if !present {
		return fallback, true
	}
	#partial switch v in value {
	case json.Null:
		return fallback, true
	case json.Integer:
		return int(v), true
	case json.Float:
		return int(v), true
	case string:
		trimmed := strings.trim_space(v)
		if !all_digits(trimmed) {
			return 0, false
		}
		parsed, parse_ok := strconv.parse_int(trimmed)
		if !parse_ok {
			return 0, false
		}
		return int(parsed), true
	}
	return 0, false
}

// WINDOWS_GIT_BASH 是 Windows 上默认用的 bash：Git for Windows 自带的那个。
// 用绝对路径走它，免得 PATH 里先碰到 System32 下的 WSL bash（路径语义不一样）。
WINDOWS_GIT_BASH :: `C:\Program Files\Git\bin\bash.exe`

// shell_candidates 按顺序列出执行命令要试的 shell。
// Windows 上 Git Bash 在就用它，否则退回 PATH 里的 bash / sh。
shell_candidates :: proc() -> []string {
	shells := make([dynamic]string, 0, 3)
	when ODIN_OS == .Windows {
		if file_exists(WINDOWS_GIT_BASH) {
			append(&shells, WINDOWS_GIT_BASH)
		}
	}
	append(&shells, "bash", "sh")
	return shells[:]
}

// shell_start 起一个 `bash -lc 命令`，输出写进 output_file。
shell_start :: proc(
	shell, command, working_dir: string,
	output_file: ^os.File,
) -> (os.Process, os.Error) {
	return os.process_start(
		os.Process_Desc {
			working_dir = working_dir,
			command = {shell, "-lc", command},
			stdout = output_file,
			stderr = output_file,
			stdin = nil,
		},
	)
}

// close_file 关文件；关不掉也没有补救手段，写一句警告就好。
close_file :: proc(file: ^os.File) {
	if err := os.close(file); err != nil {
		warn("[omf] close:", os.error_string(err))
	}
}

// kill_process 杀掉进程；杀不掉也没别的办法，写一句警告就好。
kill_process :: proc(process: os.Process) {
	if err := os.process_kill(process); err != nil {
		warn("[omf] process_kill:", os.error_string(err))
	}
}

// reap_process 收掉一个已经被杀掉的进程，并把它的结束状态交回来。
reap_process :: proc(process: os.Process) -> os.Process_State {
	state, err := os.process_wait(process)
	if err != nil {
		// 收尸失败没有补救手段，也不该让 agent 停下，写一句到 stderr 就好。
		warn("[omf] process_wait after kill:", os.error_string(err))
	}
	return state
}

// is_wait_timeout 判断 process_wait 的返回是不是"还活着"。
is_wait_timeout :: proc(err: os.Error) -> bool {
	if general, ok := err.(os.General_Error); ok {
		return general == .Timeout
	}
	return false
}

// run_bash 执行一次 bash 调用。返回给模型的文本，以及是否被用户打断。
run_bash :: proc(
	agent: ^Agent,
	args: json.Value,
	index: int,
) -> (result: string, interrupted: bool) {
	object, is_object := object_of(args)
	if !is_object {
		return "bash: arguments must be a JSON object; nothing was run", false
	}
	command := obj_string(object, "command", "")
	fallback := agent.cfg.bash_timeout_s
	if fallback < 1 {
		fallback = 120
	}
	timeout_s, timeout_ok := timeout_from(object, fallback)
	if !timeout_ok {
		return "bash: timeout_s must be a number of seconds; nothing was run", false
	}
	if timeout_s < 1 || timeout_s > 86400 {
		return fmt.aprintf(
			"bash: timeout_s must be between 1 and 86400 seconds, got {}; nothing was run",
			timeout_s,
		), false
	}

	working_dir := agent.cfg.workdir
	if !make_dirs(working_dir) {
		return fmt.aprintf("bash: the workdir {} cannot be created; nothing was run", working_dir), false
	}
	output_file_path := output_path(agent, index)
	output_file, open_error := os.open(
		output_file_path,
		{.Create, .Read, .Write, .Trunc, .Inheritable},
	)
	if open_error != nil {
		return fmt.aprintf(
			"bash: cannot open {} ({}) ; nothing was run",
			output_file_path,
			os.error_string(open_error),
		), false
	}

	// 文件头就是 transcript 里会被去掉的那一行；先写下来，读的时候按长度切掉。
	os.write_string(output_file, strings.concatenate({"$ ", command, "\n"}))
	started_at := now_unix()
	process: os.Process
	started := false
	for shell in shell_candidates() {
		start_error: os.Error
		process, start_error = shell_start(shell, command, working_dir, output_file)
		if start_error == nil {
			started = true
			break
		}
	}
	if !started {
		os.close(output_file)
		return "bash: no bash or sh found on this machine", false
	}

	state: os.Process_State
	killed := false
	running := true
	poll := 100 * time.Millisecond
	for running {
		if interrupt_pending() {
			kill_process(process)
			state = reap_process(process)
			close_file(output_file)
			return "", true
		}
		wait_state, wait_error := os.process_wait(process, poll)
		if wait_error == nil {
			state = wait_state
			break
		}
		if !is_wait_timeout(wait_error) {
			// 等不到这个进程了：杀掉它，当作超时处理，免得挂在这里。
			killed = true
			kill_process(process)
			state = reap_process(process)
			break
		}
		if now_unix() - started_at >= f64(timeout_s) {
			killed = true
			kill_process(process)
			state = reap_process(process)
			break
		}
	}
	duration_s := now_unix() - started_at
	close_file(output_file)

	text := read_tool_output(output_file_path)
	prefix := strings.concatenate({"$ ", command, "\n"})
	if strings.has_prefix(text, prefix) {
		text = text[len(prefix):]
	}

	agent.meta.bash_calls += 1
	limit := agent.cfg.tool_output_max_chars
	if limit <= 0 {
		limit = 40000
	}
	shown := truncate_middle(text, limit, output_file_path)
	tail := fmt.aprintf("[exit {}, {:.1f}s]", state.exit_code, duration_s)
	if killed {
		tail = fmt.aprintf("[killed after {}s timeout]", timeout_s)
	}

	journal_fields := new_object(6)
	journal_fields["tool"] = json.String("bash")
	journal_fields["exit_code"] = json.Integer(state.exit_code)
	journal_fields["killed"] = json.Boolean(killed)
	journal_fields["duration_s"] = json.Float(round_1(duration_s))
	journal_fields["chars"] = json.Integer(len(text))
	journal_fields["output"] = json.String(output_file_path)
	agent_journal(agent, "tool_result", journal_fields)

	body := ""
	if !is_blank(shown) {
		body = strings.concatenate({strings.trim_right(shown, "\n"), "\n"})
	}
	return strings.concatenate({body, tail}), false
}

// TOOL_OUTPUT_LIMIT 是完整工具输出读回内存的上限：超过它只留头尾各一半。
TOOL_OUTPUT_LIMIT :: 4_000_000
TOOL_OUTPUT_HALF :: 2_000_000

// read_tool_output 读工具输出；文件特别大时只留头 2MB 和尾 2MB，不整体读进内存。
read_tool_output :: proc(path: string) -> string {
	file, open_error := os.open(path, {.Read})
	if open_error != nil {
		warn("[omf] cannot open", path, ":", os.error_string(open_error))
		return ""
	}
	defer close_file(file)

	size, size_error := os.seek(file, 0, .End)
	if size_error != nil {
		warn("[omf] cannot seek", path, ":", os.error_string(size_error))
		return ""
	}
	if size <= TOOL_OUTPUT_LIMIT {
		if _, seek_error := os.seek(file, 0, .Start); seek_error != nil {
			return ""
		}
		data, read_error := os.read_entire_file_from_file(file, context.allocator)
		if read_error != nil {
			warn("[omf] cannot read", path, ":", os.error_string(read_error))
			return ""
		}
		return repair_utf8(string(data))
	}

	head := make([]byte, TOOL_OUTPUT_HALF)
	if _, seek_error := os.seek(file, 0, .Start); seek_error != nil {
		return ""
	}
	head_count, head_error := os.read(file, head)
	if head_error != nil {
		return ""
	}
	tail := make([]byte, TOOL_OUTPUT_HALF)
	if _, seek_error := os.seek(file, -i64(TOOL_OUTPUT_HALF), .End); seek_error != nil {
		return ""
	}
	tail_count, tail_error := os.read(file, tail)
	if tail_error != nil {
		return ""
	}
	note := fmt.aprintf(
		"\n…[{} bytes omitted here; full output: {}]…\n",
		size - TOOL_OUTPUT_LIMIT,
		path,
	)
	return repair_utf8(
		strings.concatenate({string(head[:head_count]), note, string(tail[:tail_count])}),
	)
}
