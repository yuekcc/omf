// Skills：查找、front matter 解析，以及 system prompt 里的 <available_skills> 块。
//
// 一个 skill 就是一个目录里的 SKILL.md，开头用 front matter 写 name: 和 description:（Agent Skills 格式）。
// 先找用户自己的，再找项目的，同名的后者覆盖前者。进上下文的只有名字、描述和路径：
// 文件在任务匹配时才读，所以一个很长的 skill 在用到之前不占上下文。
package omf

import "core:fmt"
import "core:os"
import "core:strings"

@(private)
SKILL_FILE_NAME :: "SKILL.md"
@(private)
SKILL_TEXT_LIMIT :: 8000
@(private)
DESCRIPTION_LIMIT :: 500

// SKILL_PROMPT_INTRO 是 <available_skills> 块的开场白。
@(private)
SKILL_PROMPT_INTRO :: `If a skill in <available_skills> applies to the current task, read its SKILL.md first with bash using the path in <location>. Then do the steps in the skill. If more than one skill applies, select the most accurate one. If no skill applies, do not read a skill. The skill can give a relative path. Make an absolute path from the directory of that SKILL.md before you use it.

The user can also start a skill with /skill:<skill_name>. If <skill_name> matches the name of a skill exactly, use that skill in the same way.`

// Skill 是清单里的一条：上下文里只放名字、描述和路径。
Skill :: struct {
	name:             string,
	description:      string,
	path:             string,
	model_invocation: bool,
}

// parse_header 读 SKILL.md 开头两条 --- 之间的 `key: value`，并报告头部是否完整。
// 值可以带引号，也可以写在 `>` 或 `|` 后面的缩进行里；只认这几行，别的 YAML 不读。
// 没看到闭合的 ---（比如被扫描上限截断）时返回 false，调用方不能相信缺失的字段。
@(private)
parse_header :: proc(text: string) -> (map[string]string, bool) {
	out := make(map[string]string, 4)
	lines := strings.split_lines(text)
	if len(lines) == 0 || strings.trim_space(lines[0]) != "---" {
		return out, true
	}
	key := ""
	for index in 1 ..< len(lines) {
		line := lines[index]
		if strings.trim_space(line) == "---" {
			return out, true
		}
		if key != "" && len(line) > 0 && (line[0] == ' ' || line[0] == CH_TAB) {
			// 缩进行是上一行的续行。
			out[key] = strings.trim_space(
				strings.concatenate({out[key], " ", strings.trim_space(line)}),
			)
			continue
		}
		colon := strings.index(line, ":")
		if colon < 0 {
			continue
		}
		name := strings.trim_space(line[:colon])
		if name == "" || strings.has_prefix(name, "#") {
			continue
		}
		value := strings.trim_space(line[colon + 1:])
		key = name
		if value == ">" || value == "|" || value == ">-" || value == "|-" {
			out[key] = ""
		} else if len(value) >= 2 && (value[0] == '"' || value[0] == 39) && value[len(value) - 1] == value[0] {
			out[key] = value[1:len(value) - 1]
		} else {
			out[key] = value
		}
	}
	return out, false
}

// front_matter 只取头部字段。
@(private)
front_matter :: proc(text: string) -> map[string]string {
	meta, _ := parse_header(text)
	return meta
}

// collapse_spaces 把连续空白压成一个空格。
@(private)
collapse_spaces :: proc(text: string) -> string {
	builder := strings.builder_make_len_cap(0, len(text))
	pending_space := false
	for r in text {
		if r == ' ' || r == '\t' || r == '\n' || r == '\r' {
			pending_space = true
			continue
		}
		if pending_space && strings.builder_len(builder) > 0 {
			strings.write_byte(&builder, ' ')
		}
		pending_space = false
		strings.write_rune(&builder, r)
	}
	return strings.to_string(builder)
}

// model_invocation_allowed 读 disable-model-invocation：设成 true/yes/1 的 skill
// 仍然能由人用 /skill:名称 调用，但不进模型的上下文。
@(private)
model_invocation_allowed :: proc(value: string) -> bool {
	lower := strings.to_lower(value, context.temp_allocator)
	return lower != "true" && lower != "yes" && lower != "1"
}

// skill_dirs 是找 skill 的目录，按优先级排列（靠后的同名 skill 覆盖靠前的）：
// 共用的 ~/.agents/skills（只在默认 profile 下）、本框架自己的 $OMF_HOME/skills，
// 然后仓库的和 cwd 的。用户主目录本身不作为项目目录。
@(private)
shared_skills_dir :: proc(managed_home: string) -> (string, bool) {
	home, ok := user_home()
	if !ok {
		return "", false
	}
	// 自定义的 OMF_HOME 是隔离的 profile，不读共享目录。
	if !equal_path(absolute_path(managed_home), absolute_path(join_path(home, HOME_DIR_NAME))) {
		return "", false
	}
	return join_path(home, ".agents", "skills"), true
}

