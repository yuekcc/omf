// 输入区下方的 `/` 命令与 `@` 路径补全弹窗：子序列模糊匹配，按终端宽度裁剪。
package omf_tui

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"

Command_Entry :: struct {
	text:        string,
	description: string,
}

BUILTIN_COMMANDS := [?]Command_Entry{
	{"/quit", "exit"},
	{"/exit", "exit"},
	{"/q", "exit"},
	{"/help", "show this help"},
	{"/status", "show turn and token counters"},
	{"/transcript", "show transcript path"},
	{"/skills", "list discovered skills"},
}

Completion_Context :: struct {
	commands: []Command_Entry,
	cwd:      string,
}

fuzzy_match :: proc(query: string, candidate: string) -> (score: i32, ok: bool) {
	if len(query) == 0 {
		return 0, true
	}
	if len(candidate) == 0 {
		return 0, false
	}
	qi := 0
	total: i32 = 0
	consecutive: i32 = 0
	last_match_idx := -1
	for ci in 0 ..< len(candidate) {
		if qi >= len(query) {
			break
		}
		cb := candidate[ci]
		qb := query[qi]
		if to_lower_ascii(cb) == to_lower_ascii(qb) {
			total += 10
			if ci == 0 {
				total += 15
			} else {
				prev := candidate[ci - 1]
				if prev == '/' || prev == '-' || prev == '_' || prev == ' ' || prev == ':' {
					total += 12
				}
			}
			if last_match_idx >= 0 {
				if ci == last_match_idx + 1 {
					consecutive += 1
					total += consecutive * 8
				} else {
					consecutive = 0
					total -= i32(min(10, ci - last_match_idx))
				}
			}
			last_match_idx = ci
			qi += 1
		}
	}
	if qi < len(query) {
		return 0, false
	}
	total -= i32(min(50, len(candidate) / 8))
	return total, true
}

to_lower_ascii :: proc(b: u8) -> u8 {
	return (b >= 'A' && b <= 'Z') ? b + 32 : b
}

starts_with_fold_ascii :: proc(text, prefix: string) -> bool {
	if len(prefix) > len(text) {
		return false
	}
	for i in 0 ..< len(prefix) {
		if to_lower_ascii(text[i]) != to_lower_ascii(prefix[i]) {
			return false
		}
	}
	return true
}

Autocomplete_Kind :: enum {
	command,
	path,
}

Candidate :: struct {
	label:       string,
	description: string,
	score:       i32,
	is_dir:      bool,
}

Autocomplete_Popup :: struct {
	allocator:       runtime.Allocator,
	items:           [dynamic]Candidate,
	kind:            Autocomplete_Kind,
	token_start:     int,
	token_end:       int,
	selected:        int,
	scroll:          int,
	user_navigated:  bool,
	dismissed:       bool,
	last_token:      string,
	last_token_start: int,
}

AUTOCOMPLETE_MAX_VISIBLE :: 6
AUTOCOMPLETE_MAX_SCAN    :: 256
AUTOCOMPLETE_MAX_RESULTS :: 64

autocomplete_init :: proc(allocator: runtime.Allocator) -> Autocomplete_Popup {
	popup: Autocomplete_Popup
	popup.allocator = allocator
	popup.items = make([dynamic]Candidate, 0, 8, allocator)
	return popup
}

autocomplete_clear_items :: proc(p: ^Autocomplete_Popup) {
	for item in p.items {
		delete(item.label, p.allocator)
	}
	clear(&p.items)
	p.selected = 0
	p.scroll = 0
	p.user_navigated = false
}

autocomplete_destroy :: proc(p: ^Autocomplete_Popup) {
	autocomplete_clear_items(p)
	delete(p.items)
	if len(p.last_token) > 0 {
		delete(p.last_token, p.allocator)
	}
	p.items = nil
}

autocomplete_is_open :: proc(p: ^Autocomplete_Popup) -> bool {
	return !p.dismissed && len(p.items) > 0
}

autocomplete_dismiss :: proc(p: ^Autocomplete_Popup) {
	p.dismissed = true
	p.user_navigated = false
}

autocomplete_clear :: proc(p: ^Autocomplete_Popup) {
	autocomplete_clear_items(p)
	p.dismissed = false
	if len(p.last_token) > 0 {
		delete(p.last_token, p.allocator)
		p.last_token = ""
	}
	p.last_token_start = 0
}

autocomplete_selected_item :: proc(p: ^Autocomplete_Popup) -> (item: Candidate, ok: bool) {
	if !autocomplete_is_open(p) || p.selected >= len(p.items) {
		return item, false
	}
	return p.items[p.selected], true
}

autocomplete_sync_scroll :: proc(p: ^Autocomplete_Popup) {
	if p.selected < p.scroll {
		p.scroll = p.selected
	} else if p.selected >= p.scroll + AUTOCOMPLETE_MAX_VISIBLE {
		p.scroll = p.selected + 1 - AUTOCOMPLETE_MAX_VISIBLE
	}
}

