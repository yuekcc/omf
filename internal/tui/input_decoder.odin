// 全屏 TUI 输入解码：legacy 键盘、Kitty CSI-u / modifyOtherKeys、SGR 鼠标和括号粘贴。
package tui

import "base:runtime"
import "core:strings"

Key_Kind :: enum {
	rune,
	tab,
	enter,
	backspace,
	delete,
	insert,
	left,
	right,
	up,
	down,
	home,
	end,
	page_up,
	page_down,
	escape,
	ignore,
}

Key_Mod :: enum {
	shift,
	alt,
	ctrl,
}

Key_Mods :: bit_set[Key_Mod]

Input_Key :: struct {
	kind: Key_Kind,
	r:    rune,
	mods: Key_Mods,
}

Input_Event_Kind :: enum {
	key,
	paste,
	mouse,
	unsupported,
}

Input_Event :: struct {
	kind:          Input_Event_Kind,
	key:           Input_Key,
	paste_text:    string,
	paste_truncated: bool,
	mouse:         Mouse_Event,
}

Decoder_Mode :: enum {
	ground,
	escape,
	csi,
	ss3,
	string,
	string_escape,
	paste,
}

PASTE_TERMINATOR :: "\x1b[201~"
MAX_PASTE_BYTES  :: 8 << 20

Input_Decoder :: struct {
	allocator:    runtime.Allocator,
	mode:         Decoder_Mode,
	seq:          [64]u8,
	seq_len:      int,
	utf8_buf:     [4]u8,
	utf8_len:     int,
	utf8_need:    int,
	alt_pending:  bool,
	paste:        [dynamic]u8,
	paste_match:  int,
	paste_overflow: bool,
	events:       [dynamic]Input_Event,
}

decoder_make :: proc(allocator: runtime.Allocator) -> Input_Decoder {
	d: Input_Decoder
	d.allocator = allocator
	d.paste = make([dynamic]u8, 0, 256, allocator)
	d.events = make([dynamic]Input_Event, 0, 8, allocator)
	return d
}

decoder_destroy :: proc(d: ^Input_Decoder) {
	input_events_free(d)
	delete(d.events)
	delete(d.paste)
	d.events = nil
	d.paste = nil
}

input_events_free :: proc(d: ^Input_Decoder) {
	for ev in d.events {
		if ev.kind == .paste && len(ev.paste_text) > 0 {
			delete(ev.paste_text, d.allocator)
		}
	}
	clear(&d.events)
}

decoder_reset :: proc(d: ^Input_Decoder) {
	d.mode = .ground
	d.seq_len = 0
	d.utf8_len = 0
	d.utf8_need = 0
	d.alt_pending = false
	clear(&d.paste)
	d.paste_match = 0
	d.paste_overflow = false
}

decoder_incomplete :: proc(d: ^Input_Decoder) -> bool {
	return d.mode != .ground || d.utf8_len > 0
}

emit_event_key :: proc(d: ^Input_Decoder, kind: Key_Kind, r: rune = 0, mods: Key_Mods = {}) {
	m := mods
	if d.alt_pending {
		m |= {.alt}
		d.alt_pending = false
	}
	append(&d.events, Input_Event{kind = .key, key = Input_Key{kind = kind, r = r, mods = m}})
}

emit_key :: proc(d: ^Input_Decoder, kind: Key_Kind, r: rune = 0, mods: Key_Mods = {}) {
	append(&d.events, Input_Event{kind = .key, key = Input_Key{kind = kind, r = r, mods = mods}})
}

emit_unsupported :: proc(d: ^Input_Decoder) {
	append(&d.events, Input_Event{kind = .unsupported})
}

ground_emit_key :: proc(d: ^Input_Decoder, kind: Key_Kind, r: rune = 0, mods: Key_Mods = {}) {
	m := mods
	if d.alt_pending {
		m |= {.alt}
		d.alt_pending = false
	}
	emit_key(d, kind, r, m)
}

decoder_feed_bytes :: proc(d: ^Input_Decoder, data: []u8) {
	for b in data {
		decode_byte(d, b)
	}
}

decoder_timeout :: proc(d: ^Input_Decoder) {
	#partial switch d.mode {
	case .paste:
		flush_paste_match(d)
		emit_paste(d)
	case .escape:
		emit_key(d, .escape)
		d.mode = .ground
		d.seq_len = 0
	case .csi, .ss3:
		emit_key(d, .ignore)
		d.mode = .ground
		d.seq_len = 0
	case .string, .string_escape:
		emit_unsupported(d)
		d.mode = .ground
		d.seq_len = 0
	case .ground:
		if d.utf8_len > 0 {
			d.utf8_len = 0
			d.utf8_need = 0
			d.alt_pending = false
			emit_key(d, .ignore)
		}
	}
}

