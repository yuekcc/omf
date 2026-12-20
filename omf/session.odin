// 会话目录：一个对话就是一个文件夹，可以随时查看、编辑、继续。
//
//   prompt.md         系统提示词，启动时读一次
//   config.json       模型、api_base、workdir、超时等，启动时读一次
//   task.md           headless 运行的任务
//   session.json      会话 id、cwd、创建时间
//   transcript.json   发给模型的 items，每轮后重写
//   log/              journal.jsonl、harness.log、outputs/、result.md
//   .state/           meta.json、transcript.last_good.json、last_error.txt
package omf

import "core:encoding/json"
import "core:fmt"
import "core:math/rand"
import "base:intrinsics"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// 用户的会话都在这个目录名下，每个会话一个文件夹，可以随时查看、编辑、继续。
@(private)
HOME_ENV :: "OMF_HOME"
@(private)
HOME_DIR_NAME :: ".omf"
@(private)
SESSIONS_DIR_NAME :: "sessions"

VERSION :: "0.1.1-omf"

// 内置的系统提示词：编译进二进制，建会话时写进会话目录，之后以会话里的那份为准。
@(private)
PROMPT_TEMPLATE :: #load("prompt.md", string)

// Config 对应 config.json。max_turns 为 0 表示不设上限（config.json 里写 null）。
Config :: struct {
	model:                 string,
	api_base:              string,
	api_key:               string,
	api_key_env:           string,
	workdir:               string,
	bash_timeout_s:        int,
	tool_output_max_chars: int,
	max_turns:             int,
	request_timeout_s:     int,
	image_max_bytes:       int,
	status_line:           bool,
	context_files:         bool,
	reasoning_effort:      string,
}

// default_config 新建会话时的默认设置。headless 运行得有上限，人可以随时打断交互会话。
@(private)
default_config :: proc(workdir: string, interactive: bool) -> Config {
	max_turns := 50
	if interactive {
		max_turns = 0
	}
	return Config {
		model = "deepseek-v4.1-flash",
		api_base = "http://127.0.0.1:8788/v1",
		api_key = "sk-1234",
		api_key_env = "OPENAI_API_KEY",
		workdir = workdir,
		bash_timeout_s = 120,
		tool_output_max_chars = 40000,
		max_turns = max_turns,
		request_timeout_s = 600,
		image_max_bytes = 4_000_000,
		status_line = true,
		context_files = true,
		reasoning_effort = "max",
	}
}

// config_apply_json 把 JSON 对象里的字段覆盖到 config 上；缺的字段保留原值。
@(private)
config_apply_json :: proc(config: ^Config, object: json.Object) {
	config.model = obj_string(object, "model", config.model)
	config.api_base = obj_string(object, "api_base", config.api_base)
	config.api_key = obj_string(object, "api_key", config.api_key)
	config.api_key_env = obj_string(object, "api_key_env", config.api_key_env)
	if workdir := obj_string(object, "workdir", ""); workdir != "" {
		config.workdir = workdir
	}
	config.bash_timeout_s = int(obj_int(object, "bash_timeout_s", i64(config.bash_timeout_s)))
	config.tool_output_max_chars = int(
		obj_int(object, "tool_output_max_chars", i64(config.tool_output_max_chars)),
	)
	if _, present := obj_get(object, "max_turns"); present {
		if obj_is_null(object, "max_turns") {
			config.max_turns = 0
		} else {
			config.max_turns = int(obj_int(object, "max_turns", i64(config.max_turns)))
		}
	}
	config.request_timeout_s = int(obj_int(object, "request_timeout_s", i64(config.request_timeout_s)))
	config.image_max_bytes = int(obj_int(object, "image_max_bytes", i64(config.image_max_bytes)))
	config.status_line = obj_bool(object, "status_line", config.status_line)
	config.context_files = obj_bool(object, "context_files", config.context_files)
	config.reasoning_effort = obj_string(object, "reasoning_effort", config.reasoning_effort)
	if config.bash_timeout_s < 1 {
		config.bash_timeout_s = 120
	}
	if config.request_timeout_s < 1 {
		config.request_timeout_s = 600
	}
	if config.image_max_bytes <= 0 {
		config.image_max_bytes = 4_000_000
	}
	if config.reasoning_effort == "" {
		config.reasoning_effort = "max"
	}
}

