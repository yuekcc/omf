// 终端颜色能力检测与语义配色。
// 遵循 NO_COLOR、TERM=dumb、COLORTERM 和 Windows Terminal / VS Code 的环境提示。
package tui

import "core:os"
import "core:strings"

Color_Mode :: enum {
	none,
	ansi16,
	ansi256,
	truecolor,
}

Preset :: enum {
	default,
	amber,
	nord,
	catppuccin,
}

Rgb :: struct {
	r, g, b: u8,
}

Role :: enum {
	accent,
	muted,
	border,
	user_badge,
	user_panel,
	thinking,
	tool_input,
	tool_output,
	tool_panel,
	tool_hint,
	tool_header,
	warn,
	tool_ok,
	tool_err,
	diff_add,
	diff_del,
	diff_add_tinted,
	diff_del_tinted,
	diff_add_emph,
	diff_del_emph,
	diff_hunk,
	md_heading,
	md_code,
	md_quote,
	md_italic,
	md_strike,
	md_link,
	md_fence,
	md_table_header,
	syn_keyword,
	syn_string,
	syn_comment,
	syn_number,
	syn_type,
	badge_secure,
	selection,
	selection_row,
	panel_title,
	panel_key,
	panel_value,
	bold_only,
}

Color_Spec :: struct {
	ansi16_fg:      u8,
	ansi16_bg:      u8,
	ansi256:        u8,
	rgb:            Rgb,
	bg_ansi256:     i32,
	bg_rgb:         Rgb,
	has_bg_rgb:     bool,
	background:     bool,
	bold:           bool,
	dim:            bool,
	italic:         bool,
	underline:      bool,
	strikethrough:  bool,
	reverse:        bool,
}

