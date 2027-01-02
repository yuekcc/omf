#+build linux, darwin, freebsd, openbsd, netbsd
// 在桌面环境下用系统命令打开网页链接；SSH 或无桌面时返回 false，由调用方复制地址。
package omf_tui

import "base:runtime"
import "core:os"
import "core:thread"
import "omf:tui"

// open_link_reap 等打开链接的子进程结束并回收它，免得留下僵尸进程。
@(private)
open_link_reap :: proc(data: rawptr) {
	process := cast(^os.Process)data
	_, _ = os.process_wait(process^, os.TIMEOUT_INFINITE)
	free(process, runtime.heap_allocator())
}

open_link :: proc(url: string) -> bool {
	if !tui.web_url_valid(url) {
		return false
	}
	if os.get_env("SSH_CONNECTION", context.temp_allocator) != "" ||
	   os.get_env("SSH_TTY", context.temp_allocator) != "" {
		return false
	}
	opener := "xdg-open"
	when ODIN_OS == .Darwin {
		opener = "open"
	} else {
		if os.get_env("DISPLAY", context.temp_allocator) == "" &&
		   os.get_env("WAYLAND_DISPLAY", context.temp_allocator) == "" {
			return false
		}
	}
	process, start_error := os.process_start(os.Process_Desc{command = []string{opener, url}})
	if start_error != nil {
		return false
	}
	handle := new(os.Process, runtime.heap_allocator())
	handle^ = process
	if worker := thread.create_and_start_with_data(handle, open_link_reap, nil, .Low, true); worker == nil {
		free(handle, runtime.heap_allocator())
	}
	return true
}
