# omf (Oh-My-Freehand)

一个最小的 coding agent，拆成五个 Odin 包：`omf`（agent SDK）、`omf-tui`（命令行入口）、`tui`（全屏终端界面组件库）、`omf-acp`（ACP 适配器）和 `lineedit`（独立的行编辑库）。

目录结构：

- `cmd/omf-tui/main.odin`、`cmd/omf-acp/main.odin`：可执行入口的壳子，只调用对应包的 `run_cli`。
- `internal/omf`：agent SDK。实现 agent loop、会话目录、skills、bash 工具和 Responses API 客户端。它不访问终端、不读取命令行参数、不安装信号处理程序。
- `internal/tui`：全屏终端界面组件库，不导入仓库内其它包，只依赖 `core:` / `base:` 和 `vendor:commonmark`。提供终端读写与原始模式、输入解码、行差分渲染、全屏布局、会话视图、输入区、补全、Markdown、diff、主题等组件；命令清单、帮助内容、thinking 文案、加载阶段文案、页脚文案、工具名与 bash 结果格式等应用语义都不在其中，这些由 `omf-tui` 提供。
- `internal/omf-tui`：命令行与应用层。负责参数解析、会话选择、headless 运行、交互事件循环和 omf SDK 对接，界面组装使用 `tui` 的组件。
- `internal/omf-acp`：ACP（Agent Client Protocol）适配器实现，让 Zed 等支持 ACP 的编辑器通过 stdio 集成 omf。
- `internal/lineedit`：独立的行编辑库，仓库里保留但 `omf-tui` 已不再导入；交互模式改用自研的全屏输入区。

`internal` 作为 Odin 的 library collection：编译和测试都带 `-collection:omf=internal`，内部导入写成 `import "omf:omf"`、`import "omf:tui"`、`import omf_tui "omf:omf-tui"`、`import omf_acp "omf:omf-acp"`、`import "omf:lineedit"`。

`omf` 系列只用 Odin 自带库与 vendor 包；模型接口用 OpenAI Responses API，HTTP 请求使用 `vendor:curl`（libcurl），Markdown 解析使用 `vendor:commonmark`（cmark），输入区编辑原语使用 `core:text/edit`，不调用外部 `curl`。

## 编译与运行

```bash
odin build cmd/omf-tui -collection:omf=internal -out:omf.exe         # 也可以 -o:speed
./omf.exe                               # 全屏交互模式（需要 TTY）
./omf.exe -p "列出当前目录的文件"        # 单次任务，最终回复打到 stdout
./omf.exe --sessions                    # 列出会话
./omf.exe --skills                      # 列出本目录会被告知的 skills
./omf.exe -c                            # 继续本目录最近的会话
./omf.exe --resume <会话 id 前缀> -p "继续"
./omf.exe --model X --api-base Y --workdir Z -p "..."   # 只对新建会话生效

odin build cmd/omf-acp -collection:omf=internal -out:omf-acp.exe     # ACP 适配器，由编辑器启动
```

默认端点 `http://127.0.0.1:8788/v1`，api_key 默认 `sk-1234`。如果 `api_key_env`（默认 `OPENAI_API_KEY`）指向的环境变量已设置，程序优先使用该环境变量的值。Windows 上命令只在 Git Bash 里执行：按 `OMF_BASH` 环境变量、PATH 上 `git` 所在的 Git 安装目录、`ProgramFiles` / `ProgramFiles(x86)` / `LOCALAPPDATA` 的顺序查找 `bash.exe`，PATH 里的 `bash.exe` 也只在不是 WSL 启动器（`System32`、`WindowsApps`）时才用。找不到 Git Bash 时 bash 工具直接报错，不退回 WSL。其它系统用 PATH 上的 `bash` 或 `sh`。`-p` 的参数或位置参数写 `-` 时，程序从标准输入读取任务。

## 交互模式（全屏 TUI）

