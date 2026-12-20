// 几个不依赖网络和终端的小测试：跑 `odin test omf`。
package omf

import "base:intrinsics"
import "core:encoding/json"
import "core:net"
import "core:os"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

// 目标：provider_digest 从一次回复里取出 item、调用和助手文字。
// 方法：喂一段 Responses API 形状的 JSON，检查三样东西。
@(test)
test_provider_digest :: proc(t: ^testing.T) {
	response := `{
		"status": "completed",
		"output": [
			{"type": "message", "role": "assistant", "content": [
				{"type": "output_text", "text": "running it"}
			]},
			{"type": "function_call", "id": "fc_1", "call_id": "call_1",
			 "name": "bash", "arguments": "{\"command\": \"ls\"}"}
		]
	}`
	value, parse_error := json.parse_string(response, .JSON5, true)
	testing.expect_value(t, parse_error, json.Error.None)
	digest := provider_digest(value)
	testing.expect_value(t, len(digest.items), 2)
	testing.expect_value(t, len(digest.calls), 1)
	testing.expect_value(t, digest.calls[0].name, "bash")
	testing.expect_value(t, digest.calls[0].call_id, "call_1")
	testing.expect_value(t, digest.text, "running it")
}

// 目标：被打断留下的空调用会被补上一条错误结果；靠后的空调用也补得上。
// 方法：构造 call、call、output 三条 item，检查补出来的是两条、位置正确。
@(test)
test_provider_pair_calls :: proc(t: ^testing.T) {
	items := make([dynamic]json.Value, 0, 4)
	append(&items, provider_call_item("call_a"))
	append(&items, provider_call_item("call_b"))
	append(&items, provider_tool_result("call_b", "ok"))
	append(&items, provider_note("next"))
	added := provider_pair_calls(&items, NO_RESULT)
	testing.expect_value(t, added, 1)
	testing.expect_value(t, len(items), 5)
	// 补出来的结果跟在"这一段调用"后面，也就是紧挨着 call_a。
	testing.expect_value(t, item_type(items[3]), "function_call_output")
}

// bytes_of 把一个字符串常量当成字节切片用，Parse 层的入口要的是 []byte。
@(private)
bytes_of :: proc(text: string) -> []byte {
	return transmute([]byte)text
}

@(private)
provider_call_item :: proc(call_id: string) -> json.Value {
	call := new_object(5)
	call["type"] = json.String("function_call")
	call["id"] = json.String(fmt.aprintf("fc_{}", call_id))
	call["call_id"] = json.String(call_id)
	call["name"] = json.String("bash")
	call["arguments"] = json.String("{}")
	return object_value(call)
}

// 目标：front_matter 只读两条 --- 之间的 name/description，值可以带引号、可以续行。
@(test)
test_front_matter :: proc(t: ^testing.T) {
	meta := front_matter(
		"---\nname: my-skill\ndescription: >\n" +
			"  a long\n  description\n" +
			"disable-model-invocation: true\n---\nbody\n",
	)
	testing.expect_value(t, meta["name"], "my-skill")
	testing.expect_value(t, meta["description"], "a long description")
	testing.expect_value(t, meta["disable-model-invocation"], "true")
	testing.expect(t, !model_invocation_allowed(meta["disable-model-invocation"]))
	testing.expect(t, model_invocation_allowed(""))
	testing.expect_value(t, len(front_matter("no front matter here")), 0)
}

// 目标：collect_candidates 认得引号里的、括号后面的、带转义空格的图片路径。
@(test)
test_image_candidates :: proc(t: ^testing.T) {
	candidates := collect_candidates(`看看 'my shot.png' 里的报错。`)
	testing.expect_value(t, len(candidates), 1)
	testing.expect_value(t, candidates[0].raw, "my shot.png")

	candidates = collect_candidates("look at /tmp/a.jpg, please")
	testing.expect_value(t, len(candidates), 1)
	testing.expect_value(t, candidates[0].raw, "/tmp/a.jpg")

	candidates = collect_candidates(`open "b.webp"`)
	testing.expect_value(t, len(candidates), 1)
	testing.expect_value(t, candidates[0].shell_escaped, false)

	candidates = collect_candidates("看看 test.png 里的图")
	testing.expect_value(t, len(candidates), 1)
	testing.expect_value(t, candidates[0].raw, "test.png")

	// 不是图片结尾的词不算；"note.png.bak" 会被切成 "note.png"（点号是结束符）。
	testing.expect_value(t, len(collect_candidates("just a.txt and words")), 0)
	candidates = collect_candidates("note.png.bak")
	testing.expect_value(t, len(candidates), 1)
	testing.expect_value(t, candidates[0].raw, "note.png")
}