THEME_ACCENT :: Color_Spec{ansi16_fg = 36, ansi256 = 81, rgb = {103, 212, 242}, bg_ansi256 = -1}
THEME_MUTED :: Color_Spec{ansi16_fg = 90, ansi256 = 245, rgb = {148, 154, 166}, bg_ansi256 = -1, dim = true}
THEME_BORDER :: Color_Spec{ansi16_fg = 90, ansi256 = 240, rgb = {88, 96, 110}, bg_ansi256 = -1, dim = true}
THEME_USER_BADGE :: Color_Spec{ansi16_fg = 36, ansi256 = 117, rgb = {132, 204, 248}, bg_ansi256 = -1, bold = true}
THEME_USER_PANEL :: Color_Spec{ansi16_fg = 39, ansi16_bg = 44, ansi256 = 24, rgb = {25, 43, 61}, bg_ansi256 = -1, background = true}
THEME_THINKING :: Color_Spec{ansi16_fg = 90, ansi256 = 246, rgb = {156, 163, 175}, bg_ansi256 = -1, dim = true, italic = true}
THEME_TOOL_INPUT :: Color_Spec{ansi16_fg = 36, ansi256 = 81, rgb = {103, 212, 242}, bg_ansi256 = -1, bold = true}
THEME_TOOL_OUTPUT :: Color_Spec{ansi16_fg = 32, ansi256 = 114, rgb = {152, 195, 121}, bg_ansi256 = -1, bold = true}
THEME_TOOL_PANEL :: Color_Spec{ansi16_fg = 39, ansi16_bg = 100, ansi256 = 236, rgb = {40, 43, 50}, bg_ansi256 = -1, background = true}
THEME_TOOL_HINT :: Color_Spec{ansi16_fg = 37, ansi256 = 250, rgb = {180, 185, 194}, bg_ansi256 = -1}
THEME_TOOL_HEADER :: Color_Spec{ansi16_fg = 33, ansi256 = 180, rgb = {229, 192, 123}, bg_ansi256 = -1, bold = true}
THEME_WARN :: Color_Spec{ansi16_fg = 33, ansi256 = 214, rgb = {229, 192, 123}, bg_ansi256 = -1}
THEME_TOOL_OK :: Color_Spec{ansi16_fg = 32, ansi256 = 114, rgb = {152, 195, 121}, bg_ansi256 = -1}
THEME_TOOL_ERR :: Color_Spec{ansi16_fg = 31, ansi256 = 203, rgb = {224, 108, 117}, bg_ansi256 = -1}
THEME_DIFF_ADD :: Color_Spec{ansi16_fg = 32, ansi256 = 114, rgb = {152, 195, 121}, bg_ansi256 = -1}
THEME_DIFF_DEL :: Color_Spec{ansi16_fg = 31, ansi256 = 203, rgb = {224, 108, 117}, bg_ansi256 = -1}
THEME_DIFF_ADD_TINTED :: Color_Spec{ansi16_fg = 32, ansi256 = 114, rgb = {166, 218, 149}, bg_ansi256 = 22, bg_rgb = {20, 40, 29}, has_bg_rgb = true}
THEME_DIFF_DEL_TINTED :: Color_Spec{ansi16_fg = 31, ansi256 = 203, rgb = {238, 135, 143}, bg_ansi256 = 52, bg_rgb = {48, 22, 28}, has_bg_rgb = true}
THEME_DIFF_ADD_EMPH :: Color_Spec{ansi16_fg = 32, ansi256 = 157, rgb = {212, 250, 199}, bg_ansi256 = 28, bg_rgb = {37, 84, 54}, has_bg_rgb = true, bold = true}
THEME_DIFF_DEL_EMPH :: Color_Spec{ansi16_fg = 31, ansi256 = 217, rgb = {255, 198, 202}, bg_ansi256 = 88, bg_rgb = {92, 35, 45}, has_bg_rgb = true, bold = true}
THEME_DIFF_HUNK :: Color_Spec{ansi16_fg = 36, ansi256 = 75, rgb = {97, 175, 239}, bg_ansi256 = -1}
THEME_MD_HEADING :: Color_Spec{ansi16_fg = 36, ansi256 = 81, rgb = {103, 212, 242}, bg_ansi256 = -1, bold = true}
THEME_MD_CODE :: Color_Spec{ansi16_fg = 33, ansi256 = 180, rgb = {229, 192, 123}, bg_ansi256 = -1}
THEME_MD_QUOTE :: Color_Spec{ansi16_fg = 90, ansi256 = 245, rgb = {148, 154, 166}, bg_ansi256 = -1, italic = true}
THEME_MD_ITALIC :: Color_Spec{ansi16_fg = 39, ansi256 = 252, rgb = {220, 223, 228}, bg_ansi256 = -1, italic = true}
THEME_MD_STRIKE :: Color_Spec{ansi16_fg = 90, ansi256 = 245, rgb = {148, 154, 166}, bg_ansi256 = -1, dim = true, strikethrough = true}
THEME_MD_LINK :: Color_Spec{ansi16_fg = 36, ansi256 = 38, rgb = {0, 150, 175}, bg_ansi256 = -1, underline = true}
THEME_MD_FENCE :: Color_Spec{ansi16_fg = 90, ansi256 = 244, rgb = {132, 140, 154}, bg_ansi256 = -1, bold = true}
THEME_MD_TABLE_HEADER :: Color_Spec{ansi16_fg = 36, ansi256 = 81, rgb = {103, 212, 242}, bg_ansi256 = -1, bold = true}
THEME_SYN_KEYWORD :: Color_Spec{ansi16_fg = 35, ansi256 = 176, rgb = {198, 120, 221}, bg_ansi256 = -1}
THEME_SYN_STRING :: Color_Spec{ansi16_fg = 32, ansi256 = 114, rgb = {152, 195, 121}, bg_ansi256 = -1}
THEME_SYN_COMMENT :: Color_Spec{ansi16_fg = 90, ansi256 = 243, rgb = {127, 132, 142}, bg_ansi256 = -1, dim = true, italic = true}
THEME_SYN_NUMBER :: Color_Spec{ansi16_fg = 33, ansi256 = 173, rgb = {209, 154, 102}, bg_ansi256 = -1}
THEME_SYN_TYPE :: Color_Spec{ansi16_fg = 36, ansi256 = 180, rgb = {229, 192, 123}, bg_ansi256 = -1}
THEME_BADGE_SECURE :: Color_Spec{ansi16_fg = 32, ansi256 = 114, rgb = {152, 195, 121}, bg_ansi256 = -1, bold = true}
THEME_SELECTION :: Color_Spec{ansi16_fg = 39, ansi256 = 255, rgb = {255, 255, 255}, bg_ansi256 = -1, reverse = true}
THEME_SELECTION_ROW :: Color_Spec{ansi16_fg = 36, ansi256 = 81, rgb = {132, 224, 250}, bg_ansi256 = 24, bg_rgb = {24, 48, 68}, has_bg_rgb = true, bold = true}
THEME_PANEL_TITLE :: Color_Spec{ansi16_fg = 36, ansi256 = 81, rgb = {103, 212, 242}, bg_ansi256 = -1, bold = true}
THEME_PANEL_KEY :: Color_Spec{ansi16_fg = 90, ansi256 = 246, rgb = {156, 163, 175}, bg_ansi256 = -1}
THEME_PANEL_VALUE :: Color_Spec{ansi16_fg = 37, ansi256 = 253, rgb = {230, 233, 239}, bg_ansi256 = -1}
THEME_BOLD_ONLY :: Color_Spec{ansi16_fg = 39, ansi256 = 255, rgb = {255, 255, 255}, bg_ansi256 = -1, bold = true}

