// headless 入口与产物：单次任务、退出码。这些是命令行交互行为，不属于 SDK。
package main

import "core:fmt"
import omf "../omf"

// prepare_headless_task 读会话并加上开场任务：续上会话时 task 是下一条消息，新会话从它开场。
prepare_headless_task :: proc(agent: ^omf.Agent, task: string, has_task: bool) -> (resumed: bool) {
	resumed = omf.start(agent)
	if resumed {
		if has_task {
			omf.ask(agent, task)
			omf.save_transcript(agent, true)
		}
	} else {
		task_text := task
		if !has_task {
			if text, ok := omf.session_read_task(omf.agent_home(agent)); ok {
				task_text = text
			} else {
				task_text = "No task given."
			}
		}
		omf.ask(agent, task_text)
		omf.save_transcript(agent, true)
	}
	return resumed
}

// run_headless 处理 task（或 task.md）直到模型不再调用工具。
run_headless :: proc(agent: ^omf.Agent, task: string, has_task: bool) -> int {
	prepare_headless_task(agent, task, has_task)
	omf.agent_log(agent, fmt.aprintf("start: model={} workdir={}", omf.agent_model(agent), omf.agent_workdir(agent)))
	result := omf.run_turn(agent)
	if result.status == omf.STATUS_INTERRUPT {
		omf.interrupted(agent)
		omf.agent_clear_interrupt(agent)
		return 130
	}
	omf.agent_finish(agent, result.status, result.summary)
	if result.status == omf.STATUS_ERROR {
		return 1
	}
	return 0
}
