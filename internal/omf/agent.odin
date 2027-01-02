// agent 循环：把 transcript 发出去，执行模型要求的工具调用，把结果接上去，再来一轮。
// 模型不再调用工具时这一轮就结束了 —— 没有别的规则替它做这个决定。
package omf

import "base:intrinsics"
import "core:crypto/sha3"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// NOTE_EDIT_FAILED 是采纳 transcript 编辑失败时的说法。
@(private)
NOTE_EDIT_FAILED :: "[harness] transcript.json was edited but could not be loaded ({}); " +
	"the previous transcript is used."

// NOTE_RESUME_REPAIRED 说明续会话时补上的那条错误结果是怎么来的。
@(private)
NOTE_RESUME_REPAIRED :: "[harness] a tool call had no result because the process stopped " +
	"before it returned; it got an error result. Re-run it if still needed."

// NO_RESULT 补在被打断的进程留下的空工具结果上。
@(private)
NO_RESULT :: "[harness] this tool call has no result: the agent process stopped before it returned"
@(private)
INTERRUPTED_RESULT :: "[interrupted by the user before this finished]"
@(private)
TRANSCRIPT_SHAPE_ERROR :: `expected {"items": [ {...}, ... ]}`
@(private)
TRANSCRIPT_HEAD :: string("{\n  \"items\": [")
@(private)
TRANSCRIPT_TAIL :: string("\n  ]\n}\n")
@(private)
TRANSCRIPT_INDENT :: string("    ")

// 状态字符串：写进 meta.json 和 result.md。
STATUS_RUNNING :: "running"
STATUS_IDLE :: "idle"
STATUS_DONE :: "done"
STATUS_REPLIED :: "replied"
STATUS_ERROR :: "error"
STATUS_MAX_TURNS :: "stopped_max_turns"
STATUS_INTERRUPT :: "interrupt"
STATUS_CONTEXT_FULL :: "context_full"

// Meta 是 .state/meta.json 的内容：轮次、token 计数、状态。
@(private)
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
	transcript_sha:      string,
}

// Event_Kind 是 agent 发出的事件种类。宿主订阅后自行决定怎么显示或记录。
Event_Kind :: enum {
	Model_Call,
	Tool_Start,
	Tool_End,
	Thought,
	Thought_Delta,
	Reply,
	Reply_Delta,
	Notice,
	Error,
}

// Agent_Event 是一次事件的全部信息；不用的字段留空。
Agent_Event :: struct {
	kind:    Event_Kind,
	name:    string,
	command: string,
	args:    string,
	text:    string,
	turn:    i64,
}

// Event_Handler 由宿主提供：agent 只管发事件，不决定怎么显示。
Event_Handler :: #type proc(user_data: rawptr, event: Agent_Event)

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

	interactive:    bool,
	transcript_sha: string,
	transcript_hash:       sha3.Context,
	transcript_hash_valid: bool,
	transcript_file_known: bool,
	transcript_dirty:      bool,
	transcript_items:      int,
	transcript_tail:       i64,
	transcript_size:       i64,
	transcript_mtime:      i64,
	good_known:            bool,
	good_prefix:           bool,
	good_items:            int,
	good_tail:             i64,
	good_size:             i64,
	good_mtime:            i64,
	saved_len:      int,
	step_len:       int,                  // 这次模型调用开始时的 saved_len，本轮编辑后的尾巴从这里算
	has_step_len:   bool,
	edited_pending: bool,                 // 采纳了手动编辑，但服务还没接受
	edit_tail:      [dynamic]json.Value, // 不在这次临时编辑里的本轮条目，被拒时补回
	on_event:       Event_Handler,
	event_data:     rawptr,
	interrupt:      u32,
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
	agent.edit_tail = make([dynamic]json.Value, 0, 4)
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
@(private)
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

// agent_on_event 设置宿主的事件处理程序；显示问题绝不能打断 agent。
agent_on_event :: proc(agent: ^Agent, handler: Event_Handler, user_data: rawptr = nil) {
	agent.on_event = handler
	agent.event_data = user_data
}

// agent_observe 把事件交给宿主；没有订阅者时丢弃。
agent_observe :: proc(agent: ^Agent, event: Agent_Event) {
	if agent.on_event != nil {
		agent.on_event(agent.event_data, event)
	}
}

// agent_request_interrupt 请求结束当前回合；可从信号处理程序里调用。
agent_request_interrupt :: proc "contextless" (agent: ^Agent) {
	intrinsics.atomic_store(&agent.interrupt, 1)
}

// agent_clear_interrupt 清掉中断请求，开始下一个回合前由宿主调用。
agent_clear_interrupt :: proc(agent: ^Agent) {
	intrinsics.atomic_store(&agent.interrupt, 0)
}

// agent_interrupt_pending 报告是否有人要求中断。
agent_interrupt_pending :: proc "contextless" (agent: ^Agent) -> bool {
	return intrinsics.atomic_load(&agent.interrupt) != 0
}

