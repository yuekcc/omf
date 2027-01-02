// 终端 Markdown 渲染：用 Odin 自带的 vendor:commonmark 解析器，
// 这里只负责把语法树映射成终端样式、折行、代码高亮和 GFM 管道表格扩展。
package tui

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import commonmark "vendor:commonmark"

MAX_BLOCK_WIDTH      :: 240
MAX_TABLE_COLS       :: 16
MAX_TABLE_LINE_BYTES :: 4096

Align :: enum {
	left,
	center,
	right,
}

Code_Lang :: enum {
	plain,
	zig,
	rust,
	c_like,
	js_ts,
	python,
	shell,
	json,
	diff,
}

// --- 代码块语法高亮 ---

parse_code_lang :: proc(raw: string) -> Code_Lang {
	trimmed := strings.trim(raw, " \t")
	if len(trimmed) == 0 {
		return .plain
	}
	end := 0
	for end < len(trimmed) && !is_ascii_space(trimmed[end]) {
		end += 1
	}
	lang := trimmed[:end]
	if strings.equal_fold(lang, "zig") {
		return .zig
	}
	if strings.equal_fold(lang, "rust") || strings.equal_fold(lang, "rs") {
		return .rust
	}
	if strings.equal_fold(lang, "c") || strings.equal_fold(lang, "cpp") || strings.equal_fold(lang, "c++") ||
	   strings.equal_fold(lang, "h") || strings.equal_fold(lang, "go") || strings.equal_fold(lang, "java") {
		return .c_like
	}
	if strings.equal_fold(lang, "js") || strings.equal_fold(lang, "ts") || strings.equal_fold(lang, "jsx") ||
	   strings.equal_fold(lang, "tsx") || strings.equal_fold(lang, "javascript") || strings.equal_fold(lang, "typescript") {
		return .js_ts
	}
	if strings.equal_fold(lang, "py") || strings.equal_fold(lang, "python") {
		return .python
	}
	if strings.equal_fold(lang, "sh") || strings.equal_fold(lang, "bash") || strings.equal_fold(lang, "zsh") || strings.equal_fold(lang, "shell") {
		return .shell
	}
	if strings.equal_fold(lang, "json") || strings.equal_fold(lang, "jsonc") || strings.equal_fold(lang, "context") {
		return .json
	}
	if strings.equal_fold(lang, "diff") || strings.equal_fold(lang, "patch") {
		return .diff
	}
	return .plain
}

is_ascii_space :: proc(b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\v' || b == '\f'
}

is_ident_char :: proc(c: u8) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

is_ascii_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

is_ascii_alpha :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

is_ascii_upper :: proc(c: u8) -> bool {
	return c >= 'A' && c <= 'Z'
}

is_ascii_lower :: proc(c: u8) -> bool {
	return c >= 'a' && c <= 'z'
}

has_lower :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		if is_ascii_lower(c) {
			return true
		}
	}
	return false
}

append_highlighted_code :: proc(out: ^strings.Builder, th: Theme, lang: Code_Lang, line: string) {
	if len(line) == 0 {
		return
	}
	if lang == .plain {
		theme_paint(out, th, .md_code, line)
		return
	}
	if lang == .diff {
		if strings.has_prefix(line, "+") && !strings.has_prefix(line, "+++") {
			theme_paint(out, th, .diff_add, line)
		} else if strings.has_prefix(line, "-") && !strings.has_prefix(line, "---") {
			theme_paint(out, th, .diff_del, line)
		} else if strings.has_prefix(line, "@@") {
			theme_paint(out, th, .diff_hunk, line)
		} else {
			theme_paint(out, th, .muted, line)
		}
		return
	}
	if lang == .json {
		append_highlighted_json(out, th, line)
		return
	}
	hash_comment := lang == .python || lang == .shell
	i := 0
	for i < len(line) {
		c := line[i]
		if !hash_comment && i + 1 < len(line) && c == '/' && line[i + 1] == '/' {
			theme_paint(out, th, .syn_comment, line[i:])
			return
		}
		if hash_comment && c == '#' {
			theme_paint(out, th, .syn_comment, line[i:])
			return
		}
		if c == '"' || c == '\'' {
			end := scan_quoted(line, i, c)
			theme_paint(out, th, .syn_string, line[i:end])
			i = end
			continue
		}
		if lang == .zig && c == '@' && i + 1 < len(line) && is_ascii_alpha(line[i + 1]) {
			end := i + 1
			for end < len(line) && is_ident_char(line[end]) {
				end += 1
			}
			theme_paint(out, th, .syn_type, line[i:end])
			i = end
			continue
		}
		if is_ascii_digit(c) && (i == 0 || !is_ident_char(line[i - 1])) {
			end := i + 1
			for end < len(line) && (is_ident_char(line[end]) || line[end] == '.') {
				end += 1
			}
			theme_paint(out, th, .syn_number, line[i:end])
			i = end
			continue
		}
		if is_ascii_alpha(c) || c == '_' {
			end := i + 1
			for end < len(line) && is_ident_char(line[end]) {
				end += 1
			}
			word := line[i:end]
			if is_keyword(lang, word) {
				theme_paint(out, th, .syn_keyword, word)
			} else if is_primitive_type(lang, word) || (len(word) >= 2 && is_ascii_upper(word[0]) && has_lower(word[1:])) {
				theme_paint(out, th, .syn_type, word)
			} else {
				strings.write_string(out, word)
			}
			i = end
			continue
		}
		strings.write_byte(out, c)
		i += 1
	}
}

