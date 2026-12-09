// agent 循环：把 transcript 发出去，执行模型要求的工具调用，把结果接上去，再来一轮。
// 模型不再调用工具时这一轮就结束了 —— 没有别的规则替它做这个决定。
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// NOTE_EDIT_FAILED 是采纳 transcript 编辑失败时的说法。
NOTE_EDIT_FAILED :: "[harness] transcript.json was edited but could not be loaded ({}); " +
	"the previous transcript is used."

// NOTE_RESUME_REPAIRED 说明续会话时补上的那条错误结果是怎么来的。
NOTE_RESUME_REPAIRED :: "[harness] a tool call had no result because the process stopped " +
	"before it returned; it got an error result. Re-run it if still needed."

// NO_RESULT 补在被打断的进程留下的空工具结果上。
NO_RESULT :: "[harness] this tool call has no result: the agent process stopped before it returned"
INTERRUPTED_RESULT :: "[interrupted by the user before this finished]"

// 状态字符串：与 freehand-mini 的取值一致，写进 meta.json 和 result.md。
STATUS_RUNNING :: "running"
STATUS_IDLE :: "idle"
STATUS_DONE :: "done"
STATUS_REPLIED :: "replied"
STATUS_ERROR :: "error"
STATUS_MAX_TURNS :: "stopped_max_turns"
STATUS_INTERRUPT :: "interrupt"

// Meta 是 .state/meta.json 的内容：轮次、token 计数、状态。
Meta :: struct {
	turn:                i64,
	t0_unix:             f64,
	status:              string,
	finish_summary:      string,
	model_calls:         i64,
	input_tokens:        i64,
	cached_tokens:       i64,
	output_tokens:       i64,
	tool_calls:          i64,
	bash_calls:          i64,
	last_context_tokens: i64,
	model_latency_s:     f64,
	transcript_edits:    i64,
	session_id:          string,
	version:             string,
	elapsed_s:           f64,
}

// Agent 是一个会话的全部状态。items 就是 transcript。
Agent :: struct {
	home:           string,
	log_dir:        string,
	out_dir:        string,
	state_dir:      string,
	cfg:            Config,
	tools:          json.Array,
	prompt:         string,
	items:          [dynamic]json.Value,
	notes:          [dynamic]string,
	fresh:          bool,
	interactive:    bool,
	transcript_sha: string,
	saved_len:      int,
	renderer:       Renderer,
	meta:           Meta,
}

// Turn_Result 是一轮跑完的结果。
Turn_Result :: struct {
	status:  string,
	summary: string,
}

// --- 文件 ---

agent_new :: proc(home: string, interactive: bool) -> Agent {
	agent := Agent {
		home      = home,
		log_dir   = join_path(home, "log"),
		out_dir   = join_path(home, "log", "outputs"),
		state_dir = join_path(home, ".state"),
		fresh     = true,
		interactive = interactive,
	}
	for directory in ([?]string{agent.log_dir, agent.out_dir, agent.state_dir}) {
		if !make_dirs(directory) {
			warn("[omf] cannot create directory:", directory)
		}
	}
	agent.cfg = default_config(home, interactive)
	agent.tools = tools_array()
	agent.items = make([dynamic]json.Value, 0, 16)
	agent.notes = make([dynamic]string, 0, 4)
	agent.meta = Meta {
		t0_unix    = now_unix(),
		status     = STATUS_RUNNING,
		session_id = random_suffix(32),
		version    = VERSION,
	}
	return agent
}

// agent_log 往 log/harness.log 追加一行（人看的时间线）。
agent_log :: proc(agent: ^Agent, text: string) {
	line := fmt.aprintf("{} {}\n", local_stamp("%H:%M:%S", now_unix()), text)
	if !append_text(join_path(agent.log_dir, "harness.log"), line) {
		warn("[omf] cannot append to harness.log")
	}
}