// 目标：truncate_middle 保留头尾，并在中间说明省略了多少字符、完整输出在哪。
@(test)
test_truncate_middle :: proc(t: ^testing.T) {
	long := strings.repeat("x", 100)
	short := truncate_middle(long, 20, "/tmp/full.txt")
	testing.expect(t, strings.has_prefix(short, "xxxxxxxxxx"))
	testing.expect(t, strings.contains(short, "80 chars omitted"))
	testing.expect_value(t, truncate_middle("abc", 20, "/tmp/full.txt"), "abc")
	// 中文：切点落在 3 字节字符中间时退到字符开头。
	chinese := strings.repeat("中", 10)
	cut := truncate_middle(chinese, 10, "/tmp/full.txt")
	testing.expect(t, strings.has_prefix(cut, "中"))
	testing.expect(t, strings.contains(cut, "24 chars omitted"))
}

// 目标：meta 写出去再读回来还是同一份数据；max_turns 为 null 表示不限。
@(test)
test_config_roundtrip :: proc(t: ^testing.T) {
	config := default_config("/tmp/work", false)
	testing.expect_value(t, config.max_turns, 50)
	object := config_to_json(config)
	object["max_turns"] = json.Null(nil)
	back := config_from_json(object, "/tmp/home")
	testing.expect_value(t, back.max_turns, 0)
	testing.expect_value(t, back.workdir, "/tmp/work")
	testing.expect_value(t, back.model, config.model)
	testing.expect_value(t, back.context_files, true)
	object["context_files"] = json.Boolean(false)
	back = config_from_json(object, "/tmp/home")
	testing.expect_value(t, back.context_files, false)
	delete_key(&object, "context_files")
	back = config_from_json(object, "/tmp/home")
	testing.expect_value(t, back.context_files, true)
	empty := config_to_json(default_config("/tmp/work", false))
	empty["workdir"] = json.String("")
	back_empty := config_from_json(empty, "/tmp/home")
	testing.expect_value(t, back_empty.workdir, "/tmp/home")
}

// 目标：思考强度默认是 max，能从 config.json 改，空值回退到 max；请求体带上 reasoning.effort。
@(test)
test_reasoning_effort :: proc(t: ^testing.T) {
	config := default_config("/tmp/work", false)
	testing.expect_value(t, config.reasoning_effort, "max")
	body := provider_body(config, nil, tools_array(), "test")
	reasoning, has_reasoning := obj_object(body, "reasoning")
	testing.expect(t, has_reasoning)
	testing.expect_value(t, obj_string(reasoning, "effort", ""), "max")

	object := config_to_json(config)
	object["reasoning_effort"] = json.String("low")
	back := config_from_json(object, "/tmp/home")
	testing.expect_value(t, back.reasoning_effort, "low")
	object["reasoning_effort"] = json.String("")
	back = config_from_json(object, "/tmp/home")
	testing.expect_value(t, back.reasoning_effort, "max")
	missing := config_to_json(config)
	delete_key(&missing, "reasoning_effort")
	back = config_from_json(missing, "/tmp/home")
	testing.expect_value(t, back.reasoning_effort, "max")
}

// 目标：全局 config.json 给新会话提供默认值，缺的字段保留内置默认值，
// 交互/headless 的 max_turns 默认值仍然有效，坏文件回退到内置默认值。
@(test)
test_global_config_defaults :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	dir := join_path(temp, fmt.aprintf("config-{}", random_suffix(8)))
	defer os.remove_all(dir)
	make_dirs(dir)
	path := join_path(dir, "config.json")

	written := write_text(
		path,
		`{"model":"m1","api_base":"https://x/v1","bash_timeout_s":7,"max_turns":null}`,
	)
	testing.expect(t, written)
	headless := new_session_config(path, "/tmp/work", false)
	testing.expect_value(t, headless.model, "m1")
	testing.expect_value(t, headless.api_base, "https://x/v1")
	testing.expect_value(t, headless.bash_timeout_s, 7)
	testing.expect_value(t, headless.request_timeout_s, 600)
	testing.expect_value(t, headless.workdir, "/tmp/work")
	testing.expect_value(t, headless.max_turns, 0)

	// max_turns 没写时：headless 50，交互不限。
	testing.expect(t, write_text(path, `{"model":"m2","workdir":"/global/work"}`))
	headless = new_session_config(path, "/tmp/work", false)
	testing.expect_value(t, headless.model, "m2")
	testing.expect_value(t, headless.workdir, "/global/work")
	testing.expect_value(t, headless.max_turns, 50)
	interactive := new_session_config(path, "/tmp/work", true)
	testing.expect_value(t, interactive.max_turns, 0)

	// 文件不存在或坏掉时回退到内置默认值。
	built_in := default_config("/tmp/work", false)
	missing := new_session_config(join_path(dir, "missing.json"), "/tmp/work", false)
	testing.expect_value(t, missing.model, built_in.model)
	testing.expect(t, write_text(path, "not json"))
	broken := new_session_config(path, "/tmp/work", false)
	testing.expect_value(t, broken.model, built_in.model)
}

