// 几个不依赖网络和终端的小测试：跑 `odin test internal/omf -collection:omf=internal`。
package omf

import "base:intrinsics"
import "core:encoding/json"
import "core:net"
import "core:os"
import "core:fmt"
import "core:mem"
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
	testing.expect(t, os.remove(join_path(first.state_dir, "meta.json")) == nil)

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
// statuses 可选，缺省全是 200。
@(private)
Fake_Server :: struct {
	sock:          net.TCP_Socket,
	responses:     []string,
	statuses:      []int,
	content_types: []string,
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
	for response, index in server.responses {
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
		status := 200
		reason := "OK"
		if index < len(server.statuses) && server.statuses[index] > 0 {
			status = server.statuses[index]
			reason = "Error"
		}
		content_type := "application/json"
		if index < len(server.content_types) && len(server.content_types[index]) > 0 {
			content_type = server.content_types[index]
		}
		reply := fmt.aprintf(
			"HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
			status,
			reason,
			content_type,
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

Event_Log :: struct {
	delta_reply: [dynamic]u8,
	reply:       string,
	reply_count: int,
}

@(private)
record_agent_events :: proc(user_data: rawptr, event: Agent_Event) {
	log := cast(^Event_Log)user_data
	#partial switch event.kind {
	case .Reply_Delta:
		append(&log.delta_reply, ..transmute([]u8)event.text)
	case .Reply:
		log.reply = event.text
		log.reply_count += 1
	}
}

// 目标：SSE 回复边收边发 Reply_Delta，最终回复通过 Reply 发出，结果和普通 JSON 一样。
@(test)
test_streaming_sse_reply :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-sse-{}", random_suffix(8)))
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

	stream := "event: response.created\n" +
		"data: {\"type\":\"response.created\",\"response\":{\"id\":\"r1\",\"status\":\"in_progress\",\"output\":[]}}\n\n" +
		"event: response.output_item.added\n" +
		"data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[]}}\n\n" +
		"event: response.output_text.delta\n" +
		"data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"hel\"}\n\n" +
		"event: response.output_text.delta\n" +
		"data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"lo\"}\n\n" +
		"event: response.completed\n" +
		"data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"hello\"}]}],\"usage\":{\"input_tokens\":3,\"output_tokens\":2}}}\n\n"
	responses := [?]string{stream}
	content_types := [?]string{"text/event-stream"}
	server := Fake_Server {
		sock          = server_sock,
		responses     = responses[:],
		content_types = content_types[:],
	}
	server_thread := thread.create_and_start_with_data(&server, serve_fake)

	agent := agent_new(home, false)
	testing.expect(t, !start(&agent))
	agent.cfg.workdir = workdir
	agent.cfg.api_base = fmt.aprintf("http://127.0.0.1:{}/v1", bound.port)
	agent.cfg.request_timeout_s = 5
	log := Event_Log{delta_reply = make([dynamic]u8, 0, 16)}
	agent_on_event(&agent, record_agent_events, &log)
	ask(&agent, "say hi")
	result := run_turn(&agent)

	thread.join(server_thread)
	thread.destroy(server_thread)

	testing.expect_value(t, result.status, STATUS_DONE)
	testing.expect_value(t, result.summary, "hello")
	testing.expect_value(t, string(log.delta_reply[:]), "hello")
	testing.expect_value(t, log.reply_count, 1)
	testing.expect_value(t, log.reply, "hello")
}

Delta_Log :: struct {
	reply:   [dynamic]u8,
	thought: [dynamic]u8,
}

@(private)
record_deltas :: proc(user_data: rawptr, kind: Delta_Kind, text: string) {
	log := cast(^Delta_Log)user_data
	if kind == .Reply {
		append(&log.reply, ..transmute([]u8)text)
	} else {
		append(&log.thought, ..transmute([]u8)text)
	}
}

// 目标：SSE 解析器能处理任意切分的字节、思考增量和终结事件。
@(test)
test_sse_parser_chunks :: proc(t: ^testing.T) {
	stream := "event: response.reasoning_summary_text.delta\n" +
		"data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"先看\"}\n\n" +
		": keepalive\n\n" +
		"event: response.output_text.delta\n" +
		"data: {\"type\":\"response.output_text.delta\",\"delta\":\"ok\"}\n\n" +
		"event: response.completed\n" +
		"data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}\n\n"
	log := Delta_Log {
		reply   = make([dynamic]u8, 0, 16),
		thought = make([dynamic]u8, 0, 16),
	}
	state: SSE_State
	sse_init(&state, record_deltas, &log)
	bytes := transmute([]u8)stream
	step := 7
	for start := 0; start < len(bytes); start += step {
		end := min(start + step, len(bytes))
		sse_feed(&state, bytes[start:end])
	}
	final, api_error, ok := sse_result(&state, 200, stream)
	testing.expect(t, ok)
	testing.expect_value(t, api_error.status, 0)
	testing.expect_value(t, string(log.thought[:]), "先看")
	testing.expect_value(t, string(log.reply[:]), "ok")
	object, is_object := object_of(final)
	testing.expect(t, is_object)
	testing.expect_value(t, obj_string(object, "status", ""), "completed")
}

// 目标：正常追加时 transcript.json 只写新增部分，last_good 也跟着增量更新。
@(test)
test_transcript_incremental_append :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect(t, temp_error == nil)
	home := join_path(temp, fmt.aprintf("omf-inc-write-{}", random_suffix(8)))
	defer os.remove_all(home)
	agent := agent_new(home, true)
	agent.cfg = default_config(home, true)
	append_item(&agent, provider_note("one"))
	testing.expect(t, save_transcript(&agent, true))
	before, before_ok := read_text(transcript_path(&agent))
	testing.expect(t, before_ok)
	testing.expect(t, strings.has_prefix(before, TRANSCRIPT_HEAD))
	testing.expect(t, strings.has_suffix(before, TRANSCRIPT_TAIL))

	append_item(&agent, provider_note("two"))
	append_item(&agent, provider_note("three"))
	testing.expect(t, save_transcript(&agent, false))
	after, after_ok := read_text(transcript_path(&agent))
	testing.expect(t, after_ok)
	old_prefix := before[:len(before) - len(TRANSCRIPT_TAIL)]
	testing.expect(t, strings.has_prefix(after, old_prefix))
	testing.expect(t, strings.has_suffix(after, TRANSCRIPT_TAIL))
	testing.expect_value(t, agent.transcript_sha, sha3_hex(after))
	testing.expect_value(t, agent.transcript_size, i64(len(after)))

	value, read_ok := read_json_file(transcript_path(&agent))
	testing.expect(t, read_ok)
	object, _ := object_of(value)
	items, _ := obj_array(object, "items")
	testing.expect_value(t, len(items), 3)
	testing.expect_value(t, item_text(items[2]), "three")

	append_item(&agent, provider_note("four"))
	testing.expect(t, save_transcript(&agent, true))
	good_text, good_ok := read_text(join_path(agent.state_dir, "transcript.last_good.json"))
	testing.expect(t, good_ok)
	current_text, current_ok := read_text(transcript_path(&agent))
	testing.expect(t, current_ok)
	testing.expect_value(t, good_text, current_text)
}