autocomplete_move_up :: proc(p: ^Autocomplete_Popup) {
	if !autocomplete_is_open(p) {
		return
	}
	p.user_navigated = true
	if p.selected > 0 {
		p.selected -= 1
	} else {
		p.selected = len(p.items) - 1
	}
	autocomplete_sync_scroll(p)
}

autocomplete_move_down :: proc(p: ^Autocomplete_Popup) {
	if !autocomplete_is_open(p) {
		return
	}
	p.user_navigated = true
	if p.selected + 1 < len(p.items) {
		p.selected += 1
	} else {
		p.selected = 0
	}
	autocomplete_sync_scroll(p)
}

autocomplete_common_prefix_len :: proc(p: ^Autocomplete_Popup) -> int {
	if len(p.items) == 0 {
		return 0
	}
	length := len(p.items[0].label)
	for item in p.items[1:] {
		length = min(length, len(item.label))
		i := 0
		for i < length && p.items[0].label[i] == item.label[i] {
			i += 1
		}
		length = i
	}
	return length
}

autocomplete_refresh :: proc(
	p: ^Autocomplete_Popup,
	buf: string,
	cursor: int,
	ctx: Completion_Context,
) {
	clamped := min(cursor, len(buf))
	token_start := clamped
	for token_start > 0 && !is_ascii_space(buf[token_start - 1]) {
		token_start -= 1
	}
	token := buf[token_start:clamped]

	active: Maybe(Autocomplete_Kind)
	if token_start == 0 && len(token) >= 1 && token[0] == '/' {
		active = Autocomplete_Kind.command
	} else if len(token) >= 1 && token[0] == '@' {
		active = Autocomplete_Kind.path
	}
	kind, has_kind := active.?
	if !has_kind {
		autocomplete_clear(p)
		return
	}

	same_token := token_start == p.last_token_start && token == p.last_token
	if same_token && p.dismissed {
		return
	}
	if !same_token {
		p.dismissed = false
		if len(p.last_token) > 0 {
			delete(p.last_token, p.allocator)
		}
		p.last_token = strings.clone(token, p.allocator)
		p.last_token_start = token_start
	} else if len(p.items) > 0 {
		p.token_start = token_start
		p.token_end = clamped
		return
	}

	autocomplete_clear_items(p)
	p.kind = kind
	p.token_start = token_start
	p.token_end = clamped

	if kind == .command {
		autocomplete_populate_commands(p, token, ctx.commands)
	} else {
		autocomplete_populate_paths(p, token, ctx.cwd)
	}
}

autocomplete_populate_commands :: proc(p: ^Autocomplete_Popup, token: string, extra: []Command_Entry) {
	query := token[1:]
	has_prefix := false
	if len(query) > 0 {
		for cmd in BUILTIN_COMMANDS {
			body := strings.has_prefix(cmd.text, "/") ? cmd.text[1:] : cmd.text
			if starts_with_fold_ascii(body, query) {
				has_prefix = true
				break
			}
		}
		if !has_prefix {
			for cmd in extra {
				body := strings.has_prefix(cmd.text, "/") ? cmd.text[1:] : cmd.text
				if starts_with_fold_ascii(body, query) {
					has_prefix = true
					break
				}
			}
		}
	}
	for cmd in BUILTIN_COMMANDS {
		if score, ok := autocomplete_rank_command(query, cmd.text, has_prefix); ok {
			autocomplete_append_unique_command(p, cmd.text, cmd.description, score)
		}
	}
	for cmd in extra {
		desc := "Template"
		if strings.has_prefix(cmd.text, "/skill:") {
			desc = "Skill"
		} else if len(cmd.description) > 0 {
			desc = cmd.description
		}
		if score, ok := autocomplete_rank_command(query, cmd.text, has_prefix); ok {
			autocomplete_append_unique_command(p, cmd.text, desc, score)
		}
	}
	sort_candidates(p.items[:])
}

autocomplete_rank_command :: proc(query: string, name: string, prefix_only: bool) -> (score: i32, ok: bool) {
	if len(query) == 0 {
		return 0, true
	}
	body := strings.has_prefix(name, "/") ? name[1:] : name
	is_prefix := starts_with_fold_ascii(body, query)
	if prefix_only && !is_prefix {
		return 0, false
	}
	fuzzy, fuzzy_ok := fuzzy_match(query, body)
	if !fuzzy_ok {
		return 0, false
	}
	if is_prefix {
		fuzzy += 100
	}
	return fuzzy, true
}

autocomplete_append_unique_command :: proc(p: ^Autocomplete_Popup, name: string, desc: string, score: i32) {
	for existing in p.items {
		if existing.label == name {
			return
		}
	}
	append(&p.items, Candidate{
		label = strings.clone(name, p.allocator),
		description = desc,
		score = score,
	})
}

