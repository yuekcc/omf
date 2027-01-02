# omf 关键流程

本文按代码实际实现整理 omf 的主要流程。模块划分、文件作用与配置字段见仓库根目录 `README.md`，这里只说明流程怎么走。

## 1. 包结构与依赖方向

```
cmd/omf-tui  ──►  internal/omf-tui  ──►  internal/tui（仅依赖 core/base/vendor）
                        │
                        └─────────────►  internal/omf
cmd/omf-acp  ──►  internal/omf-acp   ──►  internal/omf
internal/lineedit（独立保留，当前无人导入）
```

- `omf` 是 agent SDK：agent loop、会话目录、skills、bash 工具、Responses API 客户端。不接触终端、命令行参数、信号和协议。
- `omf-tui` 是 CLI 与应用层：参数解析、会话选择、headless 运行、交互事件循环。
- `tui` 是全屏界面组件库，不导入仓库内其它包。
- `omf-acp` 是 ACP 适配器，把 SDK 事件翻译成 JSON-RPC 通知。
- 编译统一带 `-collection:omf=internal`，内部导入写作 `import "omf:omf"`。

## 2. 启动流程（omf-tui）

入口 `cmd/omf-tui/main.odin` 只调用 `omf_tui.run_cli(argv)`：

1. 设置 `context.assertion_failure_proc = omf_assertion_failure`，断言失败时把诊断写进会话的 `.state/last_error.txt` 再按默认方式崩溃。
2. 安装 Ctrl-C 处理程序（`install_interrupt_handler`）。
3. `run(argv)` 解析参数：
   - `-h/--help`、`--version`、`--sessions`、`--skills` 直接输出并返回 0。
   - `--resume ID` 按前缀唯一匹配会话；`-c` 取当前 cwd 的最近会话。两者都命中已有会话时，`--model/--api-base/--workdir` 只提示不生效。
   - 任务来自 `-p`，其次位置参数，值为 `-` 时从 stdin 读全部内容。
4. 没有命中的会话时调用 `omf.session_create(cwd, !has_task)` 建新会话，再用 `session_apply_overrides` 写入命令行覆盖项（仅对新会话）。
5. 创建 `Agent`，`agent_new(dir, interactive)`，并 `set_active_agent(agent)` 供信号处理程序使用。
6. 有任务 → 写 `task.md`，进入 headless；无任务 → 进入全屏交互 `app_run`。

```mermaid
flowchart TD
    A[run_cli] --> B[安装断言处理与信号处理]
    B --> C[parse_args]
    C -->|--sessions / --skills / -h / --version| D[打印并返回]
    C --> E{有 --resume 或 -c?}
    E -->|命中| F[已有会话目录]
    E -->|未命中/未指定| G[session_create 新会话]
    G --> H[session_apply_overrides]
    F --> I[agent_new]
    H --> I
    I --> J{有任务?}
    J -->|是| K[run_headless]
    J -->|否| L[app_run 全屏交互]
```

## 3. 配置与会话目录

### 配置合并

- 新建会话：`default_config(workdir, interactive)` → 叠加 `$OMF_HOME/config.json` → 叠加命令行覆盖 → 写入会话 `config.json`。之后改用户级配置不影响已有会话。
- 打开已有会话：`agent.start` 里的 `load_config` 只读会话自己的 `config.json`，缺字段用默认值补齐；文件不是合法 JSON 对象时追加一条 harness 提示并用默认值。
- `api_key` 取值顺序：环境变量 `api_key_env`（默认 `OPENAI_API_KEY`）非空优先，其次配置里的 `api_key`。
- headless 会话默认 `max_turns = 50`，交互会话默认 `max_turns = null`（不限）。

### 会话目录

会话根目录为 `$OMF_HOME/sessions/<YYYYMMDD-HHMMSS-6位随机>/`（`OMF_HOME` 默认 `~/.omf`，权限 0700）。目录内文件：