// 目标：旧会话 meta.json 里保存的是 SHA-256 摘要时，续会话仍能识别内容未改动。
@(test)
test_legacy_sha256_meta_is_accepted :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect(t, temp_error == nil)
	home := join_path(temp, fmt.aprintf("omf-legacy-{}", random_suffix(8)))
	defer os.remove_all(home)
	agent := agent_new(home, true)
	agent.cfg = default_config(home, true)
	append_item(&agent, provider_note("kept"))
	testing.expect(t, save_transcript(&agent, true))
	text, text_ok := read_text(transcript_path(&agent))
	testing.expect(t, text_ok)
	meta_path := join_path(agent.state_dir, "meta.json")
	meta_value, meta_ok := read_json_file(meta_path)
	testing.expect(t, meta_ok)
	meta_object, _ := object_of(meta_value)
	meta_object["transcript_sha"] = json.String(sha256_hex(text))
	_, written := write_json_file(meta_path, meta_object)
	testing.expect(t, written)

	resumed := agent_new(home, true)
	testing.expect(t, start(&resumed))
	testing.expect_value(t, len(resumed.items), 1)
	testing.expect_value(t, item_text(resumed.items[0]), "kept")
	testing.expect_value(t, resumed.transcript_sha, sha3_hex(text))
	testing.expect_value(t, resumed.meta.transcript_edits, i64(0))
}

// 目标：transcript.json 被截断时，续会话从 last_good 恢复内容，下一次保存修复文件。
@(test)
test_truncated_transcript_recovers_last_good :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect(t, temp_error == nil)
	home := join_path(temp, fmt.aprintf("omf-trunc-{}", random_suffix(8)))
	defer os.remove_all(home)
	first := agent_new(home, true)
	first.cfg = default_config(home, true)
	append_item(&first, provider_note("accepted"))
	testing.expect(t, save_transcript(&first, true))
	truncated := write_bytes_atomic(transcript_path(&first), transmute([]byte)string(`{"items": [`))
	testing.expect(t, truncated)

	resumed := agent_new(home, true)
	testing.expect(t, start(&resumed))
	testing.expect_value(t, len(resumed.items), 1)
	testing.expect_value(t, item_text(resumed.items[0]), "accepted")
	load_transcript_if_edited(&resumed)
	testing.expect(t, save_transcript(&resumed, true))
	value, read_ok := read_json_file(transcript_path(&resumed))
	testing.expect(t, read_ok)
	object, _ := object_of(value)
	items, _ := obj_array(object, "items")
	testing.expect_value(t, len(items), 1)
	testing.expect_value(t, item_text(items[0]), "accepted")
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

