#+build windows
package tui

import "core:os"
import "core:sync"
import "core:sys/windows"
import "core:thread"
import "core:time"

Raw_Mode :: struct {
	input_handle:  windows.HANDLE,
	output_handle: windows.HANDLE,
	input_mode:    windows.DWORD,
	output_mode:   windows.DWORD,
	has_input:     bool,
	has_output:    bool,
	input_cp:      windows.CODEPAGE,
	output_cp:     windows.CODEPAGE,
	has_cp:        bool,
}

STD_INPUT_HANDLE  :: windows.DWORD(transmute(u32)i32(-10))
STD_OUTPUT_HANDLE :: windows.DWORD(transmute(u32)i32(-11))
CP_UTF8           :: windows.CODEPAGE(65001)

enter_raw_mode :: proc() -> (mode: Raw_Mode, ok: bool) {
	in_handle := windows.GetStdHandle(STD_INPUT_HANDLE)
	out_handle := windows.GetStdHandle(STD_OUTPUT_HANDLE)
	if in_handle == windows.INVALID_HANDLE || in_handle == nil {
		return mode, false
	}
	saved_in: windows.DWORD
	if !windows.GetConsoleMode(in_handle, &saved_in) {
		return mode, false
	}
	new_in := (saved_in & ~(
		windows.ENABLE_LINE_INPUT |
		windows.ENABLE_ECHO_INPUT |
		windows.ENABLE_PROCESSED_INPUT |
		windows.ENABLE_WINDOW_INPUT
	)) | windows.ENABLE_VIRTUAL_TERMINAL_INPUT
	if !windows.SetConsoleMode(in_handle, new_in) {
		return mode, false
	}
	mode.input_handle = in_handle
	mode.input_mode = saved_in
	mode.has_input = true

	if out_handle != windows.INVALID_HANDLE && out_handle != nil {
		saved_out: windows.DWORD
		if windows.GetConsoleMode(out_handle, &saved_out) {
			new_out := saved_out |
				windows.ENABLE_PROCESSED_OUTPUT |
				windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING |
				windows.DISABLE_NEWLINE_AUTO_RETURN
			if windows.SetConsoleMode(out_handle, new_out) {
				mode.output_handle = out_handle
				mode.output_mode = saved_out
				mode.has_output = true
			}
		}
	}

	prev_out_cp := windows.GetConsoleOutputCP()
	prev_in_cp := windows.GetConsoleCP()
	if u32(prev_out_cp) != 0 || u32(prev_in_cp) != 0 {
		mode.output_cp = prev_out_cp
		mode.input_cp = prev_in_cp
		mode.has_cp = true
		_ = windows.SetConsoleOutputCP(CP_UTF8)
		_ = windows.SetConsoleCP(CP_UTF8)
	}
	return mode, true
}

leave_raw_mode :: proc(mode: ^Raw_Mode) {
	if mode.has_cp {
		if u32(mode.output_cp) != 0 {
			_ = windows.SetConsoleOutputCP(mode.output_cp)
		}
		if u32(mode.input_cp) != 0 {
			_ = windows.SetConsoleCP(mode.input_cp)
		}
		mode.has_cp = false
	}
	if mode.has_output {
		_ = windows.SetConsoleMode(mode.output_handle, mode.output_mode)
		mode.has_output = false
	}
	if mode.has_input {
		_ = windows.SetConsoleMode(mode.input_handle, mode.input_mode)
		mode.has_input = false
	}
}

// 控制台的 WaitForSingleObject 会因 focus 等不会转成字节的事件立即返回，
// 随后 os.read 会一直阻塞，主循环就不再轮询窗口大小和 worker 事件。
// 用一个常驻读线程阻塞在 os.read 上，主线程只等事件或超时。
@(private="file")
Input_Reader :: struct {
	started: bool,
	event:   windows.HANDLE,
	thread:  ^thread.Thread,
	mutex:   sync.Mutex,
	data:    [dynamic]u8,
	eof:     bool,
}