append_seq :: proc(d: ^Input_Decoder, b: u8) -> bool {
	if d.seq_len >= len(d.seq) {
		return false
	}
	d.seq[d.seq_len] = b
	d.seq_len += 1
	return true
}

is_final_byte :: proc(b: u8) -> bool {
	return b >= 0x40 && b <= 0x7e
}

decode_byte :: proc(d: ^Input_Decoder, b: u8) {
	#partial switch d.mode {
	case .ground:
		ground_byte(d, b)
	case .escape:
		escape_byte(d, b)
	case .csi:
		if !append_seq(d, b) {
			emit_unsupported(d)
			d.mode = .ground
			d.seq_len = 0
			return
		}
		if is_final_byte(b) {
			handle_csi(d)
		}
	case .ss3:
		if !append_seq(d, b) {
			emit_unsupported(d)
			d.mode = .ground
			d.seq_len = 0
			return
		}
		if is_final_byte(b) {
			handle_ss3(d)
		}
	case .string:
		if b == 0x07 {
			emit_unsupported(d)
			d.mode = .ground
			d.seq_len = 0
		} else if b == 0x1b {
			d.mode = .string_escape
		}
	case .string_escape:
		if b == '\\' {
			emit_unsupported(d)
			d.mode = .ground
			d.seq_len = 0
		} else {
			d.mode = .string
		}
	case .paste:
		paste_byte(d, b)
	}
}

escape_byte :: proc(d: ^Input_Decoder, b: u8) {
	switch b {
	case '[':
		d.mode = .csi
		d.seq_len = 0
	case 'O':
		d.mode = .ss3
		d.seq_len = 0
	case ']', 'P', '^', '_':
		d.mode = .string
		d.seq_len = 0
	case 0x1b:
		emit_key(d, .escape)
		d.seq_len = 0
	case:
		d.alt_pending = true
		d.mode = .ground
		ground_byte(d, b)
	}
}

utf8_sequence_length :: proc(b: u8) -> int {
	if b >= 0xc2 && b <= 0xdf {
		return 2
	}
	if b >= 0xe0 && b <= 0xef {
		return 3
	}
	if b >= 0xf0 && b <= 0xf4 {
		return 4
	}
	return 0
}

ground_byte :: proc(d: ^Input_Decoder, b: u8) {
	if d.utf8_len > 0 {
		if b >= 0x80 && b <= 0xbf {
			d.utf8_buf[d.utf8_len] = b
			d.utf8_len += 1
			if d.utf8_len < d.utf8_need {
				return
			}
			n := d.utf8_len
			r, size := decode_rune_utf8(d.utf8_buf[:n])
			d.utf8_len = 0
			d.utf8_need = 0
			if r == 0xfffd && size != n {
				d.alt_pending = false
				emit_key(d, .ignore)
			} else {
				ground_emit_key(d, .rune, r)
			}
			return
		}
		d.utf8_len = 0
		d.utf8_need = 0
		d.alt_pending = false
		emit_key(d, .ignore)
	}
	if b == 0x1b {
		d.mode = .escape
		d.seq_len = 0
		return
	}
	if b < 0x80 {
		switch b {
		case 0x7f, 0x08:
			ground_emit_key(d, .backspace)
		case 0x09:
			ground_emit_key(d, .tab)
		case 0x0a, 0x0d:
			ground_emit_key(d, .enter)
		case 0x00:
			ground_emit_key(d, .rune, ' ', {.ctrl})
		case 0x01 ..= 0x07, 0x0b, 0x0c, 0x0e ..= 0x1a:
			ground_emit_key(d, .rune, rune(int('a') + int(b) - 1), {.ctrl})
		case 0x1c:
			ground_emit_key(d, .rune, '\\', {.ctrl})
		case 0x1d:
			ground_emit_key(d, .rune, ']', {.ctrl})
		case 0x1e:
			ground_emit_key(d, .rune, '^', {.ctrl})
		case 0x1f:
			ground_emit_key(d, .rune, '_', {.ctrl})
		case:
			ground_emit_key(d, .rune, rune(b))
		}
		return
	}
	need := utf8_sequence_length(b)
	if need == 0 {
		d.alt_pending = false
		emit_key(d, .ignore)
		return
	}
	d.utf8_need = need
	d.utf8_buf[0] = b
	d.utf8_len = 1
}