Theme :: struct {
	mode:   Color_Mode,
	preset: Preset,
}

theme_init :: proc(mode: Color_Mode) -> Theme {
	return Theme{mode = mode, preset = .default}
}

theme_spec_base :: proc(role: Role) -> Color_Spec {
	switch role {
	case .accent:           return THEME_ACCENT
	case .muted:            return THEME_MUTED
	case .border:           return THEME_BORDER
	case .user_badge:       return THEME_USER_BADGE
	case .user_panel:       return THEME_USER_PANEL
	case .thinking:         return THEME_THINKING
	case .tool_input:       return THEME_TOOL_INPUT
	case .tool_output:      return THEME_TOOL_OUTPUT
	case .tool_panel:       return THEME_TOOL_PANEL
	case .tool_hint:        return THEME_TOOL_HINT
	case .tool_header:      return THEME_TOOL_HEADER
	case .warn:             return THEME_WARN
	case .tool_ok:          return THEME_TOOL_OK
	case .tool_err:         return THEME_TOOL_ERR
	case .diff_add:         return THEME_DIFF_ADD
	case .diff_del:         return THEME_DIFF_DEL
	case .diff_add_tinted:  return THEME_DIFF_ADD_TINTED
	case .diff_del_tinted:  return THEME_DIFF_DEL_TINTED
	case .diff_add_emph:    return THEME_DIFF_ADD_EMPH
	case .diff_del_emph:    return THEME_DIFF_DEL_EMPH
	case .diff_hunk:        return THEME_DIFF_HUNK
	case .md_heading:       return THEME_MD_HEADING
	case .md_code:          return THEME_MD_CODE
	case .md_quote:         return THEME_MD_QUOTE
	case .md_italic:        return THEME_MD_ITALIC
	case .md_strike:        return THEME_MD_STRIKE
	case .md_link:          return THEME_MD_LINK
	case .md_fence:         return THEME_MD_FENCE
	case .md_table_header:  return THEME_MD_TABLE_HEADER
	case .syn_keyword:      return THEME_SYN_KEYWORD
	case .syn_string:       return THEME_SYN_STRING
	case .syn_comment:      return THEME_SYN_COMMENT
	case .syn_number:       return THEME_SYN_NUMBER
	case .syn_type:         return THEME_SYN_TYPE
	case .badge_secure:     return THEME_BADGE_SECURE
	case .selection:        return THEME_SELECTION
	case .selection_row:    return THEME_SELECTION_ROW
	case .panel_title:      return THEME_PANEL_TITLE
	case .panel_key:        return THEME_PANEL_KEY
	case .panel_value:      return THEME_PANEL_VALUE
	case .bold_only:        return THEME_BOLD_ONLY
	}
	return THEME_MUTED
}