// 目标：format_commas 与 zero_pad 的输出格式。
@(test)
test_format_helpers :: proc(t: ^testing.T) {
	testing.expect_value(t, format_commas(0), "0")
	testing.expect_value(t, format_commas(999), "999")
	testing.expect_value(t, format_commas(1000), "1,000")
	testing.expect_value(t, format_commas(-1234567), "-1,234,567")
	testing.expect_value(t, zero_pad(7, 3), "007")
	testing.expect_value(t, zero_pad(1234, 3), "1234")
}

// 目标：parse_transcript 接受 {"items": [...]} 和裸数组，拒绝别的东西。
@(test)
test_parse_transcript :: proc(t: ^testing.T) {
	ok, items, _ := parse_transcript(bytes_of(`{"items": [{"type": "message"}]}`))
	testing.expect(t, ok)
	testing.expect_value(t, len(items), 1)
	ok, items, _ = parse_transcript(bytes_of(`[{"type": "message"}, {"type": "note"}]`))
	testing.expect(t, ok)
	testing.expect_value(t, len(items), 2)
	ok, _, _ = parse_transcript(bytes_of(`{"items": [1, 2]}`))
	testing.expect(t, !ok)
	ok, _, _ = parse_transcript(bytes_of(`not json`))
	testing.expect(t, !ok)
}

// 目标：invalid_arguments 挡住缺参数和类型不对的调用，放行合法的。
@(test)
test_invalid_arguments :: proc(t: ^testing.T) {
	cases := [?]struct {
		args:    string,
		invalid: bool,
	}{
		{`{"command": "ls"}`, false},
		{`{"command": "ls", "timeout_s": 5}`, false},
		{`{"command": "ls", "timeout_s": "5"}`, false},
		{`{"command": "ls", "timeout_s": null}`, false},
		{`{"command": "ls", "timeout_s": "5s"}`, true},
		{`{"timeout_s": 5}`, true},
		{`{"command": 5}`, true},
		{`"not an object"`, true},
	}
	for item in cases {
		value, parse_error := json.parse_string(item.args, .JSON5, true)
		testing.expect_value(t, parse_error, json.Error.None)
		_, invalid := invalid_arguments("bash", value)
		testing.expect_value(t, invalid, item.invalid)
	}
	value, parse_error := json.parse_string(`{"command": "ls", "timeout_s": null}`, .JSON5, true)
	testing.expect_value(t, parse_error, json.Error.None)
	object, _ := object_of(value)
	seconds, ok := timeout_from(object, 42)
	testing.expect(t, ok)
	testing.expect_value(t, seconds, 42)
}

// 目标：repair_utf8 把非法字节换成替换字符，合法文本原样返回。
@(test)
test_repair_utf8 :: proc(t: ^testing.T) {
	testing.expect_value(t, repair_utf8("plain"), "plain")
	builder := strings.builder_make()
	strings.write_byte(&builder, 'a')
	strings.write_byte(&builder, 0xff)
	strings.write_byte(&builder, 'b')
	broken := strings.to_string(builder)
	fixed := repair_utf8(broken)
	testing.expect(t, strings.contains(fixed, "a"))
	testing.expect(t, strings.contains(fixed, "b"))
	testing.expect_value(t, len(fixed), 5) // "a" + U+FFFD(3 字节) + "b"
}

// 目标：一个真会话目录里，被改过的 transcript.json 会在下一轮请求前被采纳，
// 而且本轮新加的 item 会接在被采纳的 item 之后。
// 方法：建一个临时会话，写两条 item，再手改文件成一条并加一条，调用后检查结果。
@(test)
test_transcript_edit_adoption :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-test-{}", random_suffix(8)))
	defer os.remove_all(home)

	agent := agent_new(home, true)
	defer delete(agent.notes)
	agent.cfg = default_config(home, true)
	append(&agent.items, provider_note("first"))
	testing.expect(t, save_transcript(&agent, true))

	// 人在这一轮里改文件：只留一条，再加一条自己的。
	edited := new_object(1)
	modified := new_array(2)
	append(&modified, provider_note("kept"))
	append(&modified, provider_user("added by hand", nil))
	edited["items"] = array_value(modified)
	_, written := write_json_file(transcript_path(&agent), edited)
	testing.expect(t, written)

	// 本轮本来还多了这一条，采纳编辑后应当接在最后。
	append(&agent.items, provider_note("from this turn"))
	load_transcript_if_edited(&agent)

	testing.expect_value(t, len(agent.items), 3)
	first, _ := object_of(agent.items[0])
	testing.expect_value(t, obj_string(first, "role", ""), "developer")
	testing.expect_value(t, agent.meta.transcript_edits, i64(1))
	last, _ := object_of(agent.items[2])
	testing.expect_value(t, obj_string(last, "role", ""), "developer")
}

