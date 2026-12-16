// Skills，以及一个会话开场时收到的那段环境与指示。
//
// 一个 skill 就是一个目录里的 SKILL.md，开头用 front matter 写 name: 和 description:（Agent Skills 格式）。
// 先找用户自己的，再找项目的，同名的后者覆盖前者。进上下文的只有名字、描述和路径：
// 文件在任务匹配时才读，所以一个很长的 skill 在用到之前不占上下文。
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

PROJECT_FILES := [?]string{"AGENTS.md", "CLAUDE.md"}
SKILL_FILE_NAME :: "SKILL.md"
SKILL_TEXT_LIMIT :: 8000
DESCRIPTION_LIMIT :: 500

// SKILL_PROMPT_INTRO 是 <available_skills> 块的开场白，和 ap 的提示词一致（只把 read_file 改成 bash）。
SKILL_PROMPT_INTRO :: `If a skill in <available_skills> applies to the current task, read its SKILL.md first with bash using the path in <location>. Then do the steps in the skill. If more than one skill applies, select the most accurate one. If no skill applies, do not read a skill. The skill can give a relative path. Make an absolute path from the directory of that SKILL.md before you use it.

The user can also start a skill with /<skill_name>. If <skill_name> matches the name of a skill exactly, use that skill in the same way.`

// NO_SKILLS_NOTE 是 --skills 找不到 skill 时的那行说明。
NO_SKILLS_NOTE :: "No skills. A skill is a directory with a SKILL.md that opens with " +
	"`name:` and `description:`, in:\n"

// Skill 是清单里的一条：上下文里只放名字、描述和路径。
Skill :: struct {
	name:             string,
	description:      string,
	path:             string,
	model_invocation: bool,
}

// git_root 从 cwd 向上找仓库根（有 .git 的那一级，worktree 的 .git 文件也算）。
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

// front_matter 读 SKILL.md 开头两条 --- 之间的 `key: value`。
// 值可以带引号，也可以写在 `>` 或 `|` 后面的缩进行里；只认这几行，别的 YAML 不读。
front_matter :: proc(text: string) -> map[string]string {
	out := make(map[string]string, 4)
	lines := strings.split_lines(text)
	if len(lines) == 0 {
		return out
	}
	if strings.trim_space(lines[0]) != "---" {
		return out
	}
	key := ""
	for index in 1 ..< len(lines) {
		line := lines[index]
		if strings.trim_space(line) == "---" {
			break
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
		} else {
			out[key] = trim_quotes(value)
		}
	}
	return out
}

// trim_quotes 去掉两端的一种引号，对应 Python 的 str.strip("\"'").
trim_quotes :: proc(text: string) -> string {
	start := 0
	end := len(text)
	for start < end && (text[start] == '"' || text[start] == 39) {
		start += 1
	}
	for end > start && (text[end - 1] == '"' || text[end - 1] == 39) {
		end -= 1
	}
	return text[start:end]
}

// collapse_spaces 把连续空白压成一个空格，对应 Python 的 " ".join(s.split())。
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
// 仍然能由人用 /名称 调用，但不进模型的上下文。
model_invocation_allowed :: proc(value: string) -> bool {
	lower := strings.to_lower(value, context.temp_allocator)
	return lower != "true" && lower != "yes" && lower != "1"
}

// skill_dirs 是找 skill 的目录，按优先级排列：用户自己的（本框架的 home、共用的 ~/.agents/skills），
// 然后仓库的和 cwd 的 —— 靠后的同名 skill 覆盖靠前的。
skill_dirs :: proc(cwd: string) -> []string {
	dirs := make([dynamic]string, 0, 6)
	append(&dirs, join_path(session_home(), "skills"))
	if home, ok := user_home(); ok {
		append(&dirs, join_path(home, ".agents", "skills"))
	}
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
		append(&dirs, join_path(base, ".agents", "skills"))
		append(&dirs, join_path(base, HOME_DIR_NAME, "skills"))
	}
	return dirs[:]
}

// path_in_list 报告列表里有没有这个路径。
path_in_list :: proc(paths: []string, path: string) -> bool {
	for candidate in paths {
		if equal_path(candidate, path) {
			return true
		}
	}
	return false
}

// read_skill 读一个 SKILL.md 目录项；不是合法的 skill 时返回 false。
read_skill :: proc(root: string, entry_name: string) -> (Skill, bool) {
	path := join_path(root, entry_name, SKILL_FILE_NAME)
	text, ok := read_text(path)
	if !ok {
		return {}, false
	}
	if len(text) > SKILL_TEXT_LIMIT {
		text = text[:SKILL_TEXT_LIMIT]
	}
	meta := front_matter(text)
	name := meta["name"]
	if name == "" {
		name = entry_name
	}
	description := collapse_spaces(meta["description"])
	if len(description) > DESCRIPTION_LIMIT {
		description = description[:DESCRIPTION_LIMIT]
	}
	return Skill {
			name = name,
			description = description,
			path = path,
			model_invocation = model_invocation_allowed(meta["disable-model-invocation"]),
		},
		true
}

