// 组件共用的小工具。
package tui

import "core:fmt"
import "core:time"

now_ms :: proc() -> i64 {
	return i64(time.now()._nsec / 1_000_000)
}

// fold_hint_diff / fold_hint_future_diff 是折叠行里附带的展开提示，按键部分由宿主设置。
fold_hint_diff := "│ … more diff (click)"
fold_hint_future_diff := "│ … click to expand future diffs"

set_fold_key_hint :: proc(key: string) {
	if len(key) == 0 {
		fold_hint_diff = "│ … more diff (click)"
		fold_hint_future_diff = "│ … click to expand future diffs"
		return
	}
	fold_hint_diff = fmt.aprintf("│ … more diff (click or {})", key)
	fold_hint_future_diff = fmt.aprintf("│ … {} to expand future diffs", key)
}