// config_from_json 读会话的 config.json：缺的字段用默认值补上，多余字段忽略。
@(private)
config_from_json :: proc(object: json.Object, home: string) -> Config {
	workdir := obj_string(object, "workdir", home)
	if workdir == "" {
		workdir = home
	}
	config := default_config(workdir, false)
	config_apply_json(&config, object)
	return config
}

// global_config_path 是用户级默认配置：$OMF_HOME/config.json。
// 只影响新建的会话；老会话仍然用自己的 config.json。
@(private)
global_config_path :: proc() -> string {
	return join_path(session_home(), "config.json")
}

// new_session_config 生成新会话的配置：内置默认值，叠加全局配置文件（存在时）。
// 命令行上的 --model / --api-base / --workdir 由调用方在这之后覆盖。
@(private)
new_session_config :: proc(global_path: string, workdir: string, interactive: bool) -> Config {
	config := default_config(workdir, interactive)
	if !file_exists(global_path) {
		return config
	}
	value, read_ok := read_json_file(global_path)
	if !read_ok {
		warn(fmt.aprintf("[omf] cannot parse {}; the built-in defaults are used", global_path))
		return config
	}
	object, is_object := object_of(value)
	if !is_object {
		warn(fmt.aprintf("[omf] {} must be a JSON object; the built-in defaults are used", global_path))
		return config
	}
	config_apply_json(&config, object)
	return config
}

// config_to_json 把 Config 写回 config.json 的形状。
@(private)
config_to_json :: proc(config: Config) -> json.Object {
	object := new_object(13)
	object["model"] = json.String(config.model)
	object["api_base"] = json.String(config.api_base)
	object["api_key"] = json.String(config.api_key)
	object["api_key_env"] = json.String(config.api_key_env)
	object["workdir"] = json.String(config.workdir)
	object["bash_timeout_s"] = json.Integer(config.bash_timeout_s)
	object["tool_output_max_chars"] = json.Integer(config.tool_output_max_chars)
	if config.max_turns > 0 {
		object["max_turns"] = json.Integer(config.max_turns)
	} else {
		object["max_turns"] = json_null()
	}
	object["request_timeout_s"] = json.Integer(config.request_timeout_s)
	object["image_max_bytes"] = json.Integer(config.image_max_bytes)
	object["status_line"] = json.Boolean(config.status_line)
	object["context_files"] = json.Boolean(config.context_files)
	object["reasoning_effort"] = json.String(config.reasoning_effort)
	return object
}

// HOME_PERMISSIONS 是会话根目录的权限：只有自己可读写进入。
@(private)
HOME_PERMISSIONS :: os.Permissions{.Execute_User, .Write_User, .Read_User}

// ensure_private_home 建好会话根目录并只留给自己访问（0700）。
// 会话和日志都是纯文本；挡住其他本机账号的是目录权限。旧版本留下的宽松目录第一次用到时收紧。
@(private)
ensure_private_home :: proc(path: string) {
	if !os.is_directory(path) {
		_ = os.make_directory_all(path, HOME_PERMISSIONS)
	}
	info, stat_error := os.stat(path, context.temp_allocator)
	if stat_error != nil {
		return
	}
	// Windows 上 chmod 的权限位只是参考。
	if (transmute(u32)info.mode & 0o077) != 0 && home_owned_by_user(path) {
		_ = os.change_mode(path, HOME_PERMISSIONS)
	}
}