交互模式需要标准输入和输出都是 TTY；非 TTY 时程序报错并以 1 退出，不会退回逐行模式。界面进入备用屏，由 `Fullscreen_Renderer` 只重绘变化行，退出或 Ctrl-D 时恢复终端。

- 编辑：Enter 提交；Shift+Enter、Alt+Enter 或行尾 `\` 加 Enter 换行；Tab 补全 `/` 命令和 `/skill:名称`、Enter 接受当前建议；↑/↓ 浏览多行或历史，Ctrl-P/Ctrl-N 或 Alt+↑/↓ 在用户消息间跳转；Ctrl-A/E/B/F、Ctrl-W/U/K、选区复制/剪切（Ctrl-C/Ctrl-X，OSC 52）等常用行编辑键可用。
- 视图：Ctrl-O 展开/折叠工具输出和思考块；PgUp/PgDn 滚动；Ctrl-F 在输入为空时打开转写搜索，输入字面量、↑/↓ 切换命中、Esc 取消；鼠标可滚轮、拖滚动条、点折叠行、选择文本。支持括号粘贴和 SGR 鼠标。
- 链接：回复里的网页链接以链接色加下划线显示文字和地址，点击打开默认浏览器；SSH 会话或没有桌面环境时改为把地址复制到剪贴板。终端支持真彩色（`COLORTERM=truecolor` / `24bit`）时用调色板的 RGB 值，否则用最近的颜色。
- 运行中：模型回合在 worker 线程里执行，界面继续响应；回复和思考文本随 SSE 增量到达边收边显示，每段结束后按全文重画一次；此时 Enter 把新消息排队，当前回合结束后自动提交；Ctrl-C 在空闲时清空输入，在回合运行中中断当前回合；Ctrl-D 在空输入时退出。
- 命令：`/help` 打开可滚动帮助对话框；`/status`、`/transcript`、`/skills` 的输出写入会话视图；`/quit`（或 `/exit`、`/q`）退出。
- Markdown 由 `vendor:commonmark` 解析；终端只负责标题、列表、引用、行内样式、代码块高亮和 GFM 管道表格的布局与配色。

## 配置

用户级默认配置位于 `$OMF_HOME/config.json`（默认 `~/.omf/config.json`）。这个文件可以不存在。新建会话时，程序先读取内置默认值，再用用户级配置文件覆盖。命令行里的 `--model`、`--api-base` 和 `--workdir` 优先级最高。会话生成后，该会话的 `config.json` 就是合并后的结果。此后修改用户级配置文件不会影响已有会话。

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
  "context_files": true,
  "reasoning_effort": "max"
}
```

所有字段都能省略，省略的字段使用内置默认值。`max_turns: null` 表示不限。省略 `max_turns` 时，headless 模式默认 50，交互会话不限。文件不是合法 JSON 或不是 JSON 对象时，程序只向 stderr 写一条提示，然后继续使用内置默认值。

## 代码地图

### `internal/omf`（SDK）

| 文件 | 作用 |
| --- | --- |
| `agent.odin` | agent loop、会话状态读写、transcript 采纳、事件向外发、中断标志、meta |
| `session.odin` | 会话目录、会话级 config.json 与 `$OMF_HOME/config.json`、会话查找 |
| `prompt.odin` | system prompt 组装：Tools、Environment、全局与项目 AGENTS.md、各节拼接 |
| `skills.odin` | SKILL.md front matter、skills 查找顺序、`<available_skills>` 块、`/skill:名称` 展开 |
| `tools.odin` | bash 工具定义与执行、超时、输出截断 |
| `shell.odin`, `shell_*.odin` | 找 Git Bash / POSIX shell、把命令交给 bash、Windows Job Object 结束进程树 |
| `providers.odin` | Responses API 客户端（libcurl）、SSE 流式解析、item 构造与回复解析、空调用补齐 |
| `images.odin` | 消息里的图片路径识别、MIME 嗅探、`data:` URL |
| `json_util.odin`, `util.odin` | JSON 与文件、时间、格式化的小工具 |
| `prompt.md` | 内置的系统提示词（编译进二进制，建会话时写进会话目录） |
| `home_permissions_*.odin` | 会话根目录只对自己开放（0700） |
| `tests.odin` | SDK 侧的 `@(test)` 小测试：解析、配对、截断、编辑采纳、会话查找、图片限额 |

