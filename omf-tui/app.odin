// 交互式全屏 TUI 的运行时：事件循环、输入处理、worker 线程和界面渲染。
package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import omf "../omf"

Dialog_Kind :: enum {
	help,
}

Turn_Request :: struct {
	display: string,
	message: string,
}

Ui_Event_Kind :: enum {
	model_call,
	tool_start,
	tool_end,
	thought,
	reply,
	notice,
	error,
	turn_done,
}

Ui_Event :: struct {
	kind:    Ui_Event_Kind,
	name:    string,
	command: string,
	args:    string,
	text:    string,
	summary: string,
	status:  string,
	turn:    i64,
}

Turn_Job :: struct {
	app:     ^App,
	message: string,
}

App :: struct {
	allocator:          runtime.Allocator,
	agent:              ^omf.Agent,
	theme:              Theme,
	view:               Conversation_View,
	editor:             Editor_State,
	painter:            Fullscreen_Renderer,
	decoder:            Input_Decoder,
	loader:             Loader,
	search:             Search_State,
	search_active:      bool,
	dialog:             Maybe(Dialog_Kind),
	dialog_scroll:      int,
	completion_ctx:     Completion_Context,
	skill_commands:     [dynamic]Command_Entry,
	queued:             [dynamic]Turn_Request,
	turn_active:        bool,
	turn_started_ms:    i64,
	next_loader_frame_ms: i64,
	dirty:              bool,
	quit:               bool,
	event_mutex:        sync.Mutex,
	pending_events:     [dynamic]Ui_Event,
	pump_buffer:        [dynamic]Ui_Event,
	tool_counter:       int,
	current_tool_id:    string,
	current_tool_name:  string,
	current_tool_command: string,
	current_tool_start_ms: i64,
	last_size:          Size,
	frame_arena:        mem.Dynamic_Arena,
}



now_ms :: proc() -> i64 {
	return i64(time.now()._nsec / 1_000_000)
}

// --- 初始化和清理 ---

app_init :: proc(app: ^App, agent: ^omf.Agent) {
	app.allocator = context.allocator
	app.agent = agent
	app.theme = theme_init(theme_detect(os.is_tty(os.stdout)))
	app.view = conv_init(app.allocator)
	editor_init(&app.editor, app.allocator)
	app.painter = renderer_init(app.allocator)
	app.decoder = decoder_make(app.allocator)
	app.search = search_state_init(app.allocator)
	app.loader = Loader{}
	app.search_active = false
	app.dialog = nil
	app.dialog_scroll = 0
	app.skill_commands = make([dynamic]Command_Entry, 0, 8, app.allocator)
	cwd := omf.agent_workdir(agent)
	for skill in omf.skills_list(cwd) {
		desc := len(skill.description) > 0 ? strings.clone(skill.description, app.allocator) : strings.clone("(no description)", app.allocator)
		append(&app.skill_commands, Command_Entry{
			text = fmt.aprintf("/skill:{}", skill.name, allocator = app.allocator),
			description = desc,
		})
	}
	app.completion_ctx = Completion_Context{
		commands = app.skill_commands[:],
		cwd = cwd,
	}
	app.queued = make([dynamic]Turn_Request, 0, 4, app.allocator)
	app.pending_events = make([dynamic]Ui_Event, 0, 8, app.allocator)
	app.pump_buffer = make([dynamic]Ui_Event, 0, 8, app.allocator)
	app.event_mutex = {}
	app.turn_active = false
	app.current_tool_id = ""
	app.current_tool_name = ""
	app.current_tool_command = ""
	app.last_size = term_size()
	app.dirty = true
	app.quit = false
	omf.agent_on_event(agent, worker_event_handler, app)
}

app_destroy :: proc(app: ^App) {
	omf.agent_on_event(app.agent, nil, nil)
	if len(app.current_tool_id) > 0 {
		delete(app.current_tool_id, app.allocator)
	}
	if len(app.current_tool_name) > 0 {
		delete(app.current_tool_name, app.allocator)
	}
	if len(app.current_tool_command) > 0 {
		delete(app.current_tool_command, app.allocator)
	}
	for req in app.queued {
		delete(req.display, app.allocator)
		delete(req.message, app.allocator)
	}
	delete(app.queued)
	for cmd in app.skill_commands {
		delete(cmd.text, app.allocator)
		delete(cmd.description, app.allocator)
	}
	delete(app.skill_commands)
	// pending_events / pump_buffer 里可能还有未处理的事件。
	app_free_events(&app.pending_events, app.allocator)
	app_free_events(&app.pump_buffer, app.allocator)
	delete(app.pending_events)
	delete(app.pump_buffer)
	decoder_destroy(&app.decoder)
	search_state_destroy(&app.search)
	editor_destroy(&app.editor)
	conv_destroy(&app.view)
	renderer_destroy(&app.painter)
}

