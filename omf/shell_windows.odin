#+build windows
// Windows 上的 shell：只用 Git Bash（不用 System32 下启动 WSL 的 bash.exe），
// 命令经环境变量或临时文件交给 bash，进程放进 Job Object 以便连同子进程一起结束。
package omf

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"
import win "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	CreateJobObjectW :: proc(attributes: rawptr, name: win.LPCWSTR) -> win.HANDLE ---
	AssignProcessToJobObject :: proc(job: win.HANDLE, process: win.HANDLE) -> win.BOOL ---
	TerminateJobObject :: proc(job: win.HANDLE, exit_code: win.UINT) -> win.BOOL ---
}

@(private)
NO_BASH :: "no bash was found. Install Git for Windows (https://gitforwindows.org), or set OMF_BASH to the full path of bash.exe"

// COMMAND_ENV 把命令带进 bash：Git Bash 读命令行时会把引号里的两个反斜杠并成一个，
// 所以命令不能作为参数传，只能放进环境变量再由 bash eval。
@(private)
COMMAND_ENV :: "__OMF_COMMAND"
@(private)
COMMAND_FILE_ENV :: "__OMF_COMMAND_FILE"
@(private)
COMMAND_TEXT_MAX :: 30000

@(private)
EVAL_COMMAND :: `__omf=$__OMF_COMMAND; unset __OMF_COMMAND; eval "$__omf"`
@(private)
EVAL_FILE :: `__omf=$(<"$__OMF_COMMAND_FILE"); rm -f "$__OMF_COMMAND_FILE"; unset __OMF_COMMAND_FILE; eval "$__omf"`

// is_wsl_launcher 报告这个 bash.exe 是不是 WSL 的启动器：System32、Sysnative 或应用商店的别名。
@(private)
is_wsl_launcher :: proc(path: string) -> bool {
	low := strings.to_lower(path, context.temp_allocator)
	normalized, _ := strings.replace_all(low, "/", "\\", context.temp_allocator)
	return strings.contains(normalized, "\\system32\\") ||
		strings.contains(normalized, "\\sysnative\\") ||
		strings.contains(normalized, "\\windowsapps\\")
}

// find_bash 找 Git Bash。PATH 里的 bash.exe 如果是 WSL 的启动器就不算；找不到返回 false。
@(private)
find_bash :: proc() -> (string, bool) {
	if named := os.get_env(BASH_ENV, context.temp_allocator); named != "" {
		if !is_wsl_launcher(named) && os.is_file(named) {
			return named, true
		}
		return "", false
	}
	candidates := make([dynamic]string, 0, 8)
	if git, ok := path_lookup("git.exe"); ok {
		// <root>\cmd\git.exe 或 <root>\mingw64\bin\git.exe：Git Bash 在 <root>\bin 或同级的 bin 里。
		location := filepath.dir(git)
		parent := filepath.dir(location)
		append(&candidates, join_path(parent, "bin", "bash.exe"))
		append(&candidates, join_path(filepath.dir(parent), "bin", "bash.exe"))
	}
	for variable in ([]string{"ProgramFiles", "ProgramW6432", "ProgramFiles(x86)"}) {
		if base := os.get_env(variable, context.temp_allocator); base != "" {
			append(&candidates, join_path(base, "Git", "bin", "bash.exe"))
		}
	}
	if local := os.get_env("LOCALAPPDATA", context.temp_allocator); local != "" {
		append(&candidates, join_path(local, "Programs", "Git", "bin", "bash.exe"))
	}
	for candidate in candidates {
		if os.is_file(candidate) && !is_wsl_launcher(candidate) {
			return candidate, true
		}
	}
	if found, ok := path_lookup("bash.exe"); ok && !is_wsl_launcher(found) {
		return found, true
	}
	return "", false
}

// utf16_length 数命令占多少个 UTF-16 码元：Windows 的环境变量和命令行都按这个长度设上限。
@(private)
utf16_length :: proc(text: string) -> int {
	total := 0
	for r in text {
		total += 1
		if r > 0xFFFF {
			total += 1
		}
	}
	return total
}

// env_has 报告环境变量列表里有没有这个键。
@(private)
env_has :: proc(env: []string, key: string) -> bool {
	prefix := strings.concatenate({key, "="})
	for entry in env {
		if strings.has_prefix(entry, prefix) {
			return true
		}
	}
	return false
}

