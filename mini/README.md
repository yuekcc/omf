# mini

从 Freehand 抽取出的最小实现：一个 agent loop、一个工具（bash）、一份系统提示词、一个会话目录、朴素终端输出。
不依赖任何第三方库（只用 Python 标准库，Python 3.10+），唯一的模型接口是 OpenAI Responses API。

## 运行

在仓库根目录（`mini` 的父目录）：

```bash
python -m mini                                  # 交互模式
python -m mini -p "列出当前目录的文件"            # 单次任务，最终回复打到 stdout
python -m mini --sessions                       # 列出会话
python -m mini --skills                         # 列出本目录会被告知的 skills
python -m mini -c                               # 继续本目录最近的会话
python -m mini --resume <会话 id 前缀> -p "继续"
```

默认连本地端点 `http://127.0.0.1:8788/v1`，api_key 默认 `sk-1234`。若设置了 `api_key_env` 指向的环境变量（默认 `OPENAI_API_KEY`），则环境变量优先。

新建会话时可用 `--model`、`--api-base`、`--workdir` 覆盖配置。Windows 下必须有 bash（Git Bash/WSL 等）。

## 会话目录

每个会话是 `$MINI_FREEHAND_HOME/sessions/<id>/`（默认 `~/.freehand-mini`）下的一个文件夹：

| 文件 | 作用 |
| --- | --- |
| `prompt.md` | 系统提示词，启动时读一次 |
| `config.json` | 模型、api_base、api_key、workdir、超时等，启动时读一次 |
| `task.md` | headless 运行的任务 |
| `transcript.json` | 发给模型的 items，每轮后重写；手动改动会在下一次请求前被采纳 |
| `log/journal.jsonl` | 每次模型调用、工具调用、中断等事件 |
| `log/outputs/` | bash 的完整输出（transcript 里过长时中段被截断） |
| `log/result.md` | headless 运行的最终状态与回复 |
| `.state/meta.json` | turn、token、状态计数 |

## Skills

一个 skill 是一个目录里的 `SKILL.md`，开头用 front matter 写 `name:` 和 `description:`（Agent Skills 格式）。
查找目录，靠后的同名 skill 覆盖靠前的：

| 目录 | 作用 |
| --- | --- |
| `$MINI_FREEHAND_HOME/skills/`（默认 `~/.freehand-mini/skills`） | 你自己的 |
| `~/.agents/skills/` | 与其它 agent 共用的 |
| `<git 根>/.agents/skills/`、`<cwd>/.agents/skills/` | 项目的 |
| `<git 根>/.freehand-mini/skills/`、`<cwd>/.freehand-mini/skills/` | 项目的，mini 专用 |

会话的第一条消息前面会带一个 `<context>` 块：环境（cwd、os、shell、日期、git 根）、`$MINI_FREEHAND_HOME/AGENTS.md`、
仓库根到 cwd 的 `AGENTS.md`/`CLAUDE.md`，以及每个 skill 的名字、描述和路径。模型按需自己读 `SKILL.md`，
所以一个长 skill 在用到之前不占上下文；`disable-model-invocation: true` 的 skill 不进这个块。

交互模式里 `/名称 参数` 发出的是一条「读这个 skill 的文件并照做」的请求。`--skills` 列出找到的 skill 和查找目录。

## 图片

消息里写一个本地图片路径（png / jpeg / gif / webp，可带引号或转义的空格），它就会作为 `input_image` part
附在那条消息上，例如 `看看 'shot 2026-01-01.png' 里的报错`。图片按字节嗅探类型：超过 `image_max_bytes`
（默认 4,000,000）或内容不是这四种图片之一的不会被附加，只在 stderr 提示一句。

`transcript.json` 里存的就是 Responses API 自己的 `input_image` part（`data:` URL + base64），所以模型也能
自己发一张图来看：把 `{"type": "input_image", "image_url": "data:image/png;base64,…", "detail": "auto"}`
放进某条 user message 的 `content`，下一轮就会发出去。图片不单独落盘，只在 transcript 里。

## 与完整 Freehand 的差别

保留：单一 ReAct 循环、bash 工具、`prompt.md`、会话目录与 transcript 的可编辑性、读回编辑后的
transcript、崩溃后给缺失的工具结果补错误结果、状态行、headless / 交互两种入口、Ctrl-C 中断、
skills 清单与 `/名称` 调用、图片作为 `input_image` part。

去掉：多 provider、流式与 WebSocket、ChatGPT 登录与鉴权存储、重试与退避、上下文压缩、
hooks/MCP、skill 的斜杠命令别名与内置命令、模型价格与成本、Web/桌面界面、富终端渲染（颜色、spinner、补全、历史）、
图片落盘与剪贴板粘贴、回复里的 Markdown 图片显示。

`tools.py` 的 `timeout_s` 在 POSIX 上用进程组整组杀掉；Windows 上只能杀 shell，子进程可能残留。
