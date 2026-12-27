// 入口壳子：stdio 上的 JSON-RPC 循环交给 omf_acp 处理。
package main

import "core:os"
import omf_acp "omf:omf-acp"

main :: proc() {
	os.exit(omf_acp.run_cli(os.args[1:]))
}
