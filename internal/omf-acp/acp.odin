// ACP（Agent Client Protocol）适配层：把 omf SDK 的会话和事件翻译成 JSON-RPC 消息。
package omf_acp

import "base:intrinsics"
import "base:runtime"
import "core:bufio"
import "core:encoding/json"
import "core:flags"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "omf:omf"

// ACP_PROTOCOL_VERSION 是本程序支持的 ACP 协议版本。
ACP_PROTOCOL_VERSION :: 1

// TOOL_OUTPUT_DISPLAY_LIMIT 是发给编辑器的工具输出上限；更长的部分留在 omf 日志里。
TOOL_OUTPUT_DISPLAY_LIMIT :: 20_000

FILE_URI_PREFIX :: "file://"

// Session 是一个 ACP 会话：只保留目录和并发状态，agent 每次 prompt 从磁盘重建，
// 跑完就释放内存，空闲会话不占着整份 transcript。
Session :: struct {
	id:                   string,
	dir:                  string,
	mu:                   sync.Mutex,
	agent:                ^omf.Agent,
	busy:                 u32,
	cancel_requested:     u32,
	tool_seq:             int,
	current_tool_call_id: string,
	reply_streamed:       bool,
	thought_streamed:     bool,
}

// active_session_dir 是当前线程正在跑的会话目录，断言失败时用它写 last_error.txt。
@(thread_local)
active_session_dir: string

acp_assertion_failure :: proc(
	prefix: string,
	message: string,
	loc: runtime.Source_Code_Location,
) -> ! {
	text := fmt.aprintf("{}: {} ({}:{}:{})", prefix, message, loc.file_path, loc.line, loc.column)
	omf.warn(text)
	if len(active_session_dir) > 0 {
		path :=
			filepath.join(
				[]string{active_session_dir, ".state", "last_error.txt"},
				context.temp_allocator,
			) or_else
			""
		_ = os.write_entire_file(path, transmute([]byte)strings.concatenate({text, "\n"}))
	}
	runtime.default_assertion_failure_proc(prefix, message, loc)
}

// Prompt_Job 交给工作线程跑一轮 session/prompt，主循环继续读输入以便接收取消。
Prompt_Job :: struct {
	session:    ^Session,
	request_id: json.Value,
	text:       string,
}

out_mutex: sync.Mutex
sessions: map[string]^Session
active_prompts: u32

flag_model: string
flag_has_model: bool
flag_api_base: string
flag_has_api_base: bool

// --- JSON 小工具 ---

object_value :: proc(object: json.Object) -> json.Value {
	return object
}

array_value :: proc(elements: [dynamic]json.Value) -> json.Value {
	return json.Array(elements)
}

jstr :: proc(object: json.Object, key: string, fallback: string = "") -> string {
	if value, ok := object[key]; ok {
		if text, is_text := value.(string); is_text {
			return text
		}
	}
	return fallback
}

// --- 输出 ---

write_message :: proc(message: json.Object) {
	encoded, encode_error := json.marshal(message, json.Marshal_Options{spec = .JSON})
	if encode_error != nil {
		omf.warn("[omf-acp] cannot encode a message:", encode_error)
		return
	}
	line := make([]byte, len(encoded) + 1)
	copy(line, encoded)
	line[len(encoded)] = '\n'
	sync.mutex_lock(&out_mutex)
	defer sync.mutex_unlock(&out_mutex)
	written := 0
	for written < len(line) {
		count, write_error := os.write(os.stdout, line[written:])
		if write_error != nil || count <= 0 {
			return
		}
		written += count
	}
}

send_result :: proc(id: json.Value, result: json.Object) {
	message := make(json.Object, 3)
	message["jsonrpc"] = json.String("2.0")
	message["id"] = id
	message["result"] = object_value(result)
	write_message(message)
}