theme_spec :: proc(theme: Theme, role: Role) -> Color_Spec {
	spec := theme_spec_base(role)
	if theme.mode == .ansi16 && role == .selection_row {
		spec.reverse = true
	}
	if theme.preset == .default {
		return spec
	}
	switch theme.preset {
	case .default:
	case .amber:
		#partial switch role {
		case .accent, .md_heading, .md_table_header, .tool_input, .panel_title:
			spec.ansi16_fg = 33
			spec.ansi256 = 214
			spec.rgb = {247, 164, 29}
		case .selection_row:
			spec.ansi16_fg = 33
			spec.ansi256 = 221
			spec.rgb = {255, 198, 92}
			spec.bg_ansi256 = 236
			spec.bg_rgb = {45, 35, 21}
			spec.has_bg_rgb = true
		case .user_badge:
			spec.ansi16_fg = 33
			spec.ansi256 = 221
			spec.rgb = {255, 194, 82}
		case .user_panel:
			spec.ansi256 = 235
			spec.rgb = {28, 26, 24}
		case .tool_panel:
			spec.ansi256 = 234
			spec.rgb = {24, 25, 30}
		case .border:
			spec.ansi256 = 239
			spec.rgb = {86, 82, 76}
		case:
		}
	case .nord:
		#partial switch role {
		case .accent, .md_heading, .md_table_header, .tool_input, .panel_title:
			spec.ansi16_fg = 36
			spec.ansi256 = 110
			spec.rgb = {136, 192, 208}
		case .selection_row:
			spec.ansi16_fg = 36
			spec.ansi256 = 117
			spec.rgb = {143, 188, 187}
			spec.bg_ansi256 = 237
			spec.bg_rgb = {46, 59, 78}
			spec.has_bg_rgb = true
		case .user_badge:
			spec.ansi256 = 111
			spec.rgb = {129, 161, 193}
		case .user_panel:
			spec.ansi256 = 236
			spec.rgb = {46, 52, 64}
		case .tool_panel:
			spec.ansi256 = 235
			spec.rgb = {39, 44, 54}
		case .border:
			spec.ansi256 = 60
			spec.rgb = {76, 86, 106}
		case:
		}
	case .catppuccin:
		#partial switch role {
		case .accent, .md_heading, .md_table_header, .tool_input, .panel_title:
			spec.ansi16_fg = 35
			spec.ansi256 = 183
			spec.rgb = {203, 166, 247}
		case .selection_row:
			spec.ansi16_fg = 35
			spec.ansi256 = 183
			spec.rgb = {203, 166, 247}
			spec.bg_ansi256 = 237
			spec.bg_rgb = {46, 39, 68}
			spec.has_bg_rgb = true
		case .user_badge:
			spec.ansi256 = 216
			spec.rgb = {250, 179, 135}
		case .user_panel:
			spec.ansi256 = 236
			spec.rgb = {39, 38, 56}
		case .tool_panel:
			spec.ansi256 = 235
			spec.rgb = {30, 30, 46}
		case .border:
			spec.ansi256 = 60
			spec.rgb = {88, 91, 112}
		case:
		}
	}
	return spec
}

theme_detect :: proc(supports_ansi: bool) -> Color_Mode {
	if !supports_ansi {
		return .none
	}
	if value := os.get_env("NO_COLOR", context.temp_allocator); len(value) > 0 {
		return .none
	}
	if term := os.get_env("TERM", context.temp_allocator); len(term) > 0 {
		if term == "dumb" {
			return .none
		}
		if strings.contains(term, "256color") {
			if ct := os.get_env("COLORTERM", context.temp_allocator); strings.contains(ct, "truecolor") || strings.contains(ct, "24bit") {
				return .truecolor
			}
			return .ansi256
		}
	}
	if ct := os.get_env("COLORTERM", context.temp_allocator); strings.contains(ct, "truecolor") || strings.contains(ct, "24bit") {
		return .truecolor
	}
	if wt := os.get_env("WT_SESSION", context.temp_allocator); len(wt) > 0 {
		return .truecolor
	}
	if tp := os.get_env("TERM_PROGRAM", context.temp_allocator); strings.equal_fold(tp, "vscode") {
		return .truecolor
	}
	return .ansi16
}

