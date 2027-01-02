# omf 包使用说明

`internal/omf` 是 omf 的 agent SDK，包名 `omf`。它提供 agent 回合循环、会话目录、配置读写、skills、bash 工具和 Responses API 客户端。它不访问终端，不解析命令行参数，不安装信号处理程序。这些工作由宿主完成。

`omf-tui` 和 `omf-acp` 是两个可参考的宿主。SDK 的公开接口散在 `agent.odin`、`session.odin`、`skills.odin` 等文件里，其余标识符带 `@(private)`。

## 编译与导入

编译时把 `internal` 注册为 `omf` collection，导入写成 `import "omf:omf"`。

```bash
odin build yourapp -collection:omf=internal -out:yourapp.exe
odin check internal/omf -collection:omf=internal -vet -no-entry-point
```

`omf` 包没有 `main`。宿主自己提供入口，只依赖 Odin 自带库和 vendor 包。

## 最小示例

下面是一个 headless 宿主：新建会话，设好模型，跑一个任务，最后打印结果。

```odin
package main

import "core:fmt"
import "omf:omf"

on_event :: proc(user_data: rawptr, event: omf.Agent_Event) {
	#partial switch event.kind {
	case .Tool_Start:
		fmt.eprintln("$", event.command)
	case .Notice:
		fmt.eprintln(event.text)
	}
}

main :: proc() {
	cwd := "."
	dir, ok := omf.session_create(cwd, false)
	if !ok {
		fmt.eprintln("cannot create session")
		return
	}
	overrides := omf.Config_Overrides {
		model     = "deepseek-v4.1-flash",
		has_model = true,
	}
	if !omf.session_apply_overrides(dir, overrides) {
		fmt.eprintln("cannot write config")
		return
	}

	agent := new(omf.Agent)
	agent^ = omf.agent_new(dir, false)
	omf.agent_on_event(agent, on_event)

	omf.start(agent)
	omf.ask(agent, "列出当前目录的文件")
	omf.save_transcript(agent, true)
	result := omf.run_turn(agent)
	if result.status == omf.STATUS_INTERRUPT {
		omf.interrupted(agent)
		omf.agent_finish(agent, omf.STATUS_INTERRUPT, "interrupted by user")
		omf.agent_clear_interrupt(agent)
	} else {
		omf.agent_finish(agent, result.status, result.summary)
	}
	fmt.println(result.summary)
}
```

`agent` 也可以放在栈上，通过 `&agent` 传给各个过程。用 `new` 分配时，内存由宿主负责。`omf` 内部用默认分配器分配，不逐个释放，宿主可以像 `omf-acp` 那样把一次回合放在 `virtual.Arena` 里，结束后整体释放。

## 调用顺序

一次完整的会话按下面的顺序走。

1. 用 `session_create(cwd, interactive)` 新建会话目录。续用旧会话时跳过这一步。
2. 新建会话后，用 `session_apply_overrides` 写入模型、`api_base` 或 `workdir`。
3. 调 `agent_new(dir, interactive)` 创建 `Agent`。
4. 调 `agent_on_event` 注册事件处理程序。
5. 调 `start(&agent)` 读回状态、配置和提示词。
6. 用 `ask` 或 `submit` 发送用户消息。
7. 用 `agent_finish` 写入最终状态和摘要。

`start` 之前 `agent.cfg` 只是默认值。读取配置请放在 `start` 之后。

`submit(&agent, text)` 等于 `ask` 加 `run_turn`，并更新 `meta.status`。需要先写盘再跑时，按示例分步调用 `ask`、`save_transcript`、`run_turn`。

## 会话与配置

### 会话目录

会话根目录由 `OMF_HOME` 决定，默认是 `~/.omf`。每个会话是 `sessions/<id>/` 下的一个目录，id 形如 `YYYYMMDD-HHMMSS-xxxxxx`。

| 文件 | 作用 |
| --- | --- |
| `prompt.md` | 系统提示词正文，`start` 读一次 |
| `config.json` | 模型、`api_base`、超时等配置 |
| `session.json` | 会话 id、cwd、创建时间 |
| `task.md` | headless 任务文本，由 `session_write_task` 写入 |
| `transcript.json` | 发给模型的 item 数组 |
| `log/journal.jsonl` | 结构化事件记录 |
| `log/harness.log` | 人读时间线 |
| `log/outputs/` | bash 完整输出 |
| `log/result.md` | `agent_finish` 写入的最终状态 |
| `.state/meta.json` | 轮次、token 计数、状态 |
| `.state/transcript.last_good.json` | 上一次被服务接受的 transcript |
| `.state/last_error.txt` | 崩溃诊断位置，由宿主写入 |

### Config 字段

