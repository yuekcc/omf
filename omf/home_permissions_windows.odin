#+build windows
package omf

// home_owned_by_user 在 Windows 上总是为真：没有 os.getuid，权限位也只是参考。
// 没有 getuid，权限位也只是参考。
@(private)
home_owned_by_user :: proc(_: string) -> bool {
	return true
}