// item_text 取消息类 item 的第一段文本，方便检查 transcript 里留下了什么。
@(private)
item_text :: proc(item: json.Value) -> string {
	object, ok := object_of(item)
	if !ok {
		return ""
	}
	content, has_content := obj_array(object, "content")
	if !has_content || len(content) == 0 {
		return ""
	}
	part, is_object := object_of(content[0])
	if !is_object {
		return ""
	}
	return obj_string(part, "text", "")
}

// 目标：Windows 上命令经环境变量交给 Git Bash，长命令走临时文件，WSL 的启动器不算。
@(test)
test_shell_invocation :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		testing.expect(t, is_wsl_launcher(`C:\Windows\System32\bash.exe`))
		testing.expect(t, is_wsl_launcher("C:/Windows/System32/bash.exe"))
		testing.expect(t, !is_wsl_launcher(`C:\Program Files\Git\bin\bash.exe`))
		command := `printf 'a\\b'`
		argv, env, file, ok := shell_invocation(`C:\Program Files\Git\bin\bash.exe`, command)
		testing.expect(t, ok)
		testing.expect_value(t, len(argv), 3)
		testing.expect_value(t, argv[1], "-lc")
		testing.expect(t, strings.contains(argv[2], "__OMF_COMMAND"))
		testing.expect(t, env_has(env, "CHERE_INVOKING"))
		testing.expect_value(t, file, "")
		found_command := false
		expected := strings.concatenate({"__OMF_COMMAND=", command})
		for entry in env {
			if entry == expected {
				found_command = true
			}
		}
		testing.expect(t, found_command)

		long := strings.concatenate({"echo ", strings.repeat("x", 31000)})
		argv, env, file, ok = shell_invocation(`C:\Program Files\Git\bin\bash.exe`, long)
		testing.expect(t, ok)
		testing.expect(t, file != "")
		defer os.remove(file)
		testing.expect(t, os.is_file(file))
		testing.expect(t, !env_has(env, "__OMF_COMMAND"))
		testing.expect(t, env_has(env, "__OMF_COMMAND_FILE"))
		if path, found := find_bash(); found {
			testing.expect(t, !is_wsl_launcher(path))
		}
	} else {
		argv, env, file, ok := shell_invocation("bash", "echo hi")
		testing.expect(t, ok)
		testing.expect_value(t, len(argv), 3)
		testing.expect_value(t, argv[2], "echo hi")
		testing.expect(t, env == nil)
		testing.expect_value(t, file, "")
	}
}

// 目标：手动编辑还没被服务接受时，save_transcript 不改写 last_good。
@(test)
test_edit_pending_keeps_last_good :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-pending-{}", random_suffix(8)))
	defer os.remove_all(home)
	agent := agent_new(home, true)
	agent.cfg = default_config(home, true)
	append_item(&agent, provider_note("accepted"))
	testing.expect(t, save_transcript(&agent, true))

	write_transcript_labels(transcript_path(&agent), []string{"edited"})
	load_transcript_if_edited(&agent)
	testing.expect(t, agent.edited_pending)
	testing.expect(t, save_transcript(&agent, true))
	good_value, good_ok := read_json_file(join_path(agent.state_dir, "transcript.last_good.json"))
	testing.expect(t, good_ok)
	good_object, _ := object_of(good_value)
	good_items, _ := obj_array(good_object, "items")
	testing.expect_value(t, len(good_items), 1)
	testing.expect_value(t, item_text(good_items[0]), "accepted")

	// 服务接受后，下一次保存才更新 last_good。
	agent.edited_pending = false
	testing.expect(t, save_transcript(&agent, true))
	good_value, good_ok = read_json_file(join_path(agent.state_dir, "transcript.last_good.json"))
	testing.expect(t, good_ok)
	good_object, _ = object_of(good_value)
	good_items, _ = obj_array(good_object, "items")
	testing.expect_value(t, item_text(good_items[0]), "edited")
}

// image_user_item 构造一条只带一张图片的用户消息，模拟模型在 transcript.json 里追加图片。
@(private)
image_user_item :: proc() -> json.Value {
	image := new_object(2)
	image["type"] = json.String("input_image")
	image["image_url"] = json.String("data:image/png;base64,AAAA")
	content := new_array(1)
	append(&content, object_value(image))
	message := new_object(3)
	message["type"] = json.String("message")
	message["role"] = json.String("user")
	message["content"] = array_value(content)
	return object_value(message)
}

