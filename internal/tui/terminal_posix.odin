#+build linux, darwin, freebsd, openbsd, netbsd
package tui

import "core:c"
import "core:os"
import "core:sys/posix"

Raw_Mode :: struct {
	saved:     posix.termios,
	has_saved: bool,
}

enter_raw_mode :: proc() -> (mode: Raw_Mode, ok: bool) {
	fd := posix.FD(os.fd(os.stdin))
	attrs: posix.termios
	if posix.tcgetattr(fd, &attrs) != .OK {
		return mode, false
	}
	raw := attrs
	raw.c_iflag &~= {.IGNBRK, .BRKINT, .PARMRK, .ISTRIP, .INLCR, .IGNCR, .ICRNL, .IXON}
	raw.c_oflag &~= {.OPOST}
	raw.c_lflag &~= {.ECHO, .ECHONL, .ICANON, .ISIG, .IEXTEN}
	raw.c_cflag |= {.CS8}
	raw.c_cc[.VMIN] = 1
	raw.c_cc[.VTIME] = 0
	if posix.tcsetattr(fd, .TCSANOW, &raw) != .OK {
		return mode, false
	}
	mode.saved = attrs
	mode.has_saved = true
	return mode, true
}

leave_raw_mode :: proc(mode: ^Raw_Mode) {
	if mode.has_saved {
		fd := posix.FD(os.fd(os.stdin))
		if posix.tcsetattr(fd, .TCSANOW, &mode.saved) == .OK {
			mode.has_saved = false
		}
	}
}

read_input_timeout :: proc(buf: []u8, timeout_ms: int) -> (n: int, timed_out: bool, eof: bool) {
	fd := posix.FD(os.fd(os.stdin))
	fds := [1]posix.pollfd{{fd = fd, events = {.IN}}}
	res := posix.poll(&fds[0], 1, c.int(timeout_ms))
	if res < 0 {
		return 0, true, false
	}
	if res == 0 {
		return 0, true, false
	}
	got, err := os.read(os.stdin, buf)
	if err != nil {
		return 0, true, false
	}
	if got <= 0 {
		return 0, false, true
	}
	return got, false, false
}

// 通过 OSC 52 把文本送到终端剪贴板。
write_clipboard :: proc(text: string) -> bool {
	return write_osc52_clipboard(text)
}