| 字段 | 默认值 | 说明 |
| --- | --- | --- |
| `model` | `deepseek-v4.1-flash` | 模型名 |
| `api_base` | `http://127.0.0.1:8788/v1` | Responses API 地址 |
| `api_key` | `sk-1234` | 密钥 |
| `api_key_env` | `OPENAI_API_KEY` | 环境变量名，变量非空时优先 |
| `workdir` | 会话 cwd | bash 的工作目录 |
| `bash_timeout_s` | `120` | bash 默认超时 |
| `tool_output_max_chars` | `40000` | transcript 里工具输出的上限 |
| `max_turns` | headless 50，交互 0 | 0 表示不限 |
| `request_timeout_s` | `600` | 单次模型请求超时 |
| `image_max_bytes` | `4000000` | 单张图片上限 |
| `status_line` | `true` | 每步后给模型追加一行计数 |
| `context_files` | `true` | 读取全局和项目的 `AGENTS.md` |
| `reasoning_effort` | `max` | 传给模型的 reasoning 设置 |

`Config` 里的 `max_turns` 为 0 时，`config.json` 写成 `null`。

新建会话时，`session_create` 先取内置默认值，再叠加 `$OMF_HOME/config.json`。`session_apply_overrides` 只覆盖 `model`、`api_base`、`workdir` 三项。之后的修改不会影响已有会话，因为每个会话读自己的 `config.json`。

### 会话查找

| 过程 | 作用 |
| --- | --- |
| `session_create(cwd, interactive)` | 新建会话目录，返回路径和是否成功 |
| `session_apply_overrides(dir, overrides)` | 写入 `Config_Overrides` 中带 `has_*` 的字段 |
| `session_write_task(dir, text)` | 写 `task.md` |
| `session_error_path(dir)` | 返回 `.state/last_error.txt` 的路径 |
| `session_list()` | 列出全部会话，新的在前 |
| `session_latest(cwd)` | 找该 cwd 最近的会话 |
| `session_find(prefix)` | 按 id 前缀查找，唯一匹配时返回 |

`session_list` 返回的 `Session_Info` 含 `id`、`cwd`、`path`、`turns` 四个字段。

## 事件

`agent_on_event(&agent, handler, user_data)` 注册处理程序。事件在调用 `run_turn` 或 `submit` 的线程里同步发出，宿主自己处理线程同步。

`Agent_Event` 的字段是 `kind`、`name`、`command`、`args`、`text`、`turn`。不用的字段留空。

| `Event_Kind` | 触发时机 | 有内容的字段 |
| --- | --- | --- |
| `.Model_Call` | 每次模型请求前 | `turn` |
| `.Thought_Delta` | 流式思考摘要的增量 | `text`、`turn` |
| `.Thought` | 一段思考摘要结束 | `text`、`turn` |
| `.Reply_Delta` | 流式回复文字的增量 | `text`、`turn` |
| `.Reply` | 一段助手回复结束 | `text` |
| `.Tool_Start` | 工具调用前 | `name`、`command`、`args` |
| `.Tool_End` | 工具调用后 | `name`、`text` |
| `.Notice` | SDK 提示，例如附加了图片 | `text` |
| `.Error` | 预留给宿主 | `text` |

几条要注意的行为：

- SDK 请求模型时带 `stream: true`。服务返回 SSE 时先发增量和 `.Reply_Delta` / `.Thought_Delta`，每段结束后再发带全文的 `.Reply` / `.Thought`。服务直接返回 JSON 时不发增量，只发全文事件。
- `.Reply` 覆盖每一段助手文字，包括最后一轮回复。`Turn_Result.summary` 是同一段文字，宿主不要两边都显示。
- 宿主自己决定怎么显示增量。收到增量后要渲染临时内容，并在全文事件到达时替换或忽略全文，避免重复。
- 服务在流式回复中途出错时，已经发出的增量不会进入 transcript，错误通过回合状态返回。
- SDK 当前不发 `.Error` 事件，模型错误通过 `Turn_Result.status` 和 `summary` 返回。
- `notify(&agent, text)` 可以让宿主动作发一条 `.Notice`。

## 回合与状态

`start(&agent)` 返回 bool，表示是否续上了旧会话。它读 `meta.json`、`transcript.json`、`config.json` 和 `prompt.md`，组装系统提示词，并为上次中断留下的空工具调用补结果。

`run_turn(&agent)` 反复调用模型和执行工具，直到模型不再调用工具。它返回 `Turn_Result{status, summary}`。

