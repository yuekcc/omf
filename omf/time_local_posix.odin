#+build linux, darwin, freebsd, openbsd, netbsd
package omf

import "core:sys/posix"

// local_time 把 Unix 秒转成本地时间；用 localtime_r 写进局部结构，可多线程调用。
@(private)
local_time :: proc(at_unix: f64) -> (Local_Time, bool) {
	seconds := posix.time_t(i64(at_unix))
	broken: posix.tm
	if posix.localtime_r(&seconds, &broken) == nil {
		return {}, false
	}
	return Local_Time{
		year   = int(broken.tm_year) + 1900,
		month  = int(broken.tm_mon) + 1,
		day    = int(broken.tm_mday),
		hour   = int(broken.tm_hour),
		minute = int(broken.tm_min),
		second = int(broken.tm_sec),
	}, true
}