// 目标：本轮工具执行后，只在末尾追加图片的编辑接在本轮输出之后，保持已有前缀不变；
// 不是图片的编辑仍插在本轮输出之前。
@(test)
test_mid_turn_image_edit_follows_output :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-view-{}", random_suffix(8)))
	defer os.remove_all(home)
	agent := agent_new(home, true)
	agent.cfg = default_config(home, true)
	append_item(&agent, provider_note("prefix"))
	testing.expect(t, save_transcript(&agent, true))
	append_item(&agent, provider_note("turn output"))

	document := new_object(1)
	edited_items := new_array(2)
	append(&edited_items, provider_note("prefix"))
	append(&edited_items, image_user_item())
	document["items"] = array_value(edited_items)
	_, written := write_json_file(transcript_path(&agent), document)
	testing.expect(t, written)

	load_transcript_if_edited(&agent, mid_turn = true)
	testing.expect_value(t, len(agent.items), 3)
	testing.expect_value(t, item_text(agent.items[0]), "prefix")
	testing.expect_value(t, item_text(agent.items[1]), "turn output")
	testing.expect(t, image_message(agent.items[2]))

	// 不是只在末尾追加图片的编辑：仍然接在本轮输出之前。
	home2 := join_path(temp, fmt.aprintf("omf-view-{}", random_suffix(8)))
	defer os.remove_all(home2)
	other := agent_new(home2, true)
	other.cfg = default_config(home2, true)
	append_item(&other, provider_note("prefix"))
	testing.expect(t, save_transcript(&other, true))
	append_item(&other, provider_note("turn output"))
	write_transcript_labels(transcript_path(&other), []string{"prefix", "edited"})
	load_transcript_if_edited(&other, mid_turn = true)
	testing.expect_value(t, len(other.items), 3)
	testing.expect_value(t, item_text(other.items[1]), "edited")
	testing.expect_value(t, item_text(other.items[2]), "turn output")
}

// 目标：服务拒绝被改过的 transcript 时，恢复上次被接受的版本，并保留本轮新加的消息。
@(test)
test_rejected_transcript_edit_restores_last_good :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-revert-{}", random_suffix(8)))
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
	rejected := `{"error":{"message":"invalid input","type":"invalid_request_error"}}`
	accepted :=
		`{"id":"r2","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok after revert"}]}]}`
	responses := [?]string{rejected, accepted}
	statuses := [?]int{400, 200}
	server := Fake_Server {
		sock      = server_sock,
		responses = responses[:],
		statuses  = statuses[:],
	}
	server_thread := thread.create_and_start_with_data(&server, serve_fake)

	agent := agent_new(home, false)
	testing.expect(t, !start(&agent))
	agent.cfg.workdir = workdir
	agent.cfg.api_base = fmt.aprintf("http://127.0.0.1:{}/v1", bound.port)
	agent.cfg.request_timeout_s = 5
	append_item(&agent, provider_note("accepted baseline"))
	testing.expect(t, save_transcript(&agent, true))
	write_transcript_labels(transcript_path(&agent), []string{"edited by hand"})

	result := submit(&agent, "new question")

	thread.join(server_thread)
	thread.destroy(server_thread)

	testing.expect_value(t, result.status, STATUS_DONE)
	testing.expect_value(t, result.summary, "ok after revert")
	testing.expect_value(t, item_text(agent.items[0]), "accepted baseline")
	found_question := false
	found_edited := false
	for item in agent.items {
		text := item_text(item)
		if text == "new question" {
			found_question = true
		}
		if strings.contains(text, "edited by hand") {
			found_edited = true
		}
	}
	testing.expect(t, found_question)
	testing.expect(t, !found_edited)
}

// 目标：服务在 input_transformations 里说丢掉了某条 reasoning 时，transcript 里也删掉它。
@(test)
test_run_turn_prunes_removed_reasoning :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-prune-{}", random_suffix(8)))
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
	response :=
		`{"id":"r","status":"completed","input_transformations":[{"type":"reasoning","action":"removed","id":"rs_old"}],"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"done"}]}]}`
	responses := [?]string{response}
	server := Fake_Server{sock = server_sock, responses = responses[:]}
	server_thread := thread.create_and_start_with_data(&server, serve_fake)

	agent := agent_new(home, false)
	testing.expect(t, !start(&agent))
	agent.cfg.workdir = workdir
	agent.cfg.api_base = fmt.aprintf("http://127.0.0.1:{}/v1", bound.port)
	agent.cfg.request_timeout_s = 5
	reasoning := new_object(2)
	reasoning["type"] = json.String("reasoning")
	reasoning["id"] = json.String("rs_old")
	append_item(&agent, object_value(reasoning))
	ask(&agent, "hello")

	result := run_turn(&agent)

	thread.join(server_thread)
	thread.destroy(server_thread)

	testing.expect_value(t, result.status, STATUS_DONE)
	found_old := false
	for item in agent.items {
		object, ok := object_of(item)
		if ok && obj_string(object, "type") == "reasoning" && obj_string(object, "id") == "rs_old" {
			found_old = true
		}
	}
	testing.expect(t, !found_old)
	journal_text, journal_ok := read_text(join_path(agent.log_dir, "journal.jsonl"))
	testing.expect(t, journal_ok)
	testing.expect(t, strings.contains(journal_text, "input_transformations"))
}

// 目标：provider_digest 保留消息的 phase，重放历史时不丢阶段。
@(test)
test_provider_digest_keeps_message_phase :: proc(t: ^testing.T) {
	response :=
		`{"status":"completed","output":[{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"done"}]}]}`
	value, parse_error := json.parse_string(response, .JSON5, true)
	testing.expect_value(t, parse_error, json.Error.None)
	digest := provider_digest(value)
	message, _ := object_of(digest.items[0])
	testing.expect_value(t, obj_string(message, "phase", ""), "final_answer")
}