app_free_events :: proc(events: ^[dynamic]Ui_Event, allocator: runtime.Allocator) {
	for ev in events {
		if len(ev.name) > 0 {
			delete(ev.name, allocator)
		}
		if len(ev.command) > 0 {
			delete(ev.command, allocator)
		}
		if len(ev.args) > 0 {
			delete(ev.args, allocator)
		}
		if len(ev.text) > 0 {
			delete(ev.text, allocator)
		}
		if len(ev.summary) > 0 {
			delete(ev.summary, allocator)
		}
		if len(ev.status) > 0 {
			delete(ev.status, allocator)
		}
	}
	clear(events)
}

// --- worker 事件 ---

worker_event_handler :: proc(user_data: rawptr, event: omf.Agent_Event) {
	app := cast(^App)user_data
	ev: Ui_Event
	switch event.kind {
	case .Model_Call:
		ev.kind = .model_call
	case .Tool_Start:
		ev.kind = .tool_start
	case .Tool_End:
		ev.kind = .tool_end
	case .Thought:
		ev.kind = .thought
	case .Reply:
		ev.kind = .reply
	case .Notice:
		ev.kind = .notice
	case .Error:
		ev.kind = .error
	}
	ev.turn = event.turn
	if len(event.name) > 0 {
		ev.name = strings.clone(event.name, app.allocator)
	}
	if len(event.command) > 0 {
		ev.command = strings.clone(event.command, app.allocator)
	}
	if len(event.args) > 0 {
		ev.args = strings.clone(event.args, app.allocator)
	}
	if len(event.text) > 0 {
		ev.text = strings.clone(event.text, app.allocator)
	}
	sync.mutex_lock(&app.event_mutex)
	append(&app.pending_events, ev)
	sync.mutex_unlock(&app.event_mutex)
}

worker_run :: proc(data: rawptr) {
	job := cast(^Turn_Job)data
	app := job.app
	result := omf.submit(app.agent, job.message)
	ev := Ui_Event{
		kind = .turn_done,
		status = strings.clone(result.status, app.allocator),
		summary = strings.clone(result.summary, app.allocator),
	}
	sync.mutex_lock(&app.event_mutex)
	append(&app.pending_events, ev)
	sync.mutex_unlock(&app.event_mutex)
	delete(job.message, app.allocator)
	free(job, app.allocator)
}

app_pump_events :: proc(app: ^App) {
	sync.mutex_lock(&app.event_mutex)
	tmp := app.pending_events
	app.pending_events = app.pump_buffer
	app.pump_buffer = tmp
	sync.mutex_unlock(&app.event_mutex)

	for i in 0 ..< len(app.pump_buffer) {
		ev := &app.pump_buffer[i]
		app_process_ui_event(app, ev)
	}
	app_free_events(&app.pump_buffer, app.allocator)
}

app_loader_elapsed :: proc(app: ^App) -> u64 {
	now := now_ms()
	if now <= app.turn_started_ms {
		return 0
	}
	return u64(now - app.turn_started_ms)
}

app_set_loader_phase :: proc(app: ^App, phase: Loader_Phase, detail: string) {
	if loader_set_phase(&app.loader, phase, detail, app_loader_elapsed(app)) {
		app.dirty = true
	}
}

app_process_ui_event :: proc(app: ^App, ev: ^Ui_Event) {
	switch ev.kind {
	case .model_call:
		app_set_loader_phase(app, .thinking, "")
	case .thought:
		text := ev.text
		truncated := false
		if len(text) > THINKING_PREVIEW_BYTES {
			text = utf8_prefix_max_bytes(text, THINKING_PREVIEW_BYTES)
			truncated = true
		}
		conv_append_thinking(&app.view, app.theme, text, truncated)
		app.dirty = true
	case .reply:
		app_append_assistant_markdown(app, ev.text)
	case .tool_start:
		app_handle_tool_start(app, ev)
	case .tool_end:
		app_handle_tool_end(app, ev)
	case .notice:
		app_append_plain(app, ev.text)
	case .error:
		app_append_error(app, ev.text)
	case .turn_done:
		app_finish_turn(app, ev)
	}
}