// agent_journal 往 log/journal.jsonl 追加一条结构化事件。
agent_journal :: proc(agent: ^Agent, kind: string, fields: json.Object) {
	record := new_object(3 + len(fields))
	record["ts"] = json.Float(round_3(now_unix()))
	record["turn"] = json.Integer(agent.meta.turn)
	record["kind"] = json.String(kind)
	for key, value in fields {
		record[key] = value
	}
	encoded := json_compact(record)
	if encoded == nil {
		warn("[omf] cannot encode a journal record")
		return
	}
	journal_path := join_path(agent.log_dir, "journal.jsonl")
	if !append_text(journal_path, strings.concatenate({string(encoded), "\n"})) {
		warn("[omf] cannot append to journal.jsonl")
	}
}

// agent_observe 把一个事件交给渲染器；显示问题绝不能打断 agent。
agent_observe :: proc(agent: ^Agent, event: Render_Event) {
	render_event(&agent.renderer, event)
}

// notify 是一条给用户看的提示。
notify :: proc(agent: ^Agent, text: string) {
	agent_observe(agent, Render_Event{kind = .Notice, text = text})
}

// output_path 是这一轮第 index 个工具调用的完整输出文件。
output_path :: proc(agent: ^Agent, index: int) -> string {
	// 工具序号从 1 开始（t001_c1.txt），与 freehand-mini 的命名一致。
	assert(index >= 1, "tool call indexes start at 1")
	name := fmt.aprintf("t{}_c{}.txt", zero_pad(int(agent.meta.turn), 3), index)
	return join_path(agent.out_dir, name)
}

// transcript_path 是 transcript.json 的位置。
transcript_path :: proc(agent: ^Agent) -> string {
	return join_path(agent.home, "transcript.json")
}

// load_config 读 config.json；读不到就用默认值。
load_config :: proc(agent: ^Agent) {
	path := join_path(agent.home, "config.json")
	value, read_ok := read_json_file(path)
	if !read_ok {
		if file_exists(path) {
			append(
				&agent.notes,
				"[harness] config.json must be a JSON object; the defaults are used.",
			)
		}
		agent.cfg = default_config(agent.home, agent.interactive)
		return
	}
	object, is_object := object_of(value)
	if !is_object {
		append(&agent.notes, "[harness] config.json must be a JSON object; the defaults are used.")
		agent.cfg = default_config(agent.home, agent.interactive)
		return
	}
	agent.cfg = config_from_json(object, agent.home)
}

// load_prompt 读会话里的 prompt.md（没有就写一份内置的），并替换两个占位符。
load_prompt :: proc(agent: ^Agent) {
	path := join_path(agent.home, "prompt.md")
	if !file_exists(path) {
		if !write_text(path, PROMPT_TEMPLATE) {
			warn("[omf] cannot write prompt.md in", agent.home)
		}
	}
	text, ok := read_text(path)
	if !ok {
		append(&agent.notes, "[harness] prompt.md could not be read; the built-in prompt is used.")
		text = PROMPT_TEMPLATE
	}
	with_path, _ := strings.replace_all(text, "{transcript_path}", transcript_path(agent))
	agent.prompt, _ = strings.replace_all(with_path, "{image_part}", IMAGE_PART_NAME)
}

// save_transcript 重写 transcript.json，记住它的摘要，并在 good 时留一份 last_good。
save_transcript :: proc(agent: ^Agent, good: bool = true) -> bool {
	document := new_object(1)
	document["items"] = array_value(agent.items)
	raw, ok := write_json_file(transcript_path(agent), document)
	if !ok {
		warn("[omf] cannot write transcript.json in", agent.home)
		return false
	}
	agent.transcript_sha = sha256_hex(string(raw))
	agent.saved_len = len(agent.items)
	// 与 load_state 里的 saved_len 赋值配对：saved_len 永远是"文件里已有的条数"。
	assert(agent.saved_len == len(agent.items))
	if good {
		good_path := join_path(agent.state_dir, "transcript.last_good.json")
		if !copy_file(transcript_path(agent), good_path) {
			warn("[omf] cannot write transcript.last_good.json in", agent.state_dir)
		}
	}
	return true
}