// 目标：config.json 里的坏值不会让 agent 卡住（bash 超时有下限）。
@(test)
test_config_rejects_bad_timeout :: proc(t: ^testing.T) {
	object := config_to_json(default_config("/tmp", false))
	object["bash_timeout_s"] = json.Integer(0)
	object["request_timeout_s"] = json.Integer(-5)
	config := config_from_json(object, "/tmp")
	testing.expect_value(t, config.bash_timeout_s, 120)
	testing.expect_value(t, config.request_timeout_s, 600)
}

// 目标：宿主要求中断后 agent 看得到，清掉后恢复。
@(test)
test_interrupt_flag :: proc(t: ^testing.T) {
	agent: Agent
	testing.expect(t, !agent_interrupt_pending(&agent))
	agent_request_interrupt(&agent)
	testing.expect(t, agent_interrupt_pending(&agent))
	agent_clear_interrupt(&agent)
	testing.expect(t, !agent_interrupt_pending(&agent))
}

// 目标：被打断的回合会给空着的调用补一条结果，transcript 仍然合法，状态回到 idle。
// 方法：建临时会话，留下一个没有结果的 call，调用 interrupted() 后检查。
@(test)
test_interrupted_repairs_transcript :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-test-{}", random_suffix(8)))
	defer os.remove_all(home)

	agent := agent_new(home, true)
	defer delete(agent.notes)
	agent.cfg = default_config(home, true)
	append(&agent.items, provider_call_item("call_z"))
	interrupted(&agent)

	testing.expect_value(t, len(agent.items), 2)
	testing.expect_value(t, item_type(agent.items[1]), "function_call_output")
	result, _ := object_of(agent.items[1])
	testing.expect_value(t, obj_string(result, "output", ""), INTERRUPTED_RESULT)
	testing.expect_value(t, agent.meta.status, STATUS_IDLE)
}

// 目标：按 id 前缀找会话要求唯一匹配，session_latest 按 cwd 找最近会话。
@(test)
test_session_selection :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	root := join_path(temp, fmt.aprintf("sessions-{}", random_suffix(8)))
	defer os.remove_all(root)
	id1 := "20260101-000000-aaa111"
	id2 := "20260101-000000-aaa222"
	d1 := join_path(root, id1)
	d2 := join_path(root, id2)
	make_dirs(d1)
	make_dirs(d2)
	cwd1 := join_path(temp, fmt.aprintf("cwd1-{}", random_suffix(6)))
	cwd2 := join_path(temp, fmt.aprintf("cwd2-{}", random_suffix(6)))
	defer os.remove_all(cwd1)
	defer os.remove_all(cwd2)
	make_dirs(cwd1)
	make_dirs(cwd2)

	one := new_object(2)
	one["id"] = json.String(id1)
	one["cwd"] = json.String(absolute_path(cwd1))
	_, ok1 := write_json_file(join_path(d1, "session.json"), one)
	two := new_object(2)
	two["id"] = json.String(id2)
	two["cwd"] = json.String(absolute_path(cwd2))
	_, ok2 := write_json_file(join_path(d2, "session.json"), two)
	testing.expect(t, ok1 && ok2)

	_, ambiguous := session_find_in(root, "20260101-000000-aaa")
	testing.expect(t, !ambiguous)
	found, unique := session_find_in(root, "20260101-000000-aaa1")
	testing.expect(t, unique)
	testing.expect(t, equal_path(found, d1))
	latest, has_latest := session_latest_in(root, cwd1)
	testing.expect(t, has_latest)
	testing.expect(t, equal_path(latest, d1))
	_, none := session_latest_in(root, temp)
	testing.expect(t, !none)
}

// 目标：project_files 只认 AGENTS.md，不认 CLAUDE.md。
@(test)
test_project_files_ignores_claude_md :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	base := join_path(temp, fmt.aprintf("claude-{}", random_suffix(8)))
	defer os.remove_all(base)
	make_dirs(join_path(base, ".git"))
	write_text(join_path(base, "CLAUDE.md"), "claude only")
	testing.expect_value(t, len(project_files(base)), 0)
	write_text(join_path(base, "AGENTS.md"), "agents")
	found := project_files(base)
	testing.expect_value(t, len(found), 1)
	testing.expect(t, equal_path(found[0], join_path(base, "AGENTS.md")))
}