| 文件 | 写入时机 |
| --- | --- |
| `prompt.md` | 建会话时写入内置模板；启动时读一次并替换 `{transcript_path}`、`{image_part}` 占位符 |
| `config.json` | 建会话 / 覆盖参数时 |
| `session.json` | 建会话时（id、cwd、created、interactive） |
| `task.md` | headless 启动前 |
| `transcript.json` | 每次模型接受的请求后、每个工具调用前后保存，正常只追加新增 item |
| `.state/meta.json` | 每次 `save_transcript` 与结束时 |
| `.state/transcript.last_good.json` | 被服务接受的 transcript 备份 |
| `log/journal.jsonl` | 模型调用、工具调用、编辑、中断、结束等结构化记录 |
| `log/harness.log` | 人读时间线 |
| `log/outputs/t<轮次>_c<序号>.txt` | bash 完整输出 |
| `log/result.md` | `agent_finish` 写入最终状态与摘要 |

## 4. 系统提示词构建

`start` 依次执行：`load_state` → `load_config` → `load_prompt` → `build_system_prompt`。组装逻辑在 `internal/omf/prompt.odin`，skill 清单在 `internal/omf/skills.odin`，工具说明在 `internal/omf/tools.odin`。

`build_system_prompt(base, cwd, load_context)` 在 `prompt.md` 正文后按顺序拼接：

1. `## Tools`：bash 的名称、说明与参数 JSON Schema。
2. `## Environment`：OS、cwd、当前本地时间、是否 git 仓库。
3. `## Available skills`：`<available_skills>` 块，只含每个 skill 的 name、description、location；带 `disable-model-invocation: true` 的 skill 不出现。
4. `## Global memory (AGENTS.md)`：`~/.agents/AGENTS.md`，内容包在 `<append_context>` 里。
5. `## Project memory (路径)`：从 git 根到 cwd 各级目录的 `AGENTS.md`，由外往里。

`context_files: false` 时跳过第 4、5 节；没有内容的节不出现。

Skill 查找目录按优先级从低到高：`~/.agents/skills`（仅默认 profile）→ `$OMF_HOME/skills` → `<git根>/.agents/skills`、`<git根>/.omf/skills` → `<cwd>/.agents/skills`、`<cwd>/.omf/skills`，同名时后者覆盖前者。SKILL.md 只解析开头 `---` 之间的 `key: value`；扫描上限内没看到闭合 `---` 时，按禁止模型调用处理。

## 5. Agent 回合循环（run_turn）

核心是一次 ReAct 循环：`run_turn` 反复调用模型，执行模型请求的工具调用，直到模型不再调用工具、出现终止条件或被中断。模型请求走 SSE 流式，增量通过 `Reply_Delta` / `Thought_Delta` 事件交给宿主，整段结束后再用 `Reply` / `Thought` 发全文。不重试。

```mermaid
flowchart TD
    S[run_turn 开始] --> A{中断 pending?}
    A -->|是| RI[返回 interrupt]
    A -->|否| MT{达到 max_turns?}
    MT -->|是| RM[返回 stopped_max_turns]
    MT -->|否| E1[load_transcript_if_edited 采纳手动编辑]
    E1 --> E2[flush_notes 把攒下的提示变成 developer 消息]
    E2 --> E3[turn+1，发 Model_Call 事件，记录 step_len]
    E3 --> C[call_model 发 Responses 请求]
    C -->|失败| F{中断 pending?}
    F -->|是| RI
    F -->|否| RJ{revert_rejected_edit 恢复被拒的手动编辑?}
    RJ -->|恢复了| E1
    RJ -->|否| RE[返回 error + failure_text]
    C -->|成功| OK[清除 edited_pending / edit_tail，记录 token 与延迟]
    OK --> T{input_transformations 有 removed?}
    T -->|是| PR[从 transcript 删掉对应 reasoning item]
    T -->|否| TH
    PR --> TH
    TH[取出 thought 发 Thought 事件] --> CTX{上下文窗口耗尽?}
    CTX -->|是| CF[只保留本轮 user 消息并保存，返回 context_full]
    CTX -->|否| EMP{无 text 无调用且非 incomplete?}
    EMP -->|是| EMR{连续 3 次?}
    EMR -->|是| RE3[返回 error]
    EMR -->|否| SL[等待 200ms 后重试]
    SL --> E1
    EMP -->|否| INC{incomplete?}
    INC -->|是| IN3{连续 3 次?}
    IN3 -->|是| RE4[返回 error]
    IN3 -->|否| INN[追加 harness 提示，继续处理已取出的 item]
    INC -->|否| APP[把 digest.items 追加进 transcript]
    INN --> APP
    APP --> TXT[有 text 则记 journal 并发 Reply 事件]
    TXT --> CALLS{有工具调用?}
    CALLS -->|是| SM[save_mid_turn 先把调用写盘]
    SM --> LOOP[逐个 run_tool_call，每次后 save_mid_turn]
    LOOP --> L2[本轮内再采纳一次手动编辑，追加状态行，save_transcript]
    CALLS -->|否| L2
    L2 --> DONE{无调用且非 incomplete?}
    DONE -->|是| RET[返回 done/replied + 文本]
    DONE -->|否| A
```