app_handle_tool_start :: proc(app: ^App, ev: ^Ui_Event) {
	app.tool_counter += 1
	app_clear_current_tool(app)
	app.current_tool_id = fmt.aprintf("call-{}", app.tool_counter, allocator = app.allocator)
	app.current_tool_name = strings.clone(ev.name, app.allocator)
	arg := ev.name == "bash" ? ev.command : ev.args
	if len(arg) > 0 {
		app.current_tool_command = strings.clone(arg, app.allocator)
	}
	app.current_tool_start_ms = now_ms()
	app_set_loader_phase(app, .tool, ev.name)
	cols := term_size().col
	header := format_tool_header_alloc(app.allocator, app.theme, ev.name, app.current_tool_command, cols, .running)
	conv_append_tool_text(&app.view, header, app.current_tool_id)
	delete(header, app.allocator)
	app.dirty = true
}

app_handle_tool_end :: proc(app: ^App, ev: ^Ui_Event) {
	if len(app.current_tool_id) == 0 {
		app_append_plain(app, ev.text)
		return
	}
	cols := term_size().col
	summary := ""
	is_error := false
	if ev.name == "bash" {
		summary, is_error = bash_result_status(ev.text, app.allocator)
	}
	status := is_error ? Tool_Status.err : Tool_Status.ok
	header := format_tool_header_alloc(app.allocator, app.theme, app.current_tool_name, app.current_tool_command, cols, status)
	_ = conv_update_tool_header(&app.view, app.current_tool_id, header)
	delete(header, app.allocator)

	body := ev.name == "bash" ? bash_result_body(ev.text) : ev.text
	if len(body) > 0 {
		if looks_like_unified_diff(body) {
			conv_append_tool_diff(&app.view, body, app.current_tool_id)
		} else {
			conv_append_tool_body(&app.view, body, app.current_tool_id)
		}
	} else {
		conv_append_tool_body(&app.view, "", app.current_tool_id)
	}
	duration_ms: u64 = 0
	now := now_ms()
	if now > app.current_tool_start_ms {
		duration_ms = u64(now - app.current_tool_start_ms)
	}
	endline: string
	if is_error {
		endline = format_tool_end_error_alloc(app.allocator, app.theme, summary, duration_ms)
	} else {
		endline = format_tool_end_ok_alloc(app.allocator, app.theme, summary, duration_ms)
	}
	conv_append_tool_text(&app.view, endline, app.current_tool_id)
	delete(endline, app.allocator)
	delete(summary, app.allocator)
	app_set_loader_phase(app, .streaming, "")
	app.dirty = true
}

looks_like_unified_diff :: proc(text: string) -> bool {
	if strings.contains(text, "diff --git ") {
		return true
	}
	if strings.contains(text, "\n@@ ") || strings.has_prefix(text, "@@ ") {
		if strings.contains(text, "+++ ") && strings.contains(text, "--- ") {
			return true
		}
	}
	return false
}

app_clear_current_tool :: proc(app: ^App) {
	if len(app.current_tool_id) > 0 {
		delete(app.current_tool_id, app.allocator)
	}
	if len(app.current_tool_name) > 0 {
		delete(app.current_tool_name, app.allocator)
	}
	if len(app.current_tool_command) > 0 {
		delete(app.current_tool_command, app.allocator)
	}
	app.current_tool_id = ""
	app.current_tool_name = ""
	app.current_tool_command = ""
}

app_finish_turn :: proc(app: ^App, ev: ^Ui_Event) {
	app.turn_active = false
	app_clear_current_tool(app)
	switch ev.status {
	case omf.STATUS_INTERRUPT:
		omf.interrupted(app.agent)
		omf.agent_clear_interrupt(app.agent)
		app_append_plain(app, "[interrupted]")
	case omf.STATUS_ERROR:
		app_append_error(app, ev.summary)
	case omf.STATUS_DONE, omf.STATUS_REPLIED:
		if len(ev.summary) > 0 {
			app_append_assistant_markdown(app, ev.summary)
		}
	case:
		if len(ev.summary) > 0 {
			msg := fmt.aprintf("[harness] {}", ev.summary, allocator = app.allocator)
			app_append_plain(app, msg)
			delete(msg, app.allocator)
		}
	}
	app.dirty = true
	if !app.quit && len(app.queued) > 0 {
		req := app.queued[0]
		ordered_remove(&app.queued, 0)
		app_start_turn(app, req)
	}
}

// --- 会话输出 ---

app_append_plain :: proc(app: ^App, text: string) {
	trimmed := strings.trim_right(text, "\r\n")
	if len(trimmed) == 0 {
		return
	}
	conv_append_text(&app.view, trimmed)
	conv_append_text(&app.view, "\n")
	app.dirty = true
}

app_append_error :: proc(app: ^App, text: string) {
	msg := fmt.aprintf("[error] {}", text, allocator = app.allocator)
	app_append_plain(app, msg)
	delete(msg, app.allocator)
}