// notify 是一条给用户看的提示。
notify :: proc(agent: ^Agent, text: string) {
	agent_observe(agent, Agent_Event{kind = .Notice, text = text})
}

// output_path 是这一轮第 index 个工具调用的完整输出文件。
@(private)
output_path :: proc(agent: ^Agent, index: int) -> string {
	// 工具序号从 1 开始（t001_c1.txt）。
	assert(index >= 1, "tool call indexes start at 1")
	name := fmt.aprintf("t{}_c{}.txt", zero_pad(int(agent.meta.turn), 3), index)
	return join_path(agent.out_dir, name)
}

// transcript_path 是 transcript.json 的位置。
transcript_path :: proc(agent: ^Agent) -> string {
	return join_path(agent.home, "transcript.json")
}

// load_config 读 config.json；读不到就用默认值。
@(private)
load_config :: proc(agent: ^Agent) {
	path := join_path(agent.home, "config.json")
	value, read_ok := read_json_file(path)
	object, is_object := object_of(value)
	if !read_ok || !is_object {
		if read_ok || os.is_file(path) {
			append(
				&agent.notes,
				"[harness] config.json must be a JSON object; the defaults are used.",
			)
		}
		agent.cfg = default_config(agent.home, agent.interactive)
		return
	}
	agent.cfg = config_from_json(object, agent.home)
}

