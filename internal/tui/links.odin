// Markdown 链接标记与可点击范围的提取。
// 链接标签和地址都用 OSC 8 形式的私有标记包起来，绘制前去掉标记并记下列区间。
package tui

import "base:runtime"
import "core:strings"

LINK_MARKER_PREFIX :: "\x1b]8;omf;"
LINK_MARKER_SUFFIX :: "\x1b\\"
LINK_MARKER_CLOSE  :: "\x1b]8;omf;\x1b\\"
LINK_MAX_URL_BYTES :: 2000

Link_Span :: struct {
	start: int, // 0 起的显示列，含
	end:   int, // 不含
	url:   string,
}

// web_url_valid 判断地址是不是可以打开或复制的网页链接。
web_url_valid :: proc(url: string) -> bool {
	if len(url) == 0 || len(url) > LINK_MAX_URL_BYTES {
		return false
	}
	rest := ""
	if strings.has_prefix(url, "https://") {
		rest = url[len("https://"):]
	} else if strings.has_prefix(url, "http://") {
		rest = url[len("http://"):]
	} else {
		return false
	}
	if len(rest) == 0 {
		return false
	}
	for byte in transmute([]u8)url {
		if byte <= 0x20 || byte == 0x7f {
			return false
		}
	}
	return true
}

write_link_open :: proc(out: ^strings.Builder, url: string) {
	strings.write_string(out, LINK_MARKER_PREFIX)
	strings.write_string(out, url)
	strings.write_string(out, LINK_MARKER_SUFFIX)
}

write_link_close :: proc(out: ^strings.Builder) {
	strings.write_string(out, LINK_MARKER_CLOSE)
}

// parse_link_marker 认出自己写入的链接标记，返回地址和是开还是关。
parse_link_marker :: proc(seq: string) -> (url: string, is_marker: bool, is_open: bool) {
	if len(seq) < len(LINK_MARKER_PREFIX) + len(LINK_MARKER_SUFFIX) {
		return "", false, false
	}
	if !strings.has_prefix(seq, LINK_MARKER_PREFIX) || !strings.has_suffix(seq, LINK_MARKER_SUFFIX) {
		return "", false, false
	}
	url = seq[len(LINK_MARKER_PREFIX):len(seq) - len(LINK_MARKER_SUFFIX)]
	return url, true, len(url) > 0
}

// extract_row_links 去掉一行里的链接标记，按可见列记下每个链接的范围。
// carry 记住跨到下一行的链接地址；不是 Markdown 渲染的行只去标记，不产生可点的链接。
extract_row_links :: proc(
	text: string,
	carry: ^string,
	allow: bool,
	out_allocator: runtime.Allocator,
	span_allocator: runtime.Allocator,
	spans: ^[dynamic]Link_Span,
) -> (clean: string, first: int, count: int) {
	first = len(spans^)
	out: strings.Builder
	strings.builder_init_none(&out, out_allocator)
	cols := 0
	i := 0
	open_url := ""
	if allow {
		open_url = carry^
	}
	open_start := 0
	for i < len(text) {
		if text[i] == 0x1b {
			next := skip_escape_sequence(text, i)
			seq := text[i:next]
			if url, is_marker, is_open := parse_link_marker(seq); is_marker {
				if is_open {
					if allow {
						open_url = url
						open_start = cols
					}
				} else {
					if allow && len(open_url) > 0 && cols > open_start {
						append(spans, Link_Span{
							start = open_start,
							end   = cols,
							url   = strings.clone(open_url, span_allocator),
						})
					}
					open_url = ""
				}
				i = next
				continue
			}
			strings.write_string(&out, seq)
			i = next
			continue
		}
		if text[i] == '\r' {
			i += 1
			continue
		}
		if text[i] == '\t' {
			strings.write_byte(&out, text[i])
			cols += 4
			i += 1
			continue
		}
		step := decode_utf8_step(text[i:])
		if step.len == 0 {
			break
		}
		size := max(step.len, 1)
		if step.cp >= 0x20 && step.cp != 0x7f {
			cols += codepoint_width(step.cp)
		}
		strings.write_string(&out, text[i:i + size])
		i += size
	}
	if allow && len(open_url) > 0 && cols > open_start {
		append(spans, Link_Span{
			start = open_start,
			end   = cols,
			url   = strings.clone(open_url, span_allocator),
		})
	}
	if allow {
		carry^ = open_url
	} else {
		carry^ = ""
	}
	count = len(spans^) - first
	return strings.to_string(out), first, count
}

// link_url_at 返回这一行某一列（0 起）上的链接地址。
link_url_at :: proc(view: ^Conversation_View, row, col: int) -> (url: string, ok: bool) {
	if row <= 0 || row > len(view.hit_rows) {
		return "", false
	}
	hit, has_hit := view.hit_rows[row - 1].?
	if !has_hit || hit.link_count <= 0 {
		return "", false
	}
	end := min(hit.link_first + hit.link_count, len(view.link_spans))
	for index in hit.link_first ..< end {
		span := view.link_spans[index]
		if col >= span.start && col < span.end {
			return span.url, true
		}
	}
	return "", false
}

clear_link_spans :: proc(v: ^Conversation_View) {
	for span in v.link_spans {
		delete(span.url, v.allocator)
	}
	clear(&v.link_spans)
}
