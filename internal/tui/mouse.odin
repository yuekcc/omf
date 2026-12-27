// Xterm SGR 鼠标事件与 Kitty / modifyOtherKeys 增强按键解析。
package tui

import "core:strings"

MOUSE_ENABLE  :: "\x1b[?1006h\x1b[?1002h"
MOUSE_DISABLE :: "\x1b[?1002l\x1b[?1006l"
// 打开 Kitty 键盘协议（disambiguate）和 xterm modifyOtherKeys level 2，
// 让终端能区分 Shift+Enter / Alt+Enter 和普通 Enter。
ENHANCED_KEYS_ENABLE  :: "\x1b[>1u\x1b[>4;2m"
ENHANCED_KEYS_DISABLE :: "\x1b[<u\x1b[>4;0m"

Mouse_Kind :: enum {
	left,
	left_motion,
	left_release,
	wheel_up,
	wheel_down,
	ignored,
}

Mouse_Event :: struct {
	row:  int,
	col:  int,
	kind: Mouse_Kind,
}

parse_uint_text :: proc(text: string, limit: int) -> (value: int, ok: bool) {
	if len(text) == 0 || len(text) > limit {
		return 0, false
	}
	result := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		result = result * 10 + int(c - '0')
	}
	return result, true
}

mouse_event_parse :: proc(final: u8, params: string) -> (event: Mouse_Event, ok: bool) {
	if (final != 'M' && final != 'm') || len(params) == 0 || params[0] != '<' {
		return event, false
	}
	rest := params[1:]
	fields: [3]string
	count := 0
	for {
		semi := index_byte_from(rest, 0, ';')
		if count >= 3 {
			return event, false
		}
		if semi < 0 {
			fields[count] = rest
			count += 1
			break
		}
		fields[count] = rest[:semi]
		count += 1
		rest = rest[semi + 1:]
	}
	if count != 3 {
		return event, false
	}
	code, code_ok := parse_uint_text(fields[0], 4)
	col, col_ok := parse_uint_text(fields[1], 6)
	row, row_ok := parse_uint_text(fields[2], 6)
	if !code_ok || !col_ok || !row_ok || row == 0 || col == 0 {
		return event, false
	}
	kind: Mouse_Kind = .ignored
	if final == 'm' && (code == 0 || code == 3) {
		kind = .left_release
	} else if final == 'M' {
		switch code {
		case 0:
			kind = .left
		case 32:
			kind = .left_motion
		case 64:
			kind = .wheel_up
		case 65:
			kind = .wheel_down
		case:
			kind = .ignored
		}
	}
	return Mouse_Event{row = row, col = col, kind = kind}, true
}

index_byte_from :: proc(text: string, start: int, byte: u8) -> int {
	idx := strings.index_byte(text[start:], byte)
	return idx < 0 ? -1 : start + idx
}

Enhanced_Key_Kind :: enum {
	byte,
	alt_byte,
	escape,
	newline,
	shift_tab,
	ignore,
}

Enhanced_Key :: struct {
	kind: Enhanced_Key_Kind,
	byte: u8,
	mods: Key_Mods,
}

enhanced_key_parse :: proc(final: u8, params: string) -> (key: Enhanced_Key, ok: bool) {
	if final == 'u' {
		return enhanced_parse_kitty(params)
	}
	if final == '~' && strings.has_prefix(params, "27;") {
		return enhanced_parse_modify_other_keys(params)
	}
	return key, false
}

enhanced_parse_kitty :: proc(params: string) -> (key: Enhanced_Key, ok: bool) {
	if len(params) == 0 {
		return key, false
	}
	fields := split_semicolons_temp(params)
	if len(fields) == 0 {
		return key, false
	}
	key_fields := split_by_char_temp(fields[0], ':')
	if len(key_fields) == 0 {
		return key, false
	}
	cp, cp_ok := parse_uint_text(key_fields[0], 8)
	if !cp_ok {
		return key, false
	}
	shifted_cp := -1
	base_cp := -1
	if len(key_fields) > 1 && len(key_fields[1]) > 0 {
		v, v_ok := parse_uint_text(key_fields[1], 8)
		if !v_ok {
			return key, false
		}
		shifted_cp = v
	}
	if len(key_fields) > 2 && len(key_fields[2]) > 0 {
		v, v_ok := parse_uint_text(key_fields[2], 8)
		if !v_ok {
			return key, false
		}
		base_cp = v
	}
	mod_raw := 1
	event_type := 1
	if len(fields) > 1 && len(fields[1]) > 0 {
		mod_fields := split_by_char_temp(fields[1], ':')
		if len(mod_fields[0]) > 0 {
			v, v_ok := parse_uint_text(mod_fields[0], 6)
			if !v_ok {
				return key, false
			}
			mod_raw = v
		}
		if len(mod_fields) > 1 && len(mod_fields[1]) > 0 {
			v, v_ok := parse_uint_text(mod_fields[1], 4)
			if !v_ok {
				return key, false
			}
			event_type = v
		}
	}
	if mod_raw == 0 {
		return key, false
	}
	if event_type == 3 {
		return Enhanced_Key{kind = .ignore}, true
	}
	return enhanced_decode(cp, shifted_cp, base_cp, mod_raw), true
}