// 目标：SKILL.md 的头部被扫描上限截断、没有闭合的 --- 时，不能相信 disable-model-invocation 没写。
@(test)
test_skill_incomplete_header_hides_from_model :: proc(t: ^testing.T) {
	meta, complete := parse_header("---\nname: a\n")
	testing.expect(t, !complete)
	testing.expect_value(t, meta["name"], "a")
	_, complete = parse_header("---\nname: a\n---\nbody")
	testing.expect(t, complete)

	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	cwd := join_path(temp, fmt.aprintf("omf-skill-{}", random_suffix(8)))
	defer os.remove_all(cwd)
	skill_dir := join_path(cwd, ".omf", "skills", "broken-skill")
	testing.expect(t, make_dirs(skill_dir))
	body := strings.concatenate(
		{"---\nname: broken-skill\ndescription: ", strings.repeat("x", 9000), "\n"},
	)
	testing.expect(t, write_text(join_path(skill_dir, "SKILL.md"), body))
	found := false
	for skill in skills_list(cwd) {
		if skill.name == "broken-skill" {
			found = true
			testing.expect(t, !skill.model_invocation)
		}
	}
	testing.expect(t, found)
}

// 目标：共享的 ~/.agents/skills 只在默认 profile 下读取；用户主目录本身不作为项目目录重复加入。
@(test)
test_shared_skills_dir_profile_isolation :: proc(t: ^testing.T) {
	home, ok := user_home()
	testing.expect(t, ok)
	dir, shared := shared_skills_dir(join_path(home, HOME_DIR_NAME))
	testing.expect(t, shared)
	testing.expect(t, strings.has_suffix(dir, "skills"))
	_, isolated := shared_skills_dir(join_path(home, "omf-custom-profile"))
	testing.expect(t, !isolated)
	count := 0
	for candidate in skill_dirs(home) {
		if equal_path(candidate, join_path(home, ".agents", "skills")) {
			count += 1
		}
	}
	testing.expect(t, count <= 1)
}

// 目标：bash 工具经环境变量把命令交给 Git Bash，引号里的两个反斜杠不被合并。
@(test)
test_run_bash_keeps_backslashes :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-bash-{}", random_suffix(8)))
	defer os.remove_all(home)
	workdir := join_path(home, "work")
	make_dirs(workdir)
	agent := agent_new(home, false)
	agent.cfg = default_config(workdir, false)
	agent.cfg.bash_timeout_s = 10
	args_value, parse_error := json.parse_string(
		`{"command": "printf '%s' 'a\\\\b'"}`,
		.JSON5,
		true,
	)
	testing.expect_value(t, parse_error, json.Error.None)
	result, was_interrupted := run_bash(&agent, args_value, 1)
	testing.expect(t, !was_interrupted)
	testing.expect(t, strings.contains(result, `a\\b`))
}

// 目标：Windows 上超时结束时，命令启动的子进程也一起结束（Job Object）。
@(test)
test_windows_bash_kills_child_processes :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		temp, _ := os.temp_directory(context.allocator)
		home := join_path(temp, fmt.aprintf("omf-tree-{}", random_suffix(8)))
		defer os.remove_all(home)
		workdir := join_path(home, "work")
		make_dirs(workdir)
		agent := agent_new(home, false)
		agent.cfg = default_config(workdir, false)
		agent.cfg.bash_timeout_s = 10
		args_value, _ := json.parse_string(
			`{"command": "(sleep 2; echo alive > child.txt) & wait", "timeout_s": 1}`,
			.JSON5,
			true,
		)
		run_bash(&agent, args_value, 1)
		time.sleep(2600 * time.Millisecond)
		testing.expect(t, !os.is_file(join_path(workdir, "child.txt")))
	}
}

// 目标：sha3_hex 的结果存进 agent.transcript_sha 后，不依赖调用线程的临时分配器。
@(test)
test_sha3_hex_outlives_temp_allocator :: proc(t: ^testing.T) {
	saved := context.temp_allocator
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	context.temp_allocator = mem.dynamic_arena_allocator(&arena)
	digest := sha3_hex("abc")
	context.temp_allocator = saved
	mem.dynamic_arena_destroy(&arena)
	defer delete(digest, context.allocator)
	testing.expect_value(t, digest, "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532")
}