append_highlighted_json :: proc(out: ^strings.Builder, th: Theme, line: string) {
	i := 0
	for i < len(line) {
		c := line[i]
		if c == '"' {
			end := scan_quoted(line, i, '"')
			look := end
			for look < len(line) && (line[look] == ' ' || line[look] == '\t') {
				look += 1
			}
			is_key := look < len(line) && line[look] == ':'
			theme_paint(out, th, is_key ? .accent : .syn_string, line[i:end])
			i = end
			continue
		}
		if (is_ascii_digit(c) || (c == '-' && i + 1 < len(line) && is_ascii_digit(line[i + 1]))) && (i == 0 || !is_ident_char(line[i - 1])) {
			end := i + 1
			for end < len(line) && (is_ascii_digit(line[end]) || line[end] == '.' || line[end] == 'e' || line[end] == 'E' || line[end] == '+' || line[end] == '-') {
				end += 1
			}
			theme_paint(out, th, .syn_number, line[i:end])
			i = end
			continue
		}
		if is_ascii_alpha(c) {
			end := i + 1
			for end < len(line) && is_ascii_alpha(line[end]) {
				end += 1
			}
			word := line[i:end]
			if word == "true" || word == "false" || word == "null" {
				theme_paint(out, th, .syn_keyword, word)
			} else {
				strings.write_string(out, word)
			}
			i = end
			continue
		}
		strings.write_byte(out, c)
		i += 1
	}
}

scan_quoted :: proc(line: string, start: int, quote: u8) -> int {
	i := start + 1
	for i < len(line) {
		if line[i] == '\\' && i + 1 < len(line) {
			i += 2
			continue
		}
		if line[i] == quote {
			return i + 1
		}
		i += 1
	}
	return len(line)
}

is_keyword :: proc(lang: Code_Lang, word: string) -> bool {
	COMMON_KEYWORDS := [?]string{
		"const", "var", "let", "fn", "func", "function", "def", "pub", "return",
		"if", "else", "for", "while", "switch", "match", "break", "continue", "struct",
		"enum", "union", "class", "type", "import", "from", "export", "try", "catch",
		"defer", "errdefer", "async", "await", "true", "false", "null", "nil", "None",
		"True", "False", "undefined", "comptime", "orelse",
	}
	for kw in COMMON_KEYWORDS {
		if word == kw {
			return true
		}
	}
	switch lang {
	case .rust:
		return word == "mut" || word == "impl" || word == "trait" || word == "use" || word == "mod"
	case .shell:
		return word == "then" || word == "fi" || word == "do" || word == "done" || word == "esac" || word == "case" || word == "in" || word == "local"
	case .python:
		return word == "with" || word == "as" || word == "yield" || word == "lambda" || word == "pass" || word == "raise"
	case .plain, .zig, .c_like, .js_ts, .json, .diff:
		return false
	}
	return false
}

is_primitive_type :: proc(lang: Code_Lang, word: string) -> bool {
	if lang != .zig && lang != .rust && lang != .c_like && lang != .js_ts {
		return false
	}
	TYPES := [?]string{
		"void", "bool", "u8", "u16", "u32", "u64", "usize", "i8", "i16", "i32", "i64", "isize",
		"f32", "f64", "anyerror", "anyopaque", "anytype", "int", "char", "float", "double", "string", "number",
	}
	for t in TYPES {
		if word == t {
			return true
		}
	}
	return false
}

