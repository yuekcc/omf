// 交互模式的内置命令清单和 /help 对话框内容。
package omf_tui

import "omf:tui"

COMMANDS := [?]tui.Command_Entry{
	{"/quit", "exit"},
	{"/exit", "exit"},
	{"/q", "exit"},
	{"/help", "show this help"},
	{"/status", "show turn and token counters"},
	{"/transcript", "show transcript path"},
	{"/skills", "list discovered skills"},
}

HELP_LINES := [?]string{
	"Enter a task to start a turn. /quit leaves.",
	"Type / for command hints; Tab completes; Enter accepts a suggestion.",
	"Up/Down navigate lines or history; Ctrl-P/Ctrl-N jump between your messages.",
	"Fullscreen: Ctrl-F or /search searches the transcript (not available).",
	"Ctrl-O toggles expanded tool output and thinking.",
	"Ctrl-C interrupts the active turn or clears the prompt; Ctrl-D exits on empty line.",
	"Alt+Up / Alt+Down jump between your messages when the prompt is empty.",
	"PgUp / PgDn / End scroll the conversation; End jumps to the latest output.",
	"Commands: /help /status /transcript /skills /quit",
}