app_append_assistant_markdown :: proc(app: ^App, text: string) {
	if len(strings.trim_space(text)) == 0 {
		return
	}
	width := max(1, term_size().col - 1)
	rendered := markdown_render_alloc(app.allocator, app.theme, text, width, false)
	if len(rendered) > 0 {
		conv_append_text(&app.view, rendered)
		conv_append_text(&app.view, "\n")
	}
	delete(rendered, app.allocator)
	app.dirty = true
}

app_start_turn :: proc(app: ^App, req: Turn_Request) {
	conv_follow_latest(&app.view)
	conv_append_user_message(&app.view, req.display)
	conv_append_text(&app.view, "\n")
	app.turn_active = true
	app.turn_started_ms = now_ms()
	app.next_loader_frame_ms = 0
	app.loader = Loader{}
	loader_set_phase(&app.loader, .thinking, "", 0)
	app_clear_current_tool(app)
	job := new(Turn_Job, app.allocator)
	job^ = Turn_Job{app = app, message = req.message}
	delete(req.display, app.allocator)
	worker := thread.create_and_start_with_data(job, worker_run, nil, .Normal, true)
	if worker == nil {
		app.turn_active = false
		delete(job.message, app.allocator)
		free(job, app.allocator)
		app_append_error(app, "cannot start the agent worker thread")
	}
	app.dirty = true
}

app_wait_worker :: proc(app: ^App) {
	if !app.turn_active {
		return
	}
	omf.agent_request_interrupt(app.agent)
	for app.turn_active {
		app_pump_events(app)
		if !app.turn_active {
			break
		}
		time.sleep(10 * time.Millisecond)
	}
}

// --- 初始横幅 ---

app_append_banner :: proc(app: ^App, resumed: bool) {
	state := resumed ? "resumed" : "new"
	first_line := fmt.aprintf("omf | {} session {}", state, filepath.base(omf.agent_home(app.agent)), allocator = app.allocator)
	app_append_plain(app, first_line)
	delete(first_line, app.allocator)
	second_line := fmt.aprintf(
		"model {} | workdir {}",
		omf.agent_model(app.agent),
		omf.agent_workdir(app.agent),
		allocator = app.allocator,
	)
	app_append_plain(app, second_line)
	delete(second_line, app.allocator)
	third_line := fmt.aprintf("transcript {}", omf.transcript_path(app.agent), allocator = app.allocator)
	app_append_plain(app, third_line)
	delete(third_line, app.allocator)
	app_append_plain(app, "Type /quit to exit, /status for counters, /help for commands.")
	app_append_plain(app, strings.trim_right(skills_banner(omf.agent_workdir(app.agent)), "\n"))
	conv_append_text(&app.view, "\n")
}

// --- 输入提交和命令 ---

app_submit_prompt :: proc(app: ^App) {
	text := strings.trim(editor_text(&app.editor), " \t\r\n")
	if len(text) == 0 {
		return
	}
	if strings.has_prefix(text, "/") {
		switch text {
		case "/quit", "/exit", "/q":
			app.quit = true
			editor_clear(&app.editor)
			autocomplete_clear(&app.editor.completion)
			app.dirty = true
			return
		case "/help":
			app.dialog = Dialog_Kind.help
			app.dialog_scroll = 0
			editor_clear(&app.editor)
			autocomplete_clear(&app.editor.completion)
			app.dirty = true
			return
		case "/status":
			app_append_plain(app, omf.status_line(app.agent))
			editor_clear(&app.editor)
			autocomplete_clear(&app.editor.completion)
			return
		case "/transcript":
			app_append_plain(app, omf.transcript_path(app.agent))
			editor_clear(&app.editor)
			autocomplete_clear(&app.editor.completion)
			return
		case "/skills":
			app_append_plain(app, strings.trim_right(describe_skills(omf.agent_workdir(app.agent)), "\n"))
			editor_clear(&app.editor)
			autocomplete_clear(&app.editor.completion)
			return
		}
	}
	display := strings.clone(text, app.allocator)
	message := strings.clone(text, app.allocator)
	if expanded, ok := omf.expand_skill(omf.agent_workdir(app.agent), text); ok {
		delete(message, app.allocator)
		message = expanded
	}
	editor_history_push(&app.editor, display)
	editor_clear(&app.editor)
	autocomplete_clear(&app.editor.completion)

	if app.turn_active {
		append(&app.queued, Turn_Request{display = display, message = message})
		app.dirty = true
	} else {
		app_start_turn(app, Turn_Request{display = display, message = message})
	}
}

// --- 键盘/鼠标事件分发 ---

