// 全屏会话记录的字面量搜索：只搜保留在 ring 里的可见行，匹配按逻辑行进行。
package tui

import "base:runtime"
import "core:fmt"
import "core:strings"

SEARCH_MAX_QUERY_BYTES :: 256
SEARCH_MAX_MATCHES     :: 2048
SEARCH_PROMPT_ROWS     :: 2

Search_State :: struct {
	allocator:       runtime.Allocator,
	query:           [dynamic]u8,
	matches:         [dynamic]int,
	cursor:          int,
	saved_anchor:    Maybe(int),
	saved_following: bool,
}

search_state_init :: proc(allocator: runtime.Allocator) -> Search_State {
	state: Search_State
	state.allocator = allocator
	state.query = make([dynamic]u8, 0, 32, allocator)
	state.matches = make([dynamic]int, 0, 16, allocator)
	return state
}

search_state_destroy :: proc(s: ^Search_State) {
	delete(s.query)
	delete(s.matches)
	s.query = nil
	s.matches = nil
}

search_count :: proc(s: ^Search_State) -> int {
	return len(s.matches)
}

search_is_active :: proc(s: ^Search_State) -> bool {
	return len(s.query) > 0
}

search_position :: proc(s: ^Search_State) -> int {
	if len(s.matches) == 0 {
		return 0
	}
	return min(s.cursor, len(s.matches) - 1) + 1
}

search_current :: proc(s: ^Search_State) -> (row: int, ok: bool) {
	if len(s.matches) == 0 {
		return 0, false
	}
	return s.matches[min(s.cursor, len(s.matches) - 1)], true
}

search_capture_page :: proc(s: ^Search_State, view: ^Conversation_View) {
	s.saved_anchor = conv_page_end(view)
	s.saved_following = conv_is_following(view)
}

search_restore_page :: proc(s: ^Search_State, view: ^Conversation_View) {
	if s.saved_following {
		view.anchor = nil
	} else {
		view.anchor = s.saved_anchor
	}
	view.search_hit_row = nil
}

search_begin :: proc(s: ^Search_State, view: ^Conversation_View) {
	search_clear(s)
	search_capture_page(s, view)
	view.search_hit_row = nil
}

search_refresh :: proc(s: ^Search_State, view: ^Conversation_View) {
	conv_collect_matches(view, string(s.query[:]), &s.matches)
	if len(s.matches) == 0 {
		s.cursor = 0
		view.search_hit_row = nil
		return
	}
	if hit, has_hit := view.search_hit_row.?; has_hit {
		for row, index in s.matches {
			if row == hit {
				s.cursor = index
				conv_jump_to_search_row(view, row)
				return
			}
		}
	}
	s.cursor = len(s.matches) - 1
	conv_jump_to_search_row(view, s.matches[s.cursor])
}

search_step :: proc(s: ^Search_State, view: ^Conversation_View, forward: bool) {
	total := len(s.matches)
	if total == 0 {
		return
	}
	if forward {
		s.cursor = (s.cursor + 1) % total
	} else {
		s.cursor = s.cursor == 0 ? total - 1 : s.cursor - 1
	}
	if !conv_jump_to_search_row(view, s.matches[s.cursor]) {
		conv_collect_matches(view, string(s.query[:]), &s.matches)
		if len(s.matches) == 0 {
			return
		}
		if s.cursor >= len(s.matches) {
			s.cursor = len(s.matches) - 1
		}
		conv_jump_to_search_row(view, s.matches[s.cursor])
	}
}

search_push_byte :: proc(s: ^Search_State, byte: u8) -> bool {
	if len(s.query) >= SEARCH_MAX_QUERY_BYTES {
		return false
	}
	append(&s.query, byte)
	return true
}

search_push_slice :: proc(s: ^Search_State, bytes: string) -> bool {
	if len(s.query) + len(bytes) > SEARCH_MAX_QUERY_BYTES {
		return false
	}
	for b in transmute([]u8)bytes {
		append(&s.query, b)
	}
	return true
}

search_pop_byte :: proc(s: ^Search_State) -> bool {
	if len(s.query) == 0 {
		return false
	}
	end := len(s.query) - 1
	for end > 0 && (s.query[end] & 0xc0) == 0x80 {
		end -= 1
	}
	resize(&s.query, end)
	return true
}

search_clear :: proc(s: ^Search_State) {
	clear(&s.query)
	clear(&s.matches)
	s.cursor = 0
	s.saved_anchor = nil
	s.saved_following = false
}

search_fold_byte :: proc(b: u8) -> u8 {
	return (b >= 'A' && b <= 'Z') ? b + 32 : b
}

search_is_ascii_query :: proc(query: string) -> bool {
	for b in transmute([]u8)query {
		if b >= 0x80 {
			return false
		}
	}
	return true
}