// 目标：context_files 为 false 时不拼全局和项目记忆；为 true 时用 append_context 标签包装。
@(test)
test_context_files_switch :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	base := join_path(temp, fmt.aprintf("ctx-{}", random_suffix(8)))
	defer os.remove_all(base)
	make_dirs(join_path(base, ".git"))
	write_text(join_path(base, "AGENTS.md"), "project rules")
	project_path := display_path(join_path(base, "AGENTS.md"))

	off := prompt_sections(base, false)
	for section in off {
		testing.expect(t, !strings.contains(section, "<append_context"))
		testing.expect(t, !strings.contains(section, "## Global memory"))
		testing.expect(t, !strings.contains(section, "## Project memory"))
	}

	on := prompt_sections(base, true)
	found_project := false
	for section in on {
		if strings.contains(section, project_path) {
			found_project = true
			testing.expect(t, strings.contains(section, "## Project memory"))
			testing.expect(t, strings.contains(section, fmt.aprintf(`<append_context path="{}">`, escape_xml(project_path))))
			testing.expect(t, strings.contains(section, "project rules"))
			testing.expect(t, strings.contains(section, "</append_context>"))
		}
	}
	testing.expect(t, found_project)
}

// 目标：仓库根就是 cwd（或不在 git 仓库里）时，project_files 不会走到仓库外面。
@(test)
test_project_files_stops_at_repo_root :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	base := join_path(temp, fmt.aprintf("pf-{}", random_suffix(8)))
	defer os.remove_all(base)
	repo := join_path(base, "repo")
	sub := join_path(repo, "sub")
	make_dirs(join_path(repo, ".git"))
	make_dirs(sub)
	write_text(join_path(base, "AGENTS.md"), "outer")
	write_text(join_path(repo, "AGENTS.md"), "inner")
	write_text(join_path(sub, "AGENTS.md"), "sub")

	at_root := project_files(repo)
	testing.expect_value(t, len(at_root), 1)
	testing.expect(t, equal_path(at_root[0], join_path(repo, "AGENTS.md")))
	at_sub := project_files(sub)
	testing.expect_value(t, len(at_sub), 2)
	testing.expect(t, equal_path(at_sub[0], join_path(repo, "AGENTS.md")))
	testing.expect(t, equal_path(at_sub[1], join_path(sub, "AGENTS.md")))
}

// 目标：find_images 先看大小，太大和不是图片的文件只报问题、不读成图片。
@(test)
test_find_images_limits :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	dir := join_path(temp, fmt.aprintf("img-{}", random_suffix(8)))
	defer os.remove_all(dir)
	make_dirs(dir)
	png_signature := [?]u8{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a}
	big := make([]u8, 16)
	copy(big, png_signature[:])
	testing.expect(t, write_bytes_atomic(join_path(dir, "big.png"), big))
	fake := [?]u8{'t', 'e', 'x', 't', 'd', 'a', 't', 'a'}
	testing.expect(t, write_bytes_atomic(join_path(dir, "fake.png"), fake[:]))
	testing.expect(t, write_bytes_atomic(join_path(dir, "good.png"), png_signature[:]))

	found, problems := find_images("look at big.png fake.png good.png", dir, 10)
	testing.expect_value(t, len(found), 1)
	testing.expect_value(t, len(problems), 2)
	delete(found)
	delete(problems)
}

// 目标：parse_response 把 401、非 JSON、error 对象都变成对的 Api_Error，正常回复能解析。
@(test)
test_parse_response :: proc(t: ^testing.T) {
	_, err_401, ok_401 := parse_response(401, `{"error":{"message":"bad key"}}`)
	testing.expect(t, !ok_401)
	testing.expect_value(t, err_401.status, 401)
	testing.expect_value(t, err_401.body, `{"error":{"message":"bad key"}}`)

	_, err_json, ok_json := parse_response(200, "not json")
	testing.expect(t, !ok_json)
	testing.expect_value(t, err_json.status, 200)
	testing.expect(t, strings.contains(err_json.body, "not JSON"))

	_, err_object, ok_object := parse_response(200, `{"error":{"message":"boom"}}`)
	testing.expect(t, !ok_object)
	testing.expect_value(t, err_object.status, 200)
	testing.expect(t, strings.contains(err_object.body, "boom"))

	parsed, _, ok_reply := parse_response(200, `{"id":"r1","output":[]}`)
	testing.expect(t, ok_reply)
	object, is_object := object_of(parsed)
	testing.expect(t, is_object)
	testing.expect_value(t, obj_string(object, "id", ""), "r1")
}