decode_rune_utf8 :: proc(bytes: []u8) -> (r: rune, size: int) {
	if len(bytes) == 0 {
		return 0xfffd, 0
	}
	if bytes[0] < 0x80 {
		return rune(bytes[0]), 1
	}
	size = 1
	cp: u32 = 0
	if len(bytes) >= 2 && (bytes[1] & 0xc0) == 0x80 {
		switch {
		case bytes[0] >= 0xc2 && bytes[0] <= 0xdf:
			cp = (u32(bytes[0] & 0x1f) << 6) | u32(bytes[1] & 0x3f)
			size = 2
		case bytes[0] >= 0xe0 && bytes[0] <= 0xef && len(bytes) >= 3 && (bytes[2] & 0xc0) == 0x80:
			cp = (u32(bytes[0] & 0x0f) << 12) | (u32(bytes[1] & 0x3f) << 6) | u32(bytes[2] & 0x3f)
			size = 3
		case bytes[0] >= 0xf0 && bytes[0] <= 0xf4 && len(bytes) >= 4 && (bytes[3] & 0xc0) == 0x80:
			cp = (u32(bytes[0] & 0x07) << 18) | (u32(bytes[1] & 0x3f) << 12) | (u32(bytes[2] & 0x3f) << 6) | u32(bytes[3] & 0x3f)
			size = 4
		case:
			return 0xfffd, 1
		}
	} else {
		return 0xfffd, 1
	}
	if (cp >= 0xd800 && cp <= 0xdfff) || cp > 0x10ffff {
		return 0xfffd, size
	}
	return rune(cp), size
}

decode_modifier :: proc(code: int) -> (mods: Key_Mods, ok: bool) {
	if code == 0 {
		return {}, true
	}
	bits := code - 1
	if bits < 0 || bits > 0xff {
		return {}, false
	}
	if (bits & ~int(1 | 2 | 4 | 64 | 128)) != 0 {
		return {}, false
	}
	if bits & 1 != 0 {
		mods |= {.shift}
	}
	if bits & 2 != 0 {
		mods |= {.alt}
	}
	if bits & 4 != 0 {
		mods |= {.ctrl}
	}
	return mods, true
}

split_params_temp :: proc(params: string) -> []string {
	parts := make([dynamic]string, 0, 4, context.temp_allocator)
	start := 0
	for i in 0 ..< len(params) {
		if params[i] == ';' {
			append(&parts, params[start:i])
			start = i + 1
		}
	}
	append(&parts, params[start:])
	return parts[:]
}

parse_positive_int :: proc(text: string) -> (value: int, ok: bool) {
	if len(text) == 0 {
		return 0, false
	}
	value = 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		value = value * 10 + int(c - '0')
	}
	return value, true
}

handle_csi :: proc(d: ^Input_Decoder) {
	final := d.seq[d.seq_len - 1]
	params := string(d.seq[:d.seq_len - 1])
	d.mode = .ground
	d.seq_len = 0

	if final == 'M' || final == 'm' {
		if event, ok := mouse_event_parse(final, params); ok {
			append(&d.events, Input_Event{kind = .mouse, mouse = event})
		}
		return
	}
	if final == 'u' || (final == '~' && strings.has_prefix(params, "27;")) {
		if ek, ok := enhanced_key_parse(final, params); ok {
			emit_enhanced_key(d, ek)
			return
		}
	}

	switch final {
	case 'A', 'B', 'C', 'D', 'H', 'F':
		mods: Key_Mods
		if len(params) > 0 {
			fields := split_params_temp(params)
			if len(fields) >= 2 {
				code, code_ok := parse_positive_int(fields[1])
				decoded, decoded_ok := decode_modifier(code)
				if !code_ok || !decoded_ok {
					return
				}
				mods = decoded
			}
		}
		kind: Key_Kind = .up
		switch final {
		case 'A':
			kind = .up
		case 'B':
			kind = .down
		case 'C':
			kind = .right
		case 'D':
			kind = .left
		case 'H':
			kind = .home
		case 'F':
			kind = .end
		}
		emit_key(d, kind, 0, mods)
	case 'Z':
		emit_key(d, .tab, 0, {.shift})
	case '~':
		fields := split_params_temp(params)
		if len(fields) == 0 {
			return
		}
		code, ok := parse_positive_int(fields[0])
		if !ok {
			return
		}
		mods: Key_Mods
		if len(fields) >= 2 {
			mcode, mok := parse_positive_int(fields[1])
			decoded, decoded_ok := decode_modifier(mcode)
			if !mok || !decoded_ok {
				return
			}
			mods = decoded
		}
		switch code {
		case 1, 7:
			emit_key(d, .home, 0, mods)
		case 4, 8:
			emit_key(d, .end, 0, mods)
		case 2:
			emit_key(d, .insert, 0, mods)
		case 3:
			emit_key(d, .delete, 0, mods)
		case 5:
			emit_key(d, .page_up, 0, mods)
		case 6:
			emit_key(d, .page_down, 0, mods)
		case 200:
			d.mode = .paste
			clear(&d.paste)
			d.paste_match = 0
			d.paste_overflow = false
		case 201:
			emit_key(d, .ignore)
		case:
			emit_unsupported(d)
		}
	case 'P' ..= 'S':
		emit_unsupported(d)
	case:
		emit_unsupported(d)
	}
}