// 第一次出现的位置。ASCII 查询不区分大小写；含非 ASCII 字节的查询要求精确匹配。
search_find_bytes :: proc(haystack: string, needle: string) -> (index: int, ok: bool) {
	if len(needle) == 0 || len(haystack) < len(needle) {
		return 0, false
	}
	ignore_case := search_is_ascii_query(needle)
	i := 0
	last := len(haystack) - len(needle)
	outer: for i <= last {
		if i > 0 && (haystack[i] & 0xc0) == 0x80 {
			i += 1
			continue
		}
		for offset in 0 ..< len(needle) {
			got := haystack[i + offset]
			want := needle[offset]
			if ignore_case {
				if search_fold_byte(got) != search_fold_byte(want) {
					i += 1
					continue outer
				}
			} else if got != want {
				i += 1
				continue outer
			}
		}
		return i, true
	}
	return 0, false
}

search_plain_text_alloc :: proc(allocator: runtime.Allocator, text: string) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	i := 0
	for i < len(text) {
		if text[i] == 0x1b {
			i = skip_escape_sequence(text, i)
			continue
		}
		strings.write_byte(&out, text[i])
		i += 1
	}
	return strings.to_string(out)
}

// 把查询命中处加反显高亮；匹配跨过 SGR 序列时，在转义之后重新打开反显。
search_highlight_alloc :: proc(allocator: runtime.Allocator, th: Theme, text: string, query: string) -> string {
	if len(query) == 0 || th.mode == .none {
		return strings.clone(text, allocator)
	}
	plain := search_plain_text_alloc(allocator, text)
	matches := make([dynamic][2]int, 0, 4, allocator)
	pos := 0
	for pos <= len(plain) {
		offset, found := search_find_bytes(plain[pos:], query)
		if !found {
			break
		}
		start := pos + offset
		append(&matches, [2]int{start, start + len(query)})
		pos = start + len(query)
	}
	if len(matches) == 0 {
		delete(matches)
		return strings.clone(text, allocator)
	}
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	plain_pos := 0
	i := 0
	match_idx := 0
	highlighted := false
	for i < len(text) {
		if text[i] == 0x1b {
			if highlighted && plain_pos >= matches[match_idx][1] {
				strings.write_string(&out, "\x1b[27m")
				highlighted = false
			}
			next := skip_escape_sequence(text, i)
			seq := text[i:next]
			strings.write_string(&out, seq)
			if highlighted && len(seq) >= 3 && seq[1] == '[' && seq[len(seq) - 1] == 'm' {
				strings.write_string(&out, "\x1b[7m")
			}
			i = next
			continue
		}
		for match_idx < len(matches) && plain_pos >= matches[match_idx][1] {
			match_idx += 1
		}
		want_highlight := match_idx < len(matches) && plain_pos >= matches[match_idx][0] && plain_pos < matches[match_idx][1]
		if want_highlight && !highlighted {
			strings.write_string(&out, "\x1b[7m")
			highlighted = true
		} else if !want_highlight && highlighted {
			strings.write_string(&out, "\x1b[27m")
			highlighted = false
		}
		strings.write_byte(&out, text[i])
		i += 1
		plain_pos += 1
	}
	if highlighted {
		strings.write_string(&out, "\x1b[27m")
	}
	delete(matches)
	return strings.to_string(out)
}

search_status_alloc :: proc(allocator: runtime.Allocator, state: ^Search_State) -> string {
	if len(state.query) == 0 {
		return strings.clone("", allocator)
	}
	if len(state.matches) == 0 {
		return strings.clone("no matches · Esc", allocator)
	}
	return fmt.aprintf("{}/{} · ↑/↓ · Esc", search_position(state), search_count(state), allocator = allocator)
}

// 搜索栏：左侧 `/` 提示，右侧显示匹配计数。
search_prompt_line_alloc :: proc(allocator: runtime.Allocator, th: Theme, state: ^Search_State, width: int) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	theme_paint(&out, th, .accent, "/")
	strings.write_byte(&out, ' ')
	if len(state.query) == 0 {
		theme_paint(&out, th, .muted, "search transcript")
	} else {
		safe: strings.Builder
		strings.builder_init_none(&safe, allocator)
		append_clipped_text(&safe, string(state.query[:]), width)
		strings.write_string(&out, strings.to_string(safe))
	}
	status := search_status_alloc(allocator, state)
	defer delete(status, allocator)
	used := visible_width(strings.to_string(out)) + 1
	if len(status) > 0 && used + len(status) + 2 <= width {
		pad := width - (used + len(status))
		for _ in 0 ..< pad {
			strings.write_byte(&out, ' ')
		}
		theme_paint(&out, th, .muted, status)
	}
	return strings.to_string(out)
}