theme_open_spec :: proc(b: ^strings.Builder, theme: Theme, spec: Color_Spec) {
	if theme.mode == .none {
		return
	}
	strings.write_string(b, "\x1b[")
	first := true
	if spec.reverse {
		strings.write_byte(b, '7')
		first = false
	}
	if spec.bold {
		if !first { strings.write_byte(b, ';') }
		strings.write_byte(b, '1')
		first = false
	}
	if spec.dim {
		if !first { strings.write_byte(b, ';') }
		strings.write_byte(b, '2')
		first = false
	}
	if spec.italic {
		if !first { strings.write_byte(b, ';') }
		strings.write_byte(b, '3')
		first = false
	}
	if spec.underline {
		if !first { strings.write_byte(b, ';') }
		strings.write_byte(b, '4')
		first = false
	}
	if spec.strikethrough {
		if !first { strings.write_byte(b, ';') }
		strings.write_byte(b, '9')
		first = false
	}
	if spec.ansi16_fg != 39 {
		if !first { strings.write_byte(b, ';') }
		switch theme.mode {
		case .none:
		case .ansi16:
			strings.write_int(b, int(spec.ansi16_fg))
		case .ansi256:
			strings.write_string(b, "38;5;")
			strings.write_int(b, int(spec.ansi256))
		case .truecolor:
			strings.write_string(b, "38;2;")
			strings.write_int(b, int(spec.rgb.r))
			strings.write_byte(b, ';')
			strings.write_int(b, int(spec.rgb.g))
			strings.write_byte(b, ';')
			strings.write_int(b, int(spec.rgb.b))
		}
		first = false
	}
	if spec.background {
		if !first { strings.write_byte(b, ';') }
		switch theme.mode {
		case .none:
		case .ansi16:
			if spec.ansi16_bg < 10 {
				strings.write_int(b, int(spec.ansi16_bg) + 40)
			} else {
				strings.write_int(b, int(spec.ansi16_bg))
			}
		case .ansi256:
			strings.write_string(b, "48;5;")
			strings.write_int(b, int(spec.ansi256))
		case .truecolor:
			strings.write_string(b, "48;2;")
			strings.write_int(b, int(spec.rgb.r))
			strings.write_byte(b, ';')
			strings.write_int(b, int(spec.rgb.g))
			strings.write_byte(b, ';')
			strings.write_int(b, int(spec.rgb.b))
		}
		first = false
	} else if theme.mode == .truecolor && spec.has_bg_rgb {
		if !first { strings.write_byte(b, ';') }
		strings.write_string(b, "48;2;")
		strings.write_int(b, int(spec.bg_rgb.r))
		strings.write_byte(b, ';')
		strings.write_int(b, int(spec.bg_rgb.g))
		strings.write_byte(b, ';')
		strings.write_int(b, int(spec.bg_rgb.b))
		first = false
	} else if theme.mode == .ansi256 && spec.bg_ansi256 >= 0 {
		if !first { strings.write_byte(b, ';') }
		strings.write_string(b, "48;5;")
		strings.write_int(b, int(spec.bg_ansi256))
		first = false
	}
	strings.write_byte(b, 'm')
}

theme_open :: proc(b: ^strings.Builder, theme: Theme, role: Role) {
	if theme.mode == .none {
		return
	}
	theme_open_spec(b, theme, theme_spec(theme, role))
}

theme_close :: proc(b: ^strings.Builder, theme: Theme) {
	if theme.mode == .none {
		return
	}
	strings.write_string(b, "\x1b[0m")
}

theme_paint :: proc(b: ^strings.Builder, theme: Theme, role: Role, text: string) {
	if len(text) == 0 {
		return
	}
	theme_open(b, theme, role)
	strings.write_string(b, text)
	theme_close(b, theme)
}

// 用具体的 ColorSpec 上色（diff 强调色等需要改 bold 字段的场景）。
theme_paint_spec :: proc(b: ^strings.Builder, theme: Theme, spec: Color_Spec, text: string) {
	if len(text) == 0 {
		return
	}
	if theme.mode == .none {
		strings.write_string(b, text)
		return
	}
	theme_open_spec(b, theme, spec)
	strings.write_string(b, text)
	theme_close(b, theme)
}
