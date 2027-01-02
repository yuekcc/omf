// System prompt 组装：prompt.md 正文之后依次拼上工具说明、环境、skills 和 AGENTS.md 记忆。
package omf

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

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

// global_memory_path 是人共享的全局 AGENTS.md：~/.agents/AGENTS.md。
@(private)
global_memory_path :: proc() -> string {
	home, ok := user_home()
	if !ok {
		return ""
	}
	return join_path(home, ".agents", "AGENTS.md")
}

// memory_section 把一份 AGENTS.md 包成带路径的 append_context 节。
@(private)
memory_section :: proc(heading, path: string) -> string {
	text, ok := read_text(path)
	if !ok {
		return ""
	}
	return fmt.aprintf(
		"## {}\n\n<append_context path=\"{}\">\n{}\n</append_context>\n",
		heading,
		escape_xml(display_path(path)),
		text,
	)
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
		if section := memory_section("Global memory (AGENTS.md)", path); section != "" {
			append(&sections, section)
		}
	}
	for path in project_files(cwd) {
		if section := memory_section(
			fmt.aprintf("Project memory ({})", display_path(path)),
			path,
		); section != "" {
			append(&sections, section)
		}
	}
	return sections[:]
}

// build_system_prompt 拼出完整的 system prompt：prompt.md 正文加 `## Tools`，再加各个分节，
// 各节之间空一行。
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