// 目标：离线改过的 transcript.json 在恢复时先当待接受的编辑，不直接覆盖 last_good。
@(test)
test_offline_transcript_edit_is_provisional :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-offline-{}", random_suffix(8)))
	defer os.remove_all(home)

	first := agent_new(home, true)
	first.cfg = default_config(home, true)
	append_item(&first, provider_note("accepted"))
	testing.expect(t, save_transcript(&first, true))

	write_transcript_labels(transcript_path(&first), []string{"edited offline"})

	resumed := agent_new(home, true)
	testing.expect(t, start(&resumed))
	testing.expect_value(t, len(resumed.items), 1)
	testing.expect_value(t, item_text(resumed.items[0]), "accepted")
	good_data, good_ok := read_bytes(join_path(resumed.state_dir, "transcript.last_good.json"))
	testing.expect(t, good_ok)
	testing.expect_value(t, resumed.transcript_sha, sha3_hex(string(good_data)))

	// 下一轮请求前，离线编辑才被当作手动编辑采纳，服务还没接受。
	load_transcript_if_edited(&resumed)
	testing.expect(t, resumed.edited_pending)
	testing.expect_value(t, item_text(resumed.items[0]), "edited offline")
	testing.expect(t, save_transcript(&resumed, true))
	good_value, read_ok := read_json_file(join_path(resumed.state_dir, "transcript.last_good.json"))
	testing.expect(t, read_ok)
	good_object, _ := object_of(good_value)
	good_items, _ := obj_array(good_object, "items")
	testing.expect_value(t, item_text(good_items[0]), "accepted")
}

// 目标：一轮中间的编辑被采纳时不重复本轮已经有的条目，被拒时仍保留它们。
@(test)
test_mid_turn_edit_dedupes_tail :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-tail-{}", random_suffix(8)))
	defer os.remove_all(home)

	agent := agent_new(home, true)
	agent.cfg = default_config(home, true)
	append_item(&agent, provider_note("prefix"))
	testing.expect(t, save_transcript(&agent, true))
	agent.step_len = agent.saved_len
	agent.has_step_len = true
	append_item(&agent, provider_note("turn output"))

	// 编辑器留下了本轮条目，又插了一条自己的。
	document := new_object(1)
	edited_items := new_array(3)
	append(&edited_items, provider_note("prefix"))
	append(&edited_items, provider_note("turn output"))
	append(&edited_items, provider_note("edited"))
	document["items"] = array_value(edited_items)
	_, written := write_json_file(transcript_path(&agent), document)
	testing.expect(t, written)

	load_transcript_if_edited(&agent, mid_turn = true)
	testing.expect(t, agent.edited_pending)
	testing.expect_value(t, len(agent.items), 3)
	testing.expect_value(t, item_text(agent.items[0]), "prefix")
	testing.expect_value(t, item_text(agent.items[1]), "turn output")
	testing.expect_value(t, item_text(agent.items[2]), "edited")
	// 被拒时本轮条目还在 edit_tail 里。
	testing.expect_value(t, len(agent.edit_tail), 1)
	testing.expect_value(t, item_text(agent.edit_tail[0]), "turn output")
}

// 目标：工具调用和结果在轮到它们时已经写进 transcript.json。
@(test)
test_mid_turn_save_writes_calls_and_results :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-mid-{}", random_suffix(8)))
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

	agent := agent_new(home, false)
	testing.expect(t, !start(&agent))
	agent.cfg.workdir = workdir
	agent.cfg.api_base = fmt.aprintf("http://127.0.0.1:{}/v1", bound.port)
	agent.cfg.request_timeout_s = 5

	transcript := transcript_path(&agent)
	slash_path, _ := strings.replace_all(transcript, "\\", "/", context.temp_allocator)
	first_response := fmt.aprintf(
		`{{"id":"r1","status":"completed","output":[{{"type":"function_call","id":"fc1","call_id":"call_1","name":"bash","arguments":"{{\"command\":\"grep -q function_call '%s' && echo seen || echo missing\"}}"}}]}}`,
		slash_path,
	)
	second_response :=
		`{"id":"r2","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"done"}]}]}`
	responses := [?]string{first_response, second_response}
	server := Fake_Server{sock = server_sock, responses = responses[:]}
	server_thread := thread.create_and_start_with_data(&server, serve_fake)

	ask(&agent, "go")
	result := run_turn(&agent)

	thread.join(server_thread)
	thread.destroy(server_thread)

	testing.expect_value(t, result.status, STATUS_DONE)
	found_output := false
	for item in agent.items {
		if item_type(item) != "function_call_output" {
			continue
		}
		object, _ := object_of(item)
		text := obj_string(object, "output", "")
		testing.expect(t, strings.contains(text, "seen"))
		testing.expect(t, !strings.contains(text, "missing"))
		found_output = true
	}
	testing.expect(t, found_output)
}

