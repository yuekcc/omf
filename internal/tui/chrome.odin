// 加载动画与底部状态栏。
package tui

import "base:runtime"
import "core:strings"

LOADER_FRAME_MS :: 80

Loader :: struct {
	label:            [32]u8,
	label_len:        int,
	role:             Role,
	detail:           [64]u8,
	detail_len:       int,
	ellipsis:         bool,
	progress_pct:     Maybe(u8),
	progress_msg:     [48]u8,
	progress_msg_len: int,
	elapsed_ms:       u64,
	phase_started_ms: u64,
}

loader_set_state :: proc(
	l: ^Loader,
	label: string,
	role: Role,
	detail: string,
	ellipsis: bool,
	elapsed_ms: u64,
) -> bool {
	label_n := min(len(label), len(l.label))
	detail_n := min(len(detail), len(l.detail))
	same_label := l.label_len == label_n && string(l.label[:label_n]) == label[:label_n]
	same_detail := l.detail_len == detail_n && string(l.detail[:detail_n]) == detail[:detail_n]
	if same_label && same_detail && l.role == role && l.ellipsis == ellipsis {
		return false
	}
	if !same_label || l.role != role {
		l.phase_started_ms = elapsed_ms
	}
	l.role = role
	l.ellipsis = ellipsis
	copy(l.label[:label_n], label[:label_n])
	l.label_len = label_n
	copy(l.detail[:detail_n], detail[:detail_n])
	l.detail_len = detail_n
	l.progress_pct = nil
	l.progress_msg_len = 0
	return true
}

loader_set_progress :: proc(l: ^Loader, pct: Maybe(u8), message: string) -> bool {
	clamped: Maybe(u8) = nil
	if p, ok := pct.?; ok {
		clamped = u8(min(int(100), int(p)))
	}
	n := min(len(message), len(l.progress_msg))
	same_pct := false
	if cp, cok := l.progress_pct.?; cok {
		if np, nok := clamped.?; nok && cp == np {
			same_pct = true
		}
	} else if _, nok := clamped.?; !nok {
		same_pct = true
	}
	if same_pct && string(l.progress_msg[:l.progress_msg_len]) == message[:n] {
		return false
	}
	l.progress_pct = clamped
	copy(l.progress_msg[:n], message[:n])
	l.progress_msg_len = n
	return true
}

loader_append_rule :: proc(out: ^strings.Builder, th: Theme, role: Role, glyph: string, count: int) {
	if count <= 0 {
		return
	}
	theme_open(out, th, role)
	for _ in 0 ..< count {
		strings.write_string(out, glyph)
	}
	theme_close(out, th)
}

loader_append_progress_rule :: proc(l: Loader, out: ^strings.Builder, th: Theme, width: int) {
	if width <= 0 {
		return
	}
	base := th.mode == .none ? "-" : "─"
	active := th.mode == .none ? "=" : "━"
	if p, ok := l.progress_pct.?; ok {
		filled := min(width, (int(p) * width + 50) / 100)
		loader_append_rule(out, th, .tool_ok, active, filled)
		loader_append_rule(out, th, .border, base, width - filled)
		return
	}
	span := min(width, max(1, width / 8))
	travel := width - span
	steps := (l.elapsed_ms - l.phase_started_ms) / LOADER_FRAME_MS * 3
	period := int(max(1, 2 * travel))
	step := int(steps % u64(period))
	if step > travel {
		step = 2 * travel - step
	}
	start := clamp(step, 0, travel)
	loader_append_rule(out, th, .border, base, start)
	loader_append_rule(out, th, l.role, active, span)
	loader_append_rule(out, th, .border, base, width - start - span)
}

loader_render_line_alloc :: proc(l: ^Loader, allocator: runtime.Allocator, th: Theme, max_cols: int) -> string {
	raw: strings.Builder
	strings.builder_init_none(&raw, allocator)
	frame := l.elapsed_ms / LOADER_FRAME_MS
	SPINNER := [?]string{"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"}
	ASCII := [?]string{"|", "/", "-", "\\"}
	icon := th.mode == .none ? ASCII[int(frame % u64(len(ASCII)))] : SPINNER[int(frame % u64(len(SPINNER)))]
	theme_paint(&raw, th, .accent, icon)
	strings.write_byte(&raw, ' ')
	theme_open(&raw, th, .muted)
	if l.label_len > 0 {
		strings.write_string(&raw, string(l.label[:l.label_len]))
	}
	if l.detail_len > 0 {
		if l.label_len > 0 {
			strings.write_byte(&raw, ' ')
		}
		append_clipped_text(&raw, string(l.detail[:l.detail_len]), 24)
	}
	if _, has_pct := l.progress_pct.?; has_pct || l.progress_msg_len > 0 {
		strings.write_string(&raw, " ·")
		if p, ok := l.progress_pct.?; ok {
			strings.write_string(&raw, " ")
			strings.write_int(&raw, int(p))
			strings.write_byte(&raw, '%')
		}
		if l.progress_msg_len > 0 {
			strings.write_byte(&raw, ' ')
			append_clipped_text(&raw, string(l.progress_msg[:l.progress_msg_len]), 24)
		}
	} else if l.ellipsis {
		strings.write_string(&raw, "...")
	}
	tenths := l.elapsed_ms / 100
	if tenths > 0 {
		strings.write_string(&raw, " (")
		strings.write_u64(&raw, tenths / 10)
		strings.write_byte(&raw, '.')
		strings.write_u64(&raw, tenths % 10)
		strings.write_string(&raw, "s)")
	}
	theme_close(&raw, th)
	clipped: strings.Builder
	strings.builder_init_none(&clipped, allocator)
	append_truncated_ansi(&clipped, strings.to_string(raw), max_cols, "...")
	return strings.to_string(clipped)
}