prompt_history_idle :: proc(app: ^App) -> bool {
	if len(editor_text(&app.editor)) != 0 {
		return false
	}
	if _, has_hist := app.editor.history_idx.?; has_hist {
		return false
	}
	if _, has_hint := app.editor.completion_hint.?; has_hint {
		return false
	}
	return true
}

app_process_decoder_events :: proc(app: ^App) {
	for i in 0 ..< len(app.decoder.events) {
		ev := &app.decoder.events[i]
		#partial switch ev.kind {
		case .key:
			app_handle_key(app, ev.key)
		case .paste:
			app_handle_paste(app, ev.paste_text)
		case .mouse:
			app_handle_mouse(app, ev.mouse)
		case .unsupported:
		}
	}
	input_events_free(&app.decoder)
}

app_handle_paste :: proc(app: ^App, text: string) {
	if len(text) == 0 {
		return
	}
	if _, has_dialog := app.dialog.?; has_dialog {
		return
	}
	if app.search_active {
		if search_push_slice(&app.search, text) {
			search_refresh(&app.search, &app.view)
		}
		app.dirty = true
		return
	}
	if !editor_insert(&app.editor, text) {
		app_append_plain(app, "[harness] prompt exceeds 64 KiB; paste was truncated")
	}
	app.dirty = true
}

app_handle_key :: proc(app: ^App, key: Input_Key) {
	ctrl := .ctrl in key.mods
	alt := .alt in key.mods
	shift := .shift in key.mods

	if _, has_dialog := app.dialog.?; has_dialog {
		app_handle_dialog_key(app, key)
		return
	}
	if app.search_active {
		app_handle_search_key(app, key)
		return
	}

	if key.kind == .rune && ctrl {
		switch key.r {
		case 'c':
			app_interrupt_or_clear(app)
			return
		case 'd':
			if len(editor_text(&app.editor)) == 0 {
				app.quit = true
				app.dirty = true
				return
			}
			editor_delete(&app.editor)
			app.dirty = true
			return
		case 'a':
			editor_move_home(&app.editor)
		case 'e':
			editor_move_end(&app.editor)
		case 'b':
			editor_move_left(&app.editor)
		case 'f':
			if len(editor_text(&app.editor)) == 0 {
				search_begin(&app.search, &app.view)
				app.search_active = true
				autocomplete_clear(&app.editor.completion)
			} else {
				editor_move_right(&app.editor)
			}
		case 'x':
			if sel, ok := editor_selected_text(&app.editor); ok {
				if write_osc52_clipboard(sel) {
					conv_show_notice(&app.view, "Cut", now_ms())
				}
				editor_delete_selection(&app.editor)
			}
		case 'l':
			renderer_invalidate(&app.painter)
		case 'o':
			conv_set_tools_expanded(&app.view, !app.view.tools_expanded)
		case 'p':
			editor_refresh_completion(&app.editor, app.completion_ctx)
			if autocomplete_is_open(&app.editor.completion) {
				autocomplete_move_up(&app.editor.completion)
			} else if prompt_history_idle(app) {
				conv_jump_to_previous_user_message(&app.view)
			} else {
				editor_move_up(&app.editor, max(1, term_size().col - 1))
			}
		case 'n':
			editor_refresh_completion(&app.editor, app.completion_ctx)
			if autocomplete_is_open(&app.editor.completion) {
				autocomplete_move_down(&app.editor.completion)
			} else if prompt_history_idle(app) {
				conv_jump_to_next_user_message(&app.view)
			} else {
				editor_move_down(&app.editor, max(1, term_size().col - 1))
			}
		case 'u':
			editor_kill_to_line_start(&app.editor)
		case 'k':
			editor_kill_to_line_end(&app.editor)
		case 'w':
			editor_kill_word_back(&app.editor)
		case:
			return
		}
		app.dirty = true
		return
	}

	if key.kind == .rune && alt {
		switch key.r {
		case 'b':
			editor_move_word_left(&app.editor)
			app.dirty = true
		case 'f':
			editor_move_word_right(&app.editor)
			app.dirty = true
		}
		return
	}

	switch key.kind {
	case .rune:
		if ctrl || alt {
			return
		}
		if !editor_insert_rune(&app.editor, key.r) {
			return
		}
		app.dirty = true
	case .tab:
		if shift {
			return
		}
		if editor_complete_with_tab(&app.editor, app.completion_ctx) {
			app.dirty = true
		}
	case .enter:
		if shift || alt {
			editor_insert_newline(&app.editor)
			app.dirty = true
			return
		}
		editor_refresh_completion(&app.editor, app.completion_ctx)
		if editor_complete_with_enter(&app.editor, app.completion_ctx) {
			app.dirty = true
			return
		}
		if editor_has_trailing_continuation(&app.editor) {
			editor_backspace(&app.editor)
			editor_insert_newline(&app.editor)
			app.dirty = true
			return
		}
		app_submit_prompt(app)
	case .backspace:
		editor_backspace(&app.editor)
		app.dirty = true
	case .delete:
		editor_delete(&app.editor)
		app.dirty = true
	case .left:
		if ctrl || alt {
			editor_move_word_left(&app.editor)
		} else {
			editor_move_left(&app.editor)
		}
		app.dirty = true
	case .right:
		if ctrl || alt {
			editor_move_word_right(&app.editor)
		} else {
			editor_move_right(&app.editor)
		}
		app.dirty = true
	case .up:
		if alt {
			if prompt_history_idle(app) {
				conv_jump_to_previous_user_message(&app.view)
			} else {
				editor_move_up(&app.editor, max(1, term_size().col - 1))
			}
		} else {
			editor_refresh_completion(&app.editor, app.completion_ctx)
			if autocomplete_is_open(&app.editor.completion) {
				autocomplete_move_up(&app.editor.completion)
			} else {
				editor_move_up(&app.editor, max(1, term_size().col - 1))
			}
		}
		app.dirty = true
	case .down:
		if alt {
			if prompt_history_idle(app) {
				conv_jump_to_next_user_message(&app.view)
			} else {
				editor_move_down(&app.editor, max(1, term_size().col - 1))
			}
		} else {
			editor_refresh_completion(&app.editor, app.completion_ctx)
			if autocomplete_is_open(&app.editor.completion) {
				autocomplete_move_down(&app.editor.completion)
			} else {
				editor_move_down(&app.editor, max(1, term_size().col - 1))
			}
		}
		app.dirty = true
	case .home:
		editor_move_home(&app.editor)
		app.dirty = true
	case .end:
		editor_move_end(&app.editor)
		app.dirty = true
	case .page_up:
		conv_scroll_up(&app.view, max(1, app.view.body_height - 1))
		app.dirty = true
	case .page_down:
		conv_scroll_down(&app.view, max(1, app.view.body_height - 1))
		app.dirty = true
	case .escape:
		editor_refresh_completion(&app.editor, app.completion_ctx)
		if autocomplete_is_open(&app.editor.completion) {
			autocomplete_dismiss(&app.editor.completion)
		} else if _, _, has_sel := editor_selected_range(&app.editor); has_sel {
			editor_clear_selection(&app.editor)
		}
		app.dirty = true
	case .insert, .ignore:
	}
}