关键判定细节：

- `incomplete` 且原因属于上下文窗口耗尽（`model_context_window_exceeded`、`context_window_exceeded`、`context_length_exceeded`）时立即返回 `context_full`，不执行也不重放不完整的输出；只把本轮 digest 里的 user 消息保存进 transcript。
- `incomplete` 连续 3 次以 error 结束；其它空回复（无 text、无调用、非 incomplete）连续 3 次也以 error 结束。
- `status_line: true` 时，每个有工具调用的步骤结束后追加一条包含 turn、上下文 token、累计 token 和耗时的 harness 提示。
- 返回状态：`done`（headless 正常结束）、`replied`（交互会话正常结束）、`error`、`stopped_max_turns`、`interrupt`、`context_full`。

### submit / ask / interrupted

- `ask(agent, text)`：调用 `find_images` 扫描消息里的本地图片路径（png/jpeg/gif/webp，按字节嗅探 MIME，受限 `image_max_bytes`），把成功的图片作为 `input_image` part 拼进 user 消息，超限或非法图片只发 Notice。随后写 journal。
- `submit(agent, text)`：`load_transcript_if_edited` → `flush_notes` → `ask` → 状态置 `running` 并保存 transcript → `run_turn` → 根据结果更新 `meta.status` 并存 `meta.json`。
- `interrupted(agent)`：为 transcript 里没有结果的 `function_call` 补一条 `[interrupted by the user before this finished]` 的 `function_call_output`，追加一条 harness 提示，状态改回 `idle` 并保存。

## 6. Transcript 持久化与手动编辑采纳

`transcript.json` 保存 Responses API 原生的 item 数组（`{"items": [...]}`），模型看到和能改的就是发出去的东西。

### 保存

`save_transcript(agent, good)`：

1. 写 `transcript.json`。items 只是追加时，把新 item 编成块写到收尾后缀原来所在的位置，再补上后缀并截断文件；结构变化（采纳编辑、拒绝后恢复、删除 reasoning、启动时补工具结果）时整份重写并原子替换。新格式固定为 `TRANSCRIPT_HEAD` + 若干 item 块 + `TRANSCRIPT_TAIL`，所以整份重写和追加得到同样的字节布局。
2. SHA3-256 上下文只维护收尾后缀之前的内容，追加时更新新增字节，算摘要时再补后缀；记录到 `agent.transcript_sha` 和 `meta.transcript_sha`，更新 `saved_len`。旧会话 meta 里的 SHA-256 摘要只在启动时用来识别未改动内容。
3. `good && !edited_pending` 时更新 `.state/transcript.last_good.json`；能确认旧备份是当前 items 的前缀且文件没被改过时同样只追加新 item，否则整份重写。
4. 记录文件大小和修改时间，写 `.state/meta.json`。

`save_mid_turn`（工具调用前、每个结果后）以 `good=false` 保存，并在保存前先调用 `load_transcript_if_edited(mid_turn = true)`。

### 采纳编辑

`load_transcript_if_edited` 在每次请求前、每个工具调用后调用：