send_error :: proc(id: json.Value, code: int, text: string) {
	error_object := make(json.Object, 2)
	error_object["code"] = json.Integer(code)
	error_object["message"] = json.String(text)
	message := make(json.Object, 3)
	message["jsonrpc"] = json.String("2.0")
	message["id"] = id
	message["error"] = object_value(error_object)
	write_message(message)
}

// send_update 发一条 session/update 通知。
send_update :: proc(session: ^Session, update: json.Object) {
	params := make(json.Object, 2)
	params["sessionId"] = json.String(session.id)
	params["update"] = object_value(update)
	message := make(json.Object, 3)
	message["jsonrpc"] = json.String("2.0")
	message["method"] = json.String("session/update")
	message["params"] = object_value(params)
	write_message(message)
}

// text_chunk_update 构造一条带文本块的 session/update 载荷。
text_chunk_update :: proc(session_update: string, text: string) -> json.Object {
	content := make(json.Object, 2)
	content["type"] = json.String("text")
	content["text"] = json.String(text)
	update := make(json.Object, 2)
	update["sessionUpdate"] = json.String(session_update)
	update["content"] = object_value(content)
	return update
}

// send_chunk 把一段文本作为指定类型的 session/update 内容发给编辑器。
send_chunk :: proc(session: ^Session, kind: string, text: string) {
	if len(strings.trim_space(text)) == 0 {
		return
	}
	send_update(session, text_chunk_update(kind, text))
}

// --- 内容解析 ---

hex_value :: proc(ch: byte) -> (int, bool) {
	switch ch {
	case '0' ..= '9':
		return int(ch - '0'), true
	case 'a' ..= 'f':
		return int(ch - 'a' + 10), true
	case 'A' ..= 'F':
		return int(ch - 'A' + 10), true
	}
	return 0, false
}

// percent_decode 解开 file URI 里的 %XX，目录或文件名里的空格才认得出来。
percent_decode :: proc(text: string) -> string {
	if strings.index_byte(text, '%') < 0 {
		return text
	}
	builder := strings.builder_make_len_cap(0, len(text))
	index := 0
	for index < len(text) {
		if text[index] == '%' && index + 2 < len(text) {
			high, high_ok := hex_value(text[index + 1])
			low, low_ok := hex_value(text[index + 2])
			if high_ok && low_ok {
				strings.write_byte(&builder, byte(high * 16 + low))
				index += 3
				continue
			}
		}
		strings.write_byte(&builder, text[index])
		index += 1
	}
	return strings.to_string(builder)
}

// file_uri_to_path 把 file:///abs/path 换成本地路径；不是 file URI 就原样返回。
file_uri_to_path :: proc(uri: string) -> string {
	if !strings.has_prefix(uri, FILE_URI_PREFIX) {
		return uri
	}
	rest := uri[len(FILE_URI_PREFIX):]
	when ODIN_OS == .Windows {
		// file:///C:/... -> C:/...
		if len(rest) >= 3 && rest[0] == '/' && rest[2] == ':' {
			rest = rest[1:]
		}
	}
	return percent_decode(rest)
}

// assemble_prompt 把 ACP 的 ContentBlock 数组拼成一条 omf 用户消息。
// 文本、resource_link 和内嵌文本资源都转成文字；不支持的块跳过。
assemble_prompt :: proc(prompt: json.Array) -> (string, bool) {
	pieces := make([dynamic]string, 0, 4)
	for block_value in prompt {
		block, is_object := block_value.(json.Object)
		if !is_object {
			continue
		}
		switch jstr(block, "type") {
		case "text":
			text := jstr(block, "text")
			if len(text) > 0 {
				append(&pieces, text)
			}
		case "resource_link":
			uri := jstr(block, "uri")
			if len(uri) == 0 {
				continue
			}
			location := file_uri_to_path(uri)
			name := jstr(block, "name")
			if len(name) > 0 {
				append(&pieces, fmt.aprintf("{}: {}", name, location))
			} else {
				append(&pieces, location)
			}
		case "resource":
			resource_value, has_resource := block["resource"]
			if !has_resource {
				continue
			}
			resource, is_resource_object := resource_value.(json.Object)
			if !is_resource_object {
				continue
			}
			if text := jstr(resource, "text"); len(text) > 0 {
				append(&pieces, text)
			} else if uri := jstr(resource, "uri"); len(uri) > 0 {
				append(&pieces, file_uri_to_path(uri))
			}
		case:
			// 图片、音频等没有在 capabilities 里声明支持，跳过。
		}
	}
	text := strings.join(pieces[:], "\n\n")
	if len(strings.trim_space(text)) == 0 {
		return "", false
	}
	return text, true
}