### `internal/omf-tui`（CLI 与应用层，包名 `omf_tui`）

入口壳子 `cmd/omf-tui/main.odin` 只调用 `omf_tui.run_cli`。界面组件由 `internal/tui` 提供。

| 文件 | 作用 |
| --- | --- |
| `cli.odin` | `run_cli` 入口：参数解析、会话选择、headless / 交互分发、崩溃诊断 |
| `app.odin` | 交互事件循环、worker 线程、键盘/鼠标/粘贴处理、命令与排队消息，调用 `tui` 组件 |
| `headless.odin` | headless 开场任务、运行、退出码、`result.md` |
| `render.odin` | headless 的朴素终端渲染：把 SDK 事件写到 stderr，并去掉控制序列 |
| `commands.odin` | 交互模式的内置命令清单和 `/help` 对话框内容 |
| `skills_display.odin` | `--skills` 与 `/skills` 的清单，供用户阅读 |
| `tool_format.odin` | omf 工具显示名、bash 结果状态行与正文解析 |
| `message.odin` | thinking 块的展示：折叠提示、token 估算、预览上限和逐行着色 |
| `interrupt.odin` | 当前会话与 Ctrl-C 中断标志，`set_active_agent` 与 `on_sigint` |
| `console_windows.odin` | Windows 控制台绑定（`AttachConsole` / `AllocConsole`）、UTF-8 代码页与控制台事件处理程序 |
| `signal_posix.odin` | POSIX 上的 Ctrl-C 信号处理程序（`core:sys/posix`） |
| `link_windows.odin`, `link_posix.odin` | 点击网页链接时用系统浏览器打开；SSH 或无桌面时返回失败，由应用层复制地址 |
| `tests.odin` | 本层的 `@(test)` 小测试：参数解析、渲染清洗、headless 续会话、信号处理、skills 横幅和交互界面流程 |

### `internal/tui`（全屏终端界面组件，包名 `tui`）

| 文件 | 作用 |
| --- | --- |
| `util.odin` | `now_ms` 和折叠提示里的展开按键配置 |
| `message.odin` | 用户消息面板渲染 |
| `fullscreen.odin` | 全屏布局、逐行绘制、置顶用户消息、对话框覆盖层、滚动条和剪贴板提取 |
| `conversation.odin` | 有界会话记录 ring、工具输出折叠、滚动锚点、消息跳转和搜索命中 |
| `renderer.odin` | 备用屏行差分绘制器与同步输出 |
| `terminal.odin`, `terminal_windows.odin`, `terminal_posix.odin` | UTF-8/ANSI 宽度、折行、裁剪，终端尺寸，原始模式和带超时读取 |
| `input_decoder.odin` | legacy 键盘、Kitty CSI-u / modifyOtherKeys、SGR 鼠标和括号粘贴解码 |
| `editor.odin`, `prompt_layout.odin` | 自研输入区：多行编辑、历史、选区和补全弹窗接入；输入行布局 |
| `autocomplete.odin` | `/` 命令与 `/skill:名称`、`@` 文件路径补全弹窗 |
| `markdown.odin`, `diff_view.odin`, `tool_card.odin`, `search.odin`, `dialog.odin`, `chrome.odin` | 对话视图组件：Markdown 渲染、diff、工具卡片、搜索、对话框、通用加载动画和页脚 |
| `links.odin` | Markdown 网页链接标记、对话行内的可点击列范围和链接地址提取 |
| `theme.odin`, `text_selection.odin`, `mouse.odin`, `mouse_interaction.odin` | 语义配色、文本选择高亮、鼠标与增强按键解析和交互 |
| `tests.odin` | 组件侧的 `@(test)` 小测试：终端工具、输入、补全、Markdown、会话视图，不依赖 `omf` |

