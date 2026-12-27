#+build windows
package omf_tui

import win "core:sys/windows"
import "omf:omf"

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	SetStdHandle :: proc(nStdHandle: win.DWORD, hHandle: win.HANDLE) -> win.BOOL ---
}

// ATTACH_PARENT_PROCESS 是 AttachConsole 的参数，core:sys/windows 里没有定义。
ATTACH_PARENT_PROCESS :: ~win.DWORD(0)

// console_ctrl_handler 由 Windows 在控制台事件上从别的线程调用。
// 只置原子标志：Ctrl-C / Ctrl-Break 让当前回合结束，其它事件退回默认处理。
console_ctrl_handler :: proc "system" (ctrl_type: win.DWORD) -> win.BOOL {
	switch ctrl_type {
	case win.CTRL_C_EVENT, win.CTRL_BREAK_EVENT:
		on_sigint(0)
		return win.TRUE
	case:
		return win.FALSE
	}
}

// use_utf8_console 把控制台的输入输出代码页设成 UTF-8。
// Odin 的字符串本来就是 UTF-8，控制台默认代码页（比如 936）会把中文显示和输入弄成乱码。
// 没有控制台时调用失败，不影响重定向的输出。
use_utf8_console :: proc() {
	_ = win.SetConsoleOutputCP(.UTF8)
	_ = win.SetConsoleCP(.UTF8)
}

// install_interrupt_handler 在 Windows 上只靠控制台事件收 Ctrl-C。
// Windows 的 Ctrl-C 是控制台事件，不走 signal(SIGINT)。
install_interrupt_handler :: proc() {
	use_utf8_console()
	if !bool(win.SetConsoleCtrlHandler(console_ctrl_handler, win.TRUE)) {
		omf.warn("[omf] cannot install the Ctrl-C handler; Ctrl-C ends the process instead")
	}
}

// ensure_console 确保交互会话有一个控制台可以送 Ctrl-C。
// 已经挂有时什么都不做；没有时先绑父进程的控制台，绑不上就新建一个。
// 新建的控制台只用来收 Ctrl-C，原来的标准句柄会被放回去，输出重定向不受影响。
ensure_console :: proc() -> bool {
	if win.GetConsoleWindow() != nil {
		use_utf8_console()
		return true
	}
	if bool(win.AttachConsole(ATTACH_PARENT_PROCESS)) {
		use_utf8_console()
		return true
	}
	saved_stdin := win.GetStdHandle(win.STD_INPUT_HANDLE)
	saved_stdout := win.GetStdHandle(win.STD_OUTPUT_HANDLE)
	saved_stderr := win.GetStdHandle(win.STD_ERROR_HANDLE)
	if !bool(win.AllocConsole()) {
		return false
	}
	SetStdHandle(win.STD_INPUT_HANDLE, saved_stdin)
	SetStdHandle(win.STD_OUTPUT_HANDLE, saved_stdout)
	SetStdHandle(win.STD_ERROR_HANDLE, saved_stderr)
	use_utf8_console()
	return true
}