skill_dirs :: proc(cwd: string) -> []string {
	managed := session_home()
	dirs := make([dynamic]string, 0, 6)
	if shared, ok := shared_skills_dir(managed); ok {
		append(&dirs, shared)
	}
	append(&dirs, join_path(managed, "skills"))
	home, has_home := user_home()
	bases := make([dynamic]string, 0, 2)
	if root, ok := git_root(cwd); ok {
		append(&bases, root)
	} else {
		append(&bases, absolute_path(cwd))
	}
	if resolved := absolute_path(cwd); !path_in_list(bases[:], resolved) {
		append(&bases, resolved)
	}
	for base in bases {
		if has_home && equal_path(absolute_path(base), absolute_path(home)) {
			continue
		}
		append(&dirs, join_path(base, ".agents", "skills"))
		append(&dirs, join_path(base, HOME_DIR_NAME, "skills"))
	}
	return dirs[:]
}

// path_in_list 报告列表里有没有这个路径。
@(private)
path_in_list :: proc(paths: []string, path: string) -> bool {
	for candidate in paths {
		if equal_path(candidate, path) {
			return true
		}
	}
	return false
}

// read_skill 读一个 SKILL.md 目录项；不是合法的 skill 时返回 false。
@(private)
read_skill :: proc(root: string, entry_name: string) -> (Skill, bool) {
	path := join_path(root, entry_name, SKILL_FILE_NAME)
	text, ok := read_text(path)
	if !ok {
		return {}, false
	}
	if len(text) > SKILL_TEXT_LIMIT {
		text = text[:utf8_cut_end(text, SKILL_TEXT_LIMIT)]
	}
	meta, complete := parse_header(text)
	name := meta["name"]
	if name == "" {
		name = entry_name
	}
	description := collapse_spaces(meta["description"])
	if len(description) > DESCRIPTION_LIMIT {
		description = description[:utf8_cut_end(description, DESCRIPTION_LIMIT)]
	}
	return Skill {
			name = name,
			description = description,
			path = path,
			// 头部不完整时不能相信 disable-model-invocation 没写，按不允许模型调用处理。
			model_invocation = complete && model_invocation_allowed(meta["disable-model-invocation"]),
		},
		true
}

// skills_list 列出找到的 skill：一个名字一条，后出现的目录覆盖先出现的。
skills_list :: proc(cwd: string) -> []Skill {
	found := make(map[string]Skill, 8)
	order := make([dynamic]string, 0, 8)
	for root in skill_dirs(cwd) {
		if !os.is_directory(root) {
			continue
		}
		entries, read_error := os.read_directory_by_path(root, -1, context.allocator)
		if read_error != nil {
			warn("[omf] cannot read skills in", root)
			continue
		}
		for entry in entries {
			if entry.type != .Directory {
				continue
			}
			skill, ok := read_skill(root, entry.name)
			if !ok {
				continue
			}
			if _, already := found[skill.name]; !already {
				append(&order, skill.name)
			}
			found[skill.name] = skill
		}
	}
	skills := make([]Skill, len(order))
	for name, index in order {
		skills[index] = found[name]
	}
	return skills
}

// skills_prompt_block 是 `## Available skills` 节的内容：开场白加 <available_skills> 块。
// 没有可告知的 skill 时返回空串，这一节就不出现。
@(private)
skills_prompt_block :: proc(cwd: string) -> string {
	b := strings.builder_make()
	wrote_any := false
	for skill in skills_list(cwd) {
		if !skill.model_invocation {
			continue
		}
		if !wrote_any {
			strings.write_string(&b, SKILL_PROMPT_INTRO)
			strings.write_string(&b, "\n\n<available_skills>\n")
			wrote_any = true
		}
		strings.write_string(&b, "  <skill>\n")
		fmt.sbprintf(&b, "    <name>%s</name>\n", escape_xml(skill.name))
		fmt.sbprintf(&b, "    <description>%s</description>\n", escape_xml(skill.description))
		fmt.sbprintf(&b, "    <location>%s</location>\n", escape_xml(display_path(skill.path)))
		strings.write_string(&b, "  </skill>\n")
	}
	if !wrote_any {
		return ""
	}
	strings.write_string(&b, "</available_skills>")
	return strings.to_string(b)
}

// SKILL_PREFIX 是人类调用 skill 时的前缀：/skill:名称。
SKILL_PREFIX :: "/skill:"

// expand 把 `/skill:名称 参数` 变成"读这个 skill 的文件并照做"；不是 skill 时返回 false。
expand_skill :: proc(cwd: string, text: string) -> (string, bool) {
	space := strings.index(text, " ")
	name := text
	rest := ""
	if space >= 0 {
		name = text[:space]
		rest = text[space + 1:]
	}
	if !strings.has_prefix(name, SKILL_PREFIX) {
		return "", false
	}
	skill_name := name[len(SKILL_PREFIX):]
	if len(skill_name) == 0 {
		return "", false
	}
	for skill in skills_list(cwd) {
		if strings.equal_fold(skill_name, skill.name) {
			return fmt.aprintf(
				"Use the `{}` skill: read {} first and follow it.\n\n{}",
				skill.name,
				skill.path,
				strings.trim_space(rest),
			), true
		}
	}
	return "", false
}
