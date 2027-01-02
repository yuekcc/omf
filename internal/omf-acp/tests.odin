// 不依赖编辑器的小测试：内容块拼装、file URI 转换、初始化结果和停止原因映射。
package omf_acp

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "omf:omf"

@(private)
json_value :: proc(text: string) -> json.Value {
	value, parse_error := json.parse_string(text, .JSON, true)
	if parse_error != nil {
		return json.Null(nil)
	}
	return value
}

// 目标：assemble_prompt 拼接文本、resource_link 和内嵌文本资源，跳过图片。
@(test)
test_assemble_prompt :: proc(t: ^testing.T) {
	value := json_value(`[
		{"type": "text", "text": "看看这个文件"},
		{"type": "resource_link", "name": "main.odin", "uri": "file:///work/a%20b/main.odin"},
		{"type": "resource", "resource": {"uri": "file:///work/notes.md", "text": "note body"}},
		{"type": "image", "data": "AAAA", "mimeType": "image/png"}
	]`)
	prompt, is_array := value.(json.Array)
	testing.expect(t, is_array)
	text, ok := assemble_prompt(prompt)
	testing.expect(t, ok)
	testing.expect(t, strings.contains(text, "看看这个文件"))
	testing.expect(t, strings.contains(text, "main.odin: /work/a b/main.odin"))
	testing.expect(t, strings.contains(text, "note body"))
}

// 目标：没有可读内容的 prompt 不算有效消息。
@(test)
test_assemble_prompt_rejects_empty :: proc(t: ^testing.T) {
	value := json_value(`[{"type": "image", "data": "AAAA", "mimeType": "image/png"}]`)
	prompt, _ := value.(json.Array)
	_, ok := assemble_prompt(prompt)
	testing.expect(t, !ok)
}

// 目标：file_uri_to_path 处理 URL 编码和 Windows 盘符前的斜杠。
@(test)
test_file_uri_to_path :: proc(t: ^testing.T) {
	testing.expect_value(t, file_uri_to_path("file:///work/a%20b/main.odin"), "/work/a b/main.odin")
	testing.expect_value(t, file_uri_to_path("not-a-file-uri"), "not-a-file-uri")
	when ODIN_OS == .Windows {
		testing.expect_value(t, file_uri_to_path("file:///C:/work/main.odin"), "C:/work/main.odin")
	}
}

// 目标：initialize 结果声明协议 v1、不加载旧会话、名字是 omf。
@(test)
test_initialize_result :: proc(t: ^testing.T) {
	result := initialize_result()
	version, is_integer := result["protocolVersion"].(json.Integer)
	testing.expect(t, is_integer)
	testing.expect_value(t, version, i64(ACP_PROTOCOL_VERSION))
	capabilities, has_capabilities := result["agentCapabilities"].(json.Object)
	testing.expect(t, has_capabilities)
	load_session, is_bool := capabilities["loadSession"].(json.Boolean)
	testing.expect(t, is_bool)
	testing.expect(t, !bool(load_session))
	info, has_info := result["agentInfo"].(json.Object)
	testing.expect(t, has_info)
	name, is_string := info["name"].(json.String)
	testing.expect(t, is_string)
	testing.expect_value(t, string(name), "omf")
}

// 目标：omf 状态映射到 ACP stopReason。
@(test)
test_prompt_stop_reason :: proc(t: ^testing.T) {
	testing.expect_value(t, prompt_stop_reason(omf.STATUS_DONE), "end_turn")
	testing.expect_value(t, prompt_stop_reason(omf.STATUS_INTERRUPT), "cancelled")
	testing.expect_value(t, prompt_stop_reason(omf.STATUS_MAX_TURNS), "max_turn_requests")
	testing.expect_value(t, prompt_stop_reason(omf.STATUS_CONTEXT_FULL), "max_tokens")
}

// 目标：思考摘要的 session/update 载荷是 agent_thought_chunk + text 内容块。
@(test)
test_text_chunk_update :: proc(t: ^testing.T) {
	update := text_chunk_update("agent_thought_chunk", "先看文件")
	kind, is_kind := update["sessionUpdate"].(json.String)
	testing.expect(t, is_kind)
	testing.expect_value(t, string(kind), "agent_thought_chunk")
	content, is_object := update["content"].(json.Object)
	testing.expect(t, is_object)
	content_type, is_type := content["type"].(json.String)
	testing.expect(t, is_type)
	testing.expect_value(t, string(content_type), "text")
	text, is_text := content["text"].(json.String)
	testing.expect(t, is_text)
	testing.expect_value(t, string(text), "先看文件")
}

// 目标：一段先收到增量后收到全文时，全文跳过；没收到增量时全文照发。
@(test)
test_streamed_chunks_suppress_full_event :: proc(t: ^testing.T) {
	session := new(Session)
	defer free(session)

	kind, text, ok := acp_stream_chunk(session, .Reply_Delta, "hel")
	testing.expect(t, ok)
	testing.expect_value(t, kind, "agent_message_chunk")
	testing.expect_value(t, text, "hel")
	_, _, skipped := acp_stream_chunk(session, .Reply, "hello")
	testing.expect(t, !skipped)
	_, reply_text, sent := acp_stream_chunk(session, .Reply, "hello")
	testing.expect(t, sent)
	testing.expect_value(t, reply_text, "hello")

	kind, text, ok = acp_stream_chunk(session, .Thought_Delta, "why")
	testing.expect(t, ok)
	testing.expect_value(t, kind, "agent_thought_chunk")
	testing.expect_value(t, text, "why")
	_, _, thought_skipped := acp_stream_chunk(session, .Thought, "why")
	testing.expect(t, !thought_skipped)
	_, thought_text, thought_sent := acp_stream_chunk(session, .Thought, "why")
	testing.expect(t, thought_sent)
	testing.expect_value(t, thought_text, "why")
}
