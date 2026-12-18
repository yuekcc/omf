# omf (Oh-My-Freehand)

一个最小的 coding agent，拆成三个 Odin 包：

- `omf`：agent SDK。负责 agent loop、会话目录、skills、bash 工具和 Responses API 客户端，不碰终端、不读命令行参数、不装信号处理程序。
- `omf-tui`：命令行与交互入口。负责参数解析、交互循环、headless 运行、终端输出、Ctrl-C 和结果文件。
- `omf-acp`：ACP（Agent Client Protocol）适配器，让 Zed 等支持 ACP 的编辑器通过 stdio 集成 omf。

依赖只有 Odin 自带库（`core`）和 vendor 库。模型接口用 OpenAI Responses API，HTTP 请求走 `vendor:curl`（libcurl），不调用外部 `curl`。

## 编译与运行

```bash
odin build omf-tui -out:omf.exe         # 也可以 -o:speed
./omf.exe                               # 交互模式
./omf.exe -p "列出当前目录的文件"        # 单次任务，最终回复打到 stdout
./omf.exe --sessions                    # 列出会话
./omf.exe --skills                      # 列出本目录会被告知的 skills
./omf.exe -c                            # 继续本目录最近的会话
./omf.exe --resume <会话 id 前缀> -p "继续"
./omf.exe --model X --api-base Y --workdir Z -p "..."   # 只对新建会话生效

odin build omf-acp -out:omf-acp.exe     # ACP 适配器，由编辑器启动
```

默认端点 `http://127.0.0.1:8788/v1`，api_key 默认 `sk-1234`。设置了 `api_key_env`（默认 `OPENAI_API_KEY`）指向的环境变量时优先用它。Windows 上如果 `C:\Program Files\Git\bin\bash.exe` 存在就用它执行命令，否则用 PATH 里的 `bash` 或 `sh`。任务写 `-` 从标准输入读。

## 配置

用户级默认配置在 `$OMF_HOME/config.json`（默认 `~/.omf/config.json`），这个文件可有可无。新建会话时先取内置默认值，再用它覆盖，最后套上命令行里的 `--model` / `--api-base` / `--workdir`。会话生成后，它的 `config.json` 就是合并后的结果；之后再改全局文件，已有会话不受影响。

```json
{
  "model": "deepseek-v4.1-flash",
  "api_base": "http://127.0.0.1:8788/v1",
  "api_key_env": "OPENAI_API_KEY",
  "bash_timeout_s": 120,
  "tool_output_max_chars": 40000,
  "max_turns": null,
  "request_timeout_s": 600,
  "image_max_bytes": 4000000,
  "status_line": true,
  "reasoning_effort": "max"
}
```

所有字段都能省略，缺的用内置默认值。`max_turns: null` 是不限；不写时 headless 默认 50，交互会话不限。文件不是合法 JSON 或者不是对象时，只在 stderr 提示一句，然后继续用内置默认值。

## 代码地图

### `omf`（SDK）

| 文件 | 作用 |
| --- | --- |
| `agent.odin` | agent loop、会话状态读写、transcript 采纳、事件向外发、中断标志、meta |
| `session.odin` | 会话目录、会话级 config.json 与 `$OMF_HOME/config.json`、会话查找 |
| `skills.odin` | SKILL.md front matter、skills 查找顺序、system prompt 分节、`/名称` 展开 |
| `tools.odin` | bash 工具定义与执行、超时、输出截断 |
| `providers.odin` | Responses API 客户端（libcurl）、item 构造与回复解析、空调用补齐 |
| `images.odin` | 消息里的图片路径识别、MIME 嗅探、`data:` URL |
| `json_util.odin`, `util.odin` | JSON 与文件、时间、格式化的小工具 |
| `prompt.md` | 内置的系统提示词（编译进二进制，建会话时写进会话目录） |
| `home_permissions_*.odin` | 会话根目录只对自己开放（0700） |
| `tests.odin` | SDK 侧的 `@(test)` 小测试：解析、配对、截断、编辑采纳、会话查找、图片限额 |

### `omf-tui`（CLI / TUI）

| 文件 | 作用 |
| --- | --- |
| `main.odin` | 参数解析、会话选择、headless / 交互入口、Ctrl-C 处理、崩溃诊断 |
| `headless.odin` | headless 开场任务、运行、退出码、`result.md` |
| `render.odin` | 朴素终端渲染：把 SDK 事件打到 stdout 或 stderr，并去掉控制序列 |
| `skills_display.odin` | `--skills` 与 `/skills` 的人看清单 |
| `console_windows.odin` | Windows 控制台绑定（`AttachConsole` / `AllocConsole`）与控制台事件处理程序 |
| `tests.odin` | TUI 侧的 `@(test)` 小测试：参数解析、渲染清洗、信号处理、headless 续会话 |

