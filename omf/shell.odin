// 执行 bash 命令用的 shell：Windows 上是 Git Bash，其它系统是 PATH 上的 bash 或 sh。
// 具体怎么找、怎么把命令交进去、怎么结束整个进程树，由平台文件实现。
package omf

import "core:os"
import "core:strings"

// BASH_ENV 是显式指定 bash 路径的环境变量。Windows 上它指向的必须是 Git Bash，不能是 WSL 的启动器。
@(private)
BASH_ENV :: "OMF_BASH"

// path_lookup 在 PATH 里找文件；Windows 上传入带 .exe 的名字。
// PATH 的条目在 Windows 上可能带引号，比较前去掉。
@(private)
path_lookup :: proc(name: string) -> (string, bool) {
	path_env := os.get_env("PATH", context.temp_allocator)
	if path_env == "" {
		return "", false
	}
	separator := ":"
	when ODIN_OS == .Windows {
		separator = ";"
	}
	for entry in strings.split(path_env, separator, context.temp_allocator) {
		dir := strings.trim_space(entry)
		if len(dir) >= 2 && dir[0] == '"' && dir[len(dir) - 1] == '"' {
			dir = dir[1:len(dir) - 1]
		}
		if dir == "" {
			continue
		}
		candidate := join_path(dir, name)
		if os.is_file(candidate) {
			return candidate, true
		}
	}
	return "", false
}