### `internal/omf-acp`（ACP 适配器，包名 `omf_acp`）

入口壳子 `cmd/omf-acp/main.odin` 只调用 `omf_acp.run_cli`。

| 文件 | 作用 |
| --- | --- |
| `acp.odin` | `run_cli` 入口与 stdio 上的 JSON-RPC 2.0 循环、`initialize` / `session/new` / `session/prompt` / `session/cancel`、把 SDK 事件翻译成 `session/update` |
| `tests.odin` | ACP 侧的 `@(test)` 小测试：prompt 拼接、file URI、初始化结果、停止原因映射 |

### `internal/lineedit`（行编辑器）

来自 ap 项目的独立行编辑库，接口见 `internal/lineedit/README.md`。它现在不再被 `omf-tui` 导入，保留在仓库里可单独使用和测试。

依赖方向是单向的。`tui` 不导入仓库内其它包；`omf-tui` 导入 `omf` 和 `tui`；`omf-acp` 导入 `omf`。`omf` 也不包含终端、信号、参数解析或协议代码。`omf` 只导出宿主需要的类型和过程，其余内部实现用 `@(private)` 隐藏。会话格式和目录布局由 omf 自己定义，不承诺与其它实现互通。

## SDK 宿主接口

宿主用 `omf` 时只需要：

- 新建会话时，先调用 `omf.session_create(cwd, interactive)`，再调用 `omf.agent_new(dir, interactive)`。使用已有会话时，把会话目录直接传给 `omf.agent_new(dir, interactive)`。
- `omf.agent_on_event(&agent, handler, user_data)` 订阅 `omf.Agent_Event`（`Model_Call`、`Tool_Start`、`Tool_End`、`Thought`、`Thought_Delta`、`Reply`、`Reply_Delta`、`Notice`、`Error`）。SDK 只发事件，不决定怎么显示。`Reply_Delta` 和 `Thought_Delta` 是流式增量，`Reply` 和 `Thought` 在每段结束后带全文再发一次。
- `omf.start(&agent)` 读回会话状态、配置和 prompt。
- `omf.ask(&agent, text)` 添加一条用户消息。
- `omf.submit(&agent, text)` 添加消息并运行一轮。
- `omf.run_turn(&agent)` 只运行模型与工具的循环。
- `omf.interrupted(&agent)` 在中断后补齐缺失的工具结果。
- 中断由宿主发起：信号处理程序调用 `omf.agent_request_interrupt(&agent)`，循环检查 `omf.agent_interrupt_pending(&agent)`，下一轮前调用 `omf.agent_clear_interrupt(&agent)`。

`omf` 包没有 `main`。编译检查 SDK 时使用 `odin check internal/omf -collection:omf=internal -vet -no-entry-point`。设置 `context.assertion_failure_proc`、写 `last_error.txt` 和安装 Ctrl-C 处理程序都属于宿主。

## ACP（Zed 集成）

`omf-acp` 从标准输入读取，向标准输出写入，使用按行分隔的 JSON-RPC 2.0（ACP 协议 v1）。日志只写到 stderr。它支持 `initialize`、`session/new`、`session/prompt` 和 `session/cancel`。每个 ACP 会话对应一个普通的 omf 会话目录（`$OMF_HOME/sessions/<id>/`），可以用 omf-tui 查看或继续。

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

`--model` 和 `--api-base` 可以省略。省略的值来自 `$OMF_HOME/config.json` 和内置默认值。也可以写成 `--model=...` 或 `--api-base=...`。模型配置、`api_key_env`、`bash_timeout_s` 等都复用会话的 `config.json`。

ACP 侧的行为：