// --- 初始化 ---

initialize_result :: proc() -> json.Object {
	capabilities := make(json.Object, 4)
	capabilities["loadSession"] = json.Boolean(false)

	prompt_capabilities := make(json.Object, 3)
	prompt_capabilities["image"] = json.Boolean(false)
	prompt_capabilities["audio"] = json.Boolean(false)
	prompt_capabilities["embeddedContext"] = json.Boolean(false)
	capabilities["promptCapabilities"] = object_value(prompt_capabilities)

	mcp_capabilities := make(json.Object, 2)
	mcp_capabilities["http"] = json.Boolean(false)
	mcp_capabilities["sse"] = json.Boolean(false)
	capabilities["mcpCapabilities"] = object_value(mcp_capabilities)

	capabilities["sessionCapabilities"] = object_value(make(json.Object, 0))

	agent_info := make(json.Object, 3)
	agent_info["name"] = json.String("omf")
	agent_info["title"] = json.String("Oh-My-Freehand")
	agent_info["version"] = json.String(omf.VERSION)

	result := make(json.Object, 4)
	result["protocolVersion"] = json.Integer(ACP_PROTOCOL_VERSION)
	result["agentCapabilities"] = object_value(capabilities)
	result["agentInfo"] = object_value(agent_info)
	result["authMethods"] = array_value(make([dynamic]json.Value, 0, 0))
	return result
}

// --- 事件到 ACP 更新 ---

truncate_for_display :: proc(text: string, limit: int) -> string {
	if len(text) <= limit {
		return text
	}
	note := fmt.aprintf("\n[{} more bytes truncated]", len(text) - limit)
	return strings.concatenate({omf.repair_utf8(text[:limit]), note})
}

tool_input_value :: proc(args: string) -> (json.Value, bool) {
	trimmed := strings.trim_space(args)
	if len(trimmed) == 0 || trimmed == "null" {
		return json.Null(nil), false
	}
	parsed, parse_error := json.parse_string(trimmed, .JSON5, true)
	if parse_error != nil {
		return json.String(args), true
	}
	return parsed, true
}

// acp_stream_chunk 决定一个思考/回复事件是否要作为文本块发给编辑器。
// 一段已经通过增量发过时，随后的全文事件跳过，免得内容重复。
@(private)
acp_stream_chunk :: proc(
	session: ^Session,
	kind: omf.Event_Kind,
	text: string,
) -> (chunk_kind: string, chunk: string, ok: bool) {
	#partial switch kind {
	case .Thought_Delta:
		session.thought_streamed = true
		return "agent_thought_chunk", text, true
	case .Thought:
		if session.thought_streamed {
			session.thought_streamed = false
			return "", "", false
		}
		return "agent_thought_chunk", text, true
	case .Reply_Delta:
		session.reply_streamed = true
		return "agent_message_chunk", text, true
	case .Reply:
		if session.reply_streamed {
			session.reply_streamed = false
			return "", "", false
		}
		return "agent_message_chunk", text, true
	}
	return "", "", false
}

