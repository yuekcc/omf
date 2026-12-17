# omf (Oh-My-Freehand)

`freehand-mini` 的 Odin 重写：一个 agent 循环、一个工具（bash）、一份系统提示词、一个会话目录、
朴素终端输出。只用 Odin 自带库（`core`）和 vendor 库；模型接口是 OpenAI Responses API，
HTTP 请求走 `vendor:curl`（libcurl），不是外部 `curl` 可执行程序。

会话目录格式与 Python 版 `mini` 相同，共用一个 `$MINI_FREEHAND_HOME`，所以两个实现可以接着跑同一个会话：
`python -m mini -c` 之后 `omf -c`，反过来也行。

## 编译与运行

```bash
odin build omf -out:omf.exe        # 也可以 -o:speed / -debug
./omf.exe                          # 交互模式
./omf.exe -p "列出当前目录的文件"   # 单次任务，最终回复打到 stdout
./omf.exe --sessions               # 列出会话
./omf.exe --skills                 # 列出本目录会被告知的 skills
./omf.exe -c                       # 继续本目录最近的会话
./omf.exe --resume <会话 id 前缀> -p "继续"
./omf.exe --model X --api-base Y --workdir Z -p "..."   # 只对新建会话生效
```

默认连本地端点 `http://127.0.0.1:8788/v1`，api_key 默认 `sk-1234`。
`api_key_env`（默认 `OPENAI_API_KEY`）指向的环境变量优先。
Windows 下默认用 `C:\Program Files\Git\bin\bash.exe` 来执行命令（存在就用），
否则退回 PATH 里的 `bash` / `sh`。
任务写 `-` 表示从标准输入读。

## 配置

用户级默认配置放在 `$MINI_FREEHAND_HOME/config.json`（默认 `~/.freehand-mini/config.json`），可选。
新建会话时先取内置默认值，再用这个文件覆盖，最后应用命令行上的 `--model` / `--api-base` / `--workdir`；
生成的会话 `config.json` 是合并后的结果，之后改全局文件不会影响已有会话。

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
  "status_line": true
}
```

字段都可以省略，缺的用内置默认值。`max_turns: null` 表示不限；不写时 headless 默认 50，交互会话不限。
文件不是合法 JSON 或不是对象时只在 stderr 提示一句，继续用内置默认值。

测试（测试会故意不释放内存，所以关掉泄漏统计）：

```bash
odin test omf -define:ODIN_TEST_TRACK_MEMORY=false
odin check omf -vet
```

## 代码地图

| 文件 | 作用 |
| --- | --- |
| `main.odin` | 参数解析、会话选择、headless / 交互入口、Ctrl-C 处理程序 |
| `agent.odin` | agent 循环、会话文件读写、transcript 采纳、状态行、meta |
| `providers.odin` | Responses API 客户端（libcurl）、item 构造与回复解析、空调用补齐 |
| `tools.odin` | bash 工具定义与执行、超时、输出截断 |
| `session.odin` | 会话目录、会话级 config.json 与 `$MINI_FREEHAND_HOME/config.json`、`--sessions` / `-c` / `--resume` 的支持 |
| `skills.odin` | SKILL.md front matter、skills 查找顺序、system 提示词的 `## Environment` / `## Available skills` / memory 节、`/名称` 展开 |
| `images.odin` | 消息里的图片路径识别、MIME 嗅探、`data:` URL |
| `render.odin` | 朴素终端输出 |
| `json_util.odin`, `util.odin` | JSON 与文件、时间、格式化的小工具 |
| `prompt.md` | 内置的系统提示词（编译进二进制，建会话时写进会话目录） |
| `tests.odin` | `@(test)` 小测试：解析、配对、截断、编辑采纳、中断修补 |

## 会话目录

每个会话是 `$MINI_FREEHAND_HOME/sessions/<id>/`（默认 `~/.freehand-mini`）下的一个文件夹：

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

一个 skill 是一个目录里的 `SKILL.md`，开头用 front matter 写 `name:` 和 `description:`（Agent Skills 格式）。
查找目录，靠后的同名 skill 覆盖靠前的：

| 目录 | 作用 |
| --- | --- |
| `$MINI_FREEHAND_HOME/skills/`（默认 `~/.freehand-mini/skills`） | 你自己的 |
| `~/.agents/skills/` | 与其它 agent 共用的 |
| `<git 根>/.agents/skills/`、`<cwd>/.agents/skills/` | 项目的 |
| `<git 根>/.freehand-mini/skills/`、`<cwd>/.freehand-mini/skills/` | 项目的，mini / omf 专用 |

