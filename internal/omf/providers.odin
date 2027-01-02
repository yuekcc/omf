// 唯一的模型接口：OpenAI Responses API，用 libcurl（Odin 的 vendor:curl）发请求。
//
// transcript 保留 API 自己的 item 格式，所以模型在 transcript.json 里看到和改的就是发出去的东西。
// 请求带 stream:true。服务支持 SSE 时边收边把增量交给回调，服务直接回 JSON 时照常解析。
// 不重试：一个请求一个回复。
package omf

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "vendor:curl"

// image_part_name 是提示词里对一张图片的称呼，用来替换 {image_part}。
@(private)
IMAGE_PART_NAME :: "an input_image part"

// Api_Error 是接口返回的错误，或者根本没有回复（status 为 0）。
@(private)
Api_Error :: struct {
	status: int,
	body:   string,
}

// Tool_Call 是模型要求执行的一次工具调用。
@(private)
Tool_Call :: struct {
	call_id:   string,
	name:      string,
	arguments: string,
}

// Digest 是回复里值得留下的东西：要追加的 item、要执行的调用、给用户看的文字、模型的思考摘要。
@(private)
Digest :: struct {
	items:   [dynamic]json.Value,
	calls:   [dynamic]Tool_Call,
	text:    string,
	thought: string,
}

// --- 构造 item ---

// provider_user 建一条用户消息；图片是已经做好的 input_image part。
@(private)
provider_user :: proc(text: string, images: []json.Value) -> json.Value {
	content := new_array(1 + len(images))
	append(&content, object_value(new_object_with_text("input_text", text)))
	for image in images {
		append(&content, image)
	}
	return provider_message("user", content)
}

// provider_note 建一条 developer 消息，用来告诉模型框架层面的事（状态行、被改过的 transcript）。
@(private)
provider_note :: proc(text: string) -> json.Value {
	content := new_array(1)
	append(&content, object_value(new_object_with_text("input_text", text)))
	return provider_message("developer", content)
}

@(private)
provider_message :: proc(role: string, content: [dynamic]json.Value) -> json.Value {
	message := new_object(3)
	message["type"] = json.String("message")
	message["role"] = json.String(role)
	message["content"] = array_value(content)
	return object_value(message)
}

// provider_tool_result 把一次工具的结果挂回对应的 call_id。
@(private)
provider_tool_result :: proc(call_id: string, output: string) -> json.Value {
	result := new_object(3)
	result["type"] = json.String("function_call_output")
	result["call_id"] = json.String(call_id)
	result["output"] = json.String(output)
	return object_value(result)
}

@(private)
new_object_with_text :: proc(kind, text: string) -> json.Object {
	part := new_object(2)
	part["type"] = json.String(kind)
	part["text"] = json.String(text)
	return part
}

// --- 请求 ---

// provider_sendable 回传输出 item 时去掉 id：store=false 下没有任何东西能引用它们。
@(private)
provider_sendable :: proc(items: []json.Value) -> [dynamic]json.Value {
	out := make([dynamic]json.Value, 0, len(items))
	for item in items {
		if object, ok := object_of(item); ok {
			kind := obj_string(object, "type")
			if kind == "message" || kind == "function_call" {
				append(&out, object_value(without_key(object, "id")))
				continue
			}
		}
		append(&out, item)
	}
	return out
}

// Curl_Sink 收集响应体。libcurl 的回调没有 Odin 的 context，所以回调里要用默认 context。
// Delta_Kind 是流式回复里逐步到达的文本种类。
@(private)
Delta_Kind :: enum {
	Reply,
	Thought,
}

// Delta_Handler 接收流式增量；text 只在本次调用内有效。
@(private)
Delta_Handler :: #type proc(user_data: rawptr, kind: Delta_Kind, text: string)

@(private)
SSE_Mode :: enum {
	Detect,
	JSON,
	SSE,
}

// SSE_State 解析一次请求的流式响应。
// 收到 response.completed 之类的终结事件时留下完整 response 对象供上层沿用非流式解析。
@(private)
SSE_State :: struct {
	ctx:          runtime.Context,
	mode:         SSE_Mode,
	line:         [dynamic]u8,
	data:         [dynamic]u8,
	event_name:   string,
	has_data:     bool,
	final:        json.Value,
	has_final:    bool,
	items:        [dynamic]json.Value,
	indexes:      [dynamic]int,
	has_error:    bool,
	error_text:   string,
	on_delta:     Delta_Handler,
	delta_data:   rawptr,
}