candidate_less :: proc(a, b: Candidate) -> bool {
	if a.score != b.score {
		return a.score > b.score
	}
	return a.label < b.label
}

sort_candidates :: proc(items: []Candidate) {
	// 稳定插入排序；候选数量很小。
	for i in 1 ..< len(items) {
		key := items[i]
		j := i - 1
		for j >= 0 && candidate_less(key, items[j]) {
			items[j + 1] = items[j]
			j -= 1
		}
		items[j + 1] = key
	}
}

autocomplete_populate_paths :: proc(p: ^Autocomplete_Popup, token: string, base_dir: string) {
	raw_prefix := token[1:]
	slash_pos := strings.last_index_byte(raw_prefix, '/')
	dir_part := ""
	leaf_part := raw_prefix
	if slash_pos >= 0 {
		dir_part = raw_prefix[:slash_pos + 1]
		leaf_part = raw_prefix[slash_pos + 1:]
	}
	scan_dir := base_dir
	if len(dir_part) > 0 {
		scan_dir = strings.concatenate({base_dir, "/", dir_part}, context.temp_allocator)
	}
	entries, err := os.read_directory_by_path(scan_dir, -1, context.temp_allocator)
	if err != nil {
		return
	}
	scanned := 0
	for entry in entries {
		scanned += 1
		if scanned > AUTOCOMPLETE_MAX_SCAN {
			break
		}
		name := entry.name
		if name == ".git" {
			continue
		}
		if len(leaf_part) == 0 && len(name) > 0 && name[0] == '.' {
			continue
		}
		fuzzy: i32 = 0
		if len(leaf_part) > 0 {
			matched: bool
			fuzzy, matched = fuzzy_match(leaf_part, name)
			if !matched {
				continue
			}
		}
		prefix_boost: i32 = 0
		if len(leaf_part) > 0 && starts_with_fold_ascii(name, leaf_part) {
			prefix_boost = 100
		}
		is_dir := entry.type == .Directory
		label := is_dir ? strings.concatenate({"@", dir_part, name, "/"}, p.allocator) : strings.concatenate({"@", dir_part, name}, p.allocator)
		dup := false
		for existing in p.items {
			if existing.label == label {
				dup = true
				break
			}
		}
		if dup {
			delete(label, p.allocator)
			continue
		}
		append(&p.items, Candidate{
			label = label,
			score = fuzzy + prefix_boost + (is_dir ? 5 : 0),
			is_dir = is_dir,
		})
		if len(p.items) >= AUTOCOMPLETE_MAX_RESULTS {
			break
		}
	}
	sort_candidates(p.items[:])
}

autocomplete_render_lines :: proc(
	p: ^Autocomplete_Popup,
	allocator: runtime.Allocator,
	th: Theme,
	cols_raw: int,
) -> []string {
	if !autocomplete_is_open(p) {
		return nil
	}
	max_cols := max(12, cols_raw - 1)
	total := len(p.items)
	start := min(p.scroll, max(total - 1, 0))
	end := min(total, start + AUTOCOMPLETE_MAX_VISIBLE)
	count := end - start
	out := make([]string, count + 1, allocator)
	for idx in start ..< end {
		item := p.items[idx]
		raw: strings.Builder
		strings.builder_init_none(&raw, allocator)
		if idx == p.selected {
			theme_open(&raw, th, .selection_row)
			strings.write_string(&raw, "▸ ")
			strings.write_string(&raw, item.label)
			if len(item.description) > 0 {
				lw := visible_width(item.label)
				pad := lw < 18 ? 18 - lw : 2
				for _ in 0 ..< pad {
					strings.write_byte(&raw, ' ')
				}
				strings.write_string(&raw, item.description)
			}
			strings.write_byte(&raw, ' ')
			theme_close(&raw, th)
		} else {
			strings.write_string(&raw, "  ")
			theme_paint(&raw, th, .panel_value, item.label)
			if len(item.description) > 0 {
				lw := visible_width(item.label)
				pad := lw < 18 ? 18 - lw : 2
				for _ in 0 ..< pad {
					strings.write_byte(&raw, ' ')
				}
				theme_paint(&raw, th, .muted, item.description)
			}
		}
		clipped: strings.Builder
		strings.builder_init_none(&clipped, allocator)
		append_truncated_ansi(&clipped, strings.to_string(raw), max_cols, "...")
		out[idx - start] = strings.to_string(clipped)
	}
	info := fmt.aprintf("  {}/{} · ↑/↓ select · Tab/Enter accept · Esc close", p.selected + 1, total, allocator = allocator)
	raw: strings.Builder
	strings.builder_init_none(&raw, allocator)
	theme_paint(&raw, th, .muted, info)
	clipped: strings.Builder
	strings.builder_init_none(&clipped, allocator)
	append_truncated_ansi(&clipped, strings.to_string(raw), max_cols, "...")
	out[count] = strings.to_string(clipped)
	return out
}