// flush_notes 把攒下的提示变成一条 developer 消息。框架的话总要给模型一个说法。
flush_notes :: proc(agent: ^Agent) {
	if len(agent.notes) == 0 {
		return
	}
	text := strings.join(agent.notes[:], "\n")
	append(&agent.items, provider_note(text))
	clear(&agent.notes)
}

// load_transcript_if_edited 在下次请求前采纳被编辑过的 transcript.json，
// 并把本轮之后新加的那几条 item 接在后面。
load_transcript_if_edited :: proc(agent: ^Agent) {
	path := transcript_path(agent)
	data, ok := read_bytes(path)
	if !ok {
		return
	}
	digest := sha256_hex(string(data))
	if digest == agent.transcript_sha {
		return
	}
	tail := make([dynamic]json.Value, 0, 4)
	for index := agent.saved_len; index < len(agent.items); index += 1 {
		append(&tail, agent.items[index])
	}
	loaded, items, load_error := parse_transcript(data)
	if !loaded {
		agent.transcript_sha = digest
		append(
			&agent.notes,
			fmt.aprintf(
				NOTE_EDIT_FAILED,
				load_error,
			),
		)
		return
	}
	before := agent.saved_len
	rebuilt := make([dynamic]json.Value, 0, len(items) + len(tail))
	append(&rebuilt, ..items)
	for item in tail {
		append(&rebuilt, item)
	}
	agent.items = rebuilt
	agent.transcript_sha = digest
	agent.meta.transcript_edits += 1
	kept := ""
	if len(tail) > 0 {
		kept = fmt.aprintf("; the {} items of the current turn were appended after them", len(tail))
	}
	append(
		&agent.notes,
		fmt.aprintf(
			"[harness] loaded your edited transcript.json ({} -> {} items{}).",
			before,
			len(items),
			kept,
		),
	)
	fields := new_object(3)
	fields["items_before"] = json.Integer(before)
	fields["items_after"] = json.Integer(len(items))
	fields["tail"] = json.Integer(len(tail))
	agent_journal(agent, "transcript_edit", fields)
	notify(
		agent,
		fmt.aprintf("transcript edited by the model: {} -> {} items", before, len(items)),
	)
}

// parse_transcript 解析 transcript.json：{"items": [...]} 或直接一个数组，元素都得是对象。
parse_transcript :: proc(data: []byte) -> (ok: bool, items: []json.Value, reason: string) {
	value, parse_error := json.parse_string(repair_utf8(string(data)), .JSON5, true)
	if parse_error != nil {
		return false, nil, fmt.aprintf("{}", parse_error)
	}
	array: json.Array
	if object, is_object := object_of(value); is_object {
		found, has_items := obj_array(object, "items")
		if !has_items {
			return false, nil, `expected {"items": [ {...}, ... ]}`
		}
		array = found
	} else if direct, is_array := array_of(value); is_array {
		array = direct
	} else {
		return false, nil, `expected {"items": [ {...}, ... ]}`
	}
	for item in array {
		if _, is_object := object_of(item); !is_object {
			return false, nil, `expected {"items": [ {...}, ... ]}`
		}
	}
	return true, array[:], ""
}

// save_meta 写 .state/meta.json。
save_meta :: proc(agent: ^Agent) {
	agent.meta.elapsed_s = round_1(now_unix() - agent.meta.t0_unix)
	meta_path := join_path(agent.state_dir, "meta.json")
	if _, ok := write_json_file(meta_path, meta_to_json(agent.meta)); !ok {
		warn("[omf] cannot write meta.json in", agent.state_dir)
	}
}