@(private)
Curl_Sink :: struct {
	buffer:    [dynamic]u8,
	stream:    ^SSE_State,
	interrupt: ^u32,
}

// curl_write_cb 把收到的字节追加到 Curl_Sink，并交给流式解析器。
@(private)
curl_write_cb :: proc "c" (buffer: [^]byte, size, count: c.size_t, userdata: rawptr) -> c.size_t {
	context = runtime.default_context()
	sink := cast(^Curl_Sink)userdata
	if sink.interrupt != nil && intrinsics.atomic_load(sink.interrupt) != 0 {
		return 0
	}
	total := int(size * count)
	append(&sink.buffer, ..buffer[0:total])
	if sink.stream != nil {
		sse_feed(sink.stream, buffer[0:total])
	}
	return c.size_t(total)
}

@(private)
sse_init :: proc(state: ^SSE_State, on_delta: Delta_Handler, delta_data: rawptr) {
	state^ = SSE_State {
		ctx        = context,
		line       = make([dynamic]u8, 0, 256),
		data       = make([dynamic]u8, 0, 1024),
		items      = make([dynamic]json.Value, 0, 4),
		indexes    = make([dynamic]int, 0, 4),
		on_delta   = on_delta,
		delta_data = delta_data,
	}
}

// sse_feed 接收任意切分的响应字节。第一段按开头字符区分 SSE 和普通 JSON。
@(private)
sse_feed :: proc(state: ^SSE_State, bytes: []u8) {
	saved := context
	context = state.ctx
	defer context = saved

	if state.mode == .JSON {
		return
	}
	if state.mode == .Detect {
		for b in bytes {
			if b == ' ' || b == '\t' || b == '\r' || b == '\n' {
				continue
			}
			if b == '{' || b == '[' {
				state.mode = .JSON
				return
			}
			state.mode = .SSE
			break
		}
		if state.mode != .SSE {
			return
		}
	}
	start := 0
	for i in 0 ..< len(bytes) {
		if bytes[i] != '\n' {
			continue
		}
		append(&state.line, ..bytes[start:i])
		line := string(state.line[:])
		if strings.has_suffix(line, "\r") {
			line = line[:len(line) - 1]
		}
		sse_line(state, line)
		clear(&state.line)
		start = i + 1
	}
	if start < len(bytes) {
		append(&state.line, ..bytes[start:])
	}
}

@(private)
sse_line :: proc(state: ^SSE_State, line: string) {
	if len(line) == 0 {
		sse_dispatch(state)
		return
	}
	if line[0] == ':' {
		return
	}
	field := line
	value := ""
	colon := strings.index_byte(line, ':')
	if colon >= 0 {
		field = line[:colon]
		value = line[colon + 1:]
		if len(value) > 0 && value[0] == ' ' {
			value = value[1:]
		}
	}
	switch field {
	case "data":
		if state.has_data {
			append(&state.data, '\n')
		}
		append(&state.data, ..transmute([]u8)value)
		state.has_data = true
	case "event":
		if len(state.event_name) > 0 {
			delete(state.event_name, state.ctx.allocator)
		}
		state.event_name = strings.clone(value, state.ctx.allocator)
	}
}