repeat_rule :: proc(out: ^strings.Builder, count: int) {
	for _ in 0 ..< count {
		strings.write_string(out, "─")
	}
}

code_border :: proc(a: runtime.Allocator, th: Theme, width: int, info: string, opening: bool) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, a)
	theme_open(&out, th, .border)
	strings.write_string(&out, opening ? "╭" : "╰")
	if width > 1 {
		repeat_rule(&out, 1)
	}
	theme_close(&out, th)
	used := min(width, 2)
	if len(info) > 0 && width >= 8 {
		clipped: strings.Builder
		strings.builder_init_none(&clipped, a)
		label_width := append_clipped_text(&clipped, info, min(32, width - 6))
		if label_width > 0 {
			strings.write_byte(&out, ' ')
			theme_paint(&out, th, .md_fence, strings.to_string(clipped))
			strings.write_byte(&out, ' ')
			used += label_width + 2
		}
	}
	if width > used {
		theme_open(&out, th, .border)
		repeat_rule(&out, width - used - 1)
		strings.write_string(&out, opening ? "╮" : "╯")
		theme_close(&out, th)
	}
	return strings.to_string(out)
}


// --- CommonMark AST -> 终端文本 ---

Md_Ctx :: struct {
	a:     runtime.Allocator,
	th:    Theme,
	width: int,
	wrap:  bool,
}

Inline_Style :: struct {
	role: Role,
	has:  bool,
}

inline_none :: proc() -> Inline_Style {
	return Inline_Style{}
}

inline_some :: proc(role: Role) -> Inline_Style {
	return Inline_Style{role = role, has = true}
}

cstr_string :: proc(s: cstring, a: runtime.Allocator) -> string {
	if s == nil {
		return ""
	}
	cloned, err := strings.clone_from_cstring(s, a)
	if err != nil {
		return ""
	}
	return cloned
}

paint_md_leaf :: proc(out: ^strings.Builder, ctx: ^Md_Ctx, text: string, style: Inline_Style, base: Inline_Style) {
	if len(text) == 0 {
		return
	}
	if style.has {
		if style.role == .bold_only && base.has {
			theme_close(out, ctx.th)
			spec := theme_spec(ctx.th, base.role)
			spec.bold = true
			spec.dim = false
			theme_paint_spec(out, ctx.th, spec, text)
			theme_open(out, ctx.th, base.role)
		} else {
			theme_paint(out, ctx.th, style.role, text)
		}
		return
	}
	if base.has {
		theme_paint(out, ctx.th, base.role, text)
		return
	}
	strings.write_string(out, text)
}

md_render_inline_children :: proc(ctx: ^Md_Ctx, node: ^commonmark.Node, style: Inline_Style, base: Inline_Style) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, ctx.a)
	child := commonmark.node_first_child(node)
	for child != nil {
		#partial switch child.type {
		case .Text:
			lit := cstr_string(commonmark.node_get_literal(child), ctx.a)
			paint_md_leaf(&out, ctx, lit, style, base)
		case .Soft_Break, .Line_Break:
			strings.write_byte(&out, '\n')
		case .Code:
			lit := cstr_string(commonmark.node_get_literal(child), ctx.a)
			theme_paint(&out, ctx.th, .md_code, lit)
		case .Emph:
			sub := md_render_inline_children(ctx, child, inline_some(.md_italic), base)
			strings.write_string(&out, sub)
		case .Strong:
			sub := md_render_inline_children(ctx, child, inline_some(.bold_only), base)
			strings.write_string(&out, sub)
		case .Link:
			sub := md_render_inline_children(ctx, child, inline_some(.md_link), base)
			url := cstr_string(commonmark.node_get_url(child), ctx.a)
			clickable := web_url_valid(url)
			if clickable {
				write_link_open(&out, url)
			}
			strings.write_string(&out, sub)
			if clickable {
				write_link_close(&out)
			}
			if len(url) > 0 {
				strings.write_byte(&out, ' ')
				if clickable {
					write_link_open(&out, url)
				}
				theme_paint(&out, ctx.th, .muted, url)
				if clickable {
					write_link_close(&out)
				}
			}
		case .Image:
			sub := md_render_inline_children(ctx, child, inline_some(.md_link), base)
			strings.write_string(&out, sub)
			url := cstr_string(commonmark.node_get_url(child), ctx.a)
			if len(url) > 0 {
				strings.write_byte(&out, ' ')
				clickable := web_url_valid(url)
				if clickable {
					write_link_open(&out, url)
				}
				theme_paint(&out, ctx.th, .muted, url)
				if clickable {
					write_link_close(&out)
				}
			}
		case .HTML_Inline:
			lit := cstr_string(commonmark.node_get_literal(child), ctx.a)
			paint_md_leaf(&out, ctx, lit, inline_some(.muted), inline_none())
		case:
		}
		child = commonmark.node_next(child)
	}
	return strings.to_string(out)
}