// load_state 读回 meta.json 与 transcript.json；返回是不是续上一个已有会话。
load_state :: proc(agent: ^Agent) -> bool {
	value, ok := read_json_file(join_path(agent.state_dir, "meta.json"))
	if !ok {
		return false
	}
	object, is_object := object_of(value)
	if !is_object || len(object) == 0 {
		return false
	}
	agent.meta = meta_from_json(object)
	data, has_transcript := read_bytes(transcript_path(agent))
	if has_transcript {
		loaded, items, _ := parse_transcript(data)
		rebuilt := make([dynamic]json.Value, 0, len(items))
		if loaded {
			append(&rebuilt, ..items)
			agent.transcript_sha = sha256_hex(string(data))
		} else {
			// transcript.json 坏了：退回上一份确认可用的。
			good := join_path(agent.state_dir, "transcript.last_good.json")
			if good_value, good_ok := read_json_file(good); good_ok {
				if good_object, good_is_object := object_of(good_value); good_is_object {
					if good_items, has_good := obj_array(good_object, "items"); has_good {
						append(&rebuilt, ..good_items[:])
					}
				}
			}
			agent.transcript_sha = ""
		}
		agent.items = rebuilt
		agent.saved_len = len(agent.items)
	}
	return true
}

// start 读状态、配置和提示词；返回是否续上了以前的运行。
start :: proc(agent: ^Agent) -> bool {
	resumed := load_state(agent)
	load_config(agent)
	load_prompt(agent)
	agent.fresh = !resumed
	if resumed {
		repaired := provider_pair_calls(&agent.items, NO_RESULT)
		if repaired > 0 {
			append(
				&agent.notes,
				NOTE_RESUME_REPAIRED,
			)
			save_transcript(agent, true)
		}
	}
	return resumed
}

// --- 模型 ---

// credentials 取 api_key：环境变量优先，其次 config.json 里的 api_key。
credentials :: proc(agent: ^Agent) -> string {
	if agent.cfg.api_key_env != "" {
		if value := os.get_env(agent.cfg.api_key_env, context.temp_allocator); value != "" {
			return value
		}
	}
	return agent.cfg.api_key
}

// call_model 发一次请求，并把 token 记账。
call_model :: proc(agent: ^Agent) -> (json.Value, Api_Error, bool) {
	started_at := now_unix()
	resp, api_error, ok := provider_call(
		agent.cfg,
		agent.items[:],
		agent.tools,
		agent.prompt,
		credentials(agent),
	)
	if !ok {
		return resp, api_error, false
	}
	agent.meta.model_calls += 1
	account(agent, resp, now_unix() - started_at)
	return resp, api_error, true
}

// account 累计 token 与延迟，并记一条 journal。
account :: proc(agent: ^Agent, resp: json.Value, latency_s: f64) {
	input_tokens := i64(0)
	output_tokens := i64(0)
	cached_tokens := i64(0)
	response, ok := object_of(resp)
	if ok {
		if usage, has_usage := obj_object(response, "usage"); has_usage {
			input_tokens = obj_int(usage, "input_tokens", 0)
			output_tokens = obj_int(usage, "output_tokens", 0)
			if details, has_details := obj_object(usage, "input_tokens_details"); has_details {
				cached_tokens = obj_int(details, "cached_tokens", 0)
			}
		}
	}
	agent.meta.input_tokens += input_tokens
	agent.meta.output_tokens += output_tokens
	agent.meta.cached_tokens += cached_tokens
	agent.meta.last_context_tokens = input_tokens
	agent.meta.model_latency_s = round_1(agent.meta.model_latency_s + latency_s)

	fields := new_object(6)
	fields["model"] = json.String(obj_string(response, "model", ""))
	fields["request_model"] = json.String(agent.cfg.model)
	fields["status"] = json.String(obj_string(response, "status", ""))
	fields["input_tokens"] = json.Integer(input_tokens)
	fields["output_tokens"] = json.Integer(output_tokens)
	fields["latency_s"] = json.Float(round_1(latency_s))
	agent_journal(agent, "model_call", fields)
}

// status_line 是每轮结束追加给模型的那一行计数。
status_line :: proc(agent: ^Agent) -> string {
	meta := agent.meta
	minutes := (now_unix() - meta.t0_unix) / 60
	return fmt.aprintf(
		"[harness] turn {} | context {} tokens | total in {} (cached {}) out {} | {:.1f} min elapsed",
		meta.turn,
		format_commas(meta.last_context_tokens),
		format_commas(meta.input_tokens),
		format_commas(meta.cached_tokens),
		format_commas(meta.output_tokens),
		minutes,
	)
}