### `omf-acp`（ACP 适配器）

| 文件 | 作用 |
| --- | --- |
| `main.odin` | stdio 上的 JSON-RPC 2.0 循环、`initialize` / `session/new` / `session/prompt` / `session/cancel`、把 SDK 事件翻译成 `session/update` |
| `tests.odin` | ACP 侧的 `@(test)` 小测试：prompt 拼接、file URI、初始化结果、停止原因映射 |

依赖方向是单向的：`omf-tui` 和 `omf-acp` 导入 `omf`，`omf` 不引用它们，也不包含终端、信号、参数解析或协议代码。`omf` 只导出宿主需要的类型和过程，其余内部实现用 `@(private)` 隐藏；会话格式和目录布局由 omf 自己定义，不承诺与其它实现互通。

## SDK 宿主接口

宿主用 `omf` 时只需要：

- `omf.session_create(cwd, interactive)` 或已有的会话目录，然后 `omf.agent_new(dir, interactive)`。
- `omf.agent_on_event(&agent, handler, user_data)` 订阅 `omf.Agent_Event`（`Model_Call`、`Tool_Start`、`Tool_End`、`Reply`、`Notice`、`Error`）。SDK 只发事件，不决定怎么显示。
- `omf.start(&agent)` 读回会话状态、配置和 prompt；`omf.ask(&agent, text)` 加一条用户消息；`omf.submit(&agent, text)` 加消息并跑一轮；`omf.run_turn(&agent)` 只跑模型/工具循环。`omf.interrupted(&agent)` 在中断后补齐缺失的工具结果。
- 中断由宿主发起：信号处理程序调用 `omf.agent_request_interrupt(&agent)`，循环检查 `omf.agent_interrupt_pending(&agent)`，下一轮前调用 `omf.agent_clear_interrupt(&agent)`。

`omf` 包没有 `main`；编译检查 SDK 用 `odin check omf -vet -no-entry-point`。设置 `context.assertion_failure_proc`、写 `last_error.txt`、安装 Ctrl-C 处理程序都属于宿主。

## ACP（Zed 集成）

`omf-acp` 从标准输入读、往标准输出写，使用按行分隔的 JSON-RPC 2.0（ACP 协议 v1）。日志只写到 stderr。支持 `initialize`、`session/new`、`session/prompt`、`session/cancel`；每个 ACP 会话对应一个普通的 omf 会话目录（`$OMF_HOME/sessions/<id>/`），可以用 omf-tui 查看或继续。

Zed 的 `settings.json` 示例：

```json
{
  "agent_servers": {
    "omf": {
      "type": "custom",
      "command": "/absolute/path/to/omf-acp.exe",
      "args": ["--model", "deepseek-v4.1-flash", "--api-base", "http://127.0.0.1:8788/v1"],
      "env": {}
    }
  }
}
```

`--model` 和 `--api-base` 可省略，缺的从 `$OMF_HOME/config.json` 和内置默认值来；也可以写 `--model=...` / `--api-base=...`。模型配置和 `api_key_env`、`bash_timeout_s` 等都复用会话的 `config.json`。

ACP 侧的行为：

- `initialize` 声明协议 v1、`loadSession: false`、`promptCapabilities` 只支持文本（`image` / `audio` / `embeddedContext` 均为 `false`），不支持 MCP 和认证。
- `session/prompt` 接受 `text`、`resource_link` 和内嵌文本 `resource`；`file://` URI 会转成本地路径，方便模型用 bash 读文件。
- 助手文字作为 `agent_message_chunk` 发出；每次 bash 调用发一对 `tool_call` / `tool_call_update`，附带命令和截断后的输出。
- `session/cancel` 通知调用 `omf.agent_request_interrupt`，被打断的回合以 `stopReason: "cancelled"` 应答；模型出错时返回 JSON-RPC 错误 `-32603`；`max_turns` 到达时返回 `max_turn_requests`。
- 一个会话同一时间只跑一个 prompt；回合在工作线程里跑，主循环继续读输入以接收取消。

## 会话目录

每个会话是 `$OMF_HOME/sessions/<id>/`（默认 `~/.omf`）下的一个文件夹：

| 文件 | 作用 |
| --- | --- |
| `prompt.md` | 系统提示词，启动时读一次 |
| `config.json` | 模型、api_base、api_key、workdir、超时等，启动时读一次 |
| `task.md` | headless 运行的任务 |
| `session.json` | 会话 id、cwd、创建时间 |
| `transcript.json` | 发给模型的 items，每轮后重写；手动改动会在下一次请求前被采纳 |
| `log/journal.jsonl` | 每次模型调用、工具调用、中断等事件 |
| `log/harness.log` | 人看的时间线 |
| `log/outputs/` | bash 的完整输出（transcript 里过长时中段被截断） |
| `log/result.md` | headless 运行的最终状态与回复 |
| `.state/meta.json` | turn、token、状态计数 |
| `.state/transcript.last_good.json` | 上一次确认可用的 transcript |
| `.state/last_error.txt` | 断言失败时的诊断 |