system 提示词（请求里的 `instructions`）末尾按 `ap --print-system-prompt` 的形状拼接：`## Tools`、
`## Environment`（OS、cwd、当前时间、git 仓库）、`## Available skills`（`<available_skills>`，每个 skill 的
名字、描述、`<location>`）、`## Global memory (AGENTS.md)`（`~/.agents/AGENTS.md`）和
`## Project memory (路径)`（仓库根到 cwd 的 `AGENTS.md`/`CLAUDE.md`）。没有内容的节不出现。
`disable-model-invocation: true` 的 skill 不进这个块，但人仍然可以用 `/名称` 调用。

交互模式里 `/名称 参数` 发出的是一条「读这个 skill 的文件并照做」的请求。`--skills` 列出找到的 skill 和查找目录。

## 图片

消息里写一个本地图片路径（png / jpeg / gif / webp，可带引号或转义的空格），它就会作为 `input_image` part
附在那条消息上，例如 `看看 'shot 2026-01-01.png' 里的报错`。图片按字节嗅探类型：超过 `image_max_bytes`
（默认 4,000,000）或内容不是这四种图片之一的不会被附加，只在 stderr 提示一句。

`transcript.json` 里存的就是 Responses API 自己的 `input_image` part（`data:` URL + base64），所以模型也能
自己发一张图来看：把 `{"type": "input_image", "image_url": "data:image/png;base64,…", "detail": "auto"}`
放进某条 user message 的 `content`，下一轮就会发出去。

## 与 Python 版 `mini` 的差别

保留：单一 ReAct 循环、bash 工具、`prompt.md`、会话目录与 transcript 的可编辑性、读回编辑后的 transcript、
崩溃/中断后给缺失的工具结果补错误结果、状态行、headless / 交互两种入口、Ctrl-C 中断、
skills 清单与 `/名称` 调用、图片作为 `input_image` part、会话目录与 Python 版互通。

实现上的差别：

- **system 提示词分节**：`## Tools`、`## Environment`、`## Available skills`、memory 按
  `ap --print-system-prompt` 的输出形状拼在 `instructions` 里；Python 版把环境/AGENTS.md/skills 的
  `<context>` 块放在第一条用户消息前面，且只读 `$MINI_FREEHAND_HOME/AGENTS.md`。
- **HTTP**：`vendor:curl`（libcurl 8.x，Windows 上链接 vendor 里自带的静态库），不额外依赖任何第三方包。
- **内存**：进程很短命，代码里一律用默认分配器分配、不逐个释放；transcript 本来也一直留在内存里。
  跑测试时要 `-define:ODIN_TEST_TRACK_MEMORY=false`，否则会报"泄漏"。
- **transcript.json 的键序**：Odin 的 map 不保序，写文件时按 key 排序（Python 版按插入顺序）。
  内容与语义完全相同，只是文件看起来不一样。
- **Ctrl-C**：用 C 库的 `signal` 置一个原子标志，模型请求（libcurl 的进度回调）和 bash 轮询都会检查它，
  打断后照常补结果、把状态改回 idle，headless 退出码 130。提示符上按 Ctrl-C 只清掉这一行。
  在 Windows 上要真正把 Ctrl-C 送到本进程，需要一个控制台；管道里跑时没有 Ctrl-C。
- **杀进程**：超时或打断时 `os.process_kill` 只杀 shell 本身，不像 Python 版那样在 POSIX 上整组杀
  （`killpg`）。Windows 上 Python 版也只杀 shell。要长时间跑的活儿请自己 nohup 到后台并写日志。
- **崩溃诊断**：断言/越界失败时用自定义的断言处理程序往 `.state/last_error.txt` 写一行诊断再按默认方式崩溃；
  没有 Python 的 traceback。
- **时间**：会话 id 与日志时间用 C 库的 `localtime`/`strftime`（本地时区），`meta.json` 的 `t0` 是 Unix 秒。
- **git 根**：向上找 `.git`（worktree 的 `.git` 文件也算），不调用 `git rev-parse`。

去掉的（与 Python 版一样不存在）：多 provider、流式与 WebSocket、ChatGPT 登录与鉴权存储、重试与退避、
上下文压缩、hooks/MCP、模型价格与成本、Web/桌面界面、富终端渲染、图片落盘与剪贴板粘贴。