// failure_text 把接口错误说成人能看懂的一句话。
failure_text :: proc(api_error: Api_Error) -> string {
	if api_error.status == 0 {
		return api_error.body
	}
	if api_error.status == 401 {
		return fmt.aprintf(
			"the API did not accept the key (HTTP 401): {}",
			head_of(api_error.body, 1000),
		)
	}
	return fmt.aprintf("the API answered HTTP {}: {}", api_error.status, head_of(api_error.body, 2000))
}

// --- 循环 ---

// run_turn 调用模型并执行它的工具，直到它不再调用工具为止。
run_turn :: proc(agent: ^Agent) -> Turn_Result {
	start_turn := agent.meta.turn
	empty_replies := 0
	for {
		if interrupt_pending() {
			return Turn_Result{status = STATUS_INTERRUPT}
		}
		if agent.cfg.max_turns > 0 && agent.meta.turn - start_turn >= i64(agent.cfg.max_turns) {
			return Turn_Result {
				status = STATUS_MAX_TURNS,
				summary = fmt.aprintf("max_turns={} reached", agent.cfg.max_turns),
			}
		}
		load_transcript_if_edited(agent)
		flush_notes(agent)
		agent.meta.turn += 1
		agent_observe(agent, Render_Event{kind = .Model_Call, turn = agent.meta.turn})
		resp, api_error, ok := call_model(agent)
		if !ok {
			if interrupt_pending() {
				return Turn_Result{status = STATUS_INTERRUPT}
			}
			return Turn_Result{status = STATUS_ERROR, summary = failure_text(api_error)}
		}
		digest := provider_digest(resp)
		response_status := ""
		if response, is_object := object_of(resp); is_object {
			response_status = obj_string(response, "status", "")
		}
		incomplete := response_status == "incomplete"
		if len(digest.calls) == 0 && is_blank(digest.text) && !incomplete {
			// 一次完成的请求也可能什么都没有；重试，但不留一条空的助手回合。
			empty_replies += 1
			if empty_replies >= 3 {
				return Turn_Result {
					status = STATUS_ERROR,
					summary = "the model returned no text or tool calls in 3 consecutive responses",
				}
			}
			time.sleep(200 * time.Millisecond)
			continue
		}
		empty_replies = 0
		for item in digest.items {
			append(&agent.items, item)
		}
		if incomplete {
			details := "null"
			if response, is_object := object_of(resp); is_object {
				if encoded := json_compact(obj_value(response, "incomplete_details")); encoded != nil {
					details = string(encoded)
				}
			}
			append(
				&agent.notes,
				fmt.aprintf("[harness] the model response was cut off: {}", details),
			)
		}
		if !is_blank(digest.text) {
			fields := new_object(1)
			fields["text"] = json.String(digest.text)
			agent_journal(agent, "assistant", fields)
			if len(digest.calls) > 0 {
				// 有工具要跑时，助手这句话是跑工具之前的解说。
				agent_observe(agent, Render_Event{kind = .Reply, text = digest.text})
			}
		}
		for call, index in digest.calls {
			if interrupt_pending() {
				return Turn_Result{status = STATUS_INTERRUPT}
			}
			if run_tool_call(agent, call, index + 1) {
				return Turn_Result{status = STATUS_INTERRUPT}
			}
		}
		load_transcript_if_edited(agent) // 本轮内通过 bash 改过的 transcript 也要采纳
		if agent.cfg.status_line {
			append(&agent.notes, status_line(agent))
		}
		save_transcript(agent, true)
		save_meta(agent)
		agent_log(
			agent,
			fmt.aprintf(
				"{} | {} tool calls | {} items",
				status_line(agent),
				len(digest.calls),
				len(agent.items),
			),
		)
		if len(digest.calls) == 0 && !incomplete {
			status := STATUS_DONE
			if agent.interactive {
				status = STATUS_REPLIED
			}
			return Turn_Result{status = status, summary = digest.text}
		}
	}
}