1. 先用文件大小和修改时间与上次写出时比较，相同则直接返回。变了才读文件并比较 SHA3-256 摘要；与 `transcript_sha` 相同则返回。
2. 把文件解析成 items（支持 `{"items": [...]}` 或直接数组，JSON5）。解析失败只追加一条 harness 提示，视为编辑无效。
3. 计算本轮还没写进文件的 tail：通常从 `saved_len` 起；本轮工具执行中（`mid_turn && has_step_len`）从 `step_len` 起。
4. 第一次采纳时把 tail 存入 `edit_tail`；后续编辑保留它，以便被服务拒绝时能恢复本轮的输出。实时视图里去掉与编辑后文件重复的条目，避免重复显示。
5. 特例：`mid_turn` 时若编辑只是在文件末尾追加了图片消息，且文件已有前缀与内存一致，就把本轮输出接在编辑后的文件之后，保持已有 reasoning 的前缀不变。
6. 标记 `edited_pending = true`，`meta.transcript_edits += 1`，写 journal 并发 Notice。

### 恢复与拒绝

```mermaid
flowchart LR
    A[启动时 load_state] --> B{transcript.json 的 sha<br/>等于 meta.transcript_sha?}
    B -->|是| C[直接读 transcript.json]
    B -->|否| D[先从 transcript.last_good.json 读]
    D --> E[下一次请求前按手动编辑采纳]
    C --> F{解析成功?}
    F -->|否| D2[退回 last_good，sha 置空]
```

- 续会话时 `start` 调用 `provider_pair_calls` 为缺少结果的 `function_call` 就地补错误结果，并记一条 harness 提示。
- 服务拒绝编辑（HTTP 400，或 HTTP 422 且诊断同时提到 input/messages 与 schema 类错误）时，`revert_rejected_edit` 用 `transcript.last_good.json` 加 `edit_tail` 重建 transcript，写 journal、重置 `edited_pending`，返回 true 让循环重试一次。HTTP 413 不按编辑被拒处理，而是作为请求过大报错。

## 7. 模型请求与响应解析

`call_model` 调 `provider_call`，参数来自 `agent.cfg`、`items`、`tools`、`prompt`、凭据和中断标志。

### 请求构造（provider_body）

- `provider_sendable`：对 `message` 和 `function_call` 类型的 item 去掉 `id` 字段（`store=false` 下不可引用）。
- 请求体：`model`、`instructions`、`tools`、`store: false`、`stream: true`、可选 `reasoning: {effort}`、`input`。
- 特例：模型为 `gpt-6.3-astra` 且 `api_base` 为官方 `https://api.openai.com/v1` 时，把 `instructions` 作为第一条 developer 消息放进 `input` 最前，`instructions` 字段留空，便于复用缓存前缀。

### 发送与解析

- 使用 `vendor:curl` 的 easy handle 向 `<api_base>/responses` POST JSON。写入回调把响应字节收进 `Curl_Sink`，同时交给 `SSE_State` 按行解析。第一段字节以 `{` 或 `[` 开头时按普通 JSON 留给 `parse_response`，否则按 SSE 处理：`response.output_text.delta` 转成 `Reply_Delta`，`response.reasoning_summary_text.delta` / `response.reasoning_text.delta` 转成 `Thought_Delta`，`response.completed` / `response.incomplete` / `response.failed` 里的 `response` 对象作为最终回复，`response.output_item.done` 用于缺少终结事件时拼出回复。写入回调也检查中断标志；进度回调同样检查，置位时中止传输；设置 `INPROGRESS`/`TIMEOUT_MS`、`FOLLOWLOCATION`、`NOSIGNAL`。
- 中断导致失败时返回 `status=0, "interrupted"`；其它传输错误返回 `no answer from <url>: ...`。
- `parse_response`：HTTP >= 400 直接作为 `Api_Error`；响应不是合法 JSON、不是对象、或含非空 `error` 字段都按失败处理。SSE 下的 `error` 事件和非空 `error` 字段也按失败处理。

### 回复解析（provider_digest）

遍历 `output` 数组：

- `message`：保留 `role` 和 `phase`；把 `refusal` part 转成 `output_text`；`output_text` 文本累加成助手文字。
- `function_call`：保留 `id`、`call_id`、`name`、`arguments`，同时记入待执行的 `calls`。
- `reasoning`：原样留在 items 里；从 `summary[].summary_text` 或 `content[].reasoning_text` 提取可显示的思考文本。
- 其它 item 原样保留。