md_render_inline_only :: proc(a: runtime.Allocator, th: Theme, text: string, base: Inline_Style) -> string {
	trimmed := strings.trim(text, " \t")
	if len(trimmed) == 0 {
		return ""
	}
	root := commonmark.parse_document_from_string(trimmed, {})
	if root == nil {
		return strings.clone(trimmed, a)
	}
	defer commonmark.node_free(root)
	ctx := Md_Ctx{a = a, th = th, width = max(len(trimmed), 1), wrap = false}
	first := commonmark.node_first_child(root)
	if first != nil && first.type == .Paragraph {
		return md_render_inline_children(&ctx, first, base, base)
	}
	return md_render_blocks(&ctx, root)
}

markdown_inline_with_base_alloc :: proc(a: runtime.Allocator, th: Theme, text: string, base: Role) -> string {
	return md_render_inline_only(a, th, text, inline_some(base))
}

md_render_code_block :: proc(ctx: ^Md_Ctx, node: ^commonmark.Node, width_raw: int) -> string {
	width := max(6, min(width_raw, MAX_BLOCK_WIDTH))
	lit := cstr_string(commonmark.node_get_literal(node), ctx.a)
	info := cstr_string(commonmark.node_get_fence_info(node), ctx.a)
	lang := parse_code_lang(info)
	out: strings.Builder
	strings.builder_init_none(&out, ctx.a)
	top := code_border(ctx.a, ctx.th, width, info, true)
	strings.write_string(&out, top)
	strings.write_byte(&out, '\n')
	inner := max(width - 4, 1)
	content := strings.trim_right(lit, "\n")
	first := true
	pos := 0
	for {
		line, ok := next_line(content, &pos)
		if !ok {
			break
		}
		line = strings.trim_right(line, "\r")
		expanded, _ := strings.replace_all(line, "\t", "    ", ctx.a)
		styled_buf: strings.Builder
		strings.builder_init_none(&styled_buf, ctx.a)
		append_highlighted_code(&styled_buf, ctx.th, lang, expanded)
		wrapped := wrap_ansi_columns_alloc(strings.to_string(styled_buf), inner, ctx.a)
		wrapped_pos := 0
		for {
			part, part_ok := next_line(wrapped, &wrapped_pos)
			if !part_ok {
				break
			}
			if !first {
				strings.write_byte(&out, '\n')
			}
			theme_paint(&out, ctx.th, .border, "│ ")
			strings.write_string(&out, part)
			pad := inner - visible_width(part)
			for _ in 0 ..< pad {
				strings.write_byte(&out, ' ')
			}
			theme_paint(&out, ctx.th, .border, " │")
			first = false
		}
	}
	if !first {
		strings.write_byte(&out, '\n')
	}
	bottom := code_border(ctx.a, ctx.th, width, "", false)
	strings.write_string(&out, bottom)
	return strings.to_string(out)
}

prefix_lines_styled :: proc(a: runtime.Allocator, th: Theme, text: string, prefix_role: Role, prefix_glyph: string, first_marker: string, cont_indent: int) -> string {
	if len(text) == 0 {
		return ""
	}
	out: strings.Builder
	strings.builder_init_none(&out, a)
	pos := 0
	first := true
	for {
		line, ok := next_line_allow_empty(text, &pos)
		if !ok {
			break
		}
		if !first {
			strings.write_byte(&out, '\n')
		}
		if len(line) > 0 {
			if first && len(first_marker) > 0 {
				theme_paint(&out, th, .accent, first_marker)
			} else {
				if len(prefix_glyph) > 0 {
					theme_paint(&out, th, prefix_role, prefix_glyph)
				}
				for _ in 0 ..< cont_indent {
					strings.write_byte(&out, ' ')
				}
			}
			strings.write_string(&out, line)
		}
		first = false
	}
	return strings.to_string(out)
}