// 目标：上下文耗尽时不再执行不完整回复里的工具调用，也不把它记成助手回合。
@(test)
test_context_exhaustion_stops_without_running_tools :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-context-{}", random_suffix(8)))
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
	response :=
		`{"id":"r1","status":"incomplete","incomplete_details":{"reason":"context_length_exceeded"},"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"partial"}]},{"type":"function_call","id":"fc1","call_id":"call_1","name":"bash","arguments":"{\"command\":\"echo ran > ran.txt\"}"}]}`
	responses := [?]string{response}
	server := Fake_Server{sock = server_sock, responses = responses[:]}
	server_thread := thread.create_and_start_with_data(&server, serve_fake)

	agent := agent_new(home, false)
	testing.expect(t, !start(&agent))
	agent.cfg.workdir = workdir
	agent.cfg.api_base = fmt.aprintf("http://127.0.0.1:{}/v1", bound.port)
	agent.cfg.request_timeout_s = 5
	ask(&agent, "fit this")
	result := run_turn(&agent)

	thread.join(server_thread)
	thread.destroy(server_thread)

	testing.expect_value(t, result.status, STATUS_CONTEXT_FULL)
	testing.expect(t, strings.contains(result.summary, "context"))
	testing.expect(t, !os.is_file(join_path(workdir, "ran.txt")))
	for item in agent.items {
		if item_type(item) == "function_call" || item_type(item) == "function_call_output" {
			testing.expect(t, false)
		}
		if item_text(item) == "partial" {
			testing.expect(t, false)
		}
	}
	found_user := false
	for item in agent.items {
		if item_text(item) == "fit this" {
			found_user = true
		}
	}
	testing.expect(t, found_user)
}

// 目标：HTTP 413 作为请求过大的错误返回，不会被当成 transcript 被拒而反复重试。
@(test)
test_http_413_is_request_too_large :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-413-{}", random_suffix(8)))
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
	responses := [?]string{`{"error":{"message":"payload too large"}}`}
	statuses := [?]int{413}
	server := Fake_Server{sock = server_sock, responses = responses[:], statuses = statuses[:]}
	server_thread := thread.create_and_start_with_data(&server, serve_fake)

	agent := agent_new(home, false)
	testing.expect(t, !start(&agent))
	agent.cfg.workdir = workdir
	agent.cfg.api_base = fmt.aprintf("http://127.0.0.1:{}/v1", bound.port)
	agent.cfg.request_timeout_s = 5
	append_item(&agent, provider_note("accepted"))
	testing.expect(t, save_transcript(&agent, true))
	write_transcript_labels(transcript_path(&agent), []string{"edited"})

	result := submit(&agent, "too big")

	thread.join(server_thread)
	thread.destroy(server_thread)

	testing.expect_value(t, result.status, STATUS_ERROR)
	testing.expect(t, strings.contains(result.summary, "413"))
	testing.expect(t, strings.contains(result.summary, "too large"))
}

// 目标：直接连 OpenAI 的 gpt-6.3-astra 把固定指令放到最前的 developer 消息里。
@(test)
test_cache_instructions_for_astra :: proc(t: ^testing.T) {
	config := default_config("work", false)
	config.model = "gpt-6.3-astra"
	config.api_base = "https://api.openai.com/v1/"
	items := make([dynamic]json.Value, 0, 1)
	append(&items, provider_user("hi", nil))
	body := provider_body(config, items[:], tools_array(), "fixed prompt")
	testing.expect_value(t, obj_string(body, "instructions", "missing"), "")
	input, has_input := obj_array(body, "input")
	testing.expect(t, has_input)
	testing.expect_value(t, len(input), 2)
	first, _ := object_of(input[0])
	testing.expect_value(t, obj_string(first, "role", ""), "developer")
	testing.expect_value(t, item_text(input[0]), "fixed prompt")

	// 其它端点或其它模型保持原来的 instructions 布局。
	config.api_base = "http://127.0.0.1:8788/v1"
	body = provider_body(config, items[:], tools_array(), "fixed prompt")
	testing.expect_value(t, obj_string(body, "instructions", ""), "fixed prompt")
	input, _ = obj_array(body, "input")
	testing.expect_value(t, len(input), 1)

	config.model = "deepseek-v4.1-flash"
	config.api_base = "https://api.openai.com/v1"
	body = provider_body(config, items[:], tools_array(), "fixed prompt")
	testing.expect_value(t, obj_string(body, "instructions", ""), "fixed prompt")
	input, _ = obj_array(body, "input")
	testing.expect_value(t, len(input), 1)
}

// 目标：调用 ask 后再保存时，先采纳离线编辑，不能被整份重写盖掉。
@(test)
test_ask_adopts_offline_transcript_edit :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-ask-edit-{}", random_suffix(8)))
	defer os.remove_all(home)

	first := agent_new(home, true)
	first.cfg = default_config(home, true)
	append_item(&first, provider_note("accepted"))
	testing.expect(t, save_transcript(&first, true))

	write_transcript_labels(transcript_path(&first), []string{"edited"})
	resumed := agent_new(home, true)
	testing.expect(t, start(&resumed))
	ask(&resumed, "new question")
	testing.expect(t, save_transcript(&resumed, true))
	text, text_ok := read_text(transcript_path(&resumed))
	testing.expect(t, text_ok)
	testing.expect(t, strings.contains(text, "edited"))
	testing.expect(t, strings.contains(text, "new question"))
	testing.expect(t, !strings.contains(text, "accepted"))
}

