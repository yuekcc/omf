// 朴素终端输出：没有颜色、没有 spinner、没有布局。每个事件就是几次打印。
package main

import "core:fmt"
import "core:os"
import "core:strings"

// clean 去掉终端控制序列：模型回复、命令或输出原样写出去可能会清屏、覆盖界面或设置剪贴板。
// 换行和制表符保留。与 Python 版 render.clean 保持一致。
clean :: proc(text: string) -> string {
	builder := strings.builder_make_len_cap(0, len(text))
	i := 0
	for i < len(text) {
		b := text[i]
		if b == 0x1b {
			// CSI: ESC [ 参数 中间字节 终止字节
			if i + 1 < len(text) && text[i+1] == '[' {
				j := i + 2
				for j < len(text) && is_csi_parameter(text[j]) {
					j += 1
				}
				for j < len(text) && is_csi_intermediate(text[j]) {
					j += 1
				}
				if j < len(text) && is_csi_final(text[j]) {
					i = j + 1
					continue
				}
				i += 1
				continue
			}
			// OSC: ESC ] 内容 (BEL 或 ESC \)
			if i + 1 < len(text) && text[i+1] == ']' {
				j := i + 2
				for j < len(text) && text[j] != 0x07 && text[j] != 0x1b {
					j += 1
				}
				if j < len(text) && text[j] == 0x07 {
					i = j + 1
					continue
				}
				if j + 1 < len(text) && text[j] == 0x1b && text[j+1] == '\\' {
					i = j + 2
					continue
				}
				i += 1
				continue
			}
			// 字符集选择: ESC ( 或 ) 后面跟一个字母或数字
			if i + 2 < len(text) && (text[i+1] == '(' || text[i+1] == ')') &&
			   is_ascii_upper_or_digit(text[i+2]) {
				i += 3
				continue
			}
			i += 1
			continue
		}
		if is_stripped_control(b) {
			i += 1
			continue
		}
		strings.write_byte(&builder, b)
		i += 1
	}
	return strings.to_string(builder)
}

is_csi_parameter :: proc(b: byte) -> bool {
	return (b >= '0' && b <= '9') || b == ';' || b == '?' || b == '<' || b == '>' || b == '='
}

is_csi_intermediate :: proc(b: byte) -> bool {
	return b >= 0x20 && b <= 0x2f
}

is_csi_final :: proc(b: byte) -> bool {
	return b >= 0x40 && b <= 0x7e
}

is_ascii_upper_or_digit :: proc(b: byte) -> bool {
	return (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
}

is_stripped_control :: proc(b: byte) -> bool {
	return b <= 0x08 || (b >= 0x0b && b <= 0x1f) || b == 0x7f
}

// Renderer 把 agent 的事件打到一个流上。
// headless 运行时把工具活动打到 stderr，把 stdout 留给最终回复。
Renderer :: struct {
	stream:      ^os.File,
	enabled:     bool,
	show_output: bool,
	show_reply:  bool,
}

// Event_Kind 是 agent 事件种类。
Event_Kind :: enum {
	Model_Call,
	Tool_Start,
	Tool_End,
	Reply,
	Notice,
	Error,
}

// Render_Event 是一次事件的全部信息；不用的字段留空。
Render_Event :: struct {
	kind:    Event_Kind,
	name:    string,
	command: string,
	args:    string,
	text:    string,
	turn:    i64,
}

// say 打印一行；流已经关掉时也没什么可做的，静默跳过。
renderer_say :: proc(renderer: ^Renderer, text: string) {
	if !renderer.enabled {
		return
	}
	// 写不出去（比如管道被关掉）也没有补救手段，静默跳过。
	fmt.fprintln(renderer.stream, clean(text))
}

// render_event 按事件种类打印。
render_event :: proc(renderer: ^Renderer, event: Render_Event) {
	switch event.kind {
	case .Tool_Start:
		if event.name == "bash" {
			renderer_say(renderer, strings.concatenate({"$ ", event.command}))
		} else {
			renderer_say(renderer, fmt.aprintf("[tool] {} {}", event.name, event.args))
		}
	case .Tool_End:
		if renderer.show_output {
			text := strings.trim_right(event.text, "\n")
			if len(text) > 0 {
				renderer_say(renderer, text)
			}
			renderer_say(renderer, "")
		}
	case .Reply:
		if renderer.show_reply {
			text := strings.trim_space(event.text)
			if len(text) > 0 {
				renderer_say(renderer, text)
				renderer_say(renderer, "")
			}
		}
	case .Notice:
		renderer_say(renderer, event.text)
	case .Error:
		renderer_say(renderer, fmt.aprintf("[error] {}", event.text))
	case .Model_Call:
		// 模型调用本身不打印；状态行会说明进度。
	}
}

// renderer_banner 是交互会话开头的那几行。
renderer_banner :: proc(renderer: ^Renderer, agent: ^Agent, resumed: bool) {
	state := "new"
	if resumed {
		state = "resumed"
	}
	first_line := fmt.aprintf(
		"omf freehand | {} session {}",
		state,
		filepath_base(agent.home),
	)
	renderer_say(renderer, first_line)
	renderer_say(renderer, fmt.aprintf("model {} | workdir {}", agent.cfg.model, agent.cfg.workdir))
	renderer_say(renderer, fmt.aprintf("transcript {}", join_path(agent.home, "transcript.json")))
	renderer_say(renderer, "Type /quit to exit, /status for counters, /help for commands.")
	renderer_say(renderer, "")
}

// stdout_renderer 是交互模式的默认渲染器。
stdout_renderer :: proc() -> Renderer {
	return Renderer{stream = os.stdout, enabled = true, show_output = true, show_reply = true}
}

// stderr_renderer 是 headless 模式的默认渲染器：stdout 只留最终回复。
stderr_renderer :: proc() -> Renderer {
	return Renderer{stream = os.stderr, enabled = true, show_output = true, show_reply = false}
}