`input_transformations` 中类型为 `reasoning` 且 `action == "removed"` 的条目，会从 transcript 和 `edit_tail` 中删除对应 id 的 reasoning item，并写 journal。

失败文案（`failure_text`）：401 提示密钥被拒，413 提示请求过大并建议减少图片，其余带 HTTP 状态和截断的响应体。

## 8. 工具执行（bash）

当前只有一个工具 `bash`。`run_tool_call` 的流程：

1. 解析 `arguments`（JSON5）；解析失败或 `invalid_arguments` 判定缺 `command`、类型不对时，不执行，直接把错误文本作为结果。
2. 记录 `meta.tool_calls`，写 journal，发 `Tool_Start` 事件（命令文本附带在事件里）。
3. 调 `run_bash`：
   - `timeout_s` 取参数值（数字、全数字字符串或 `null`），否则用 `cfg.bash_timeout_s`；合法范围 1..86400。
   - 确保 `workdir` 存在；`find_bash` 找 shell（Windows 只认非 WSL 的 Git Bash，POSIX 找 `bash`/`sh`）。
   - `shell_invocation` 准备 argv 和环境：Windows 上命令通过 `__OMF_COMMAND` 环境变量加 `eval` 传入，超过 30000 个 UTF-16 码元时写临时脚本；启动时设 `CHERE_INVOKING=1`。
   - 打开 `log/outputs/tNNN_cN.txt`，写入 `$ <命令>` 文件头，把 stdout/stderr 都重定向到该文件，stdin 为空。
   - 轮询 `os.process_wait(process, 100ms)`：每个周期检查中断标志，中断则 `job_kill` 并返回 interrupted；超过超时时间也 `job_kill` 并标记 killed。Windows 的 `job_attach`/`job_kill` 使用 Job Object 结束整棵进程树（分配失败退回 `taskkill /T`），POSIX 只终止 shell 本身。
   - 读回输出文件：超过 4MB 时只读头尾各 2MB 并插入省略说明；去掉文件头；按 `tool_output_max_chars` 做中段截断（`truncate_middle`，保留完整文件路径）；末尾追加 `[exit N, X.Xs]` 或 `[killed after Ns timeout]`。
   - 记 journal `tool_result`。
4. 把结果作为 `function_call_output` 追加进 transcript，发 `Tool_End` 事件。

## 9. 中断处理

- SDK 只提供一个原子标志：`agent_request_interrupt` 置位，`agent_interrupt_pending` 读取，`agent_clear_interrupt` 清除。
- 模型请求由 libcurl 进度回调检查该标志并中止传输；bash 由 100ms 轮询检查并杀进程；`run_turn` 的循环入口和每个工具调用前也检查。
- `omf-tui` 的信号处理程序 `on_sigint` 置 `sigint_flag` 并直接对当前 `active_agent` 调用 `agent_request_interrupt`。POSIX 用 `signal`，Windows 用 `SetConsoleCtrlHandler`。
- 全屏 TUI 在 raw 模式下把 Ctrl-C 当普通按键：回合运行中请求中断当前回合并保留草稿；空闲时清空输入；有选区时先复制到剪贴板。外部信号走 `sigint_flag`，交互循环读到后同样置中断标志。
- headless 中被中断时：`run_headless` 调用 `omf.interrupted` 补齐工具结果，`agent_finish` 写 `interrupt` 状态，退出码 130。

## 10. Headless 流程

`run_headless(agent, task)`：

1. `prepare_headless_task`：`omf.start` 读回状态/配置/提示词 → `omf.ask(task)` → `save_transcript`。
2. 写 `harness.log` 起始行。
3. `omf.run_turn(agent)`。
4. 按结果收尾：
   - `interrupt`：`interrupted` + `agent_finish("interrupt", ...)` + 清除中断标志，退出码 130。
   - `error` / `stopped_max_turns` / `context_full`：`agent_finish` 写状态和摘要，退出码 1。
   - `done`：`agent_finish`，退出码 0。

输出分发：`log/result.md` 由 `agent_finish` 写入；`renderer_event` 把 SDK 事件以朴素文本写到 stderr，所有输出经 `clean` 去掉 ANSI 控制序列；`cli.run` 最后把最终摘要打印到 stdout（成功）或 stderr（失败）。