## Skills

一个 skill 就是一个带 `SKILL.md` 的目录，文件开头用 front matter 写 `name:` 和 `description:`（Agent Skills 格式）。查找目录按顺序如下，靠后的同名 skill 覆盖靠前的：

| 目录 | 作用 |
| --- | --- |
| `$OMF_HOME/skills/`（默认 `~/.omf/skills`） | 你自己的 |
| `~/.agents/skills/` | 与其它 agent 共用的 |
| `<git 根>/.agents/skills/`、`<cwd>/.agents/skills/` | 项目的 |
| `<git 根>/.omf/skills/`、`<cwd>/.omf/skills/` | 项目的，omf 专用 |

系统提示词（请求里的 `instructions`）末尾拼接：
`## Tools`、`## Environment`（OS、cwd、当前时间、git 仓库）、`## Available skills`（`<available_skills>`，列出每个 skill 的名字、描述和 `<location>`）、`## Global memory (AGENTS.md)`（`~/.agents/AGENTS.md`）以及 `## Project memory (路径)`（从仓库根到 cwd 各级的 `AGENTS.md`/`CLAUDE.md`）。没有内容的节不出现。

带 `disable-model-invocation: true` 的 skill 不会进这个块，但人还是能在交互模式里用 `/名称` 调用。在交互模式里发 `/名称 参数`，等于让模型读这个 skill 的文件并照做。`--skills` 列出找到的 skill 和查找目录。

## 图片

消息里写一个本地图片路径（png / jpeg / gif / webp，可带引号或转义的空格），它就会作为 `input_image` part 附在那条消息上。比如 `看看 'shot 2026-01-01.png' 里的报错`。图片类型按字节嗅探；超过 `image_max_bytes`（默认 4,000,000）或者内容不属于这四种图片的不会被附加，只在 stderr 提示一句。

`transcript.json` 里存的就是 Responses API 自己的 `input_image` part（`data:` URL 加 base64），所以模型也能自己发图：把 `{"type": "input_image", "image_url": "data:image/png;base64,…", "detail": "auto"}` 放进某条 user message 的 `content`，下一轮就会带出去。

## 实现要点

- 单一 ReAct 循环：模型不再调用工具时这一轮就结束了，没有别的规则替它做这个决定。不流式、不重试。
- HTTP 请求走 `vendor:curl`（libcurl，Windows 上链接 vendor 里自带的静态库）。中断请求通过 libcurl 的进度回调打断等待中的请求。
- 内存：`omf` 里都用默认分配器分配、不逐个释放；`omf-tui` 进程很短命。`omf-acp` 每次 prompt 在独立 arena 里重建 agent，回合结束整块释放；空闲会话只留目录和 id。跑测试要加 `-define:ODIN_TEST_TRACK_MEMORY=false`，否则会报泄漏。
- Ctrl-C：宿主（`omf-tui`）用 C 库的 `signal` 或 Windows 的 `SetConsoleCtrlHandler` 调用 `omf.agent_request_interrupt`。模型请求和 bash 轮询都会检查它。打断后照常补结果，把状态改回 idle，headless 退出码 130。提示符上按 Ctrl-C 只清掉当前这一行。Windows 交互模式下没有控制台时，先 `AttachConsole` 父进程的控制台，失败就 `AllocConsole` 新建一个并恢复原来的标准句柄。
- 杀进程：超时或打断时 `os.process_kill` 只杀 shell 本身。要跑长时间任务，请自己 nohup 到后台并写日志。
- 崩溃诊断：断言或越界失败时，宿主设置的断言处理程序先往 `.state/last_error.txt` 写一行诊断，然后按默认方式崩溃。
- 时间：会话 id 和日志时间用 C 库的 `localtime`/`strftime`（本地时区），`meta.json` 的 `t0` 是 Unix 秒。
- git 根：向上找 `.git`（worktree 的 `.git` 文件也算），不调用 `git rev-parse`。
- transcript.json 的键序：Odin 的 map 不保序，写文件时按 key 排序。

没有的：多 provider、流式与 WebSocket、ChatGPT 登录与鉴权存储、重试与退避、上下文压缩、hooks/MCP、模型价格与成本、Web 与桌面界面、富终端渲染、图片落盘与剪贴板粘贴。

## 测试与检查

```bash
odin check omf -vet -no-entry-point
odin check omf-tui -vet
odin check omf-acp -vet
odin test omf -define:ODIN_TEST_TRACK_MEMORY=false
odin test omf-tui -define:ODIN_TEST_TRACK_MEMORY=false
odin test omf-acp -define:ODIN_TEST_TRACK_MEMORY=false
```