md_render_blocks :: proc(ctx: ^Md_Ctx, parent: ^commonmark.Node) -> string {
	out: strings.Builder
	strings.builder_init_none(&out, ctx.a)
	first := true
	child := commonmark.node_first_child(parent)
	for child != nil {
		part := md_render_block(ctx, child)
		if len(part) > 0 {
			if !first {
				strings.write_string(&out, "\n\n")
			}
			strings.write_string(&out, part)
			first = false
		}
		child = commonmark.node_next(child)
	}
	return strings.to_string(out)
}

md_render_block :: proc(ctx: ^Md_Ctx, node: ^commonmark.Node) -> string {
	#partial switch node.type {
	case .Document:
		return md_render_blocks(ctx, node)
	case .Paragraph:
		inline := md_render_inline_children(ctx, node, inline_none(), inline_none())
		if ctx.wrap {
			return wrap_ansi_alloc(inline, max(1, ctx.width), ctx.a)
		}
		return inline
	case .Heading:
		inline := md_render_inline_children(ctx, node, inline_some(.md_heading), inline_some(.md_heading))
		if ctx.wrap {
			return wrap_ansi_alloc(inline, max(1, ctx.width), ctx.a)
		}
		return inline
	case .Thematic_Break:
		out: strings.Builder
		strings.builder_init_none(&out, ctx.a)
		theme_open(&out, ctx.th, .border)
		repeat_rule(&out, min(max(ctx.width, 1), 32))
		theme_close(&out, ctx.th)
		return strings.to_string(out)
	case .Code_Block:
		return md_render_code_block(ctx, node, ctx.width)
	case .HTML_Block:
		lit := cstr_string(commonmark.node_get_literal(node), ctx.a)
		safe := safe_utf8_alloc(lit, ctx.a)
		out: strings.Builder
		strings.builder_init_none(&out, ctx.a)
		pos := 0
		first := true
		for {
			line, ok := next_line(safe, &pos)
			if !ok {
				break
			}
			if !first {
				strings.write_byte(&out, '\n')
			}
			theme_paint(&out, ctx.th, .muted, line)
			first = false
		}
		return strings.to_string(out)
	case .Block_Quote:
		child_ctx := ctx^
		child_ctx.width = max(1, ctx.width - 2)
		inner := md_render_blocks(&child_ctx, node)
		if len(inner) == 0 {
			return ""
		}
		out: strings.Builder
		strings.builder_init_none(&out, ctx.a)
		pos := 0
		first := true
		for {
			line, ok := next_line_allow_empty(inner, &pos)
			if !ok {
				break
			}
			if !first {
				strings.write_byte(&out, '\n')
			}
			if len(line) == 0 {
				theme_paint(&out, ctx.th, .border, "│")
			} else {
				theme_paint(&out, ctx.th, .border, "│ ")
				theme_open(&out, ctx.th, .md_quote)
				strings.write_string(&out, line)
				theme_close(&out, ctx.th)
			}
			first = false
		}
		return strings.to_string(out)
	case .List:
		return md_render_list(ctx, node)
	case .Item:
		child_ctx := ctx^
		return md_render_blocks(&child_ctx, node)
	case:
		return md_render_blocks(ctx, node)
	}
}

md_render_list :: proc(ctx: ^Md_Ctx, node: ^commonmark.Node) -> string {
	ordered := commonmark.node_get_list_type(node) == .Ordered
	start := 1
	if ordered {
		s := int(commonmark.node_get_list_start(node))
		if s > 0 {
			start = s
		}
	}
	out: strings.Builder
	strings.builder_init_none(&out, ctx.a)
	first_item := true
	item := commonmark.node_first_child(node)
	index := 0
	for item != nil {
		marker := "• "
		if ordered {
			marker = fmt.aprintf("{}. ", start + index, allocator = ctx.a)
		} else {
			first_block := commonmark.node_first_child(item)
			if first_block != nil && first_block.type == .Paragraph {
				first_inline := commonmark.node_first_child(first_block)
				if first_inline != nil && first_inline.type == .Text {
					lit := cstr_string(commonmark.node_get_literal(first_inline), ctx.a)
					if len(lit) >= 4 && lit[0] == '[' && (lit[1] == ' ' || lit[1] == 'x' || lit[1] == 'X') && lit[2] == ']' && lit[3] == ' ' {
						if lit[1] == ' ' {
							marker = "☐ "
						} else {
							marker = "☑ "
						}
						rest := strings.clone(lit[4:], ctx.a)
						cs := strings.clone_to_cstring(rest, ctx.a)
						_ = commonmark.node_set_literal(first_inline, cs)
					}
				}
			}
		}
		marker_w := visible_width(marker)
		child_ctx := ctx^
		child_ctx.width = max(1, ctx.width - marker_w)
		content := md_render_blocks(&child_ctx, item)
		prefixed := prefix_lines_styled(ctx.a, ctx.th, content, .border, "", marker, marker_w)
		if len(prefixed) > 0 {
			if !first_item {
				strings.write_byte(&out, '\n')
			}
			strings.write_string(&out, prefixed)
			first_item = false
		}
		index += 1
		item = commonmark.node_next(item)
	}
	return strings.to_string(out)
}

