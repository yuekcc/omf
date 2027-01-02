// headless 入口与产物：单次任务、退出码。这些是命令行交互行为，不属于 SDK。
package omf_tui

import "core:fmt"
import "omf:omf"

// prepare_headless_task 读会话并加上开场任务：续上会话时 task 是下一条消息，新会话从它开场。
prepare_headless_task :: proc(agent: ^omf.Agent, task: string) -> (resumed: bool) {
	resumed = omf.start(agent)
	omf.ask(agent, task)
	omf.save_transcript(agent, true)
	return resumed
}

// run_headless 处理 task 直到模型不再调用工具。
run_headless :: proc(agent: ^omf.Agent, task: string) -> int {
	prepare_headless_task(agent, task)
	omf.agent_log(agent, fmt.aprintf("start: model={} workdir={}", omf.agent_model(agent), omf.agent_workdir(agent)))
	result := omf.run_turn(agent)
	if result.status == omf.STATUS_INTERRUPT {
		omf.interrupted(agent)
		omf.agent_finish(agent, omf.STATUS_INTERRUPT, "interrupted by user")
		omf.agent_clear_interrupt(agent)
		return 130
	}
	omf.agent_finish(agent, result.status, result.summary)
	if result.status == omf.STATUS_ERROR || result.status == omf.STATUS_MAX_TURNS ||
	   result.status == omf.STATUS_CONTEXT_FULL {
		return 1
	}
	return 0
}
