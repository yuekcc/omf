#+build linux, darwin, freebsd, openbsd, netbsd
package main

import "core:strings"
import "core:sys/posix"

// home_owned_by_user 报告目录是否属于当前用户，对应 Python 的 st_uid == os.getuid()。
home_owned_by_user :: proc(path: string) -> bool {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	info: posix.stat_t
	if posix.stat(cpath, &info) != .OK {
		return false
	}
	return info.st_uid == posix.getuid()
}