// run_tool_call 执行一次工具调用并把结果接进 transcript；被用户打断时提前返回。
run_tool_call :: proc(agent: ^Agent, call: Tool_Call, index: int) -> (interrupted: bool) {
	name := call.name
	args_value: json.Value
	result := ""
	arguments_valid := false
	parsed, parse_error := json.parse_string(call.arguments, .JSON5, true)
	if parse_error == nil {
		args_value = parsed
		if problem, invalid := invalid_arguments(name, args_value); invalid {
			result = problem
		} else {
			arguments_valid = true
		}
	} else {
		args_value = object_value(new_object(0))
		result = fmt.aprintf("{}: arguments are not valid JSON ({})", name, parse_error)
	}

	agent.meta.tool_calls += 1
	encoded_args := json_compact(args_value)
	fields := new_object(2)
	fields["tool"] = json.String(name)
	fields["args"] = json.String(string(encoded_args))
	agent_journal(agent, "tool_call", fields)

	command := ""
	args_object, _ := object_of(args_value)
	if name == "bash" {
		command = obj_string(args_object, "command", "")
	}
	agent_observe(
		agent,
		Render_Event {
			kind = .Tool_Start,
			name = name,
			command = command,
			args = string(encoded_args),
		},
	)

	if arguments_valid {
		if name == "bash" {
			run_result, was_interrupted := run_bash(agent, args_value, index)
			if was_interrupted {
				return true
			}
			result = run_result
		} else {
			result = fmt.aprintf("unknown tool {}", name)
		}
	}
	append(&agent.items, provider_tool_result(call.call_id, result))
	agent_observe(agent, Render_Event{kind = .Tool_End, name = name, text = result})
	return false
}

// ask 追加一条来自人的消息：会话第一条会带上下文块，消息里点名的图片也一起附上。
// 只有新会话的第一条消息带上下文块，跟完整版 harness 一致。
ask :: proc(agent: ^Agent, text: string) {
	found, problems := find_images(text, agent.cfg.workdir, agent.cfg.image_max_bytes)
	for problem in problems {
		notify(agent, fmt.aprintf("[harness] {}", problem))
	}
	if len(found) > 0 {
		paths := make([]string, len(found))
		for image, index in found {
			paths[index] = image.path
		}
		notify(agent, fmt.aprintf("[harness] attached {}", strings.join(paths, ", ")))
	}
	context_text := ""
	if agent.fresh {
		context_text = context_block(agent.cfg.workdir)
		agent.fresh = false
	}
	parts := make([]json.Value, len(found))
	for image, index in found {
		parts[index] = image.part
	}
	append(&agent.items, provider_user(strings.concatenate({context_text, text}), parts))

	fields := new_object(2)
	fields["text"] = json.String(text)
	fields["images"] = json.Integer(len(found))
	agent_journal(agent, "user", fields)
}

// submit 加上人的一条消息并跑一轮。
submit :: proc(agent: ^Agent, text: string) -> Turn_Result {
	load_transcript_if_edited(agent)
	flush_notes(agent)
	ask(agent, text)
	agent.meta.status = STATUS_RUNNING
	save_transcript(agent, true)
	result := run_turn(agent)
	if result.status == STATUS_REPLIED || result.status == STATUS_DONE {
		agent.meta.status = STATUS_IDLE
	} else if result.status != STATUS_INTERRUPT {
		agent.meta.status = result.status
	}
	save_meta(agent)
	return result
}

// run_headless 处理 task（或 task.md）直到模型不再调用工具。续上会话时 task 是它的下一条消息；
// 新会话则从它开场。
run_headless :: proc(agent: ^Agent, task: string, has_task: bool) -> int {
	resumed := start(agent)
	if resumed {
		if has_task {
			ask(agent, task)
			save_transcript(agent, true)
		}
	} else {
		task_text := task
		if !has_task {
			if text, ok := read_text(join_path(agent.home, "task.md")); ok {
				task_text = text
			} else {
				task_text = "No task given."
			}
		}
		ask(agent, task_text)
		save_transcript(agent, true)
	}
	agent_log(agent, fmt.aprintf("start: model={} workdir={}", agent.cfg.model, agent.cfg.workdir))
	result := run_turn(agent)
	if result.status == STATUS_INTERRUPT {
		interrupted(agent)
		clear_interrupt()
		return 130
	}
	finish(agent, result.status, result.summary)
	if result.status == STATUS_ERROR {
		return 1
	}
	return 0
}

