#+build linux, darwin, freebsd, netbsd, openbsd, windows
package lineedit

import "core:os"

file_transport_make :: proc(input, output: ^os.File) -> Transport {
	ft := new(File_Transport)
	ft.input = input
	ft.output = output
	ft.tty = os.is_tty(input)
	return Transport {
		ctx = ft,
		read = file_read,
		write = file_write,
		size = file_size,
		enter_raw = file_enter_raw,
		leave_raw = file_leave_raw,
		destroy = file_destroy,
	}
}

file_write :: proc(ctx: rawptr, data: []u8) -> bool {
	ft := cast(^File_Transport)ctx
	written := 0
	for written < len(data) {
		n, err := os.write(ft.output, data[written:])
		if err != nil || n <= 0 {
			return false
		}
		written += n
	}
	return true
}

file_destroy :: proc(ctx: rawptr) {
	ft := cast(^File_Transport)ctx
	// 销毁路径没有调用方可以报告失败；leave_raw 自己已经写了诊断。
	_ = file_leave_raw(ctx)
	free(ft)
}