@(private)
sse_dispatch :: proc(state: ^SSE_State) {
	event_name := state.event_name
	state.event_name = ""
	defer if len(event_name) > 0 {
		delete(event_name, state.ctx.allocator)
	}
	if !state.has_data {
		return
	}
	event := strings.trim_space(string(state.data[:]))
	state.has_data = false
	clear(&state.data)
	if len(event) == 0 || event == "[DONE]" {
		return
	}
	value, parse_error := json.parse_string(event, .JSON5, true, state.ctx.allocator)
	if parse_error != nil {
		if !state.has_error {
			state.has_error = true
			state.error_text = fmt.aprintf(
				"cannot parse a stream event: {}",
				head_of(event, 200),
				allocator = state.ctx.allocator,
			)
		}
		return
	}
	object, is_object := object_of(value)
	if !is_object {
		return
	}
	kind := obj_string(object, "type", event_name)
	switch kind {
	case "response.output_text.delta":
		delta := obj_string(object, "delta", "")
		if len(delta) > 0 && state.on_delta != nil {
			state.on_delta(state.delta_data, .Reply, delta)
		}
	case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
		delta := obj_string(object, "delta", "")
		if len(delta) > 0 && state.on_delta != nil {
			state.on_delta(state.delta_data, .Thought, delta)
		}
	case "response.output_item.done":
		if item, has_item := obj_get(object, "item"); has_item {
			index := 0
			if index_value, has_index := obj_get(object, "output_index"); has_index {
				parsed, ok := int_of(index_value)
				if ok {
					index = int(parsed)
				}
			}
			sse_store_item(state, index, item)
		}
	case "response.completed", "response.incomplete", "response.failed":
		if response, has_response := obj_object(object, "response"); has_response {
			state.final = object_value(response)
			state.has_final = true
		}
	case "error":
		message := obj_string(object, "message", "")
		if message == "" {
			if inner, has_inner := obj_object(object, "error"); has_inner {
				message = obj_string(inner, "message", "")
			}
		}
		if message == "" {
			encoded := json_compact(value)
			if encoded != nil {
				message = string(encoded)
			}
		}
		state.has_error = true
		state.error_text = message
	}
}

@(private)
sse_store_item :: proc(state: ^SSE_State, index: int, item: json.Value) {
	for existing, i in state.indexes {
		if existing == index {
			state.items[i] = item
			return
		}
	}
	append(&state.indexes, index)
	append(&state.items, item)
}

// sse_result 把流式解析结果整理成和普通响应一样的 json.Value。
@(private)
sse_result :: proc(state: ^SSE_State, http_code: int, raw: string) -> (json.Value, Api_Error, bool) {
	if http_code >= 400 {
		return nil, Api_Error{http_code, repair_utf8(raw)}, false
	}
	if state.mode == .JSON || state.mode == .Detect {
		return parse_response(http_code, raw)
	}
	if state.has_error {
		return nil, Api_Error{0, state.error_text}, false
	}
	if state.has_final {
		if response, ok := object_of(state.final); ok {
			if !obj_is_null(response, "error") {
				encoded := json_compact(obj_value(response, "error"))
				message := "the model stream failed"
				if encoded != nil && string(encoded) != "null" {
					message = string(encoded)
				}
				return nil, Api_Error{0, message}, false
			}
			if obj_string(response, "status", "") == "failed" {
				return nil, Api_Error{0, "the model stream failed"}, false
			}
		}
		return state.final, Api_Error{}, true
	}
	if len(state.items) == 0 {
		return nil, Api_Error{0, "the model stream ended without a final response"}, false
	}
	output := new_array(len(state.items))
	used := make([]bool, len(state.items), context.allocator)
	defer delete(used)
	for _ in 0 ..< len(state.items) {
		pick := -1
		for index, i in state.indexes {
			if used[i] {
				continue
			}
			if pick < 0 || index < state.indexes[pick] {
				pick = i
			}
		}
		if pick < 0 {
			break
		}
		used[pick] = true
		append(&output, state.items[pick])
	}
	response := new_object(2)
	response["status"] = json.String("completed")
	response["output"] = array_value(output)
	return object_value(response), Api_Error{}, true
}

// curl_progress_cb 让宿主的中断请求能打断一个正在等待的请求。
// userdata 指向调用方持有的中断标志。
@(private)
curl_progress_cb :: proc "c" (
	userdata: rawptr,
	dl_total: curl.off_t,
	dl_now: curl.off_t,
	ul_total: curl.off_t,
	ul_now: curl.off_t,
) -> c.int {
	flag := cast(^u32)userdata
	if flag != nil && intrinsics.atomic_load(flag) != 0 {
		return 1 // 非零表示中止传输，libcurl 会返回 CURLE_ABORTED_BY_CALLBACK。
	}
	return 0
}

// OPENAI_API_BASE 是 OpenAI 官方 Responses 端点；固定指令前移只对它生效。
@(private)
OPENAI_API_BASE :: "https://api.openai.com/v1"