// 目标：last_good 损坏且 meta 摘要过期时，从仍然有效的 transcript.json 恢复。
@(test)
test_corrupt_last_good_recovers_from_transcript :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-bad-good-{}", random_suffix(8)))
	defer os.remove_all(home)

	first := agent_new(home, true)
	first.cfg = default_config(home, true)
	append_item(&first, provider_note("one"))
	testing.expect(t, save_transcript(&first, true))

	write_transcript_labels(transcript_path(&first), []string{"one", "two"})
	good_path := join_path(first.state_dir, "transcript.last_good.json")
	testing.expect(t, write_bytes_atomic(good_path, transmute([]byte)string(`{"items": [`)))

	resumed := agent_new(home, true)
	testing.expect(t, start(&resumed))
	testing.expect_value(t, len(resumed.items), 2)
	testing.expect_value(t, item_text(resumed.items[0]), "one")
	testing.expect_value(t, item_text(resumed.items[1]), "two")
	testing.expect(t, save_transcript(&resumed, true))
	value, read_ok := read_json_file(transcript_path(&resumed))
	testing.expect(t, read_ok)
	object, _ := object_of(value)
	items, _ := obj_array(object, "items")
	testing.expect_value(t, len(items), 2)
}

// 目标：本轮条目和历史条目结构相同时，采纳编辑不会把本轮条目误当重复项删掉。
@(test)
test_transcript_edit_dedupe_keeps_matching_turn_item :: proc(t: ^testing.T) {
	temp, temp_error := os.temp_directory(context.allocator)
	testing.expect_value(t, temp_error, os.Error(nil))
	home := join_path(temp, fmt.aprintf("omf-dedupe-{}", random_suffix(8)))
	defer os.remove_all(home)

	agent := agent_new(home, true)
	agent.cfg = default_config(home, true)
	append_item(&agent, provider_note("same"))
	append_item(&agent, provider_note("prefix"))
	testing.expect(t, save_transcript(&agent, true))
	agent.step_len = agent.saved_len
	agent.has_step_len = true
	append_item(&agent, provider_note("same"))
	append_item(&agent, provider_note("turn item"))

	write_transcript_labels(transcript_path(&agent), []string{"same", "edited"})
	load_transcript_if_edited(&agent, mid_turn = true)
	testing.expect_value(t, len(agent.items), 4)
	testing.expect_value(t, item_text(agent.items[0]), "same")
	testing.expect_value(t, item_text(agent.items[1]), "edited")
	testing.expect_value(t, item_text(agent.items[2]), "same")
	testing.expect_value(t, item_text(agent.items[3]), "turn item")
}

// 目标：SSE 的 error / failed 事件报错，缺终结事件时按 output_index 拼回复，incomplete 识别上下文耗尽。
@(test)
test_sse_error_fallback_and_incomplete :: proc(t: ^testing.T) {
	error_stream := "event: response.output_text.delta\n" +
		"data: {\"type\":\"response.output_text.delta\",\"delta\":\"half\"}\n\n" +
		"event: error\n" +
		"data: {\"type\":\"error\",\"message\":\"boom\"}\n\n"
	log := Delta_Log {
		reply   = make([dynamic]u8, 0, 8),
		thought = make([dynamic]u8, 0, 4),
	}
	error_state: SSE_State
	sse_init(&error_state, record_deltas, &log)
	sse_feed(&error_state, transmute([]byte)error_stream)
	_, api_error, error_ok := sse_result(&error_state, 200, error_stream)
	testing.expect(t, !error_ok)
	testing.expect(t, strings.contains(api_error.body, "boom"))
	testing.expect_value(t, string(log.reply[:]), "half")

	items_stream := "event: response.output_item.done\n" +
		"data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"second\"}]}}\n\n" +
		"event: response.output_item.done\n" +
		"data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"first\"}]}}\n\n"
	items_state: SSE_State
	sse_init(&items_state, nil, nil)
	sse_feed(&items_state, transmute([]byte)items_stream)
	items_resp, _, items_ok := sse_result(&items_state, 200, items_stream)
	testing.expect(t, items_ok)
	digest := provider_digest(items_resp)
	testing.expect_value(t, digest.text, "firstsecond")

	failed_stream := "event: response.failed\n" +
		"data: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\"}}\n\n"
	failed_state: SSE_State
	sse_init(&failed_state, nil, nil)
	sse_feed(&failed_state, transmute([]byte)failed_stream)
	_, failed_error, failed_ok := sse_result(&failed_state, 200, failed_stream)
	testing.expect(t, !failed_ok)
	testing.expect(t, strings.contains(failed_error.body, "failed"))

	incomplete_stream := "event: response.incomplete\n" +
		"data: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"context_length_exceeded\"},\"output\":[]}}\n\n"
	incomplete_state: SSE_State
	sse_init(&incomplete_state, nil, nil)
	sse_feed(&incomplete_state, transmute([]byte)incomplete_stream)
	incomplete_resp, _, incomplete_ok := sse_result(&incomplete_state, 200, incomplete_stream)
	testing.expect(t, incomplete_ok)
	testing.expect(t, provider_context_exhausted(incomplete_resp))
}