emit_enhanced_key :: proc(d: ^Input_Decoder, ek: Enhanced_Key) {
	switch ek.kind {
	case .byte:
		emit_raw_byte(d, ek.byte)
	case .alt_byte:
		emit_key(d, .rune, rune(ek.byte), {.alt})
	case .escape:
		emit_key(d, .escape)
	case .newline:
		emit_key(d, .enter, 0, ek.mods)
	case .shift_tab:
		emit_key(d, .tab, 0, {.shift})
	case .ignore:
	}
}

emit_raw_byte :: proc(d: ^Input_Decoder, b: u8) {
	switch b {
	case 0x7f, 0x08:
		emit_key(d, .backspace)
	case 0x09:
		emit_key(d, .tab)
	case 0x0a, 0x0d:
		emit_key(d, .enter)
	case 0x00:
		emit_key(d, .rune, ' ', {.ctrl})
	case 0x01 ..= 0x07, 0x0b, 0x0c, 0x0e ..= 0x1a:
		emit_key(d, .rune, rune(int('a') + int(b) - 1), {.ctrl})
	case 0x1c:
		emit_key(d, .rune, '\\', {.ctrl})
	case 0x1d:
		emit_key(d, .rune, ']', {.ctrl})
	case 0x1e:
		emit_key(d, .rune, '^', {.ctrl})
	case 0x1f:
		emit_key(d, .rune, '_', {.ctrl})
	case:
		emit_key(d, .rune, rune(b))
	}
}

handle_ss3 :: proc(d: ^Input_Decoder) {
	final := d.seq[d.seq_len - 1]
	d.mode = .ground
	d.seq_len = 0
	switch final {
	case 'A':
		emit_key(d, .up)
	case 'B':
		emit_key(d, .down)
	case 'C':
		emit_key(d, .right)
	case 'D':
		emit_key(d, .left)
	case 'H':
		emit_key(d, .home)
	case 'F':
		emit_key(d, .end)
	case 'M':
		emit_key(d, .enter)
	case 'p' ..= 'y':
		emit_key(d, .rune, rune(int('0') + int(final - 'p')))
	case 'n':
		emit_key(d, .rune, '.')
	case 'm':
		emit_key(d, .rune, '-')
	case 'k':
		emit_key(d, .rune, '+')
	case 'l':
		emit_key(d, .rune, ',')
	case 'o':
		emit_key(d, .rune, '/')
	case 'j':
		emit_key(d, .rune, '*')
	case 'X':
		emit_key(d, .rune, '=')
	case:
		emit_unsupported(d)
	}
}

paste_byte :: proc(d: ^Input_Decoder, b: u8) {
	term := PASTE_TERMINATOR
	for {
		if d.paste_match < len(term) && b == term[d.paste_match] {
			d.paste_match += 1
			if d.paste_match == len(term) {
				d.paste_match = 0
				emit_paste(d)
			}
			return
		}
		if d.paste_match > 0 {
			for i in 0 ..< d.paste_match {
				append_paste_byte(d, term[i])
			}
			d.paste_match = 0
			continue
		}
		append_paste_byte(d, b)
		return
	}
}

append_paste_byte :: proc(d: ^Input_Decoder, b: u8) {
	if len(d.paste) >= MAX_PASTE_BYTES {
		d.paste_overflow = true
		return
	}
	append(&d.paste, b)
}

flush_paste_match :: proc(d: ^Input_Decoder) {
	if d.paste_match > 0 {
		term := PASTE_TERMINATOR
		for i in 0 ..< d.paste_match {
			append_paste_byte(d, term[i])
		}
		d.paste_match = 0
	}
}

emit_paste :: proc(d: ^Input_Decoder) {
	flush_paste_match(d)
	out: strings.Builder
	strings.builder_init_none(&out, d.allocator)
	raw := string(d.paste[:])
	i := 0
	for i < len(raw) {
		b := raw[i]
		if b == 0x1b {
			i = skip_escape_sequence(raw, i)
		} else if b == '\r' {
			strings.write_byte(&out, '\n')
			if i + 1 < len(raw) && raw[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
		} else if b == 0x7f || (b < 0x20 && b != '\n' && b != '\t') {
			i += 1
		} else {
			strings.write_byte(&out, b)
			i += 1
		}
	}
	append(&d.events, Input_Event{
		kind = .paste,
		paste_text = strings.to_string(out),
		paste_truncated = d.paste_overflow,
	})
	clear(&d.paste)
	d.paste_match = 0
	d.paste_overflow = false
	d.mode = .ground
	d.seq_len = 0
}