// CACHE_INSTRUCTIONS_MODEL 是把固定指令放到最前以便复用缓存前缀的模型。
@(private)
CACHE_INSTRUCTIONS_MODEL :: "gpt-6.3-astra"

// provider_body 组装一次 Responses API 请求的 JSON 体。
@(private)
provider_body :: proc(
	config: Config,
	items: []json.Value,
	tools: json.Array,
	instructions: string,
) -> json.Object {
	sendable := provider_sendable(items)
	body := new_object(7)
	body["model"] = json.String(config.model)
	body["instructions"] = json.String(instructions)
	body["tools"] = json.Value(tools)
	body["store"] = json.Boolean(false)
	body["stream"] = json.Boolean(true)
	if config.reasoning_effort != "" {
		reasoning := new_object(1)
		reasoning["effort"] = json.String(config.reasoning_effort)
		body["reasoning"] = object_value(reasoning)
	}
	// Astra 把顶层 instructions 渲染在最后一条可缓存消息之后；直接连 OpenAI 时
	// 把它作为第一条 developer 消息放在最前，后续请求可以复用前缀缓存。
	if config.model == CACHE_INSTRUCTIONS_MODEL && instructions != "" &&
	   strings.trim_right(config.api_base, "/") == OPENAI_API_BASE {
		reordered := make([dynamic]json.Value, 0, len(sendable) + 1)
		append(&reordered, provider_note(instructions))
		append(&reordered, ..sendable[:])
		body["input"] = array_value(reordered)
		body["instructions"] = json.String("")
	} else {
		body["input"] = array_value(sendable)
	}
	return body
}

// provider_context_exhausted 报告回复是不是因为输入装不进上下文窗口而不完整。
// 这种请求没法靠接着写完来修复，不能重放不完整的输出。
@(private)
provider_context_exhausted :: proc(resp: json.Value) -> bool {
	object, ok := object_of(resp)
	if !ok || obj_string(object, "status", "") != "incomplete" {
		return false
	}
	details, has_details := obj_object(object, "incomplete_details")
	if !has_details {
		return false
	}
	switch obj_string(details, "reason", "") {
	case "model_context_window_exceeded", "context_window_exceeded", "context_length_exceeded":
		return true
	}
	return false
}

// provider_call 发一次请求。失败时返回 Api_Error 与 false，调用方负责把它说给用户。
@(private)
provider_call :: proc(
	config: Config,
	items: []json.Value,
	tools: json.Array,
	instructions: string,
	token: string,
	interrupt: ^u32 = nil,
	on_delta: Delta_Handler = nil,
	delta_data: rawptr = nil,
) -> (json.Value, Api_Error, bool) {
	body := provider_body(config, items, tools, instructions)
	payload := json_compact(body)
	if payload == nil {
		return nil, Api_Error{0, "the request body could not be encoded as JSON"}, false
	}

	url := strings.concatenate({strings.trim_right(config.api_base, "/"), "/responses"})
	url_c := strings.clone_to_cstring(url)
	content_type := strings.clone_to_cstring("Content-Type: application/json")

	headers: ^curl.slist
	headers = curl.slist_append(headers, content_type)
	defer curl.slist_free_all(headers)
	if token != "" {
		authorization := fmt.aprintf("Authorization: Bearer {}", token)
		headers = curl.slist_append(headers, strings.clone_to_cstring(authorization))
	}

	stream: SSE_State
	sse_init(&stream, on_delta, delta_data)
	sink := Curl_Sink {
		buffer    = make([dynamic]u8, 0, 64 * 1024),
		stream    = &stream,
		interrupt = interrupt,
	}
	handle := curl.easy_init()
	if handle == nil {
		return nil, Api_Error{0, "libcurl could not create a handle"}, false
	}
	defer curl.easy_cleanup(handle)

	// 请求体必须一直有效到 easy_perform 返回；payload 由本函数持有。
	curl.easy_setopt(handle, .URL, url_c)
	curl.easy_setopt(handle, .POST, c.long(1))
	curl.easy_setopt(handle, .POSTFIELDS, raw_data(payload))
	curl.easy_setopt(handle, .POSTFIELDSIZE_LARGE, curl.off_t(len(payload)))
	curl.easy_setopt(handle, .HTTPHEADER, headers)
	curl.easy_setopt(handle, .WRITEFUNCTION, curl_write_cb)
	curl.easy_setopt(handle, .WRITEDATA, &sink)
	curl.easy_setopt(handle, .NOPROGRESS, c.long(0))
	curl.easy_setopt(handle, .XFERINFODATA, interrupt)
	curl.easy_setopt(handle, .XFERINFOFUNCTION, curl_progress_cb)
	curl.easy_setopt(handle, .TIMEOUT_MS, c.long(config.request_timeout_s * 1000))
	curl.easy_setopt(handle, .FOLLOWLOCATION, c.long(1))
	curl.easy_setopt(handle, .NOSIGNAL, c.long(1))

	code := curl.easy_perform(handle)
	if code != .E_OK {
		if interrupt != nil && intrinsics.atomic_load(interrupt) != 0 {
			return nil, Api_Error{0, "interrupted"}, false
		}
		reason := string(curl.easy_strerror(code))
		return nil, Api_Error{0, fmt.aprintf("no answer from {}: {}", url, reason)}, false
	}

	http_code: c.long
	curl.easy_getinfo(handle, .RESPONSE_CODE, &http_code)
	return sse_result(&stream, int(http_code), string(sink.buffer[:]))
}

