// 入口壳子：命令行参数交给 omf_tui 处理。
//
// 用法：
//   omf                                 交互模式（全屏 TUI）
//   omf -p "列出当前目录的文件"          单次任务，最终回复打到 stdout
//   omf --sessions                      列出会话
//   omf --skills                        列出本目录会被告知的 skills
//   omf -c                              继续本目录最近的会话
//   omf --resume <会话 id 前缀> -p "继续"
package main

import "core:os"
import omf_tui "omf:omf-tui"

main :: proc() {
	os.exit(omf_tui.run_cli(os.args[1:]))
}