render_cmark_chunk :: proc(a: runtime.Allocator, th: Theme, text: string, width: int, wrap: bool) -> string {
	if len(strings.trim_space(text)) == 0 {
		return ""
	}
	root := commonmark.parse_document_from_string(text, {})
	if root == nil {
		return strings.clone(text, a)
	}
	defer commonmark.node_free(root)
	ctx := Md_Ctx{a = a, th = th, width = max(1, width), wrap = wrap}
	return md_render_blocks(&ctx, root)
}

// --- GFM 管道表格扩展（CommonMark 核心不包含表格） ---

Cells :: struct {
	items: [MAX_TABLE_COLS]string,
	len:   int,
}

cells_add :: proc(c: ^Cells, cell: string) -> bool {
	if c.len == len(c.items) {
		return false
	}
	c.items[c.len] = strings.trim(cell, " \t")
	c.len += 1
	return true
}

cells_parse :: proc(raw: string) -> (cells: Cells, ok: bool) {
	if len(raw) > MAX_TABLE_LINE_BYTES {
		return cells, false
	}
	line := strings.trim(raw, " \t\r")
	start := 0
	escaped := false
	saw_pipe := false
	for i in 0 ..< len(line) {
		byte := line[i]
		if byte == '\\' {
			escaped = !escaped
			continue
		}
		if byte == '|' && !escaped {
			saw_pipe = true
			if i != 0 && !cells_add(&cells, line[start:i]) {
				return cells, false
			}
			start = i + 1
		}
		escaped = false
	}
	if start < len(line) && !cells_add(&cells, line[start:]) {
		return cells, false
	}
	return cells, saw_pipe && cells.len > 0
}

Table :: struct {
	widths:     [MAX_TABLE_COLS]int,
	alignments: [MAX_TABLE_COLS]Align,
	len:        int,
	fits:       bool,
}

table_alignment :: proc(cell: string) -> (align: Align, ok: bool) {
	if len(cell) == 0 || cell == ":" {
		return .left, false
	}
	left := cell[0] == ':'
	right := cell[len(cell) - 1] == ':'
	start := left ? 1 : 0
	end := len(cell) - (right ? 1 : 0)
	if start >= end {
		return .left, false
	}
	for c in transmute([]u8)cell[start:end] {
		if c != '-' {
			return .left, false
		}
	}
	if left && right {
		return .center, true
	}
	if right {
		return .right, true
	}
	return .left, true
}

table_display_width :: proc(t: Table) -> int {
	width := 3 * t.len + 1
	for i in 0 ..< t.len {
		width += t.widths[i]
	}
	return width
}

table_border :: proc(t: Table, out: ^strings.Builder, th: Theme, glyphs: [3]string) {
	theme_open(out, th, .border)
	strings.write_string(out, glyphs[0])
	for i in 0 ..< t.len {
		repeat_rule(out, t.widths[i] + 2)
		if i + 1 == t.len {
			strings.write_string(out, glyphs[2])
		} else {
			strings.write_string(out, glyphs[1])
		}
	}
	theme_close(out, th)
}