// session_home 是会话根目录：$OMF_HOME（默认 ~/.omf），只对自己开放（0700）。
@(private)
session_home :: proc() -> string {
	path: string
	from_env := os.get_env(HOME_ENV, context.temp_allocator)
	if from_env != "" {
		path = absolute_path(strings.clone(from_env))
	} else {
		home, err := os.user_home_dir(context.temp_allocator)
		if err != nil {
			// 没有 home 目录时退回到当前目录，至少让程序还能跑起来。
			warn("[omf] no home directory; sessions go to the working directory")
			working, workdir_err := os.get_working_directory(context.temp_allocator)
			if workdir_err != nil {
				path = HOME_DIR_NAME
			} else {
				path = join_path(working, HOME_DIR_NAME)
			}
		} else {
			path = join_path(home, HOME_DIR_NAME)
		}
	}
	ensure_private_home(path)
	return path
}

// sessions_root 是所有会话目录的父目录。
@(private)
sessions_root :: proc() -> string {
	return join_path(session_home(), SESSIONS_DIR_NAME)
}

// random_suffix 生成 n 位十六进制随机串，用来避免同一秒内建的会话重名。
@(private)
random_suffix :: proc(digits: int) -> string {
	assert(digits > 0 && digits <= 32, "session ids use at most 32 hex digits")
	rand.reset(
		u64(time.time_to_unix_nano(time.now())) ~ u64(intrinsics.read_cycle_counter()),
	)
	// 每个十六进制数字吃 4 位；一个 u64 只够 16 位，用完了就再取一个。
	buf: [32]u8
	letters := "0123456789abcdef"
	value := rand.uint64()
	shift := 0
	for i in 0 ..< digits {
		if shift >= 64 {
			value = rand.uint64()
			shift = 0
		}
		buf[i] = letters[(value >> u64(shift)) & 0xf]
		shift += 4
	}
	return strings.clone(string(buf[:digits]))
}

// session_create 建一个新会话目录，并把系统提示词复制进去。
// 返回目录路径与是否成功；失败时调用方要给出错误并退出。
session_create :: proc(cwd: string, interactive: bool) -> (path: string, ok: bool) {
	id := fmt.aprintf(
		"{}-{}",
		local_stamp("%Y%m%d-%H%M%S", now_unix()),
		random_suffix(6),
	)
	path = join_path(sessions_root(), id)
	if !make_dirs(join_path(path, "log", "outputs")) {
		warn("[omf] cannot create session directory:", path)
		return "", false
	}
	if !write_text(join_path(path, "prompt.md"), PROMPT_TEMPLATE) {
		warn("[omf] cannot write prompt.md in", path)
		return path, false
	}
	defaults := new_session_config(global_config_path(), absolute_path(cwd), interactive)
	config_path := join_path(path, "config.json")
	if _, written := write_json_file(config_path, config_to_json(defaults)); !written {
		warn("[omf] cannot write config.json in", path)
		return path, false
	}
	session_object := new_object(4)
	session_object["id"] = json.String(id)
	session_object["cwd"] = json.String(absolute_path(cwd))
	session_object["created"] = json.String(local_stamp("%Y-%m-%dT%H:%M:%S", now_unix()))
	session_object["interactive"] = json.Boolean(interactive)
	if _, written := write_json_file(join_path(path, "session.json"), session_object); !written {
		warn("[omf] cannot write session.json in", path)
		return path, false
	}
	return path, true
}

// Config_Overrides 是新建/修改会话时对 config.json 的字段覆盖。
Config_Overrides :: struct {
	model:        string,
	has_model:    bool,
	api_base:     string,
	has_api_base: bool,
	workdir:      string,
	has_workdir:  bool,
}

