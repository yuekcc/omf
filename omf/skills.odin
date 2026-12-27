// Skills，以及一个会话开场时收到的那段环境与指示。
//
// 一个 skill 就是一个目录里的 SKILL.md，开头用 front matter 写 name: 和 description:（Agent Skills 格式）。
// 先找用户自己的，再找项目的，同名的后者覆盖前者。进上下文的只有名字、描述和路径：
// 文件在任务匹配时才读，所以一个很长的 skill 在用到之前不占上下文。
package omf

import "core:fmt"
import "core:os"
import "core:path/filepath"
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

// git_root 从 cwd 向上找仓库根（有 .git 的那一级，worktree 的 .git 文件也算）。
@(private)
git_root :: proc(cwd: string) -> (string, bool) {
	dir := absolute_path(cwd)
	for {
		if os.exists(join_path(dir, ".git")) {
			return dir, true
		}
		parent := filepath.dir(dir)
		if equal_path(parent, dir) {
			break
		}
		dir = parent
	}
	return "", false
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

// parent_dir 返回上一级目录；已经在根上时返回空串。
@(private)
parent_dir :: proc(path: string) -> string {
	parent := filepath.dir(path)
	if equal_path(parent, path) {
		return ""
	}
	return parent
}

// project_files 是仓库根到 cwd 之间各目录的 AGENTS.md，从外往里。
@(private)
project_files :: proc(cwd: string) -> []string {
	resolved := absolute_path(cwd)
	root := resolved
	if git_root_value, ok := git_root(cwd); ok {
		root = git_root_value
	}
	// 先收集 cwd 到 root 之间的目录（含 root），再从外往里走。
	dirs := make([dynamic]string, 0, 4)
	append(&dirs, resolved)
	dir := resolved
	for !equal_path(dir, root) {
		parent := parent_dir(dir)
		if parent == "" {
			break
		}
		append(&dirs, parent)
		dir = parent
	}
	found := make([dynamic]string, 0, 4)
	for index := len(dirs) - 1; index >= 0; index -= 1 {
		candidate := join_path(dirs[index], "AGENTS.md")
		if os.is_file(candidate) {
			append(&found, candidate)
		}
	}
	return found[:]
}

// platform_name 是提示词 `## Environment` 里的 OS 名。
@(private)
platform_name :: proc() -> string {
	when ODIN_OS == .Windows {
		return "Windows"
	} else when ODIN_OS == .Darwin {
		return "macOS"
	} else when ODIN_OS == .Linux {
		return "Linux"
	} else {
		return "unknown"
	}
}

// environment_section 是 system prompt 里的 `## Environment` 节。
@(private)
environment_section :: proc(cwd: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "## Environment\n\n")
	fmt.sbprintf(&b, "- OS: {}\n", platform_name())
	fmt.sbprintf(&b, "- cwd: {}\n", display_path(absolute_path(cwd)))
	fmt.sbprintf(&b, "- current time: {}\n", local_stamp("%Y-%m-%d %H:%M:%S", now_unix()))
	repository := "no"
	if _, ok := git_root(cwd); ok {
		repository = "yes"
	}
	fmt.sbprintf(&b, "- git repository: {}\n", repository)
	return strings.to_string(b)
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

// global_memory_path 是人共享的全局 AGENTS.md：~/.agents/AGENTS.md。
@(private)
global_memory_path :: proc() -> string {
	home, ok := user_home()
	if !ok {
		return ""
	}
	return join_path(home, ".agents", "AGENTS.md")
}

// prompt_sections 是拼在 system prompt 末尾的各节，顺序如下：
// 环境、可用技能、全局记忆、项目记忆。没有内容的节不出现。load_context 为 false 时不拼记忆。
@(private)
prompt_sections :: proc(cwd: string, load_context: bool) -> []string {
	sections := make([dynamic]string, 0, 8)
	append(&sections, environment_section(cwd))
	if block := skills_prompt_block(cwd); block != "" {
		append(&sections, fmt.aprintf("## Available skills\n\n{}\n", block))
	}
	if !load_context {
		return sections[:]
	}
	if path := global_memory_path(); path != "" {
		if text, ok := read_text(path); ok {
			append(
				&sections,
				fmt.aprintf(
					"## Global memory (AGENTS.md)\n\n<append_context path=\"{}\">\n{}\n</append_context>\n",
					escape_xml(display_path(path)),
					text,
				),
			)
		}
	}
	for path in project_files(cwd) {
		if text, ok := read_text(path); ok {
			append(
				&sections,
				fmt.aprintf(
					"## Project memory ({})\n\n<append_context path=\"{}\">\n{}\n</append_context>\n",
					display_path(path),
					escape_xml(display_path(path)),
					text,
				),
			)
		}
	}
	return sections[:]
}

// build_system_prompt 拼出完整的 system prompt：prompt.md 正文加 `## Tools`，再加各个分节，
// 各节之间空一行。
@(private)
build_system_prompt :: proc(base, cwd: string, load_context: bool) -> string {
	b := strings.builder_make()
	strings.write_string(&b, base)
	if !strings.has_suffix(base, "\n") {
		strings.write_byte(&b, '\n')
	}
	strings.write_string(&b, "\n## Tools\n")
	strings.write_string(&b, tool_prompt_section())
	strings.write_string(&b, "\n")
	for section in prompt_sections(cwd, load_context) {
		if len(section) == 0 {
			continue
		}
		strings.write_byte(&b, '\n')
		strings.write_string(&b, section)
		if !strings.has_suffix(section, "\n") {
			strings.write_byte(&b, '\n')
		}
	}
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