// 目标：meta.json 缺失但 transcript.json 还在时，仍算续上，旧对话不被覆盖。
@(test)
test_missing_meta_keeps_transcript :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-test-{}", random_suffix(8)))
	defer os.remove_all(home)

	first := agent_new(home, true)
	first.cfg = default_config(home, true)
	append(&first.items, provider_note("keep me"))
	testing.expect(t, save_transcript(&first, true))

	second := agent_new(home, true)
	resumed := start(&second)
	testing.expect(t, resumed)
	testing.expect_value(t, len(second.items), 1)
	first_item, _ := object_of(second.items[0])
	content, _ := obj_array(first_item, "content")
	part, _ := object_of(content[0])
	testing.expect_value(t, obj_string(part, "text", ""), "keep me")
}

// 目标：同一轮里连续采纳两次 transcript 编辑，不会把第一次编辑的 item 再重复一次。
@(test)
test_double_transcript_edit_no_duplicates :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-test-{}", random_suffix(8)))
	defer os.remove_all(home)

	agent := agent_new(home, true)
	agent.cfg = default_config(home, true)
	append(&agent.items, provider_note("a"))
	append(&agent.items, provider_note("b"))
	testing.expect(t, save_transcript(&agent, true))

	write_transcript_labels(transcript_path(&agent), []string{"x1", "x2", "x3", "x4"})
	append(&agent.items, provider_note("tail"))
	load_transcript_if_edited(&agent)
	write_transcript_labels(transcript_path(&agent), []string{"y1", "y2", "y3"})
	load_transcript_if_edited(&agent)

	testing.expect_value(t, len(agent.items), 4)
	expected := [?]string{"y1", "y2", "y3", "tail"}
	for index in 0 ..< 4 {
		object, _ := object_of(agent.items[index])
		content, _ := obj_array(object, "content")
		part, _ := object_of(content[0])
		testing.expect_value(t, obj_string(part, "text", ""), expected[index])
	}
}

// write_transcript_labels 把一个 item 列表写进 transcript.json，方便测试外部修改。
@(private)
write_transcript_labels :: proc(path: string, labels: []string) {
	document := new_object(1)
	items := new_array(len(labels))
	for label in labels {
		append(&items, provider_note(label))
	}
	document["items"] = array_value(items)
	_, _ = write_json_file(path, document)
}

// Hang_Server 是一个只接受连接、不回复的本地 HTTP 桩。
@(private)
Hang_Server :: struct {
	sock: net.TCP_Socket,
	done: u32,
}

@(private)
serve_hang :: proc(data: rawptr) {
	server := cast(^Hang_Server)data
	client, _, accept_error := net.accept_tcp(server.sock)
	if accept_error != nil {
		return
	}
	for intrinsics.atomic_load(&server.done) == 0 {
		time.sleep(20 * time.Millisecond)
	}
	net.close(client)
}

@(private)
interrupt_after :: proc(data: rawptr) {
	agent := cast(^Agent)data
	time.sleep(150 * time.Millisecond)
	agent_request_interrupt(agent)
}

// 目标：模型请求等待回复时，中断请求能让 libcurl 立刻返回 interrupted。
@(test)
test_interrupt_aborts_provider_call :: proc(t: ^testing.T) {
	server_sock, listen_error := net.listen_tcp(
		net.Endpoint{address = net.IP4_Loopback, port = 0},
	)
	testing.expect(t, listen_error == nil)
	bound, bound_error := net.bound_endpoint(server_sock)
	testing.expect(t, bound_error == nil)

	server := Hang_Server{sock = server_sock}
	agent: Agent
	config := default_config("/tmp", false)
	config.api_base = fmt.aprintf("http://127.0.0.1:{}/v1", bound.port)
	config.request_timeout_s = 2

	server_thread := thread.create_and_start_with_data(&server, serve_hang)
	interrupt_thread := thread.create_and_start_with_data(&agent, interrupt_after)
	started := now_unix()
	_, api_error, ok := provider_call(config, nil, tools_array(), "test", "", &agent.interrupt)
	elapsed := now_unix() - started
	intrinsics.atomic_store(&server.done, 1)
	thread.join(interrupt_thread)
	thread.join(server_thread)
	thread.destroy(interrupt_thread)
	thread.destroy(server_thread)
	net.close(server_sock)

	testing.expect(t, !ok)
	testing.expect_value(t, api_error.body, "interrupted")
	testing.expect(t, elapsed < 1.5)
}

// 目标：正在跑的 bash 命令能被中断请求停掉，不必等它跑完或超时。
@(test)
test_interrupt_stops_bash :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-test-{}", random_suffix(8)))
	defer os.remove_all(home)
	workdir := join_path(home, "work")
	make_dirs(workdir)
	agent := agent_new(home, false)
	agent.cfg = default_config(workdir, false)
	agent.cfg.bash_timeout_s = 10
	args_value, parse_error := json.parse_string(`{"command": "sleep 5"}`, .JSON5, true)
	testing.expect_value(t, parse_error, json.Error.None)

	interrupt_thread := thread.create_and_start_with_data(&agent, interrupt_after)
	started := now_unix()
	_, was_interrupted := run_bash(&agent, args_value, 1)
	elapsed := now_unix() - started
	thread.join(interrupt_thread)
	thread.destroy(interrupt_thread)

	testing.expect(t, was_interrupted)
	testing.expect(t, elapsed < 3)
}