// session_apply_overrides 把覆盖字段写进会话的 config.json，其余字段保留。
session_apply_overrides :: proc(dir: string, overrides: Config_Overrides) -> bool {
	path := join_path(dir, "config.json")
	config_object := new_object(11)
	if value, read_ok := read_json_file(path); read_ok {
		if existing, is_object := object_of(value); is_object {
			config_object = existing
		}
	}
	if overrides.has_model {
		config_object["model"] = json.String(overrides.model)
	}
	if overrides.has_api_base {
		config_object["api_base"] = json.String(overrides.api_base)
	}
	if overrides.has_workdir {
		config_object["workdir"] = json.String(overrides.workdir)
	}
	if _, written := write_json_file(path, config_object); !written {
		warn("[omf] cannot write config.json in", dir)
		return false
	}
	return true
}

// session_write_task 把 headless 任务写进会话的 task.md。
session_write_task :: proc(dir: string, text: string) -> bool {
	if !write_text(join_path(dir, "task.md"), text) {
		warn("[omf] cannot write task.md in", dir)
		return false
	}
	return true
}

// session_error_path 是崩溃时写诊断的位置。
session_error_path :: proc(dir: string) -> string {
	return join_path(dir, ".state", "last_error.txt")
}

// Session_Info 是 --sessions 与 -c 需要的那点信息。
Session_Info :: struct {
	id:    string,
	cwd:   string,
	path:  string,
	turns: i64,
}

// session_info 读一个会话目录的 session.json 和 meta.json。
@(private)
session_info :: proc(path: string) -> Session_Info {
	info := Session_Info {
		id   = filepath_base(path),
		path = path,
	}
	if value, ok := read_json_file(join_path(path, "session.json")); ok {
		if object, is_object := object_of(value); is_object {
			info.id = obj_string(object, "id", info.id)
			info.cwd = obj_string(object, "cwd", "")
		}
	}
	if value, ok := read_json_file(join_path(path, ".state", "meta.json")); ok {
		if object, is_object := object_of(value); is_object {
			info.turns = obj_int(object, "turn", 0)
		}
	}
	return info
}

// session_list 列出全部会话，新的在前（目录名以时间开头）。
session_list :: proc() -> []Session_Info {
	return session_list_in(sessions_root())
}

// session_list_in 列出 root 下的全部会话，新的在前。
@(private)
session_list_in :: proc(root: string) -> []Session_Info {
	if !dir_exists(root) {
		return nil
	}
	entries, err := os.read_directory_by_path(root, -1, context.allocator)
	if err != nil {
		warn("[omf] cannot list sessions in", root)
		return nil
	}
	names := make([dynamic]string, 0, len(entries))
	for entry in entries {
		if entry.type == .Directory {
			append(&names, strings.clone(entry.name))
		}
	}
	slice.sort_by(names[:], proc(a, b: string) -> bool {return a > b})
	sessions := make([]Session_Info, len(names))
	for name, i in names {
		sessions[i] = session_info(join_path(root, name))
	}
	return sessions
}

// session_latest 找出在本目录启动的最近一个会话。
session_latest :: proc(cwd: string) -> (string, bool) {
	return session_latest_in(sessions_root(), cwd)
}

// session_latest_in 在 root 下找出在 cwd 启动的最近一个会话。
@(private)
session_latest_in :: proc(root: string, cwd: string) -> (string, bool) {
	target := absolute_path(cwd)
	for session in session_list_in(root) {
		if session.cwd != "" && equal_path(absolute_path(session.cwd), target) {
			return session.path, true
		}
	}
	return "", false
}

// session_find 按 id 前缀找会话；只有一个匹配时才算找到。
session_find :: proc(prefix: string) -> (string, bool) {
	return session_find_in(sessions_root(), prefix)
}

// session_find_in 在 root 下按 id 前缀找会话；只有一个匹配时才算找到。
@(private)
session_find_in :: proc(root: string, prefix: string) -> (string, bool) {
	found := ""
	count := 0
	for session in session_list_in(root) {
		if strings.has_prefix(session.id, prefix) {
			found = session.path
			count += 1
		}
	}
	if count == 1 {
		return found, true
	}
	return "", false
}
