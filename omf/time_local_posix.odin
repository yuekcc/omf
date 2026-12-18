#+build linux, darwin, freebsd, openbsd, netbsd
package omf

import "core:c/libc"
import "core:sys/posix"

// local_time 把 Unix 秒转成本地时间；用 localtime_r 写进调用方的结构里，可多线程调用。
@(private)
local_time :: proc(timer: ^libc.time_t, result: ^libc.tm) -> bool {
	return posix.localtime_r(timer, result) != nil
}
