// 人看的 skill 清单：--skills 与 /skills 的输出。
package main

import "core:fmt"
import "core:strings"
import omf "../omf"

// NO_SKILLS_NOTE 是 --skills 找不到 skill 时的那行说明。
NO_SKILLS_NOTE :: "No skills. A skill is a directory with a SKILL.md that opens with " +
	"`name:` and `description:`, in:\n"

// describe_skills 是 --skills 与 /skills 的输出：找到的 skill 和去哪找。
describe_skills :: proc(cwd: string) -> string {
	skills := omf.skills_list(cwd)
	dirs := omf.skill_dirs(cwd)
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

// skills_banner 是交互会话开头展示的已加载 skill 名称清单。
skills_banner :: proc(cwd: string) -> string {
	builder := strings.builder_make()
	strings.write_string(&builder, "[Skills]\n")
	skills := omf.skills_list(cwd)
	if len(skills) == 0 {
		strings.write_string(&builder, "  (none)\n")
		return strings.to_string(builder)
	}
	strings.write_string(&builder, "  ")
	for skill, index in skills {
		if index > 0 {
			strings.write_string(&builder, ", ")
		}
		strings.write_string(&builder, skill.name)
	}
	strings.write_string(&builder, "\n")
	return strings.to_string(builder)
}