acp_event_handler :: proc(user_data: rawptr, event: omf.Agent_Event) {
	session := cast(^Session)user_data
	if session == nil {
		return
	}
	switch event.kind {
	case .Model_Call:
		// 模型调用本身没有可显示的内容；结果会通过 Reply / 工具事件体现。
	case .Tool_Start:
		session.tool_seq += 1
		tool_call_id := fmt.aprintf("call_{}", session.tool_seq)
		session.current_tool_call_id = tool_call_id
		title := event.name
		if len(event.command) > 0 {
			title = strings.concatenate({"$ ", event.command})
		} else if len(event.args) > 0 {
			title = fmt.aprintf("{} {}", event.name, event.args)
		}
		update := make(json.Object, 6)
		update["sessionUpdate"] = json.String("tool_call")
		update["toolCallId"] = json.String(tool_call_id)
		update["title"] = json.String(title)
		update["kind"] = json.String("execute")
		update["status"] = json.String("in_progress")
		if raw_input, has_raw_input := tool_input_value(event.args); has_raw_input {
			update["rawInput"] = raw_input
		}
		send_update(session, update)
	case .Tool_End:
		if len(session.current_tool_call_id) == 0 {
			return
		}
		update := make(json.Object, 4)
		update["sessionUpdate"] = json.String("tool_call_update")
		update["toolCallId"] = json.String(session.current_tool_call_id)
		update["status"] = json.String("completed")
		output := truncate_for_display(event.text, TOOL_OUTPUT_DISPLAY_LIMIT)
		if len(output) > 0 {
			content_block := make(json.Object, 2)
			content_block["type"] = json.String("text")
			content_block["text"] = json.String(output)
			content := make(json.Object, 2)
			content["type"] = json.String("content")
			content["content"] = object_value(content_block)
			blocks := make([dynamic]json.Value, 0, 1)
			append(&blocks, object_value(content))
			update["content"] = array_value(blocks)
		}
		send_update(session, update)
		session.current_tool_call_id = ""
	case .Thought_Delta, .Thought, .Reply_Delta, .Reply:
		if kind, text, ok := acp_stream_chunk(session, event.kind, event.text); ok {
			send_chunk(session, kind, text)
		}
	case .Notice:
		if len(strings.trim_space(event.text)) > 0 {
			send_chunk(session, "agent_message_chunk", strings.concatenate({"[omf] ", event.text}))
		}
	case .Error:
		if len(strings.trim_space(event.text)) > 0 {
			send_chunk(session, "agent_message_chunk", fmt.aprintf("[omf error] {}", event.text))
		}
	}
}

// --- 会话与回合 ---

handle_new_session :: proc(id: json.Value, params: json.Object) {
	cwd := jstr(params, "cwd")
	if len(cwd) == 0 || !filepath.is_abs(cwd) {
		send_error(id, -32602, "session/new requires an absolute cwd")
		return
	}
	dir, created := omf.session_create(cwd, true)
	if !created {
		send_error(id, -32603, "cannot create the session directory")
		return
	}
	if flag_has_model || flag_has_api_base {
		overrides := omf.Config_Overrides {
			model        = flag_model,
			has_model    = flag_has_model,
			api_base     = flag_api_base,
			has_api_base = flag_has_api_base,
		}
		if !omf.session_apply_overrides(dir, overrides) {
			send_error(id, -32603, "cannot write the session config")
			return
		}
	}
	session := new(Session)
	session^ = Session {
		id  = strings.clone(filepath.base(dir)),
		dir = strings.clone(dir),
	}
	sessions[session.id] = session
	active_session_dir = session.dir
	result := make(json.Object, 1)
	result["sessionId"] = json.String(session.id)
	send_result(id, result)
}