@(private="file")
input_reader: Input_Reader

@(private="file")
input_reader_run :: proc(_: rawptr) {
	buf: [4096]u8
	for {
		n, err := os.read(os.stdin, buf[:])
		if n > 0 {
			sync.mutex_lock(&input_reader.mutex)
			append(&input_reader.data, ..buf[:n])
			sync.mutex_unlock(&input_reader.mutex)
			if input_reader.event != nil {
				windows.SetEvent(input_reader.event)
			}
			continue
		}
		if err != nil {
			time.sleep(10 * time.Millisecond)
			continue
		}
		sync.mutex_lock(&input_reader.mutex)
		input_reader.eof = true
		input_reader.started = false
		sync.mutex_unlock(&input_reader.mutex)
		if input_reader.event != nil {
			windows.SetEvent(input_reader.event)
		}
		return
	}
}

read_input_timeout :: proc(buf: []u8, timeout_ms: int) -> (n: int, timed_out: bool, eof: bool) {
	if !input_reader.started {
		sync.mutex_lock(&input_reader.mutex)
		if input_reader.event == nil {
			input_reader.event = windows.CreateEventW(nil, false, false, nil)
			input_reader.data = make([dynamic]u8, 0, 4096)
		}
		clear(&input_reader.data)
		input_reader.eof = false
		input_reader.thread = thread.create_and_start_with_data(nil, input_reader_run, nil, .Normal, true)
		input_reader.started = true
		sync.mutex_unlock(&input_reader.mutex)
	}
	sync.mutex_lock(&input_reader.mutex)
	pending := len(input_reader.data)
	finished := input_reader.eof
	sync.mutex_unlock(&input_reader.mutex)
	if pending == 0 && !finished && input_reader.event != nil {
		wait_ms := windows.DWORD(timeout_ms < 0 ? windows.INFINITE : u32(timeout_ms))
		windows.WaitForSingleObject(input_reader.event, wait_ms)
	}
	sync.mutex_lock(&input_reader.mutex)
	take := min(len(buf), len(input_reader.data))
	if take > 0 {
		copy(buf[:take], input_reader.data[:take])
		remaining := len(input_reader.data) - take
		if remaining > 0 {
			copy(input_reader.data[:], input_reader.data[take:])
		}
		resize(&input_reader.data, remaining)
	}
	finished = input_reader.eof
	sync.mutex_unlock(&input_reader.mutex)
	if take > 0 {
		return take, false, false
	}
	if finished {
		return 0, false, true
	}
	return 0, true, false
}

write_windows_clipboard :: proc(text: string) -> bool {
	if len(text) == 0 {
		return false
	}
	wide := windows.utf8_to_utf16_alloc(text, context.temp_allocator)
	if wide == nil {
		return false
	}
	mem_raw := windows.GlobalAlloc(windows.GMEM_MOVEABLE | windows.GMEM_ZEROINIT, (len(wide) + 1) * size_of(u16))
	if mem_raw == nil {
		return false
	}
	mem := windows.HGLOBAL(mem_raw)
	dst := cast([^]u16)windows.GlobalLock(mem)
	if dst == nil {
		windows.GlobalFree(mem_raw)
		return false
	}
	copy(dst[:len(wide)], wide)
	windows.GlobalUnlock(mem)
	ok := false
	if windows.OpenClipboard(nil) {
		if windows.EmptyClipboard() {
			if windows.SetClipboardData(windows.CF_UNICODETEXT, windows.HANDLE(mem_raw)) != nil {
				ok = true
			}
		}
		windows.CloseClipboard()
	}
	if !ok {
		windows.GlobalFree(mem_raw)
	}
	return ok
}

// 优先写系统剪贴板，同时发送 OSC 52 供远程终端使用。
write_clipboard :: proc(text: string) -> bool {
	native_ok := write_windows_clipboard(text)
	osc_ok := write_osc52_clipboard(text)
	return native_ok || osc_ok
}