// env_set 在环境变量列表里设置一个键：已有的替换，没有的追加。
@(private)
env_set :: proc(env: []string, key, value: string) -> []string {
	prefix := strings.concatenate({key, "="})
	out := make([dynamic]string, 0, len(env) + 1)
	replaced := false
	for entry in env {
		if strings.has_prefix(entry, prefix) {
			if !replaced {
				append(&out, strings.concatenate({key, "=", value}))
				replaced = true
			}
			continue
		}
		append(&out, entry)
	}
	if !replaced {
		append(&out, strings.concatenate({key, "=", value}))
	}
	return out[:]
}

// env_less 按环境变量名（= 之前）做不区分大小写的比较：Windows 的环境块要求按名字排序。
@(private)
env_less :: proc(a, b: string) -> bool {
	ka := strings.index_byte(a, '=')
	if ka < 0 {
		ka = len(a)
	}
	kb := strings.index_byte(b, '=')
	if kb < 0 {
		kb = len(b)
	}
	n := min(ka, kb)
	for index in 0 ..< n {
		ca := a[index]
		cb := b[index]
		if ca >= 'A' && ca <= 'Z' {
			ca += 32
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 32
		}
		if ca != cb {
			return ca < cb
		}
	}
	return ka < kb
}

// env_sort 返回按名字排好序的环境变量列表。
@(private)
env_sort :: proc(env: []string) -> []string {
	out := make([]string, len(env))
	copy(out, env)
	slice.sort_by(out, env_less)
	return out
}

// shell_invocation 准备启动 bash 的参数和环境变量。
// CHERE_INVOKING=1 让 Git Bash 的登录 profile 不切回 $HOME，命令仍从 workdir 开始。
// 命令太长放不进环境变量时写临时脚本文件，由 bash 自己删除。
@(private)
shell_invocation :: proc(
	shell, command: string,
) -> (argv: []string, env: []string, command_file: string, ok: bool) {
	base, _ := os.environ(context.allocator)
	env = base
	if !env_has(env, "CHERE_INVOKING") {
		env = env_set(env, "CHERE_INVOKING", "1")
	}
	if utf16_length(command) <= COMMAND_TEXT_MAX {
		env = env_set(env, COMMAND_ENV, command)
		argv = make([]string, 3)
		argv[0] = shell
		argv[1] = "-lc"
		argv[2] = EVAL_COMMAND
		return argv, env_sort(env), "", true
	}
	dir, dir_error := os.temp_directory(context.allocator)
	if dir_error != nil {
		return nil, nil, "", false
	}
	path := join_path(dir, fmt.aprintf("omf-command-{}-{}.sh", os.get_pid(), random_suffix(8)))
	if !write_text(path, command) {
		return nil, nil, "", false
	}
	env = env_set(env, COMMAND_FILE_ENV, display_path(path))
	argv = make([]string, 3)
	argv[0] = shell
	argv[1] = "-lc"
	argv[2] = EVAL_FILE
	return argv, env_sort(env), path, true
}

// --- 进程树 ---

// Job 是装着一个命令及其子进程的 Job Object；分配失败时为 nil，退回 taskkill。
@(private)
Job :: win.HANDLE

// job_attach 把刚启动的进程放进新的 Job Object，之后结束 Job 就结束整棵进程树。
@(private)
job_attach :: proc(process: os.Process) -> Job {
	job := CreateJobObjectW(nil, nil)
	if job == nil {
		return nil
	}
	if !AssignProcessToJobObject(job, win.HANDLE(process.handle)) {
		_ = win.CloseHandle(job)
		return nil
	}
	return job
}

// job_kill 结束命令和它启动的子进程。Job Object 不可用时退回 taskkill /T。
@(private)
job_kill :: proc(process: os.Process, job: Job) {
	if job != nil && TerminateJobObject(job, 1) {
		return
	}
	helper, start_error := os.process_start(
		os.Process_Desc {
			command = []string{"taskkill", "/T", "/F", "/PID", fmt.aprintf("%d", process.pid)},
		},
	)
	if start_error != nil {
		return
	}
	_, wait_error := os.process_wait(helper, 15 * time.Second)
	if wait_error != nil {
		_ = os.process_kill(helper)
		_, _ = os.process_wait(helper)
	}
}

// job_close 释放 Job Object 的句柄。进程已经结束时调用，不会影响仍在运行的后台程序。
@(private)
job_close :: proc(job: Job) {
	if job != nil {
		_ = win.CloseHandle(job)
	}
}