// 目标：provider_digest 保留未知 item（如 reasoning），并把 refusal 文本算进回复。
@(test)
test_provider_digest_refusal_and_unknown :: proc(t: ^testing.T) {
	response := `{
		"status": "completed",
		"output": [
			{"type": "reasoning", "id": "rs_1", "encrypted_content": "abc"},
			{"type": "message", "role": "assistant", "content": [
				{"type": "refusal", "refusal": "I cannot help with that."}
			]}
		]
	}`
	value, parse_error := json.parse_string(response, .JSON5, true)
	testing.expect_value(t, parse_error, json.Error.None)
	digest := provider_digest(value)
	testing.expect_value(t, len(digest.items), 2)
	testing.expect_value(t, item_type(digest.items[0]), "reasoning")
	testing.expect_value(t, digest.text, "I cannot help with that.")
	message, _ := object_of(digest.items[1])
	content, _ := obj_array(message, "content")
	part, _ := object_of(content[0])
	testing.expect_value(t, obj_string(part, "type", ""), "output_text")
}

// 目标：provider_digest 从 reasoning item 里取出思考摘要，item 本身原样保留。
// 方法：summary 放两段 summary_text，另加一段 content 里的 reasoning_text。
@(test)
test_provider_digest_reasoning_summary :: proc(t: ^testing.T) {
	response := `{
		"status": "completed",
		"output": [
			{"type": "reasoning", "id": "rs_1", "summary": [
				{"type": "summary_text", "text": "先看文件"},
				{"type": "summary_text", "text": "再跑测试"}
			], "content": [
				{"type": "reasoning_text", "text": "补一条"}
			]}
		]
	}`
	value, parse_error := json.parse_string(response, .JSON5, true)
	testing.expect_value(t, parse_error, json.Error.None)
	digest := provider_digest(value)
	testing.expect_value(t, len(digest.items), 1)
	testing.expect_value(t, item_type(digest.items[0]), "reasoning")
	testing.expect_value(t, digest.thought, "先看文件\n再跑测试\n补一条")
	testing.expect_value(t, digest.text, "")
}

// HTTP 桩：按顺序收下每个请求，回一个固定 JSON。
@(private)
Fake_Server :: struct {
	sock:      net.TCP_Socket,
	responses: []string,
}

@(private)
parse_http_headers :: proc(headers: string) -> (content_length: int, expect_continue: bool) {
	lower := strings.to_lower(headers, context.allocator)
	defer delete(lower)
	expect_continue = strings.contains(lower, "expect: 100-continue")
	for line in strings.split_lines(lower) {
		if strings.has_prefix(line, "content-length:") {
			value := strings.trim_space(line[len("content-length:"):])
			n := 0
			for ch in value {
				if ch < '0' || ch > '9' {
					break
				}
				n = n * 10 + int(ch - '0')
			}
			return n, expect_continue
		}
	}
	return 0, expect_continue
}

@(private)
send_all :: proc(sock: net.TCP_Socket, data: []byte) {
	written := 0
	for written < len(data) {
		n, send_error := net.send_tcp(sock, data[written:])
		if send_error != nil || n <= 0 {
			return
		}
		written += n
	}
}

@(private)
serve_fake :: proc(data: rawptr) {
	server := cast(^Fake_Server)data
	// 线程自己的临时分配器，别和其它线程共用。
	context.temp_allocator = context.allocator
	for response in server.responses {
		client, _, accept_error := net.accept_tcp(server.sock)
		if accept_error != nil {
			return
		}
		buf := make([dynamic]u8, 0, 4096)
		tmp: [4096]u8
		header_end := -1
		content_length := 0
		sent_continue := false
		for {
			n, recv_error := net.recv_tcp(client, tmp[:])
			if recv_error != nil || n <= 0 {
				break
			}
			append(&buf, ..tmp[:n])
			if header_end < 0 {
				header_index := strings.index(string(buf[:]), "\r\n\r\n")
				if header_index >= 0 {
					header_end = header_index + 4
					expect_continue := false
					content_length, expect_continue = parse_http_headers(
						string(buf[:header_index]),
					)
					if expect_continue && !sent_continue {
						sent_continue = true
						cont := "HTTP/1.1 100 Continue\r\n\r\n"
						send_all(client, transmute([]byte)cont)
					}
				}
			}
			if header_end >= 0 && len(buf) >= header_end + content_length {
				break
			}
		}
		reply := fmt.aprintf(
			"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
			len(response),
			response,
		)
		send_all(client, transmute([]byte)reply)
		net.close(client)
	}
}