table_row :: proc(t: Table, out: ^strings.Builder, th: Theme, cells: Cells, header: bool, a: runtime.Allocator) {
	wrapped: [MAX_TABLE_COLS]string
	offsets: [MAX_TABLE_COLS]int
	for i in 0 ..< t.len {
		cell := i < cells.len ? cells.items[i] : ""
		styled := md_render_inline_only(a, th, cell, inline_none())
		wrapped[i] = wrap_ansi_alloc(styled, t.widths[i], a)
		offsets[i] = 0
	}
	more := true
	for more {
		more = false
		theme_paint(out, th, .border, "│")
		for i in 0 ..< t.len {
			part := ""
			if offsets[i] <= len(wrapped[i]) {
				rest := wrapped[i][offsets[i]:]
				if nl := strings.index_byte(rest, '\n'); nl >= 0 {
					part = rest[:nl]
					offsets[i] += nl + 1
					more = true
				} else {
					part = rest
					offsets[i] = len(wrapped[i]) + 1
				}
			}
			pad := t.widths[i] - visible_width(part)
			left := 0
			switch t.alignments[i] {
			case .left:
				left = 0
			case .center:
				left = pad / 2
			case .right:
				left = pad
			}
			for _ in 0 ..< left + 1 {
				strings.write_byte(out, ' ')
			}
			if header && strings.index_byte(part, 0x1b) < 0 {
				theme_paint(out, th, .md_table_header, part)
			} else {
				strings.write_string(out, part)
			}
			for _ in 0 ..< pad - left + 1 {
				strings.write_byte(out, ' ')
			}
			theme_paint(out, th, .border, "│")
		}
		if more {
			strings.write_byte(out, '\n')
		}
	}
}

table_init_with_body :: proc(a: runtime.Allocator, header, separator: Cells, body_rows: []Cells, width: int) -> (table: Table, ok: bool) {
	if header.len != separator.len {
		return table, false
	}
	table.len = header.len
	table.fits = width >= 5 * header.len + 1
	header_widths: [MAX_TABLE_COLS]int
	preferred: [MAX_TABLE_COLS]int
	for i in 0 ..< MAX_TABLE_COLS {
		header_widths[i] = 2
		preferred[i] = 2
	}
	for i in 0 ..< table.len {
		align, align_ok := table_alignment(separator.items[i])
		if !align_ok {
			return table, false
		}
		table.alignments[i] = align
		if table.fits {
			label := md_render_inline_only(a, theme_init(.none), header.items[i], inline_none())
			w := max(2, visible_width(label))
			header_widths[i] = w
			preferred[i] = w
		}
	}
	if !table.fits {
		return table, true
	}
	for row_cells in body_rows {
		for i in 0 ..< table.len {
			raw_cell := i < row_cells.len ? row_cells.items[i] : ""
			label := md_render_inline_only(a, theme_init(.none), raw_cell, inline_none())
			w := max(2, visible_width(label))
			if w > preferred[i] {
				preferred[i] = min(w, width)
			}
		}
	}
	room := width - (5 * table.len + 1)
	for i in 0 ..< table.len {
		table.widths[i] = 2
	}
	for room > 0 {
		grew := false
		for i in 0 ..< table.len {
			floor_want := min(preferred[i], max(header_widths[i], 12))
			if table.widths[i] >= floor_want {
				continue
			}
			table.widths[i] += 1
			room -= 1
			grew = true
			if room == 0 {
				break
			}
		}
		if !grew {
			break
		}
	}
	if room > 0 {
		total_deficit := 0
		for i in 0 ..< table.len {
			if preferred[i] > table.widths[i] {
				total_deficit += preferred[i] - table.widths[i]
			}
		}
		if total_deficit > 0 {
			budget := min(room, total_deficit)
			used := 0
			for i in 0 ..< table.len {
				deficit := preferred[i] - table.widths[i]
				if deficit <= 0 {
					continue
				}
				share := min(deficit, (budget * deficit) / total_deficit)
				table.widths[i] += share
				used += share
			}
			room -= used
			for room > 0 {
				grew := false
				for i in 0 ..< table.len {
					if table.widths[i] >= preferred[i] {
						continue
					}
					table.widths[i] += 1
					room -= 1
					grew = true
					if room == 0 {
						break
					}
				}
				if !grew {
					break
				}
			}
		}
	}
	for i in 0 ..< table.len {
		table.widths[i] += room / table.len
		if i < room % table.len {
			table.widths[i] += 1
		}
	}
	return table, true
}

md_is_pipe_table_candidate :: proc(line: string) -> bool {
	trimmed := strings.trim_left(line, " \t")
	if len(trimmed) == 0 {
		return false
	}
	_, ok := cells_parse(line)
	return ok
}