// skills_list 列出找到的 skill：一个名字一条，后出现的目录覆盖先出现的。
skills_list :: proc(cwd: string) -> []Skill {
	found := make(map[string]Skill, 8)
	order := make([dynamic]string, 0, 8)
	for root in skill_dirs(cwd) {
		if !dir_exists(root) {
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
parent_dir :: proc(path: string) -> string {
	parent := filepath.dir(path)
	if equal_path(parent, path) {
		return ""
	}
	return parent
}

// project_files 是仓库根到 cwd 之间的 AGENTS.md（或 CLAUDE.md），从外往里。
project_files :: proc(cwd: string) -> []string {
	resolved := absolute_path(cwd)
	root := resolved
	if git_root_value, ok := git_root(cwd); ok {
		root = absolute_path(git_root_value)
	}
	// 先收集 cwd 到 root 之间的目录，再从外往里走。
	dirs := make([dynamic]string, 0, 4)
	append(&dirs, resolved)
	dir := resolved
	for {
		parent := parent_dir(dir)
		if parent == "" {
			break
		}
		append(&dirs, parent)
		if equal_path(parent, root) {
			break
		}
		dir = parent
	}
	found := make([dynamic]string, 0, 4)
	for index := len(dirs) - 1; index >= 0; index -= 1 {
		for name in PROJECT_FILES {
			candidate := join_path(dirs[index], name)
			if file_exists(candidate) {
				append(&found, candidate)
				break
			}
		}
	}
	return found[:]
}

// platform_name 是提示词 `## Environment` 里的 OS 名，和 ap 一致。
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

// global_memory 是人共享的全局 AGENTS.md：~/.agents/AGENTS.md，和 ap 一致。
global_memory :: proc() -> (string, bool) {
	home, ok := user_home()
	if !ok {
		return "", false
	}
	path := join_path(home, ".agents", "AGENTS.md")
	if !file_exists(path) {
		return "", false
	}
	return read_text(path)
}

// prompt_sections 是拼在 system prompt 末尾的各节，顺序与 ap --print-system-prompt 一致：
// 环境、可用技能、全局记忆、项目记忆。没有内容的节不出现。
prompt_sections :: proc(cwd: string) -> []string {
	sections := make([dynamic]string, 0, 8)
	append(&sections, environment_section(cwd))
	if block := skills_prompt_block(cwd); block != "" {
		append(&sections, fmt.aprintf("## Available skills\n\n{}\n", block))
	}
	if text, ok := global_memory(); ok {
		append(
			&sections,
			fmt.aprintf("## Global memory (AGENTS.md)\n\n<global_agent_md>\n{}\n</global_agent_md>\n", text),
		)
	}
	for path in project_files(cwd) {
		if text, ok := read_text(path); ok {
			append(
				&sections,
				fmt.aprintf(
					"## Project memory ({})\n\n<project_agent_md>\n{}\n</project_agent_md>\n",
					display_path(path),
					text,
				),
			)
		}
	}
	return sections[:]
}

// build_system_prompt 拼出完整的 system prompt：prompt.md 正文加 `## Tools`，再加各个分节，
// 切分与空行跟 ap --print-system-prompt 的输出一致。
build_system_prompt :: proc(base, cwd: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, base)
	if !strings.has_suffix(base, "\n") {
		strings.write_byte(&b, '\n')
	}
	strings.write_string(&b, "\n## Tools\n")
	strings.write_string(&b, tool_prompt_section())
	strings.write_string(&b, "\n")
	for section in prompt_sections(cwd) {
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

// expand 把 `/名称 参数` 变成"读这个 skill 的文件并照做"；不是 skill 时返回 false。
expand_skill :: proc(cwd: string, text: string) -> (string, bool) {
	space := strings.index(text, " ")
	name := text
	rest := ""
	if space >= 0 {
		name = text[:space]
		rest = text[space + 1:]
	}
	if !strings.has_prefix(name, "/") {
		return "", false
	}
	for skill in skills_list(cwd) {
		if strings.equal_fold(strings.concatenate({"/", skill.name}), name) {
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

// describe_skills 是 --skills 与 /skills 的输出：找到的 skill 和去哪找。
describe_skills :: proc(cwd: string) -> string {
	skills := skills_list(cwd)
	dirs := skill_dirs(cwd)
	builder := strings.builder_make()
	if len(skills) == 0 {
		strings.write_string(
			&builder,
			NO_SKILLS_NOTE,
		)
		for dir in dirs {
			strings.write_string(&builder, fmt.aprintf("  {}\n", dir))
		}
		return strings.to_string(builder)
	}
	hidden := make([dynamic]string, 0, 2)
	for skill in skills {
		description := skill.description
		if description == "" {
			description = "(no description)"
		}
		strings.write_string(
			&builder,
			fmt.aprintf("{}: {}  ({})\n", skill.name, description, skill.path),
		)
		if !skill.model_invocation {
			append(&hidden, skill.name)
		}
	}
	strings.write_string(&builder, "\nLooked for in:\n")
	for dir in dirs {
		strings.write_string(&builder, fmt.aprintf("  {}\n", dir))
	}
	if len(hidden) > 0 {
		strings.write_string(
			&builder,
			fmt.aprintf(
				"Not offered to the model ({}): disable-model-invocation is set.\n",
				strings.join(hidden[:], ", "),
			),
		)
	}
	return strings.to_string(builder)
}