app_interrupt_or_clear :: proc(app: ^App) {
	if sel, ok := editor_selected_text(&app.editor); ok {
		if write_osc52_clipboard(sel) {
			conv_show_copied_notice(&app.view, now_ms())
		}
		editor_clear_selection(&app.editor)
		app.dirty = true
		return
	}
	if app.turn_active {
		omf.agent_request_interrupt(app.agent)
		app.dirty = true
		return
	}
	if len(editor_text(&app.editor)) > 0 {
		editor_clear(&app.editor)
		autocomplete_clear(&app.editor.completion)
		app.dirty = true
	}
}

app_handle_search_key :: proc(app: ^App, key: Input_Key) {
	ctrl := .ctrl in key.mods
	alt := .alt in key.mods
	if (key.kind == .rune && key.r == 'c' && ctrl) || key.kind == .escape {
		search_restore_page(&app.search, &app.view)
		search_clear(&app.search)
		app.search_active = false
		app.view.mouse_gesture = nil
		app.dirty = true
		return
	}
	#partial switch key.kind {
	case .enter:
		if search_count(&app.search) == 0 {
			search_restore_page(&app.search, &app.view)
		}
		app.search_active = false
		app.dirty = true
	case .backspace:
		if search_pop_byte(&app.search) {
			search_refresh(&app.search, &app.view)
		}
		app.dirty = true
	case .delete:
		if search_pop_byte(&app.search) {
			search_refresh(&app.search, &app.view)
		}
		app.dirty = true
	case .up:
		search_step(&app.search, &app.view, false)
		app.dirty = true
	case .down:
		search_step(&app.search, &app.view, true)
		app.dirty = true
	case .page_up:
		conv_scroll_up(&app.view, max(1, app.view.body_height - 1))
		app.dirty = true
	case .page_down:
		conv_scroll_down(&app.view, max(1, app.view.body_height - 1))
		app.dirty = true
	case .rune:
		if ctrl {
			if key.r == 'u' {
				search_clear(&app.search)
				app.dirty = true
			}
			return
		}
		if alt {
			return
		}
		buf, size := encode_rune_temp(key.r)
		if search_push_slice(&app.search, string(buf[:size])) {
			search_refresh(&app.search, &app.view)
		}
		app.dirty = true
	case:
	}
}