md_is_pipe_table_separator :: proc(header_line, sep_line: string) -> bool {
	h, h_ok := cells_parse(header_line)
	s, s_ok := cells_parse(sep_line)
	if !h_ok || !s_ok || h.len != s.len || h.len == 0 {
		return false
	}
	for i in 0 ..< s.len {
		if _, ok := table_alignment(s.items[i]); !ok {
			return false
		}
	}
	return true
}

md_render_table_alloc :: proc(a: runtime.Allocator, th: Theme, raw_source: string, cols: int) -> string {
	width := min(max(1, cols), MAX_BLOCK_WIDTH)
	lines := make([dynamic]string, 0, 8, a)
	pos := 0
	for {
		line, ok := next_line(raw_source, &pos)
		if !ok {
			break
		}
		append(&lines, strings.trim_right(line, "\r"))
	}
	if len(lines) >= 2 {
		header_cells, header_ok := cells_parse(lines[0])
		sep_cells, sep_ok := cells_parse(lines[1])
		if header_ok && sep_ok {
			body_cells := make([dynamic]Cells, 0, len(lines), a)
			all_valid := true
			for row_line in lines[2:] {
				c, c_ok := cells_parse(row_line)
				if !c_ok {
					all_valid = false
					break
				}
				append(&body_cells, c)
			}
			if all_valid {
				if tbl, tbl_ok := table_init_with_body(a, header_cells, sep_cells, body_cells[:], width); tbl_ok && tbl.fits {
					out: strings.Builder
					strings.builder_init_none(&out, a)
					table_border(tbl, &out, th, [3]string{"┌", "┬", "┐"})
					strings.write_byte(&out, '\n')
					table_row(tbl, &out, th, header_cells, true, a)
					strings.write_byte(&out, '\n')
					table_border(tbl, &out, th, [3]string{"├", "┼", "┤"})
					for cells in body_cells {
						strings.write_byte(&out, '\n')
						table_row(tbl, &out, th, cells, false, a)
					}
					strings.write_byte(&out, '\n')
					table_border(tbl, &out, th, [3]string{"└", "┴", "┘"})
					return strings.to_string(out)
				}
			}
		}
	}
	return render_cmark_chunk(a, th, raw_source, width, true)
}

// 把 Markdown 源码渲染成终端样式文本，返回一整段字符串（行之间用 \n 分隔）。
// wrap_prose 为真时按 width 折行；为假时普通段落保留给全屏绘制阶段按当前宽度折行。
markdown_render_alloc :: proc(allocator: runtime.Allocator, th: Theme, text: string, width_raw: int, wrap_prose: bool) -> string {
	width := min(max(1, width_raw), MAX_BLOCK_WIDTH)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	lines := make([dynamic]string, 0, 16, a)
	pos := 0
	for pos < len(text) {
		line, ok := next_line_allow_empty(text, &pos)
		if !ok {
			break
		}
		append(&lines, strings.trim_right(line, "\r"))
	}

	out: strings.Builder
	strings.builder_init_none(&out, allocator)
	have_piece := false

	append_piece :: proc(out: ^strings.Builder, piece: string, have_piece: ^bool) {
		if len(piece) == 0 {
			return
		}
		if have_piece^ {
			strings.write_string(out, "\n\n")
		}
		strings.write_string(out, piece)
		have_piece^ = true
	}

	i := 0
	chunk_start := 0
	for i < len(lines) {
		is_table := i + 1 < len(lines) && md_is_pipe_table_candidate(lines[i]) && md_is_pipe_table_separator(lines[i], lines[i+1])
		if !is_table {
			i += 1
			continue
		}
		// 先渲染表格之前的普通 Markdown。
		if i > chunk_start {
			chunk := strings.join(lines[chunk_start:i], "\n", a)
			rendered := render_cmark_chunk(a, th, chunk, width, wrap_prose)
			append_piece(&out, rendered, &have_piece)
		}
		j := i + 2
		for j < len(lines) && len(lines[j]) > 0 && md_is_pipe_table_candidate(lines[j]) {
			j += 1
		}
		table_src := strings.join(lines[i:j], "\n", a)
		rendered_table := md_render_table_alloc(a, th, table_src, width)
		append_piece(&out, rendered_table, &have_piece)
		i = j
		chunk_start = j
	}
	if chunk_start < len(lines) {
		chunk := strings.join(lines[chunk_start:], "\n", a)
		rendered := render_cmark_chunk(a, th, chunk, width, wrap_prose)
		append_piece(&out, rendered, &have_piece)
	}
	return strings.to_string(out)
}