handle_prompt :: proc(id: json.Value, params: json.Object) {
	session_id := jstr(params, "sessionId")
	session, found := sessions[session_id]
	if !found {
		send_error(id, -32602, fmt.aprintf("unknown session: {}", session_id))
		return
	}
	prompt_value, has_prompt := params["prompt"]
	prompt_array, is_array := prompt_value.(json.Array)
	if !has_prompt || !is_array {
		send_error(id, -32602, "session/prompt requires a prompt array")
		return
	}
	text, text_ok := assemble_prompt(prompt_array)
	if !text_ok {
		send_error(id, -32602, "the prompt has no text content")
		return
	}
	if intrinsics.atomic_load(&session.busy) != 0 {
		send_error(id, -32602, "a prompt is already running in this session")
		return
	}
	intrinsics.atomic_store(&session.cancel_requested, 0)
	intrinsics.atomic_store(&session.busy, 1)
	job := new(Prompt_Job)
	job^ = Prompt_Job {
		session    = session,
		request_id = id,
		text       = text,
	}
	intrinsics.atomic_add(&active_prompts, 1)
	thread.create_and_start_with_data(job, prompt_worker, nil, .Normal, true)
}

request_session_cancel :: proc(session: ^Session) {
	if intrinsics.atomic_load(&session.busy) == 0 {
		return
	}
	sync.mutex_lock(&session.mu)
	if session.agent != nil {
		omf.agent_request_interrupt(session.agent)
	} else {
		intrinsics.atomic_store(&session.cancel_requested, 1)
	}
	sync.mutex_unlock(&session.mu)
}

cancel_session :: proc(params: json.Object) {
	session_id := jstr(params, "sessionId")
	session, found := sessions[session_id]
	if !found {
		return
	}
	request_session_cancel(session)
}

prompt_stop_reason :: proc(status: string) -> string {
	switch status {
	case omf.STATUS_INTERRUPT:
		return "cancelled"
	case omf.STATUS_MAX_TURNS:
		return "max_turn_requests"
	case omf.STATUS_CONTEXT_FULL:
		return "max_tokens"
	case:
		return "end_turn"
	}
}

prompt_worker :: proc(data: rawptr) {
	job := cast(^Prompt_Job)data
	session := job.session
	main_allocator := context.allocator
	main_temp := context.temp_allocator

	arena: virtual.Arena
	arena_ok := false
	defer {
		sync.mutex_lock(&session.mu)
		session.agent = nil
		sync.mutex_unlock(&session.mu)
		session.current_tool_call_id = ""
		if arena_ok {
			virtual.arena_destroy(&arena)
		}
		context.allocator = main_allocator
		context.temp_allocator = main_temp
		free(job)
		intrinsics.atomic_store(&session.busy, 0)
		intrinsics.atomic_sub(&active_prompts, 1)
	}

	active_session_dir = session.dir
	if err := virtual.arena_init_growing(&arena); err != nil {
		send_error(job.request_id, -32603, "cannot allocate memory for the session")
		return
	}
	arena_ok = true
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	agent := new(omf.Agent)
	agent^ = omf.agent_new(session.dir, true)
	omf.agent_on_event(agent, acp_event_handler, session)
	sync.mutex_lock(&session.mu)
	session.agent = agent
	session.reply_streamed = false
	session.thought_streamed = false
	sync.mutex_unlock(&session.mu)
	if intrinsics.atomic_load(&session.cancel_requested) != 0 {
		omf.agent_request_interrupt(agent)
	}
	omf.start(agent)
	result := omf.submit(agent, job.text)
	if result.status == omf.STATUS_INTERRUPT {
		omf.interrupted(agent)
		if len(session.current_tool_call_id) > 0 {
			update := make(json.Object, 3)
			update["sessionUpdate"] = json.String("tool_call_update")
			update["toolCallId"] = json.String(session.current_tool_call_id)
			update["status"] = json.String("failed")
			send_update(session, update)
			session.current_tool_call_id = ""
		}
	}
	omf.agent_clear_interrupt(agent)
	if result.status == omf.STATUS_ERROR {
		send_error(job.request_id, -32603, result.summary)
	} else {
		response := make(json.Object, 1)
		response["stopReason"] = json.String(prompt_stop_reason(result.status))
		send_result(job.request_id, response)
	}
}