## 11. 交互模式（全屏 TUI）

### 进入与退出

`app_run(agent)`：

1. 检查 stdin 和 stdout 都是 TTY，否则报错返回 1。
2. `omf.start(agent)`；`tui.enter_raw_mode()`；写备用屏、括号粘贴、增强按键和鼠标启用序列。
3. `app_init`：初始化主题、会话视图 `Conversation_View`、输入区 `Editor_State`、行差分绘制器、输入解码器、搜索状态，补全列表加入内置命令和 `/skill:<名称>`，并注册 `worker_event_handler`。
4. 写开场横幅（新会话/续会话、模型、workdir、transcript 路径、skills 列表）。
5. 主循环 `for !app.quit`，退出时 `leave_raw_mode`、恢复备用屏和光标，`app_wait_worker` 等待正在运行的回合结束（期间请求中断并泵事件）。

### 事件循环与 worker 线程

模型回合在独立 worker 线程里跑 `omf.submit`，界面线程不阻塞：

```mermaid
sequenceDiagram
    participant U as 用户按键
    participant UI as 主循环 app_run
    participant TH as worker 线程
    participant OM as omf.Agent
    U->>UI: Enter 提交
    UI->>UI: app_submit_prompt（命令处理 / /skill 展开 / 入历史）
    alt 回合运行中
        UI->>UI: 加入 queued 队列，页脚显示排队预览
    else 空闲
        UI->>TH: app_start_turn 创建 Turn_Job 线程
    end
    TH->>OM: omf.submit(agent, message)
    OM-->>UI: 事件 handler 加锁追加到 pending_events
    UI->>UI: 每轮循环 app_pump_events 交换缓冲并处理
    TH-->>UI: 追加 turn_done 事件
    UI->>UI: app_finish_turn 收尾，若有 queued 则立即启动下一条
```

- 事件在 `worker_event_handler` 里克隆字符串并加锁追加到 `pending_events`；`app_pump_events` 与 `pump_buffer` 交换缓冲后逐条 `app_process_ui_event`，避免处理时持锁。
- 处理映射：`model_call` 切加载动画为 Thinking；`thought_delta` / `reply_delta` 累积到 live 缓冲，`app_pump_events` 按 80ms 节流重画 live 块；`thought` 截断到预览上限后按全文重画思考块；`reply` 用 `markdown_render_alloc` 渲染成 Markdown，再以 `.markdown` 行写入会话视图（链接可点击）；`tool_start`/`tool_end` 更新工具卡片（头部状态、结果正文、diff 识别、耗时）；`notice`/`error` 追加纯文本；`turn_done` 调 `app_finish_turn`。live 块用 `tui.conv_rewind` 删掉上一次渲染的行再重画，全文事件到达时也用同一位置替换；没等到全文事件（中断、出错、`context_full`、重试）就丢弃临时行，不留在会话视图里。
- `app_finish_turn` 按状态处理：`interrupt` 调 `omf.interrupted` 并清中断标志，插入 `[interrupted]`；`error`/`context_full` 显示错误；`done`/`replied` 不重复渲染回复，最终回复已经由 `Reply` 事件写入；其它状态显示 `[harness] <摘要>`。最后检查 `queued`，有排队消息就立刻开始下一回合。

### 输入与渲染节奏