app_handle_dialog_key :: proc(app: ^App, key: Input_Key) {
	ctrl := .ctrl in key.mods
	total := len(DIALOG_HELP_LINES)
	rows := term_size().row
	page_size := max(1, rows - 12)
	scroll_key: u8 = 0
	#partial switch key.kind {
	case .escape:
		app.dialog = nil
		app.dialog_scroll = 0
		app.dirty = true
		return
	case .enter:
		app.dialog = nil
		app.dialog_scroll = 0
		app.dirty = true
		return
	case .up:
		scroll_key = 'k'
	case .down:
		scroll_key = 'j'
	case .page_up:
		scroll_key = '['
	case .page_down:
		scroll_key = ']'
	case .rune:
		if ctrl && key.r == 'c' {
			app.dialog = nil
			app.dialog_scroll = 0
			app.dirty = true
			return
		}
		switch key.r {
		case 'q', 'Q', '?':
			app.dialog = nil
			app.dialog_scroll = 0
			app.dirty = true
			return
		case 'j':
			scroll_key = 'j'
		case 'k':
			scroll_key = 'k'
		case ' ':
			scroll_key = ']'
		case '[':
			scroll_key = '['
		case ']':
			scroll_key = ']'
		}
	}
	if scroll_key != 0 {
		app.dialog_scroll = dialog_scroll_offset(app.dialog_scroll, total, page_size, scroll_key)
		app.dirty = true
	}
}

app_handle_mouse :: proc(app: ^App, event: Mouse_Event) {
	if _, has_dialog := app.dialog.?; has_dialog {
		return
	}
	if app.search_active {
		return
	}
	size := term_size()
	if place_prompt_cursor(&app.editor, &app.view, size, event) {
		app.dirty = true
		return
	}
	result := handle_transcript_mouse(&app.view, &app.painter, size, event, context.temp_allocator)
	switch result.kind {
	case .handled:
		app.dirty = true
		return
	case .copy:
		if write_osc52_clipboard(result.text) {
			conv_show_copied_notice(&app.view, now_ms())
		}
		app.dirty = true
		return
	case .other:
	}
	if navigate_with_mouse(&app.view, event) {
		app.dirty = true
		return
	}
	if event.kind == .left && autocomplete_is_open(&app.editor.completion) && app.editor.completion.kind == .command {
		if event.row >= app.view.popup_row {
			index := event.row - app.view.popup_row
			item_index := app.editor.completion.scroll + index
			if index >= 0 && index < app.view.popup_rows && item_index >= 0 && item_index < len(app.editor.completion.items) {
				cand := app.editor.completion.items[item_index]
				editor_apply_completion(&app.editor, app.completion_ctx, cand)
				app.dirty = true
				return
			}
		}
	}
	if event.kind == .left || event.kind == .left_release {
		app.dirty = true
	}
}

// --- 渲染 ---

app_render :: proc(app: ^App) {
	a := context.temp_allocator
	size := term_size()
	width := max(0, size.col - 1)
	now := now_ms()

	if _, has_dialog := app.dialog.?; !has_dialog && !app.search_active {
		editor_refresh_completion(&app.editor, app.completion_ctx)
	}

	// 对话框
	dialog_lines: []string
	paged_title := ""
	if dk, has_dialog := app.dialog.?; has_dialog {
		_ = dk
		page_size := max(1, size.row - 12)
		total := len(DIALOG_HELP_LINES)
		r := dialog_visible_range(total, page_size, app.dialog_scroll)
		app.dialog_scroll = r.start
		title := "Help"
		if r.end - r.start < total {
			paged_title = fmt.aprintf("Help ({}-{}/{})", r.start + 1, r.end, total, allocator = a)
			title = paged_title
		}
		spec := Dialog_Spec{title = title, lines = DIALOG_HELP_LINES[r.start:r.end], hint = DIALOG_HINT}
		dialog_lines = dialog_render_lines(a, app.theme, spec, size.col)
	}
	// 补全弹窗
	popup_lines: []string
	if _, has_dialog := app.dialog.?; !has_dialog && !app.search_active && autocomplete_is_open(&app.editor.completion) {
		popup_lines = autocomplete_render_lines(&app.editor.completion, a, app.theme, size.col)
	}
	// 加载动画
	loader_line := ""
	activity := app.loader
	activity.elapsed_ms = app_loader_elapsed(app)
	if app.turn_active {
		loader_line = loader_render_line_alloc(&activity, a, app.theme, width)
	}
	// 搜索栏
	search_line: Maybe(string) = nil
	search_query: Maybe(string) = nil
	if app.search_active {
		search_line = search_prompt_line_alloc(a, app.theme, &app.search, width)
		if len(app.search.query) > 0 {
			search_query = string(app.search.query[:])
		}
	}
	// 页脚
	info := Footer_Info{
		model = omf.agent_model(app.agent),
		cwd = omf.agent_workdir(app.agent),
		session = filepath.base(omf.agent_home(app.agent)),
		expanded = app.view.tools_expanded,
		queued_count = len(app.queued),
		responsive_min_cols = 46,
	}
	footer := footer_render_lines(a, app.theme, info, width)

	// 排队中的消息预览
	queued_previews: []Pending_Preview
	if len(app.queued) > 0 {
		previews := make([]Pending_Preview, len(app.queued), a)
		for req, index in app.queued {
			previews[index] = Pending_Preview{key = index, text = req.display, number = index + 1}
		}
		queued_previews = previews
	}
	render_fullscreen_conversation(
		app.allocator,
		&app.painter,
		&app.view,
		&app.editor,
		loader_line,
		dialog_lines,
		popup_lines,
		footer[:],
		queued_previews,
		app.theme,
		search_line,
		search_query,
		.centered,
	)
	_ = now
}

