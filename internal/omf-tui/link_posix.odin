#+build linux, darwin, freebsd, openbsd, netbsd
// 在桌面环境下用系统命令打开网页链接；SSH 或无桌面时返回 false，由调用方复制地址。
package omf_tui

import "core:os"
import "core:strings"
import "omf:tui"

@(private)
command_exists :: proc(name: string) -> bool {
	path_env := os.get_env("PATH", context.temp_allocator)
	for entry in strings.split(path_env, ":", context.temp_allocator) {
		if len(entry) == 0 {
			continue
		}
		candidate := strings.concatenate({entry, "/", name}, context.temp_allocator)
		if os.is_file(candidate) {
			return true
		}
	}
	return false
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
	if !command_exists(opener) {
		return false
	}
	_, start_error := os.process_start(os.Process_Desc{command = []string{opener, url}})
	return start_error == nil
}
