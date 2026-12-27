#+build !windows
// POSIX 上的 shell：PATH 上的 bash 或 sh，命令直接作为 -lc 的参数。
package omf

import "core:os"

@(private)
NO_BASH :: "neither bash nor sh was found on PATH"

// find_bash 找 PATH 上的 bash，其次 sh。找不到返回 false。
@(private)
find_bash :: proc() -> (string, bool) {
	for name in ([]string{"bash", "sh"}) {
		if path, ok := path_lookup(name); ok {
			return path, true
		}
	}
	return "", false
}

// shell_invocation 准备启动 shell 的参数；环境变量沿用当前进程的。
@(private)
shell_invocation :: proc(
	shell, command: string,
) -> (argv: []string, env: []string, command_file: string, ok: bool) {
	argv = make([]string, 3)
	argv[0] = shell
	argv[1] = "-lc"
	argv[2] = command
	return argv, nil, "", true
}

// --- 进程树 ---

// Job 在 POSIX 上不使用；结束命令时只结束 shell 本身。
@(private)
Job :: struct{}

@(private)
job_attach :: proc(process: os.Process) -> Job {
	return {}
}

@(private)
job_kill :: proc(process: os.Process, job: Job) {
	if err := os.process_kill(process); err != nil {
		warn("[omf] process_kill:", os.error_string(err))
	}
}

@(private)
job_close :: proc(job: Job) {}
