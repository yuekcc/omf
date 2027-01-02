#+build windows
// 在 Windows 上用默认浏览器打开网页链接。
package omf_tui

import "core:os"
import "omf:tui"
import win "core:sys/windows"

open_link :: proc(url: string) -> bool {
	if !tui.web_url_valid(url) {
		return false
	}
	if os.get_env("SSH_CONNECTION", context.temp_allocator) != "" ||
	   os.get_env("SSH_TTY", context.temp_allocator) != "" {
		return false
	}
	wide_url := win.utf8_to_wstring_alloc(url, context.temp_allocator)
	if wide_url == nil {
		return false
	}
	wide_op := win.utf8_to_wstring_alloc("open", context.temp_allocator)
	if wide_op == nil {
		return false
	}
	result := win.ShellExecuteW(nil, wide_op, wide_url, nil, nil, win.SW_SHOWNORMAL)
	return cast(uintptr)result > 32
}
