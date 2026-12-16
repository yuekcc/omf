#+build windows
package main

// home_owned_by_user 在 Windows 上总是为真：没有 os.getuid，权限位也只是参考。
// 对应 Python 版里 getuid 为 None 的情况。
home_owned_by_user :: proc(_: string) -> bool {
	return true
}