- `initialize` 声明协议 v1、`loadSession: false`、`promptCapabilities` 只支持文本（`image` / `audio` / `embeddedContext` 均为 `false`），不支持 MCP 和认证。
- `session/prompt` 接受 `text`、`resource_link` 和内嵌文本 `resource`。程序把 `file://` URI 转换成本地路径，模型可以用 bash 读取该文件。
- 程序把助手文字作为 `agent_message_chunk` 发出。每次 bash 调用发送一对 `tool_call` 和 `tool_call_update`，其中附带命令和截断后的输出。
- 收到 `session/cancel` 通知时，程序调用 `omf.agent_request_interrupt`。被中断的回合以 `stopReason: "cancelled"` 应答。模型出错时，程序返回 JSON-RPC 错误 `-32603`。达到 `max_turns` 时，程序返回 `max_turn_requests`。
- 一个会话同一时间只运行一个 prompt。回合在工作线程里运行，主循环继续读取输入，以接收取消请求。

## 会话目录

每个会话是 `$OMF_HOME/sessions/<id>/`（默认 `~/.omf`）下的一个目录：

| 文件 | 作用 |
| --- | --- |
| `prompt.md` | 系统提示词，启动时读一次 |
| `config.json` | 模型、api_base、api_key、workdir、超时等，启动时读一次 |
| `task.md` | headless 运行的任务 |
| `session.json` | 会话 id、cwd、创建时间 |
| `transcript.json` | 发给模型的 items。正常保存只把新增条目追加到文件末尾，结构变化时才整份重写。SDK 会在下一次请求前采纳手动改动 |
| `log/journal.jsonl` | 每次模型调用、工具调用、中断等事件 |
| `log/harness.log` | 供用户阅读的时间线 |
| `log/outputs/` | bash 的完整输出（transcript 里过长时中段被截断） |
| `log/result.md` | headless 运行的最终状态与回复 |
| `.state/meta.json` | turn、token、状态计数，以及最近一次写入的 transcript 摘要 |
| `.state/transcript.last_good.json` | 上一次被服务接受的 transcript（随新增条目增量更新，手动编辑在接受前不改写它） |
| `.state/last_error.txt` | 断言失败时的诊断 |

## Skills

一个 skill 就是一个带 `SKILL.md` 的目录，文件开头用 front matter 写 `name:` 和 `description:`（Agent Skills 格式）。查找目录按优先级从低到高如下，靠后的同名 skill 覆盖靠前的：

| 目录 | 作用 |
| --- | --- |
| `~/.agents/skills/` | 与其它 agent 共用的；只在默认 profile（`OMF_HOME` 未设置或就是 `~/.omf`）下读取，自定义 `OMF_HOME` 不读它 |
| `$OMF_HOME/skills/`（默认 `~/.omf/skills`） | 你自己的，覆盖共享目录里的同名 skill |
| `<git 根>/.agents/skills/`、`<cwd>/.agents/skills/` | 项目的 |
| `<git 根>/.omf/skills/`、`<cwd>/.omf/skills/` | 项目的，omf 专用 |

用户主目录本身不作为项目目录加入（`cwd` 或 git 根是 home 时，不会把 `~/.agents/skills` 当项目 skill 再读一遍）。

系统提示词（请求里的 `instructions`）末尾依次拼接以下各节：

- `## Tools`
- `## Environment`：OS、cwd、当前时间、git 仓库
- `## Available skills`：`<available_skills>`，列出每个 skill 的名字、描述和 `<location>`
- `## Global memory (AGENTS.md)`：`~/.agents/AGENTS.md`
- `## Project memory (路径)`：从仓库根到 cwd 各级的 `AGENTS.md`

程序把记忆文件的内容放在 `<append_context path="...">` 里，没有内容的节不出现。把 `"context_files": false` 写入 `config.json` 可以关闭这两节记忆。