Footer_Info :: struct {
	location:            string,
	title:               string,
	subtitle:            string,
	heading:             string,
	idle_status:         string,
	hint:                string,
	expanded:            bool,
	queued_count:        int,
	responsive_min_cols: int,
}

shorten_cwd :: proc(cwd: string) -> string {
	if len(cwd) <= 24 {
		return cwd
	}
	last := strings.last_index_byte(cwd, '/')
	if last > 0 {
		prev := strings.last_index_byte(cwd[:last], '/')
		if prev >= 0 {
			return cwd[prev + 1:]
		}
	}
	return cwd
}

footer_join_aligned :: proc(allocator: runtime.Allocator, th: Theme, left, right: string, max_cols: int) -> string {
	raw: strings.Builder
	strings.builder_init_none(&raw, allocator)
	lw := visible_width(left)
	rw := visible_width(right)
	if lw > 0 && rw > 0 {
		if lw + 2 + rw <= max_cols {
			strings.write_string(&raw, left)
			for _ in 0 ..< max_cols - lw - rw {
				strings.write_byte(&raw, ' ')
			}
			strings.write_string(&raw, right)
		} else {
			strings.write_string(&raw, left)
			theme_paint(&raw, th, .muted, " · ")
			strings.write_string(&raw, right)
		}
	} else if lw > 0 {
		strings.write_string(&raw, left)
	} else if rw > 0 {
		strings.write_string(&raw, right)
	}
	clipped: strings.Builder
	strings.builder_init_none(&clipped, allocator)
	append_truncated_ansi(&clipped, strings.to_string(raw), max_cols, "...")
	return strings.to_string(clipped)
}

footer_render_top_line :: proc(allocator: runtime.Allocator, th: Theme, info: Footer_Info, max_cols: int) -> string {
	if max_cols < info.responsive_min_cols {
		line: strings.Builder
		strings.builder_init_none(&line, allocator)
		if len(info.title) > 0 {
			theme_open(&line, th, .muted)
			append_clipped_text(&line, info.title, max_cols - visible_width(strings.to_string(line)))
			theme_close(&line, th)
		}
		return strings.to_string(line)
	}
	left: strings.Builder
	strings.builder_init_none(&left, allocator)
	if len(info.location) > 0 {
		theme_open(&left, th, .muted)
		append_clipped_text(&left, shorten_cwd(info.location), 36)
		theme_close(&left, th)
	}
	right: strings.Builder
	strings.builder_init_none(&right, allocator)
	has_badge := false
	if info.queued_count > 0 {
		theme_open(&right, th, .accent)
		strings.write_int(&right, info.queued_count)
		strings.write_string(&right, " queued")
		theme_close(&right, th)
		has_badge = true
	}
	if info.expanded {
		if has_badge {
			theme_paint(&right, th, .muted, " · ")
		}
		theme_paint(&right, th, .muted, "expanded")
		has_badge = true
	}
	if !has_badge && len(info.idle_status) > 0 {
		theme_paint(&right, th, .muted, info.idle_status)
	}
	return footer_join_aligned(allocator, th, strings.to_string(left), strings.to_string(right), max_cols)
}

footer_render_bottom_line :: proc(allocator: runtime.Allocator, th: Theme, info: Footer_Info, max_cols: int) -> string {
	if max_cols < info.responsive_min_cols {
		line: strings.Builder
		strings.builder_init_none(&line, allocator)
		if len(info.subtitle) > 0 {
			theme_open(&line, th, .muted)
			append_clipped_text(&line, info.subtitle, max_cols)
			theme_close(&line, th)
		}
		return strings.to_string(line)
	}
	left: strings.Builder
	strings.builder_init_none(&left, allocator)
	if len(info.heading) > 0 {
		theme_open(&left, th, .muted)
		append_clipped_text(&left, info.heading, 40)
		theme_close(&left, th)
	}
	right: strings.Builder
	strings.builder_init_none(&right, allocator)
	if len(info.hint) > 0 {
		theme_paint(&right, th, .muted, info.hint)
	}
	return footer_join_aligned(allocator, th, strings.to_string(left), strings.to_string(right), max_cols)
}

footer_render_lines :: proc(
	allocator: runtime.Allocator,
	th: Theme,
	info: Footer_Info,
	max_cols: int,
) -> [3]string {
	lines: [3]string
	rule: strings.Builder
	strings.builder_init_none(&rule, allocator)
	glyph := th.mode == .none ? "-" : "─"
	loader_append_rule(&rule, th, .border, glyph, max(1, max_cols))
	lines[0] = strings.to_string(rule)
	lines[1] = footer_render_top_line(allocator, th, info, max_cols)
	lines[2] = footer_render_bottom_line(allocator, th, info, max_cols)
	return lines
}
