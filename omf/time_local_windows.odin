#+build windows
package omf

import "core:c"
import "core:c/libc"

foreign import ucrt "system:libucrt.lib"

@(default_calling_convention = "c")
foreign ucrt {
	@(link_name = "_localtime64_s")
	_localtime64_s :: proc(result: ^libc.tm, timer: ^libc.time_t) -> c.int ---
}

// local_time 把 Unix 秒转成本地时间；用线程安全的 _localtime64_s 写进调用方的结构里。
@(private)
local_time :: proc(timer: ^libc.time_t, result: ^libc.tm) -> bool {
	return _localtime64_s(result, timer) == 0
}