// finish 记下最终状态：result.md、journal、meta。
finish :: proc(agent: ^Agent, status: string, summary: string) {
	agent.meta.status = status
	agent.meta.finish_summary = summary
	result_path := join_path(agent.log_dir, "result.md")
	if !write_text(result_path, fmt.aprintf("# {}\n\n{}\n", status, summary)) {
		warn("[omf] cannot write result.md in", agent.log_dir)
	}
	fields := new_object(2)
	fields["status"] = json.String(status)
	fields["summary"] = json.String(head_of(summary, 2000))
	agent_journal(agent, "finish", fields)
	save_transcript(agent, true)
	save_meta(agent)
	agent_log(agent, fmt.aprintf("finished: {} after {} turns", status, agent.meta.turn))
}

// interrupted 给没来得及返回的工具调用补上结果，让 transcript 保持合法。
interrupted :: proc(agent: ^Agent) {
	open := provider_open_calls(agent.items[:])
	for call_id in open {
		append(&agent.items, provider_tool_result(call_id, INTERRUPTED_RESULT))
	}
	append(&agent.notes, "[harness] the user interrupted the previous turn.")
	agent_journal(agent, "interrupt", new_object(0))
	agent.meta.status = STATUS_IDLE
	save_transcript(agent, true)
	save_meta(agent)
}

// --- meta 的 JSON 形状 ---

meta_to_json :: proc(meta: Meta) -> json.Object {
	object := new_object(17)
	object["turn"] = json.Integer(meta.turn)
	object["t0"] = json.Float(meta.t0_unix)
	object["status"] = json.String(meta.status)
	object["finish_summary"] = json.String(meta.finish_summary)
	object["model_calls"] = json.Integer(meta.model_calls)
	object["input_tokens"] = json.Integer(meta.input_tokens)
	object["cached_tokens"] = json.Integer(meta.cached_tokens)
	object["output_tokens"] = json.Integer(meta.output_tokens)
	object["tool_calls"] = json.Integer(meta.tool_calls)
	object["bash_calls"] = json.Integer(meta.bash_calls)
	object["last_context_tokens"] = json.Integer(meta.last_context_tokens)
	object["model_latency_s"] = json.Float(meta.model_latency_s)
	object["transcript_edits"] = json.Integer(meta.transcript_edits)
	object["session_id"] = json.String(meta.session_id)
	object["version"] = json.String(meta.version)
	object["elapsed_s"] = json.Float(meta.elapsed_s)
	return object
}

meta_from_json :: proc(object: json.Object) -> Meta {
	return Meta {
		turn = obj_int(object, "turn", 0),
		t0_unix = obj_float(object, "t0", now_unix()),
		status = obj_string(object, "status", STATUS_IDLE),
		finish_summary = obj_string(object, "finish_summary", ""),
		model_calls = obj_int(object, "model_calls", 0),
		input_tokens = obj_int(object, "input_tokens", 0),
		cached_tokens = obj_int(object, "cached_tokens", 0),
		output_tokens = obj_int(object, "output_tokens", 0),
		tool_calls = obj_int(object, "tool_calls", 0),
		bash_calls = obj_int(object, "bash_calls", 0),
		last_context_tokens = obj_int(object, "last_context_tokens", 0),
		model_latency_s = obj_float(object, "model_latency_s", 0),
		transcript_edits = obj_int(object, "transcript_edits", 0),
		session_id = obj_string(object, "session_id", ""),
		version = obj_string(object, "version", ""),
		elapsed_s = obj_float(object, "elapsed_s", 0),
	}
}