// parse_response 把 HTTP 状态码和响应体变成回复对象、错误和是否成功。
@(private)
parse_response :: proc(http_code: int, raw_bytes: string) -> (json.Value, Api_Error, bool) {
	raw := repair_utf8(raw_bytes)
	if http_code >= 400 {
		return nil, Api_Error{http_code, raw}, false
	}
	parsed, parse_error := json.parse_string(raw, .JSON5, true)
	if parse_error != nil {
		return nil, Api_Error{200, fmt.aprintf("the reply was not JSON: {}", head_of(raw, 500))}, false
	}
	object, is_object := object_of(parsed)
	if !is_object {
		return nil, Api_Error{200, "the reply was not a JSON object"}, false
	}
	if !obj_is_null(object, "error") {
		encoded := json_compact(obj_value(object, "error"))
		return nil, Api_Error{200, string(encoded)}, false
	}
	return parsed, Api_Error{}, true
}

// head_of 取字符串的前 n 个字节，但不切在 UTF-8 字符中间。
@(private)
head_of :: proc(text: string, n: int) -> string {
	if len(text) <= n {
		return text
	}
	return text[:utf8_cut_end(text, n)]
}

// --- 解析回复 ---

// provider_digest 从一次回复里取出要留下的 item、要执行的调用和助手文字。
@(private)
provider_digest :: proc(resp: json.Value) -> Digest {
	digest := Digest {
		items = make([dynamic]json.Value, 0, 4),
		calls = make([dynamic]Tool_Call, 0, 2),
	}
	response, ok := object_of(resp)
	if !ok {
		return digest
	}
	output, has_output := obj_array(response, "output")
	if !has_output {
		return digest
	}
	builder := strings.builder_make()
	thought_builder := strings.builder_make()
	for element in output {
		item, is_object := object_of(element)
		if !is_object {
			continue
		}
		switch obj_string(item, "type") {
		case "message":
			message := new_object(4)
			message["type"] = json.String("message")
			role := obj_string(item, "role", "assistant")
			message["role"] = json.String(role)
			// phase 是服务给消息标的阶段；重放时带上，不然同一段历史会被当成别的阶段。
			if phase, has_phase := string_of(obj_value(item, "phase")); has_phase && phase != "" {
				message["phase"] = json.String(phase)
			}
			content := obj_array(item, "content") or_else json.Array(nil)
			normalized := make([dynamic]json.Value, 0, len(content))
			for part_value in content {
				part, is_part_object := object_of(part_value)
				if is_part_object && obj_string(part, "type") == "refusal" {
					text := obj_string(part, "refusal", "")
					strings.write_string(&builder, text)
					converted := new_object(2)
					converted["type"] = json.String("output_text")
					converted["text"] = json.String(text)
					append(&normalized, object_value(converted))
					continue
				}
				append(&normalized, part_value)
				if is_part_object && obj_string(part, "type") == "output_text" {
					strings.write_string(&builder, obj_string(part, "text", ""))
				}
			}
			message["content"] = array_value(normalized)
			append(&digest.items, object_value(message))
		case "function_call":
			call := new_object(5)
			call["type"] = json.String("function_call")
			call["id"] = obj_value(item, "id")
			call_id := obj_string(item, "call_id", "")
			call["call_id"] = json.String(call_id)
			call["name"] = obj_value(item, "name")
			arguments := obj_string(item, "arguments", "{}")
			call["arguments"] = json.String(arguments)
			append(&digest.items, object_value(call))
			append(
				&digest.calls,
				Tool_Call {
					call_id = call_id,
					name = obj_string(item, "name", ""),
					arguments = arguments,
				},
			)
		case "reasoning":
			// reasoning item 原样留在 transcript 里，下一次请求要带回；摘要另提取给宿主显示。
			append(&digest.items, element)
			provider_reasoning_text(&thought_builder, item)
		case:
			// 其它 item 原样留在 transcript 里，下一次请求要带回。
			append(&digest.items, element)
		}
	}
	digest.text = strings.to_string(builder)
	digest.thought = strings.to_string(thought_builder)
	return digest
}