| 状态常量 | 值 | 含义 |
| --- | --- | --- |
| `STATUS_DONE` | `done` | headless 会话正常结束 |
| `STATUS_REPLIED` | `replied` | 交互会话正常结束 |
| `STATUS_ERROR` | `error` | 模型请求失败或连续异常回复 |
| `STATUS_MAX_TURNS` | `stopped_max_turns` | 达到 `max_turns` |
| `STATUS_INTERRUPT` | `interrupt` | 回合被中断 |
| `STATUS_CONTEXT_FULL` | `context_full` | 上下文窗口耗尽 |

`STATUS_RUNNING` 和 `STATUS_IDLE` 只写在 `meta.status` 里，不作为回合结果返回。

`max_turns` 按一次 `run_turn` 调用内新增的 turn 数计算，不是整个会话的总数。

### 图片

`ask` 会扫描消息文本里的本地图片路径，类型为 png、jpeg、gif、webp，按字节判断类型。路径可以带引号或转义空格。图片作为 `input_image` 附加到 user 消息，超过 `image_max_bytes` 的图片只发 `.Notice`，不附加。

## 中断

SDK 只提供一个原子标志。

| 过程 | 作用 |
| --- | --- |
| `agent_request_interrupt(&agent)` | 置位，可从信号处理程序调用 |
| `agent_interrupt_pending(&agent)` | 查询是否已请求中断 |
| `agent_clear_interrupt(&agent)` | 开始下一回合前清除 |

模型请求由 libcurl 进度回调检查该标志并中止传输。bash 每 100ms 检查一次，置位时结束进程。`run_turn` 在循环入口和每个工具调用前也检查。

`run_turn` 返回 `STATUS_INTERRUPT` 后，宿主必须调用 `interrupted(&agent)`。它给缺少结果的工具调用补一条错误结果，追加一条提示，并把状态改回 `idle`。下一个回合开始前调用 `agent_clear_interrupt`。

## Skills

| 过程 | 作用 |
| --- | --- |
| `skills_list(cwd)` | 列出找到的 skill，返回 `[]Skill` |
| `skill_dirs(cwd)` | 按优先级返回查找目录 |
| `expand_skill(cwd, text)` | 展开 `/skill:名称 参数`，不是 skill 时返回 false |
| `SKILL_PREFIX` | 常量 `/skill:` |

同名 skill 由优先级高的目录覆盖优先级低的目录。系统提示词里的 `<available_skills>` 块由 `start` 自动拼入。带 `disable-model-invocation: true` 的 skill 不进模型上下文，但 `expand_skill` 仍可展开它，供宿主响应用户的 `/skill:` 输入。

## 宿主职责

以下工作不属于 SDK，宿主需要自己做。

- 安装信号处理程序，在处理器里调用 `agent_request_interrupt`。
- 设置 `context.assertion_failure_proc`。需要崩溃诊断时，把文本写到 `session_error_path(dir)`。
- 把事件渲染到终端或协议消息。
- 给 headless 运行定退出码。常见约定是成功 0，错误 1，中断 130。
- 决定并发方式。交互宿主通常在 worker 线程里调用 `submit`，主线程继续读输入。
- 在 `run_turn` 返回后显示 `Turn_Result.summary`，或者用 `agent_finish` 写入 `result.md` 和 `meta.json`。

`save_transcript(&agent, good)` 可用于手动保存。正常只追加新增 item，结构变化时整份重写。`good` 为 true 且当前没有待确认的手动编辑时，同时更新 `transcript.last_good.json`。`agent_finish` 内部会保存 transcript 和 meta。

## 其他公开接口

| 过程 | 作用 |
| --- | --- |
| `agent_workdir(&agent)` | 会话工作目录 |
| `agent_model(&agent)` | 会话模型名 |
| `agent_home(&agent)` | 会话目录 |
| `transcript_path(&agent)` | `transcript.json` 路径 |
| `agent_log(&agent, text)` | 往 `log/harness.log` 追加一行 |
| `status_line(&agent)` | 当前计数行文本 |
| `agent_finish_summary(&agent)` | 最近一次结束摘要 |
| `build_system_prompt(base, cwd, load_context)` | 单独拼系统提示词 |
| `repair_utf8(text)` | 修复 UTF-8 边界 |
| `warn(args...)` | 打印 SDK 警告到 stderr |

`Agent` 的字段（如 `cfg`、`items`、`meta`、`prompt`）是导出的，宿主可以读。直接修改这些字段不会触发保存，下一轮也不一定采纳。需要改对话内容时，改 `transcript.json`，SDK 会在下一次请求前读取并按规则采纳。

## 限制

- 只有一个工具 `bash`。
- 模型请求使用 SSE 流式。不重试。
- 不支持多 provider、上下文压缩、hooks 和 MCP。
- Windows 上 `bash` 工具只使用 Git Bash。找不到时直接报错，不退回 WSL。
- POSIX 上超时和中断只终止 shell 本身。长任务请用 `nohup` 启动并把输出写到文件。