// --- 输入 ---

handle_message :: proc(message: json.Value) {
	object, is_object := message.(json.Object)
	if !is_object {
		send_error(json.Null(nil), -32600, "request must be a JSON object")
		return
	}
	method := jstr(object, "method")
	if len(method) == 0 {
		// 客户端发来的响应（本程序不向客户端发请求）或者坏消息，忽略。
		return
	}
	id_value := json.Value(json.Null(nil))
	has_id := false
	if value, ok := object["id"]; ok {
		id_value = value
		has_id = true
	}
	params := make(json.Object, 0)
	if params_value, has_params := object["params"]; has_params {
		if params_object, is_params_object := params_value.(json.Object); is_params_object {
			params = params_object
		}
	}
	switch method {
	case "initialize":
		if has_id {
			send_result(id_value, initialize_result())
		}
	case "session/new":
		if has_id {
			handle_new_session(id_value, params)
		}
	case "session/prompt":
		if has_id {
			handle_prompt(id_value, params)
		}
	case "session/cancel":
		cancel_session(params)
	case "session/load":
		if has_id {
			send_error(id_value, -32601, "session/load is not supported")
		}
	case "$/cancel_request":
		// 协议级取消通知；本程序用 session/cancel 取消当前回合。
	case:
		if has_id {
			send_error(id_value, -32601, fmt.aprintf("method not found: {}", method))
		}
	}
}

handle_line :: proc(line: string) {
	value, parse_error := json.parse_string(line, .JSON, true)
	if parse_error != nil {
		send_error(json.Null(nil), -32700, "parse error")
		return
	}
	handle_message(value)
}

run :: proc() {
	reader: bufio.Reader
	bufio.reader_init(&reader, os.to_reader(os.stdin))
	defer bufio.reader_destroy(&reader)
	for {
		line, read_error := bufio.reader_read_string(&reader, '\n')
		text := strings.trim_space(line)
		if len(text) > 0 {
			handle_line(text)
		}
		if read_error != nil {
			break
		}
	}
	// 输入关闭：打断还在跑的回合，等它们收尾再退出。
	for _, session in sessions {
		request_session_cancel(session)
	}
	for intrinsics.atomic_load(&active_prompts) > 0 {
		time.sleep(20 * time.Millisecond)
	}
}

USAGE :: "usage: omf-acp [--model MODEL] [--api-base URL]"

Acp_Flags :: struct {
	model:    [dynamic]string,
	api_base: [dynamic]string,
	version:  bool,
}

parse_cli :: proc(argv: []string) -> (run_server: bool, exit_code: int) {
	raw: Acp_Flags
	parse_error := flags.parse(&raw, argv, .Unix)
	defer {
		delete(raw.model)
		delete(raw.api_base)
	}
	if parse_error != nil {
		#partial switch error in parse_error {
		case flags.Help_Request:
			fmt.println(USAGE)
			return false, 0
		case flags.Parse_Error:
			omf.warn(fmt.aprintf("omf-acp: {}", error.message))
		case flags.Validation_Error:
			omf.warn(fmt.aprintf("omf-acp: {}", error.message))
		case flags.Open_File_Error:
			omf.warn("omf-acp: cannot open a file given on the command line")
		}
		return false, 2
	}
	if raw.version {
		fmt.println(omf.VERSION)
		return false, 0
	}
	if len(raw.model) > 0 {
		flag_model = raw.model[len(raw.model) - 1]
		flag_has_model = true
	}
	if len(raw.api_base) > 0 {
		flag_api_base = raw.api_base[len(raw.api_base) - 1]
		flag_has_api_base = true
	}
	return true, 0
}

run_cli :: proc(argv: []string) -> int {
	context.assertion_failure_proc = acp_assertion_failure
	should_run, exit_code := parse_cli(argv)
	if !should_run {
		return exit_code
	}
	sessions = make(map[string]^Session)
	run()
	return 0
}