// load_prompt 读会话里的 prompt.md（没有就写一份内置的），并替换两个占位符。
@(private)
load_prompt :: proc(agent: ^Agent) {
	path := join_path(agent.home, "prompt.md")
	if !os.is_file(path) {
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

// transcript_item_block 把一个 item 编成带 4 空格缩进的多行 JSON，用于插入 items 数组。
@(private)
transcript_item_block :: proc(item: json.Value) -> ([]byte, bool) {
	pretty := json_pretty(item)
	if pretty == nil {
		return nil, false
	}
	out := make([dynamic]u8, 0, len(pretty) + 64)
	at_line_start := true
	for b in pretty {
		if at_line_start {
			append(&out, ..transmute([]u8)TRANSCRIPT_INDENT)
			at_line_start = false
		}
		append(&out, b)
		if b == '\n' {
			at_line_start = true
		}
	}
	return out[:], true
}

// transcript_append_suffix 生成从 tail 位置起追加这些 item 需要的字节：分隔符、item 块和收尾后缀。
@(private)
transcript_append_suffix :: proc(items: []json.Value, had_items: bool) -> ([]byte, bool) {
	if len(items) == 0 {
		return transmute([]byte)TRANSCRIPT_TAIL, true
	}
	out := make([dynamic]u8, 0, 1024)
	separator: string = had_items ? ",\n" : "\n"
	append(&out, ..transmute([]u8)separator)
	for item, index in items {
		if index > 0 {
			append(&out, ',', '\n')
		}
		block, block_ok := transcript_item_block(item)
		if !block_ok {
			return nil, false
		}
		append(&out, ..block)
	}
	append(&out, ..transmute([]u8)TRANSCRIPT_TAIL)
	return out[:], true
}

// transcript_document 把全部 item 编成完整的 transcript.json 字节，并返回 tail 偏移。
@(private)
transcript_document :: proc(items: []json.Value) -> (raw: []byte, tail: i64, ok: bool) {
	out := make([dynamic]u8, 0, 1024)
	append(&out, ..transmute([]u8)TRANSCRIPT_HEAD)
	if len(items) > 0 {
		append(&out, '\n')
		for item, index in items {
			if index > 0 {
				append(&out, ',', '\n')
			}
			block, block_ok := transcript_item_block(item)
			if !block_ok {
				return nil, 0, false
			}
			append(&out, ..block)
		}
	}
	tail = i64(len(out))
	append(&out, ..transmute([]u8)TRANSCRIPT_TAIL)
	return out[:], tail, true
}

// transcript_mark_rewrite 标记当前 items 与磁盘内容不再保持前缀关系，下次保存要整份重写。
@(private)
transcript_mark_rewrite :: proc(agent: ^Agent) {
	agent.transcript_dirty = true
	agent.transcript_file_known = false
	agent.transcript_hash_valid = false
	agent.good_prefix = false
}

// transcript_refresh_stat 记下 transcript.json 的大小和修改时间，供下次比较。
@(private)
transcript_refresh_stat :: proc(agent: ^Agent, path: string) -> bool {
	size, mtime, ok := file_stat(path)
	if !ok {
		agent.transcript_file_known = false
		return false
	}
	agent.transcript_size = size
	agent.transcript_mtime = mtime
	return true
}

// transcript_can_append 报告这次保存能不能只往 transcript.json 末尾追加。
@(private)
transcript_can_append :: proc(agent: ^Agent, path: string) -> bool {
	if !agent.transcript_file_known || !agent.transcript_hash_valid || agent.transcript_dirty {
		return false
	}
	if agent.transcript_items > len(agent.items) {
		return false
	}
	size, mtime, ok := file_stat(path)
	if !ok || size != agent.transcript_size || mtime != agent.transcript_mtime {
		return false
	}
	return true
}

// transcript_save_full 整份重写 transcript.json，并重置哈希和 tail 记录。
@(private)
transcript_save_full :: proc(agent: ^Agent, path: string) -> bool {
	raw, tail, ok := transcript_document(agent.items[:])
	if !ok {
		return false
	}
	if !write_bytes_atomic(path, raw) {
		return false
	}
	agent.transcript_items = len(agent.items)
	agent.transcript_tail = tail
	agent.transcript_size = i64(len(raw))
	// 哈希只维护收尾后缀之前的内容，算摘要时再补上后缀；追加时不用回退旧后缀。
	sha3.init_256(&agent.transcript_hash)
	sha3.update(&agent.transcript_hash, raw[:tail])
	agent.transcript_hash_valid = true
	agent.transcript_sha = sha3_digest_with_hex(&agent.transcript_hash, TRANSCRIPT_TAIL)
	agent.transcript_file_known = true
	agent.transcript_dirty = false
	transcript_refresh_stat(agent, path)
	return true
}

// transcript_save_append 把新 item 追加到 transcript.json 末尾。
@(private)
transcript_save_append :: proc(agent: ^Agent, path: string) -> bool {
	new_items := agent.items[agent.transcript_items:]
	if len(new_items) == 0 {
		return true
	}
	suffix, ok := transcript_append_suffix(new_items, agent.transcript_items > 0)
	if !ok {
		return false
	}
	if !write_suffix_at(path, agent.transcript_tail, suffix) {
		return false
	}
	new_tail := agent.transcript_tail + i64(len(suffix)) - i64(len(TRANSCRIPT_TAIL))
	sha3.update(&agent.transcript_hash, suffix[:len(suffix) - len(TRANSCRIPT_TAIL)])
	agent.transcript_sha = sha3_digest_with_hex(&agent.transcript_hash, TRANSCRIPT_TAIL)
	agent.transcript_items = len(agent.items)
	agent.transcript_tail = new_tail
	agent.transcript_size = new_tail + i64(len(TRANSCRIPT_TAIL))
	return transcript_refresh_stat(agent, path)
}

// save_last_good 更新上一次被服务接受的 transcript 备份；能追加时只写新增 item。
@(private)
save_last_good :: proc(agent: ^Agent) {
	good_path := join_path(agent.state_dir, "transcript.last_good.json")
	if agent.good_known && agent.good_prefix && agent.good_items <= len(agent.items) {
		size, mtime, ok := file_stat(good_path)
		if ok && size == agent.good_size && mtime == agent.good_mtime {
			new_items := agent.items[agent.good_items:]
			if len(new_items) == 0 {
				return
			}
			suffix, suffix_ok := transcript_append_suffix(new_items, agent.good_items > 0)
			if suffix_ok && write_suffix_at(good_path, agent.good_tail, suffix) {
				new_tail := agent.good_tail + i64(len(suffix)) - i64(len(TRANSCRIPT_TAIL))
				agent.good_items = len(agent.items)
				agent.good_tail = new_tail
				agent.good_size = new_tail + i64(len(TRANSCRIPT_TAIL))
				if good_size, good_mtime, good_stat := file_stat(good_path); good_stat {
					agent.good_size = good_size
					agent.good_mtime = good_mtime
					return
				}
			}
		}
	}
	raw, tail, encode_ok := transcript_document(agent.items[:])
	if !encode_ok {
		warn("[omf] cannot encode transcript.last_good.json in", agent.state_dir)
		agent.good_known = false
		return
	}
	if !write_bytes_atomic(good_path, raw) {
		warn("[omf] cannot write transcript.last_good.json in", agent.state_dir)
		agent.good_known = false
		return
	}
	agent.good_items = len(agent.items)
	agent.good_tail = tail
	agent.good_size = i64(len(raw))
	agent.good_known = true
	agent.good_prefix = true
	if good_size, good_mtime, good_stat := file_stat(good_path); good_stat {
		agent.good_size = good_size
		agent.good_mtime = good_mtime
	} else {
		agent.good_known = false
	}
}

// save_transcript 写 transcript.json。正常路径只追加新 item，结构变化时整份重写。
// 手动编辑还没被服务接受时（edited_pending），不改写 last_good，免得被拒后没东西可恢复。
save_transcript :: proc(agent: ^Agent, good: bool = true) -> bool {
	path := transcript_path(agent)
	written := false
	if transcript_can_append(agent, path) {
		written = transcript_save_append(agent, path)
	}
	if !written {
		written = transcript_save_full(agent, path)
	}
	if !written {
		warn("[omf] cannot write transcript.json in", agent.home)
		return false
	}
	agent.saved_len = len(agent.items)
	// meta.json 里记下这份 transcript 的摘要，恢复时才能把离线编辑和崩溃留下的未接受状态分开。
	agent.meta.transcript_sha = agent.transcript_sha
	// 与 load_state 里的 saved_len 赋值配对：saved_len 永远是"文件里已有的条数"。
	assert(agent.saved_len == len(agent.items))
	if good && !agent.edited_pending {
		save_last_good(agent)
	}
	save_meta(agent)
	return true
}

// append_item 往 transcript 末尾加一条；手动编辑还没被接受时同时记进 edit_tail。
@(private)
append_item :: proc(agent: ^Agent, item: json.Value) {
	append(&agent.items, item)
	if agent.edited_pending {
		append(&agent.edit_tail, item)
	}
}

// flush_notes 把攒下的提示变成一条 developer 消息。框架的话总要给模型一个说法。
@(private)
flush_notes :: proc(agent: ^Agent) {
	if len(agent.notes) == 0 {
		return
	}
	text := strings.join(agent.notes[:], "\n")
	append_item(agent, provider_note(text))
	clear(&agent.notes)
}

// load_transcript_if_edited 在下次请求前采纳被编辑过的 transcript.json，
// 并把本轮之后新加的那几条 item 接在后面。
// mid_turn 为真（本轮工具执行完）时，只在末尾追加图片的编辑会接在本轮输出之后，
// 保持已有 reasoning 的对话前缀不变。
@(private)
load_transcript_if_edited :: proc(agent: ^Agent, mid_turn: bool = false) {
	path := transcript_path(agent)
	if agent.transcript_file_known && agent.transcript_hash_valid {
		if size, mtime, stat_ok := file_stat(path); stat_ok && size == agent.transcript_size && mtime == agent.transcript_mtime {
			return
		}
	}
	data, ok := read_bytes(path)
	if !ok {
		return
	}
	digest := sha3_hex(string(data))
	if digest == agent.transcript_sha {
		if size, mtime, stat_ok := file_stat(path); stat_ok {
			agent.transcript_size = size
			agent.transcript_mtime = mtime
		}
		return
	}
	start := agent.saved_len
	if mid_turn && agent.has_step_len {
		start = agent.step_len
	}
	start = clamp(start, 0, len(agent.items))
	tail := agent.items[start:]
	loaded, items, load_error := parse_transcript(data)
	if !loaded {
		agent.transcript_sha = digest
		transcript_mark_rewrite(agent)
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
	extra := ([]json.Value)(nil)
	if len(items) >= before {
		extra = items[before:]
	}
	// 服务拒绝这次编辑时，恢复最近一次被接受的 transcript 再补上本轮条目。
	// 第一次采纳时记下本轮条目；后续编辑保留它，免得被拒后丢掉本轮的输出。
	if !agent.edited_pending {
		agent.edit_tail = make([dynamic]json.Value, 0, len(tail))
		append(&agent.edit_tail, ..tail)
	}
	// 实时视图里文件已有的条目不再重复；被拒时整份编辑作废，edit_tail 仍保留全部本轮条目。
	// 只去掉文件比编辑前前缀多出来的拷贝，场里本来就有的相同条目不能算到本轮头上。
	filtered := make([dynamic]json.Value, 0, len(tail))
	for item, index in tail {
		file_count := items_count(items, item)
		prefix_count := items_count(agent.items[:start], item)
		tail_seen := 0
		for previous in tail[:index] {
			if json_equal(previous, item) {
				tail_seen += 1
			}
		}
		if tail_seen < file_count - prefix_count {
			continue
		}
		append(&filtered, item)
	}
	tail = filtered[:]
	append_view := mid_turn && len(extra) > 0 && len(items) >= before && before <= len(agent.items) &&
		same_items(agent.items[:before], items[:before])
	if append_view {
		for item in extra {
			if !image_message(item) {
				append_view = false
				break
			}
		}
	}
	rebuilt := make([dynamic]json.Value, 0, len(agent.items) + len(extra) if append_view else len(items) + len(tail))
	if append_view {
		// 本轮输出在前，只追加图片的编辑在后。
		append(&rebuilt, ..agent.items[:])
		append(&rebuilt, ..extra)
	} else {
		append(&rebuilt, ..items)
		append(&rebuilt, ..tail)
	}
	agent.items = rebuilt
	agent.transcript_sha = digest
	transcript_mark_rewrite(agent)
	agent.meta.transcript_edits += 1
	agent.edited_pending = true
	if !append_view {
		// 文件里现在已有的条数，让保存前再改一次时只取它之后新增的条目。
		agent.saved_len = len(items)
	}
	kept := ""
	if len(tail) > 0 && !append_view {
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

// items_count 数一段 item 里有多少条和 item 结构相同。
@(private)
items_count :: proc(items: []json.Value, item: json.Value) -> int {
	count := 0
	for candidate in items {
		if json_equal(candidate, item) {
			count += 1
		}
	}
	return count
}

// image_message 报告一个 item 是不是只带文字和图片的用户消息（至少一张图片）。
@(private)
image_message :: proc(item: json.Value) -> bool {
	object, ok := object_of(item)
	if !ok {
		return false
	}
	if kind := obj_string(object, "type"); kind != "" && kind != "message" {
		return false
	}
	if obj_string(object, "role") != "user" {
		return false
	}
	content, has_content := obj_array(object, "content")
	if !has_content {
		return false
	}
	has_image := false
	for part_value in content {
		part, is_object := object_of(part_value)
		if !is_object {
			return false
		}
		switch obj_string(part, "type") {
		case "input_image":
			has_image = true
		case "input_text":
		case:
			return false
		}
	}
	return has_image
}

// same_items 报告两段 item 在结构上是否相同。
@(private)
same_items :: proc(a, b: []json.Value) -> bool {
	if len(a) != len(b) {
		return false
	}
	for index in 0 ..< len(a) {
		if !json_equal(a[index], b[index]) {
			return false
		}
	}
	return true
}

// parse_transcript 解析 transcript.json：{"items": [...]} 或直接一个数组，元素都得是对象。
@(private)
parse_transcript :: proc(data: []byte) -> (ok: bool, items: []json.Value, reason: string) {
	value, parse_error := json.parse_string(repair_utf8(string(data)), .JSON5, true)
	if parse_error != nil {
		return false, nil, fmt.aprintf("{}", parse_error)
	}
	array: json.Array
	if object, is_object := object_of(value); is_object {
		found, has_items := obj_array(object, "items")
		if !has_items {
			return false, nil, TRANSCRIPT_SHAPE_ERROR
		}
		array = found
	} else if direct, is_array := array_of(value); is_array {
		array = direct
	} else {
		return false, nil, TRANSCRIPT_SHAPE_ERROR
	}
	for item in array {
		if _, is_object := object_of(item); !is_object {
			return false, nil, TRANSCRIPT_SHAPE_ERROR
		}
	}
	return true, array[:], ""
}

// save_meta 写 .state/meta.json。
@(private)
save_meta :: proc(agent: ^Agent) {
	agent.meta.elapsed_s = round_1(now_unix() - agent.meta.t0_unix)
	meta_path := join_path(agent.state_dir, "meta.json")
	if _, ok := write_json_file(meta_path, meta_to_json(agent.meta)); !ok {
		warn("[omf] cannot write meta.json in", agent.state_dir)
	}
}

// load_transcript_into 把磁盘上的 transcript.json（坏了就用 last_good）读进 agent。
// 返回是否存在 transcript.json。
// transcript.json 的摘要和 meta.json 里记的对不上，说明文件被手动改过：先从 last_good 读，
// 让下一次 load_transcript_if_edited 把它当普通的手动编辑来采纳，服务拒绝时新消息还能保住。
@(private)
load_transcript_into :: proc(agent: ^Agent) -> bool {
	data, has_transcript := read_bytes(transcript_path(agent))
	if !has_transcript {
		return false
	}
	good := join_path(agent.state_dir, "transcript.last_good.json")
	has_tail := strings.has_suffix(string(data), TRANSCRIPT_TAIL)
	tail_offset := i64(len(data)) - i64(len(TRANSCRIPT_TAIL))
	data_ctx: sha3.Context
	sha3.init_256(&data_ctx)
	data_sha := ""
	if has_tail {
		sha3.update(&data_ctx, data[:tail_offset])
		data_sha = sha3_digest_with_hex(&data_ctx, TRANSCRIPT_TAIL)
	} else {
		sha3.update(&data_ctx, data)
		data_sha = sha3_digest_hex(&data_ctx)
	}
	saved_sha := agent.meta.transcript_sha
	mismatch := saved_sha != "" && saved_sha != data_sha
	if mismatch && sha256_hex(string(data)) == saved_sha {
		// 旧版本 meta.json 里存的是 SHA-256，内容没变就按未修改处理。
		mismatch = false
	}
	raw := data
	raw_sha := data_sha
	used_good := false
	if mismatch {
		if good_data, good_ok := read_bytes(good); good_ok {
			raw = good_data
			raw_sha = sha3_hex(string(raw))
			used_good = true
		}
	}
	loaded, items, _ := parse_transcript(raw)
	if !loaded && used_good {
		// last_good 坏了时退回原始 transcript.json，别拿空内容把有效对话盖掉。
		if data_loaded, data_items, _ := parse_transcript(data); data_loaded {
			loaded = true
			items = data_items
			raw_sha = data_sha
			used_good = false
		}
	}
	rebuilt := make([dynamic]json.Value, 0, len(items))
	if loaded {
		append(&rebuilt, ..items)
		agent.transcript_sha = raw_sha
	} else if good_data, good_ok := read_bytes(good); good_ok {
		// transcript.json 坏了：退回上一份确认可用的。
		if good_loaded, good_items, _ := parse_transcript(good_data); good_loaded {
			append(&rebuilt, ..good_items)
		}
		agent.transcript_sha = ""
	} else {
		agent.transcript_sha = ""
	}
	agent.items = rebuilt
	agent.saved_len = len(agent.items)
	if loaded && !used_good && has_tail {
		agent.transcript_hash = data_ctx
		agent.transcript_hash_valid = true
		agent.transcript_items = len(agent.items)
		agent.transcript_dirty = false
		agent.transcript_file_known = true
		agent.transcript_tail = tail_offset
		agent.good_prefix = false
		transcript_refresh_stat(agent, transcript_path(agent))
	} else {
		transcript_mark_rewrite(agent)
	}
	return true
}

// load_state 读回 meta.json 与 transcript.json；返回是不是续上一个已有会话。
// meta.json 缺失或坏了但 transcript.json 还在时，仍算续上，免得旧对话被覆盖。
@(private)
load_state :: proc(agent: ^Agent) -> bool {
	meta_loaded := false
	value, ok := read_json_file(join_path(agent.state_dir, "meta.json"))
	if ok {
		if object, is_object := object_of(value); is_object && len(object) > 0 {
			agent.meta = meta_from_json(object)
			meta_loaded = true
		}
	}
	has_transcript := load_transcript_into(agent)
	if meta_loaded {
		return true
	}
	if has_transcript {
		append(
			&agent.notes,
			"[harness] meta.json was missing or unreadable; state was loaded from transcript.json.",
		)
		return true
	}
	return false
}

// start 读状态、配置和提示词；返回是否续上了以前的运行。
start :: proc(agent: ^Agent) -> bool {
	resumed := load_state(agent)
	load_config(agent)
	load_prompt(agent)
	// Tools、环境、skills、AGENTS.md 这些节拼在 system 提示词里。
	agent.prompt = build_system_prompt(agent.prompt, agent.cfg.workdir, agent.cfg.context_files)
	if resumed {
		repaired := provider_pair_calls(&agent.items, NO_RESULT)
		if repaired > 0 {
			transcript_mark_rewrite(agent)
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
@(private)
credentials :: proc(agent: ^Agent) -> string {
	if agent.cfg.api_key_env != "" {
		if value := os.get_env(agent.cfg.api_key_env, context.temp_allocator); value != "" {
			return value
		}
	}
	return agent.cfg.api_key
}

// provider_delta 把模型请求里的流式增量转成事件。
@(private)
provider_delta :: proc(user_data: rawptr, kind: Delta_Kind, text: string) {
	agent := cast(^Agent)user_data
	event_kind: Event_Kind = .Reply_Delta
	if kind == .Thought {
		event_kind = .Thought_Delta
	}
	agent_observe(agent, Agent_Event{kind = event_kind, text = text, turn = agent.meta.turn})
}

// call_model 发一次请求，并把 token 记账。
@(private)
call_model :: proc(agent: ^Agent) -> (json.Value, Api_Error, bool) {
	started_at := now_unix()
	resp, api_error, ok := provider_call(
		agent.cfg,
		agent.items[:],
		agent.tools,
		agent.prompt,
		credentials(agent),
		&agent.interrupt,
		provider_delta,
		agent,
	)
	if !ok {
		return resp, api_error, false
	}
	agent.meta.model_calls += 1
	account(agent, resp, now_unix() - started_at)
	return resp, api_error, true
}

// account 累计 token 与延迟，并记一条 journal。
@(private)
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
@(private)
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
	if api_error.status == 413 {
		return fmt.aprintf(
			"the request is too large for the API (HTTP 413): {}. Earlier images count toward the size limit; try fewer or smaller images, or start a new session.",
			head_of(api_error.body, 1000),
		)
	}
	return fmt.aprintf("the API answered HTTP {}: {}", api_error.status, head_of(api_error.body, 2000))
}

// rejects_transcript_edit 报告接口错误是不是因为不接受被改过的 transcript。
// 400 一律当作这类错误；422 只在诊断提到输入内容的结构问题时才算，
// 不把模型设置之类的参数错误当成 transcript 问题。
@(private)
rejects_transcript_edit :: proc(api_error: Api_Error) -> bool {
	if api_error.status == 400 {
		return true
	}
	if api_error.status == 422 {
		body := strings.to_lower(api_error.body, context.temp_allocator)
		mentions_input := strings.contains(body, "input") || strings.contains(body, "messages")
		mentions_schema := strings.contains(body, "missing field") ||
			strings.contains(body, "invalid type") ||
			strings.contains(body, "unknown variant") ||
			strings.contains(body, "unknown field")
		return mentions_input && mentions_schema
	}
	return false
}

// revert_rejected_edit 在被拒后恢复上一次被服务接受的 transcript，并接上本轮条目。
// 返回是否做了恢复；恢复后调用方可以再试一次请求。
@(private)
revert_rejected_edit :: proc(agent: ^Agent, api_error: Api_Error) -> bool {
	if !agent.edited_pending || !rejects_transcript_edit(api_error) {
		return false
	}
	good_path := join_path(agent.state_dir, "transcript.last_good.json")
	good_value, good_ok := read_json_file(good_path)
	if !good_ok {
		return false
	}
	good_object, is_object := object_of(good_value)
	if !is_object {
		return false
	}
	good_items, has_items := obj_array(good_object, "items")
	if !has_items {
		return false
	}
	rebuilt := make([dynamic]json.Value, 0, len(good_items) + len(agent.edit_tail))
	append(&rebuilt, ..good_items[:])
	append(&rebuilt, ..agent.edit_tail[:])
	agent.items = rebuilt
	agent.edited_pending = false
	clear(&agent.edit_tail)
	transcript_mark_rewrite(agent)
	detail := head_of(api_error.body, 1500)
	append(
		&agent.notes,
		fmt.aprintf(
			"[harness] the API rejected your edited transcript (HTTP {}); the last accepted transcript was restored. Error: {}",
			api_error.status,
			detail,
		),
	)
	fields := new_object(1)
	fields["error"] = json.String(detail)
	agent_journal(agent, "transcript_revert", fields)
	save_transcript(agent, true)
	return true
}

// prune_removed_reasoning 删掉服务端已经丢弃的 reasoning item（input_transformations 里的 removed）。
@(private)
prune_removed_reasoning :: proc(agent: ^Agent, entries: []json.Value) {
	removed := make(map[string]bool, 4)
	for entry in entries {
		object, ok := object_of(entry)
		if !ok || obj_string(object, "type") != "reasoning" || obj_string(object, "action") != "removed" {
			continue
		}
		if id, has_id := string_of(obj_value(object, "id")); has_id && id != "" {
			removed[id] = true
		}
	}
	if len(removed) == 0 {
		return
	}
	agent.items = filter_removed_reasoning(agent.items[:], removed)
	if agent.edited_pending && len(agent.edit_tail) > 0 {
		agent.edit_tail = filter_removed_reasoning(agent.edit_tail[:], removed)
	}
	transcript_mark_rewrite(agent)
}

// filter_removed_reasoning 返回去掉指定 id 的 reasoning item 后的列表。
@(private)
filter_removed_reasoning :: proc(items: []json.Value, removed: map[string]bool) -> [dynamic]json.Value {
	out := make([dynamic]json.Value, 0, len(items))
	for item in items {
		object, ok := object_of(item)
		if ok && obj_string(object, "type") == "reasoning" {
			if id, has_id := string_of(obj_value(object, "id")); has_id && removed[id] {
				continue
			}
		}
		append(&out, item)
	}
	return out
}

// --- 循环 ---

// context_full_summary 说明上下文耗尽时停在什么地方。
@(private)
context_full_summary :: proc(agent: ^Agent) -> string {
	return fmt.aprintf(
		"the context no longer fits the model's window (last request: {} tokens before this turn)",
		format_commas(agent.meta.last_context_tokens),
	)
}

// save_mid_turn 在下一个步骤运行前把工具调用和每个已完成的结果写进 transcript.json。
// 进程在一轮中间被杀掉时，恢复后能看到哪些调用跑过；还没结果的调用由 provider_pair_calls 补上。
// good=false 让这份还没被服务接受的中间状态不进入 transcript.last_good.json。
@(private)
save_mid_turn :: proc(agent: ^Agent) {
	load_transcript_if_edited(agent, mid_turn = true)
	save_transcript(agent, good = false)
}

// run_turn 调用模型并执行它的工具，直到它不再调用工具为止。
run_turn :: proc(agent: ^Agent) -> Turn_Result {
	start_turn := agent.meta.turn
	empty_replies := 0
	incomplete_replies := 0
	for {
		if agent_interrupt_pending(agent) {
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
		agent_observe(agent, Agent_Event{kind = .Model_Call, turn = agent.meta.turn})
		agent.step_len = agent.saved_len
		agent.has_step_len = true
		resp, api_error, ok := call_model(agent)
		if !ok {
			if agent_interrupt_pending(agent) {
				return Turn_Result{status = STATUS_INTERRUPT}
			}
			if revert_rejected_edit(agent, api_error) {
				continue
			}
			return Turn_Result{status = STATUS_ERROR, summary = failure_text(api_error)}
		}
		// 服务接受了这次请求，手动编辑的 transcript 也算被接受了。
		agent.edited_pending = false
		clear(&agent.edit_tail)
		response, has_response := object_of(resp)
		if has_response {
			if transformations, has_transformations := obj_array(response, "input_transformations"); has_transformations && len(transformations) > 0 {
				fields := new_object(1)
				fields["entries"] = transformations
				agent_journal(agent, "input_transformations", fields)
				prune_removed_reasoning(agent, transformations[:])
			}
		}
		digest := provider_digest(resp)
		if !is_blank(digest.thought) {
			// 思考摘要无论后面有没有工具调用都发出去，宿主要不要显示自己决定。
			agent_observe(agent, Agent_Event{kind = .Thought, text = digest.thought, turn = agent.meta.turn})
		}
		response_status := ""
		if has_response {
			response_status = obj_string(response, "status", "")
		}
		incomplete := response_status == "incomplete"
		if provider_context_exhausted(resp) {
			// 输入已经被接受并计费，但没有可用的助手输出：保存用户消息，不执行也不重放不完整的调用。
			for item in digest.items {
				if object, is_object := object_of(item); is_object && obj_string(object, "role", "") == "user" {
					append_item(agent, item)
				}
			}
			save_transcript(agent, true)
			return Turn_Result{status = STATUS_CONTEXT_FULL, summary = context_full_summary(agent)}
		}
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
		if !incomplete {
			incomplete_replies = 0
		}
		if incomplete {
			details := "null"
			if has_response {
				if encoded := json_compact(obj_value(response, "incomplete_details")); encoded != nil {
					details = string(encoded)
				}
			}
			incomplete_replies += 1
			if incomplete_replies >= 3 {
				return Turn_Result {
					status = STATUS_ERROR,
					summary = fmt.aprintf(
						"the model response was incomplete 3 times: {}",
						details,
					),
				}
			}
			append(
				&agent.notes,
				fmt.aprintf("[harness] the model response was cut off: {}", details),
			)
		}
		for item in digest.items {
			append_item(agent, item)
		}
		if !is_blank(digest.text) {
			fields := new_object(1)
			fields["text"] = json.String(digest.text)
			agent_journal(agent, "assistant", fields)
			// 回复的全文总是通过 Reply 发出；流式期间的增量另走 Reply_Delta。
			agent_observe(agent, Agent_Event{kind = .Reply, text = digest.text})
		}
		if len(digest.calls) > 0 {
			// 调用先写进磁盘，再开始执行。
			save_mid_turn(agent)
		}
		for call, index in digest.calls {
			if agent_interrupt_pending(agent) {
				return Turn_Result{status = STATUS_INTERRUPT}
			}
			if run_tool_call(agent, call, index + 1) {
				return Turn_Result{status = STATUS_INTERRUPT}
			}
			save_mid_turn(agent)
		}
		load_transcript_if_edited(agent, mid_turn = true) // 本轮内通过 bash 改过的 transcript 也要采纳
		line := status_line(agent)
		if agent.cfg.status_line {
			append(&agent.notes, line)
		}
		save_transcript(agent, true)
		agent_log(
			agent,
			fmt.aprintf(
				"{} | {} tool calls | {} items",
				line,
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
@(private)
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
		Agent_Event {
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
	append_item(agent, provider_tool_result(call.call_id, result))
	agent_observe(agent, Agent_Event{kind = .Tool_End, name = name, text = result})
	return false
}

// ask 追加一条来自人的消息，消息里点名的图片也一起附上。
ask :: proc(agent: ^Agent, text: string) {
	load_transcript_if_edited(agent)
	found, problems := find_images(text, agent.cfg.workdir, agent.cfg.image_max_bytes)
	for problem in problems {
		notify(agent, fmt.aprintf("[harness] {}", problem))
	}
	paths := make([]string, len(found))
	parts := make([]json.Value, len(found))
	for image, index in found {
		paths[index] = image.path
		parts[index] = image.part
	}
	if len(found) > 0 {
		notify(agent, fmt.aprintf("[harness] attached {}", strings.join(paths, ", ")))
	}
	append_item(agent, provider_user(text, parts))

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

// interrupted 给没来得及返回的工具调用补上结果，让 transcript 保持合法。
interrupted :: proc(agent: ^Agent) {
	open := provider_open_calls(agent.items[:])
	for call_id in open {
		append_item(agent, provider_tool_result(call_id, INTERRUPTED_RESULT))
	}
	append(&agent.notes, "[harness] the user interrupted the previous turn.")
	agent_journal(agent, "interrupt", new_object(0))
	agent.meta.status = STATUS_IDLE
	save_transcript(agent, true)
}

// agent_finish 记下一次运行的最终状态：result.md、journal、meta。
agent_finish :: proc(agent: ^Agent, status: string, summary: string) {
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
	agent_log(agent, fmt.aprintf("finished: {} after {} turns", status, agent.meta.turn))
}

// agent_finish_summary 是最近一次 agent_finish 的摘要。
agent_finish_summary :: proc(agent: ^Agent) -> string {
	return agent.meta.finish_summary
}

// agent_workdir 是这个会话的工作目录。
agent_workdir :: proc(agent: ^Agent) -> string {
	return agent.cfg.workdir
}

// agent_model 是这个会话用的模型名。
agent_model :: proc(agent: ^Agent) -> string {
	return agent.cfg.model
}

// agent_home 是会话目录。
agent_home :: proc(agent: ^Agent) -> string {
	return agent.home
}

// --- meta 的 JSON 形状 ---

@(private)
meta_to_json :: proc(meta: Meta) -> json.Object {
	object := new_object(16)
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
	object["transcript_sha"] = json.String(meta.transcript_sha)
	return object
}

@(private)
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
		transcript_sha = obj_string(object, "transcript_sha", ""),
	}
}
