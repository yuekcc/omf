#+build windows
package omf

import "core:sys/windows"

// local_time 把 Unix 秒转成本地时间；用 Win32 的时间转换接口，可多线程调用。
@(private)
local_time :: proc(at_unix: f64) -> (Local_Time, bool) {
	// FILETIME 的单位是 100 纳秒，起点是 1601-01-01。
	ticks := i64(at_unix * 1e7) + 116444736000000000
	file_time := windows.FILETIME{
		dwLowDateTime  = u32(ticks & 0xffffffff),
		dwHighDateTime = u32(ticks >> 32),
	}
	universal: windows.SYSTEMTIME
	if !bool(windows.FileTimeToSystemTime(&file_time, &universal)) {
		return {}, false
	}
	// 传 nil 表示按当前生效的时区换算。
	local: windows.SYSTEMTIME
	if !bool(windows.SystemTimeToTzSpecificLocalTime(nil, &universal, &local)) {
		return {}, false
	}
	return Local_Time{
		year   = int(local.year),
		month  = int(local.month),
		day    = int(local.day),
		hour   = int(local.hour),
		minute = int(local.minute),
		second = int(local.second),
	}, true
}