// --- 主入口 ---

app_wait_timeout :: proc(app: ^App) -> int {
	if decoder_incomplete(&app.decoder) {
		return 20
	}
	if app.turn_active {
		return 16
	}
	return 50
}

app_run :: proc(agent: ^omf.Agent) -> int {
	if !os.is_tty(os.stdin) || !os.is_tty(os.stdout) {
		omf.warn("[omf] interactive mode needs a terminal (stdin and stdout must be a TTY)")
		return 1
	}
	resumed := omf.start(agent)
	raw, raw_ok := enter_raw_mode()
	if !raw_ok {
		omf.warn("[omf] cannot switch the terminal to raw mode")
		return 1
	}
	defer leave_raw_mode(&raw)

	write_stdout("\x1b[?1049h\x1b[?2004h" + ENHANCED_KEYS_ENABLE + MOUSE_ENABLE)
	defer {
		write_stdout(MOUSE_DISABLE + ENHANCED_KEYS_DISABLE + "\x1b[?2004l\x1b[0m\x1b[?25h\x1b[?1049l")
	}

	app := new(App)
	defer free(app)
	app_init(app, agent)
	defer app_destroy(app)
	app_append_banner(app, resumed)
	app.dirty = true

	// 交互期间用独立的帧分配器承接 context.temp_allocator 的临时分配，
	// 每帧重置它；会话和 agent 在启动时用主线程临时分配器创建的路径字符串保持不变。
	saved_temp := context.temp_allocator
	mem.dynamic_arena_init(&app.frame_arena, app.allocator, app.allocator)
	defer {
		context.temp_allocator = saved_temp
		mem.dynamic_arena_destroy(&app.frame_arena)
	}
	context.temp_allocator = mem.dynamic_arena_allocator(&app.frame_arena)

	buf: [4096]u8
	for !app.quit {
		now := now_ms()
		app_pump_events(app)

		if intrinsics.atomic_load(&sigint_flag) != 0 {
			intrinsics.atomic_store(&sigint_flag, 0)
			if app.turn_active {
				omf.agent_request_interrupt(app.agent)
			} else {
				app_interrupt_or_clear(app)
			}
		}

		size := term_size()
		if size != app.last_size {
			app.last_size = size
			app.dirty = true
		}
		if conv_expire_copied_notice(&app.view, now) {
			app.dirty = true
		}
		if _, has_gesture := app.view.mouse_gesture.?; has_gesture {
			if conv_scroll_selection(&app.view, now) {
				app.dirty = true
			}
		}

		if app.dirty || (app.turn_active && now >= app.next_loader_frame_ms) {
			app_render(app)
			app.dirty = false
			if app.turn_active {
				app.next_loader_frame_ms = now_ms() + LOADER_FRAME_MS
			} else {
				app.next_loader_frame_ms = 0
			}
		}
		mem.dynamic_arena_reset(&app.frame_arena)

		timeout := app_wait_timeout(app)
		n, timed_out, eof := read_input_timeout(buf[:], timeout)
		if eof {
			app.quit = true
			break
		}
		if n > 0 {
			decoder_feed_bytes(&app.decoder, buf[:n])
			app_process_decoder_events(app)
		} else if timed_out && decoder_incomplete(&app.decoder) {
			decoder_timeout(&app.decoder)
			app_process_decoder_events(app)
		}
		mem.dynamic_arena_reset(&app.frame_arena)
	}
	app_wait_worker(app)
	return 0
}