enhanced_parse_modify_other_keys :: proc(params: string) -> (key: Enhanced_Key, ok: bool) {
	fields := split_semicolons_temp(params)
	if len(fields) != 3 || fields[0] != "27" {
		return key, false
	}
	mod_raw, mod_ok := parse_uint_text(fields[1], 6)
	cp, cp_ok := parse_uint_text(fields[2], 8)
	if !mod_ok || !cp_ok || mod_raw == 0 {
		return key, false
	}
	return enhanced_decode(cp, -1, -1, mod_raw), true
}

enhanced_decode :: proc(cp: int, shifted_cp: int, base_cp: int, mod_raw: int) -> Enhanced_Key {
	mask := (mod_raw - 1) & 0x3f
	shift := (mask & 1) != 0
	alt := (mask & 2) != 0
	ctrl := (mask & 4) != 0
	other := (mask & ~int(7)) != 0
	if other {
		return Enhanced_Key{kind = .ignore}
	}
	key_cp := cp
	if cp >= 128 {
		key_cp = base_cp >= 0 ? base_cp : cp
	}
	// 特殊键：Enter / KP_Enter / Tab / Escape / Backspace。
	if key_cp == 13 || key_cp == 57414 {
		if !ctrl && (shift || alt) {
			mods: Key_Mods
			if shift {
				mods |= {.shift}
			}
			if alt {
				mods |= {.alt}
			}
			return Enhanced_Key{kind = .newline, mods = mods}
		}
		if mask == 0 {
			return Enhanced_Key{kind = .byte, byte = '\r'}
		}
		return Enhanced_Key{kind = .ignore}
	}
	if key_cp == 9 {
		if mask == 1 {
			return Enhanced_Key{kind = .shift_tab}
		}
		if mask == 0 {
			return Enhanced_Key{kind = .byte, byte = '\t'}
		}
		return Enhanced_Key{kind = .ignore}
	}
	if key_cp == 27 {
		if mask == 0 {
			return Enhanced_Key{kind = .escape}
		}
		return Enhanced_Key{kind = .ignore}
	}
	if key_cp == 127 || key_cp == 8 {
		if mask == 0 {
			return Enhanced_Key{kind = .byte, byte = 0x7f}
		}
		if mask == 2 || mask == 4 {
			return Enhanced_Key{kind = .byte, byte = 0x17}
		}
		return Enhanced_Key{kind = .ignore}
	}
	// Ctrl+<key>（忽略锁键位后修饰键正好是 Ctrl）。
	if mask == 4 {
		if key_cp >= 'a' && key_cp <= 'z' {
			return Enhanced_Key{kind = .byte, byte = u8(key_cp - 96)}
		}
		if key_cp >= 'A' && key_cp <= 'Z' {
			return Enhanced_Key{kind = .byte, byte = u8(key_cp - 64)}
		}
		switch key_cp {
		case '[':
			return Enhanced_Key{kind = .escape}
		case '\\':
			return Enhanced_Key{kind = .byte, byte = 0x1c}
		case ']':
			return Enhanced_Key{kind = .byte, byte = 0x1d}
		case '^':
			return Enhanced_Key{kind = .byte, byte = 0x1e}
		case '_', '/':
			return Enhanced_Key{kind = .byte, byte = 0x1f}
		case '?':
			return Enhanced_Key{kind = .byte, byte = 0x7f}
		case:
			return Enhanced_Key{kind = .ignore}
		}
	}
	// Alt+<key> / Alt+Shift+<key>。
	if alt && !ctrl {
		eff := key_cp
		if shift {
			if shifted_cp >= 0 {
				eff = shifted_cp
			} else if key_cp >= 'a' && key_cp <= 'z' {
				eff = key_cp - 32
			}
		}
		if eff >= 0x20 && eff < 0x7f {
			return Enhanced_Key{kind = .alt_byte, byte = u8(eff)}
		}
		return Enhanced_Key{kind = .ignore}
	}
	// 无修饰或仅 Shift 的可打印 ASCII。
	if !ctrl && !alt {
		if shift && shifted_cp >= 0 {
			if shifted_cp >= 0x20 && shifted_cp < 0x7f {
				return Enhanced_Key{kind = .byte, byte = u8(shifted_cp)}
			}
			return Enhanced_Key{kind = .ignore}
		}
		if key_cp >= 0x20 && key_cp < 0x7f {
			return Enhanced_Key{kind = .byte, byte = u8(key_cp)}
		}
		if key_cp == 32 {
			return Enhanced_Key{kind = .byte, byte = ' '}
		}
	}
	return Enhanced_Key{kind = .ignore}
}

// 用 temp 分配器切分；调用方只在当前表达式内使用。
split_semicolons_temp :: proc(text: string) -> []string {
	parts := make([dynamic]string, 0, 4, context.temp_allocator)
	start := 0
	for i in 0 ..< len(text) {
		if text[i] == ';' {
			append(&parts, text[start:i])
			start = i + 1
		}
	}
	append(&parts, text[start:])
	return parts[:]
}

split_by_char_temp :: proc(text: string, sep: u8) -> []string {
	parts := make([dynamic]string, 0, 4, context.temp_allocator)
	start := 0
	for i in 0 ..< len(text) {
		if text[i] == sep {
			append(&parts, text[start:i])
			start = i + 1
		}
	}
	append(&parts, text[start:])
	return parts[:]
}