带 `disable-model-invocation: true` 的 skill 不会出现在这个块里，但用户仍可以在交互模式里用 `/skill:名称` 调用它。SKILL.md 的头部被扫描上限截断、没看到闭合的 `---` 时，`disable-model-invocation` 可能没读到，这种 skill 也按不允许模型调用处理。在交互模式里输入 `/skill:名称 参数`，等同于让模型读取这个 skill 的文件并照做。`--skills` 列出找到的 skill 和查找目录。

## 图片

消息里写一个本地图片路径时，SDK 会把它作为 `input_image` part 附加到那条消息。可用的类型为 png / jpeg / gif / webp，路径可带引号或转义的空格。例如 `看看 'shot 2026-01-01.png' 里的报错`。图片类型按字节嗅探。图片超过 `image_max_bytes`（默认 4,000,000）或内容不属于这四种图片时，程序不会附加它，只向 stderr 写一条提示。

`transcript.json` 保存 Responses API 自己的 `input_image` part（`data:` URL 加 base64）。因此模型自己也能发送图片：把 `{"type": "input_image", "image_url": "data:image/png;base64,…", "detail": "auto"}` 放进某条 user message 的 `content`，下一次请求会发送它。

## 实现要点

- 单一 ReAct 循环：模型不再调用工具时这一轮就结束了，没有别的规则替它做这个决定。请求带 `stream: true`，回复增量通过 `Reply_Delta` / `Thought_Delta` 发出；服务直接回 JSON 时照常解析。不重试。
- 工具调用在执行前先写进 `transcript.json`（`good=false`，不动 `transcript.last_good.json`），每个结果返回后再写一次。保存只追加新增 item，不序列化旧内容；采纳手动编辑、拒绝后恢复、删除 reasoning、记录修复这几类结构变化才整份重写。进程在一轮中间被杀掉时，恢复后已有的结果还在，没结果的调用补一条错误结果。
- `incomplete` 回复连续出现 3 次以错误结束；原因是上下文窗口耗尽（`model_context_window_exceeded`、`context_window_exceeded`、`context_length_exceeded`）时立即以 `context_full` 结束，不执行、也不重放回复里不完整的输出。HTTP 413 按请求过大报错并提示图片占用限额，不当成上下文溢出或手动编辑被拒。
- 直连 OpenAI 官方端点（`https://api.openai.com/v1`）且模型为 `gpt-6.3-astra` 时，固定 instructions 作为第一条 developer 消息放在最前，`instructions` 字段留空，便于复用缓存前缀；其它端点、模型和本地网关保持原样。
- HTTP 请求使用 `vendor:curl`（libcurl，Windows 上链接 vendor 里自带的静态库）。程序通过 libcurl 的进度回调结束正在等待的请求。
- 内存：`omf` 里都用默认分配器分配、不逐个释放。`tui` 的会话 ring 按上限淘汰旧行并释放对应字符串，渲染帧使用临时分配器并在每帧结束释放。`omf-acp` 每次 prompt 在独立 arena 里重建 agent，回合结束后整体释放。空闲会话只保留目录和 id。运行测试时加 `-define:ODIN_TEST_TRACK_MEMORY=false`，否则会报泄漏。
- Ctrl-C：宿主（`omf-tui` 的 `install_interrupt_handler`）在 POSIX 上用 `core:sys/posix` 的 `signal`，在 Windows 上用 `SetConsoleCtrlHandler`，调用 `omf.agent_request_interrupt`。模型请求和 bash 轮询都会检查它。中断后，`omf-tui` 按正常流程补齐缺失的工具结果，并把状态改回 idle。headless 模式在中断时以退出码 130 退出，错误、`max_turns` 和 `context_full` 以 1 退出。全屏 TUI 在 raw 模式下把 Ctrl-C 当普通按键（`0x03`）解码：回合运行中中断当前回合并保留草稿，空闲时清空输入；外部信号仍然通过处理程序置中断标志。在 Windows 上 raw 模式会切到 UTF-8 代码页并启用 VT 输入；退出时恢复控制台模式、备用屏、鼠标和光标。
- 终止进程：超时或中断时，Windows 上命令放在 Job Object 里，`TerminateJobObject` 连同子进程一起结束（分配 Job 失败时退回 `taskkill /T`）；POSIX 上 `os.process_kill` 只终止 shell 本身，要运行长时间任务时请自行用 nohup 在后台启动它，并把输出写到日志文件。
- Windows 上的 bash：命令不作为 `bash -lc` 的参数直接传（Git Bash 会合并引号里的反斜杠），而是放进 `__OMF_COMMAND` 环境变量再 `eval`；超过 30000 个 UTF-16 码元时写临时脚本文件。启动 bash 时设 `CHERE_INVOKING=1`，登录 profile 不会切走 workdir。
- 手动编辑 transcript：服务接受前不改写 `transcript.last_good.json`；服务拒绝（HTTP 400，或 422 且诊断指向输入内容结构）时恢复上次被接受的版本，接上本轮新加的条目后重试一次。本轮工具执行后只在末尾追加图片的编辑接在本轮输出之后，保持已有 reasoning 的前缀不变；本轮已经有的条目在被采纳的编辑里重复出现时只在实时视图里去掉一次，被拒时仍随本轮条目补回。
- 离线编辑：恢复会话时，`transcript.json` 的摘要和 `meta.json` 里记的不一致就先从 `transcript.last_good.json` 读，下一次请求前再按手动编辑采纳；服务拒绝时新加的对话消息仍能保住。摘要用 SHA3-256 增量维护，旧会话 meta 里的 SHA-256 摘要仍能识别。每次请求和工具调用前先用文件大小和修改时间判断 `transcript.json` 是否变过，没变就跳过读取和哈希。
- Responses 回复：保留 message 的 `phase`；`input_transformations` 里标为 `removed` 的 reasoning item 从 transcript 中删掉并记入 journal。
- Windows 文件与终端：原子写改名和读取在文件被其它进程短暂占用时重试；启动时把控制台输入输出代码页设为 UTF-8，避免中文乱码。
- 崩溃诊断：断言失败或越界访问时，宿主设置的断言处理程序往 `.state/last_error.txt` 写一行诊断。随后程序按默认方式崩溃。
- 时间：会话 id 和日志时间按本地时区格式化。Windows 上用 `FileTimeToSystemTime` 和 `SystemTimeToTzSpecificLocalTime`，POSIX 上用 `localtime_r`；格式串只支持 `%Y %m %d %H %M %S` 和 `%%`，由 `internal/omf/util.odin` 的 `local_stamp` 拼出来。`meta.json` 的 `t0` 是 Unix 秒。
- git 根：向上找 `.git`（worktree 的 `.git` 文件也算），不调用 `git rev-parse`。
- transcript.json 的键序：Odin 的 map 不保序，写文件时按 key 排序。

没有的功能：

- 多 provider
- WebSocket
- ChatGPT 登录与鉴权存储
- 重试与退避
- 上下文压缩
- hooks/MCP
- 模型价格与成本
- Web 与桌面界面
- 图片保存到文件和剪贴板粘贴

## 测试与检查

```bash
odin check internal/omf -collection:omf=internal -vet -no-entry-point
odin check internal/tui -vet -no-entry-point
odin check cmd/omf-tui -collection:omf=internal -vet
odin check cmd/omf-acp -collection:omf=internal -vet
odin test internal/omf -collection:omf=internal -define:ODIN_TEST_TRACK_MEMORY=false
odin test internal/omf-tui -collection:omf=internal -define:ODIN_TEST_TRACK_MEMORY=false
odin test internal/tui -define:ODIN_TEST_TRACK_MEMORY=false
odin test internal/omf-acp -collection:omf=internal -define:ODIN_TEST_TRACK_MEMORY=false
odin test internal/lineedit -collection:omf=internal -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false
```
