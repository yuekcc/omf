#+build linux, darwin, freebsd, openbsd, netbsd
package main

import "core:sys/posix"
import omf "../omf"

// on_sigint_signal 是 POSIX 信号处理程序，只把信号号转给 on_sigint。
on_sigint_signal :: proc "c" (signal: posix.Signal) {
	on_sigint(i32(signal))
}

// install_interrupt_handler 注册 Ctrl-C 处理程序。
// 新进程拿到的"上一个处理程序"是 SIG_DFL，也就是 0；只有 SIG_ERR 表示失败。
install_interrupt_handler :: proc() {
	previous := posix.signal(.SIGINT, on_sigint_signal)
	if cast(rawptr)previous == posix.SIG_ERR {
		omf.warn("[omf] cannot install the Ctrl-C handler; Ctrl-C ends the process instead")
	}
}