// provider_reasoning_text 从 reasoning item 里取出可显示的思考文本。
// Responses API 用 summary[].type == "summary_text"；有些网关把明文放在 content[].type == "reasoning_text"。
@(private)
provider_reasoning_text :: proc(builder: ^strings.Builder, item: json.Object) {
	for key in ([]string{"summary", "content"}) {
		part_type := "summary_text"
		if key == "content" {
			part_type = "reasoning_text"
		}
		parts, has_parts := obj_array(item, key)
		if !has_parts {
			continue
		}
		for part_value in parts {
			part, is_object := object_of(part_value)
			if !is_object || obj_string(part, "type") != part_type {
				continue
			}
			text := obj_string(part, "text", "")
			if is_blank(text) {
				continue
			}
			if strings.builder_len(builder^) > 0 {
				strings.write_byte(builder, '\n')
			}
			strings.write_string(builder, text)
		}
	}
}

// answered_call_ids 收集已经有 function_call_output 的调用 id。
@(private)
answered_call_ids :: proc(items: []json.Value) -> map[string]bool {
	answered := make(map[string]bool, 8)
	for item in items {
		if object, ok := object_of(item); ok {
			if obj_string(object, "type") != "function_call_output" {
				continue
			}
			answered[obj_string(object, "call_id", "")] = true
		}
	}
	return answered
}

// provider_open_calls 找出还没有结果的调用：进程被打断时它们需要补一个错误结果。
@(private)
provider_open_calls :: proc(items: []json.Value) -> [dynamic]string {
	answered := answered_call_ids(items)
	open := make([dynamic]string, 0, 2)
	for item in items {
		object, ok := object_of(item)
		if !ok || obj_string(object, "type") != "function_call" {
			continue
		}
		call_id := obj_string(object, "call_id", "")
		if !answered[call_id] {
			append(&open, call_id)
		}
	}
	return open
}

// provider_pair_calls 给每个没有结果的调用就地补一条错误结果，让下一次请求是合法的。
// 返回值是补了多少个。
@(private)
provider_pair_calls :: proc(items: ^[dynamic]json.Value, text: string) -> int {
	have := answered_call_ids(items^[:])
	out := make([dynamic]json.Value, 0, len(items^) + 4)
	pending := make([dynamic]string, 0, 2)
	added := 0
	// 末尾多一个空 item，好让最后一段待补的调用也能被收尾。
	for index in 0 ..= len(items^) {
		at_end := index == len(items^)
		if len(pending) > 0 {
			kind := ""
			if !at_end {
				kind = item_type(items^[index])
			}
			if at_end || (kind != "function_call" && kind != "function_call_output") {
				for call_id in pending {
					append(&out, provider_tool_result(call_id, text))
					added += 1
				}
				clear(&pending)
			}
		}
		if at_end {
			break
		}
		item := items^[index]
		append(&out, item)
		if item_type(item) == "function_call" {
			if object, ok := object_of(item); ok {
				call_id := obj_string(object, "call_id", "")
				if !have[call_id] {
					append(&pending, call_id)
				}
			}
		}
	}
	items^ = out
	return added
}
