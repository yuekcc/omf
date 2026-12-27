// 中断：Ctrl-C 的处理程序从别的线程置中断标志，交互循环读它。
package omf_tui

import "base:intrinsics"
import "omf:omf"

// active_agent 是当前会话；Ctrl-C 的处理程序从别的线程读它并置中断标志。
active_agent: ^omf.Agent
sigint_flag: u32

set_active_agent :: proc(agent: ^omf.Agent) {
	intrinsics.atomic_store(&active_agent, agent)
}

on_sigint :: proc "contextless" (_: i32) {
	intrinsics.atomic_store(&sigint_flag, 1)
	agent := intrinsics.atomic_load(&active_agent)
	if agent != nil {
		omf.agent_request_interrupt(agent)
	}
}