- 主循环用 `read_input_timeout` 按超时读字节，超时值取决于状态：解码器有待续的转义序列 20ms、回运行中 16ms、空闲 50ms；字节交给 `tui.decoder` 解码成键盘/粘贴/鼠标事件后分发。
- `app_handle_key` 按顺序处理：对话框 → 搜索框 → 命令键（Ctrl-C/D/F/O/P/N/W/U/K/A/E/B/L/X 等）→ Alt 组合键 → 普通键。Enter 先尝试接受补全，再检查行尾续行符 `\`，否则提交；Shift/Alt+Enter 换行；Tab 补全。
- 每次主循环检查窗口尺寸变化、复制提示过期、鼠标拖选滚动；只有 `dirty` 为真或运行中到了下一帧动画时间才调用 `app_render` 重绘。渲染用 `frame_arena` 作为临时分配器，每帧结束重置。
- 提交内容以 `/` 开头时先匹配内置命令（`/quit`、`/help`、`/status`、`/transcript`、`/skills`）；`/skill:名称 参数` 由 `omf.expand_skill` 展开成"读取该 skill 文件并照做"的提示；其余内容原样发给模型。
- 鼠标事件优先用于定位输入光标、会话区点击/拖选/复制/点击链接（`open_link` 失败时改为复制地址）、滚轮和滚动条、点击补全弹窗。

## 12. ACP 适配器流程

`omf-acp` 从 stdin 按行读 JSON-RPC 2.0（协议版本 1），响应写到 stdout，日志写 stderr。

```mermaid
sequenceDiagram
    participant ED as 编辑器
    participant SRV as omf-acp 主循环
    participant WK as prompt_worker 线程
    participant OM as omf.Agent
    ED->>SRV: initialize
    SRV-->>ED: protocolVersion=1, capabilities（仅文本）
    ED->>SRV: session/new {cwd}
    SRV->>SRV: session_create(cwd, interactive=true) + 覆盖 model/api_base
    SRV-->>ED: sessionId
    ED->>SRV: session/prompt {sessionId, prompt[]}
    SRV->>SRV: assemble_prompt 拼文本，检查 busy，置 busy=1
    SRV->>WK: 创建线程 prompt_worker
    WK->>OM: agent_new → start → submit(text)
    OM-->>ED: 事件 handler 发 session/update（tool_call / chunk）
    ED->>SRV: session/cancel
    SRV->>WK: 请求中断 agent（或置 cancel_requested）
    WK-->>ED: result {stopReason}
```

具体行为：

- `initialize` 返回 `loadSession: false`，`promptCapabilities` 全部为 false，不支持 MCP 与认证。
- `session/new` 要求绝对路径 cwd，建普通 omf 会话目录（`interactive = true`），支持 `--model` / `--api-base` 覆盖。
- `session/prompt`：`assemble_prompt` 把 `text`、`resource_link`（`file://` URI 转本地路径）和内嵌文本 `resource` 拼成一条消息，其它块跳过；空文本返回 `-32602`。同一会话已有回合在跑时返回 `-32602`，否则清 `cancel_requested`、置 `busy`，启动 `prompt_worker` 线程，主循环继续读输入以接收取消。
- `prompt_worker` 在独立 `virtual.Arena` 里重建 agent（空闲会话不保留 transcript），注册 `acp_event_handler`，`omf.start` 后 `omf.submit`；结束前销毁 arena、释放 agent 引用、清 `busy`、减 `active_prompts`。若取消请求早于 agent 创建，创建后立即请求中断。
- 事件翻译：`Tool_Start` 发 `tool_call`（`status: in_progress`，`rawInput` 为解析后的参数）；`Tool_End` 发 `tool_call_update`（`status: completed`，输出截断到 20000 字节）；`Thought_Delta` / `Reply_Delta` 分别发 `agent_thought_chunk` / `agent_message_chunk` 增量；随后的 `Thought` / `Reply` 全文在已收过同段增量时跳过，没收到增量时按全文发；`Notice`/`Error` 以 `[omf]` / `[omf error]` 前缀作为助手文本块。
- 结果映射：`interrupt` → `stopReason: "cancelled"` 并调用 `omf.interrupted`，若有进行中的工具调用发一条 `status: failed` 的更新；`stopped_max_turns` → `"max_turn_requests"`；`context_full` → `"max_tokens"`；其它 → `"end_turn"`。`error` 返回 JSON-RPC 错误 `-32603`。
- `session/cancel` 在 `session.mu` 下请求中断 agent，agent 还没建好就置原子 `cancel_requested`。
- 未知方法返回 `-32601`；`session/load` 直接回复不支持；JSON 解析失败返回 `-32700`。
- stdin 关闭时，取消所有会话中仍在跑的回合，等待 `active_prompts` 归零后退出。

## 13. 测试入口

各层都有 `@(test)` 小测试，命令与 `-define` 参数见 `README.md`「测试与检查」。测试统一加 `-define:ODIN_TEST_TRACK_MEMORY=false`，`lineedit` 另需 `-define:ODIN_TEST_THREADS=1`。