// 目标：run_turn 跑完“调用 bash -> 拿到结果 -> 再问模型 -> 结束”的一整轮。
@(test)
test_run_turn_tool_loop :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-turn-{}", random_suffix(8)))
	defer os.remove_all(home)
	workdir := join_path(home, "work")
	make_dirs(workdir)

	server_sock, listen_error := net.listen_tcp(
		net.Endpoint{address = net.IP4_Loopback, port = 0},
	)
	testing.expect(t, listen_error == nil)
	defer net.close(server_sock)
	bound, bound_error := net.bound_endpoint(server_sock)
	testing.expect(t, bound_error == nil)
	first_response :=
		`{"id":"r1","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"running"}]},{"type":"function_call","id":"fc1","call_id":"call_1","name":"bash","arguments":"{\"command\":\"echo hi\"}"}]}`
	second_response :=
		`{"id":"r2","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"all done"}]}]}`
	responses := [?]string{first_response, second_response}
	server := Fake_Server{sock = server_sock, responses = responses[:]}
	server_thread := thread.create_and_start_with_data(&server, serve_fake)

	agent := agent_new(home, false)
	testing.expect(t, !start(&agent))
	agent.cfg.workdir = workdir
	agent.cfg.api_base = fmt.aprintf("http://127.0.0.1:{}/v1", bound.port)
	agent.cfg.request_timeout_s = 5
	ask(&agent, "say hi")
	result := run_turn(&agent)

	thread.join(server_thread)
	thread.destroy(server_thread)

	testing.expect_value(t, result.status, STATUS_DONE)
	testing.expect_value(t, result.summary, "all done")
	found_output := false
	for item in agent.items {
		if item_type(item) == "function_call_output" {
			object, _ := object_of(item)
			if strings.contains(obj_string(object, "output", ""), "hi") {
				found_output = true
			}
		}
	}
	testing.expect(t, found_output)
}

// 目标：连续 3 次 incomplete 响应会以错误结束，不会无限重试。
@(test)
test_incomplete_replies_stop :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-inc-{}", random_suffix(8)))
	defer os.remove_all(home)
	workdir := join_path(home, "work")
	make_dirs(workdir)

	server_sock, listen_error := net.listen_tcp(
		net.Endpoint{address = net.IP4_Loopback, port = 0},
	)
	testing.expect(t, listen_error == nil)
	defer net.close(server_sock)
	bound, bound_error := net.bound_endpoint(server_sock)
	testing.expect(t, bound_error == nil)
	one_incomplete :=
		`{"id":"r","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"part"}]}]}`
	responses := [?]string{one_incomplete, one_incomplete, one_incomplete}
	server := Fake_Server{sock = server_sock, responses = responses[:]}
	server_thread := thread.create_and_start_with_data(&server, serve_fake)

	agent := agent_new(home, true)
	testing.expect(t, !start(&agent))
	agent.cfg.workdir = workdir
	agent.cfg.api_base = fmt.aprintf("http://127.0.0.1:{}/v1", bound.port)
	agent.cfg.request_timeout_s = 5
	ask(&agent, "write a lot")
	result := run_turn(&agent)

	thread.join(server_thread)
	thread.destroy(server_thread)

	testing.expect_value(t, result.status, STATUS_ERROR)
	testing.expect(t, strings.contains(result.summary, "incomplete"))
}

// 目标：skill 只能由 /skill:名称 启动，旧的 /名称 不再生效。
@(test)
test_expand_skill_prefix :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	cwd := join_path(temp, fmt.aprintf("omf-skill-{}", random_suffix(8)))
	defer os.remove_all(cwd)
	skill_dir := join_path(cwd, ".omf", "skills", "demo-skill")
	testing.expect(t, make_dirs(skill_dir))
	testing.expect(
		t,
		write_text(join_path(skill_dir, "SKILL.md"), "---\nname: demo-skill\ndescription: demo\n---\n"),
	)

	expanded, ok := expand_skill(cwd, "/skill:demo-skill do it")
	testing.expect(t, ok)
	testing.expect(t, strings.contains(expanded, "Use the `demo-skill` skill"))
	testing.expect(t, strings.contains(expanded, "do it"))

	_, old_ok := expand_skill(cwd, "/demo-skill")
	testing.expect(t, !old_ok)
	_, bare_ok := expand_skill(cwd, "skill:demo-skill")
	testing.expect(t, !bare_ok)
	_, empty_ok := expand_skill(cwd, "/skill:")
	testing.expect(t, !empty_ok)
}
