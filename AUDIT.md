# Quality Audit — omf (focus: `internal/tui`)

**What this repo does:** `omf` is a coding agent written in Odin. It has an agent SDK (`internal/omf`), a CLI and interactive event loop (`internal/omf-tui`), a full-screen terminal component library (`internal/tui`), an ACP adapter (`internal/omf-acp`), and an unused `lineedit` library. It calls a Responses API endpoint and runs tools through bash.

**Assumed load:** one person, one process, one interactive session; the conversation ring holds at most 32,768 lines. There is no multi-user or multi-process sharing of a terminal.

**Scope:** every file in `internal/tui` (~11,000 lines, 30 files) and the calling paths in `internal/omf-tui/app.odin`. `internal/omf`, `internal/omf-acp`, and `internal/lineedit` were only scanned at entry points and API level. Baseline: `odin check` and all 71 tests pass. Findings were checked with temporary Odin probes; no repo code was changed.

---

## Must fix

1. **Line truncation drops wide characters and returns the wrong width** (`internal/tui/terminal.odin:290-378`, used by `internal/tui/fullscreen.odin:440, 805` and `internal/tui/diff_view.odin:172`)
   - **What this is:** `append_truncated_ansi` clips a styled line to `max_cols` columns and returns the number of columns written. Callers use that return value to pad cells and compute layout.
   - **Problem:** When a double-width character (such as CJK) does not fit the remaining budget, the loop just `break`s, so the character disappears with no ellipsis and the output is short by one or more columns. Probe results: `"abcdef界"` at `max_cols=7` with `""` ellipsis outputs `"abcdef"` (6 columns, not 7); `"abcdefgh"` at `max_cols=2` with `"..."` outputs nothing (0 columns). In the `total <= max_cols` branch the function returns `total` (the full string width) even when it stops early at `\r`/`\n`, so `diff_append_cell` pads too few spaces for any text containing a newline.
   - **Fix:** In the truncation branch, stop cleanly at the column budget (pad with a space or an ellipsis that fits), and return the actual emitted width in both branches. Add a test for a wide character at the boundary.
   - **If we skip it:** Long CJK lines lose characters at the right edge, box borders and side-by-side diff columns do not line up, and padded rows come out short.

2. **Clearing a conversation leaves stale layout state** (`internal/tui/conversation.odin:192-221`)
   - **What this is:** `conv_clear` resets `first`, `first_id`, `tool_layout_end`, and all dynamic arrays, but keeps `tool_layout_width`.
   - **Problem:** After clearing, `conv_layout_tools` sees `width == v.tool_layout_width` and sets `start = max(0, old_tool_layout_end)`. Because the new conversation has fewer lines than `old_tool_layout_end`, the loop `for id in start ..< conv_end(v)` is empty. No `.body` or `.diff_row` line gets `compact_rows` or `foldable` set, so folded tool output disappears.
   - **Fix:** Set `v.tool_layout_width = 0` and `v.tool_layout_end = 0` in `conv_clear`. Two lines.
   - **If we skip it:** Any host that clears and reuses a `Conversation_View` shows blank tool outputs until the terminal width changes.

3. **Windows reader thread can permanently end input** (`internal/tui/terminal_windows.odin:112-163`)
   - **What this is:** `read_input_timeout` starts a package-global thread that loops on `os.read(os.stdin, ...)`. On any error or `n <= 0`, it sets `input_reader.eof = true` and returns.
   - **Problem:** `app_run` treats `eof` as "quit". A transient console read error therefore ends the session instead of being ignored. Because the reader is a package-global singleton, a second interactive session in the same process sees `eof` already set and exits immediately.
   - **Fix:** Only set `eof` when `n == 0` (real EOF); retry on recoverable errors. Tie the reader to `Raw_Mode` or add an explicit stop/reset so each session owns its reader.
   - **If we skip it:** Windows sessions can quit on a momentary console error, and one process cannot run two interactive sessions.

4. **Repaint after `renderer_invalidate` leaves old lines on screen** (`internal/tui/renderer.odin:127-136`)
   - **What this is:** `renderer_invalidate` calls `renderer_drop_rows` and sets `painted = false`. On the next `relayout`, the code clears the tail only when `r.painted && len(r.rows) > len(frame)`.
   - **Problem:** Both parts of that condition are false after invalidation, so no `\x1b[2J` or `\x1b[J` is emitted. `\x1b[H` moves the cursor but does not erase cells. When Ctrl-L is pressed while a dialog or search bar is open (so the new frame is shorter), the old bottom rows stay on screen.
   - **Fix:** Emit `\x1b[2J` on `relayout` (or keep the previous row count until the tail is cleared).
   - **If we skip it:** Ctrl-L and some resize paths leave ghost lines mixed with the new frame.

5. **Help dialog draws 9 columns on a 2-column terminal** (`internal/tui/dialog.odin:46-72`)
   - **What this is:** `max_cols := max(12, cols_raw - 1)`, `inner_w := min(content_w, min(max_cols - 4, 72))`, `if inner_w < 1 { inner_w = 1 }`, `box_w := inner_w + 4`.
   - **Problem:** The hardcoded floor of 12 makes `inner_w` at least 8 and `box_w` at least 9. Probe: for `cols = 2, 3, 4, 5, 6`, every rendered row is 9 columns wide (`"╭─ ? ───╮"`), then `composite_overlay_row_alloc` cuts it to 2–6 columns and the border, title, and hint break apart.
   - **Fix:** Use `max_cols := max(4, cols_raw - 1)` and return no dialog lines when `max_cols - 4 < 1`, or clip the box to the real width.
   - **If we skip it:** Opening `/help` in a very narrow terminal scrambles the screen.

6. **Search highlight loses styling and stops mid-match across ANSI boundaries** (`internal/tui/search.odin:196-247`)
   - **What this is:** `search_highlight_alloc` strips ANSI codes to find the match, maps plain-text offsets back to byte offsets with `map_idx`, then wraps `text[byte_start:byte_end]` in reverse video.
   - **Problem:** When a match spans an SGR reset, that range contains the escape sequence itself. Probe: `"\x1b[36mRead File\x1b[0m done"` searching `"Read File done"` outputs `"\x1b[36m\x1b[7mRead File\x1b[0m done\x1b[0m"` — `\x1b[0m` turns off reverse video before `done`, so half the match is unhighlighted. Searching `"ead File don"` similarly embeds the reset in the highlighted slice.
   - **Fix:** Walk the original text once, skip escape sequences while advancing a plain-text counter, and emit `\x1b[7m` / `\x1b[27m` only around visible characters. Delete `search_plain_index_map`.
   - **If we skip it:** Searches on styled Markdown or tool output highlight only part of the match, looking like a partial hit.

7. **Truncating a conversation leaks pinned user strings and leaves dead indexes** (`internal/tui/conversation.odin:1080-1095`)
   - **What this is:** `conv_truncate_from` removes lines from the tail but does not update `pinned_users`, `user_rows`, or `user_nav_row`.
   - **Problem:** Entries pointing at removed rows remain. `conv_pinned_user_for_page` and `conv_user_row_before` can return ids that no longer exist, and `Pinned_User.text` allocated with `v.allocator` is never freed. No current caller uses it, but it is a public library procedure.
   - **Fix:** In the removal loop, free and drop `pinned_users` entries with `row >= target`, drop `user_rows` entries with `>= target`, and clear `user_nav_row`.
   - **If we skip it:** Any host that truncates a conversation gets stale jump targets and a slow leak.

8. **Alt+Enter is indistinguishable from Shift+Enter, and lock-key bits drop other shortcuts** (`internal/tui/mouse.odin:189-215`, `internal/tui/input_decoder.odin:435-445`)
   - **What this is:** `enhanced_decode` treats `shift || alt` on Enter as `.newline`, and returns `.ignore` whenever any bit outside `1|2|4` is set. `emit_enhanced_key` emits `.newline` as `enter` with `{shift}`.
   - **Problem:** Alt+Enter (both Kitty `13;3u` and modifyOtherKeys `27;2;13~`) produces the same `enter + {shift}` event as Shift+Enter, although the README promises Alt+Enter as a distinct newline key. Kitty sequences with CapsLock/NumLock bits set (`65;65u`) also hit the `other` branch or lose the real modifier set.
   - **Fix:** Carry the decoded `Key_Mods` on `.newline` instead of hardcoding `{shift}`, and mask out only the lock-key bits (64, 128) before checking for unsupported modifiers.
   - **If we skip it:** Alt+Enter cannot be handled separately, and some terminals swallow Alt-modified shortcuts.

---

## Should fix

9. **POSIX input poll treats recoverable errors as EOF** (`internal/tui/terminal_posix.odin:43-61`)
   - **What this is:** `read_input_timeout` returns `eof = true` for any `poll` error other than `EINTR`, and also for an `os.read` error after `poll` reported data.
   - **Problem:** `EAGAIN` or a transient poll error makes `app_run` set `quit = true` and exit without warning.
   - **Fix:** Return `timed_out = true` on `EINTR` and `EAGAIN`; report `eof` only when reading returns 0 bytes.
   - **If we skip it:** A recoverable terminal error closes the session.

10. **Path completion only scans the first 256 directory entries** (`internal/tui/autocomplete.odin:280-345`)
    - **What this is:** `autocomplete_populate_paths` increments `scanned` for every directory entry and stops at `AUTOCOMPLETE_MAX_SCAN` (256), even when the typed prefix filters most entries out.
    - **Problem:** In a directory with 1,000 files, typing `@x` returns no suggestions if no name starting with `x` appears in the first 256 entries returned by `os.read_directory_by_path`, although matching files exist.
    - **Fix:** Count only entries that pass the `leaf_part` filter against the 256-match budget, so the limit applies to results rather than raw directory order.
    - **If we skip it:** `@` completion silently misses files in large directories.

11. **About 320 lines of unreachable code** (`internal/tui`, verified by grepping the whole tree including tests and configs)
    - **What this is:** No callers exist for `fullscreen.odin:top_visible_line_id` (33 lines), `append_pinned_user_row` (10), `conversation.odin:conv_set_max_lines` (6), `conv_handle_scroll_key` (10), `conv_truncate_from` (16), `diff_view.odin:diff_format_preview` (40), `tool_card.odin:format_tool_body_line_alloc` (8), `count_lines_text` (7), `editor.odin:editor_completion_info` (8), `fullscreen.odin:append_plain_column_slice`'s `target_w` (2), `util.odin:fold_hint_future_diff` and its `set_fold_key_hint` branch (4), and `fullscreen.odin:Dialog_Placement.bottom_sheet` with its switch branch (7). `Fullscreen_Renderer.synchronized_output` is never set to `false`, so its branch is always taken.
    - **Problem:** These are leftovers from before the `tui` package split. Two of them (`conv_set_max_lines`, `conv_truncate_from`) also carry bugs and cannot be covered by tests.
    - **Fix:** Delete the unused procedures, enum case, field, and strings.
    - **If we skip it:** Every reader must work out which code paths are live, and dead bugs stay latent.

12. **Full tool-layout rewrap and heap formatting on every frame** (`internal/tui/conversation.odin:592-645`, `internal/tui/autocomplete.odin:400`, `internal/tui/fullscreen.odin:23`)
    - **What this is:** `conv_layout_tools` calls `wrap_ansi_alloc` on every `.body` line and frees the result each time, and `autocomplete_render_lines` / `append_pending_preview` use `fmt.aprintf` to allocate strings per frame.
    - **Problem:** With a 512-line tool output, every keystroke rewraps all 512 lines and makes hundreds of allocations. Moving the window narrower and back to its original width also triggers a full rewrap because only the immediately previous width is remembered.
    - **Fix:** Cache the wrapped row count per `Conv_Line` along with the width it was computed for; rewrap only when the width or line content changes. Use `fmt.appendf` into the existing builder.
    - **If we skip it:** Typing feels slower as tool output grows, and dragging a window edge stutters.

13. **O(n) removal in a loop for pinned users and user rows** (`internal/tui/conversation.odin:338-344`)
    - **What this is:** Each time the ring evicts its oldest line, `conv_append_line` calls `ordered_remove(&v.pinned_users, 0)` and `ordered_remove(&v.user_rows, 0)` to drop expired entries.
    - **Problem:** Once the ring reaches 32,768 lines, every new line shifts both slices left. With 1,000 recorded user messages, 1,000 new lines do about 1,000,000 element moves.
    - **Fix:** Store head indexes for these two slices (a ring like `v.lines`) and advance the head on eviction.
    - **If we skip it:** Rendering slows down during long sessions past the ring limit.

---

## Nice to have

14. **Dead local variable in `append_plain_column_slice`** (`internal/tui/fullscreen.odin:514, 548`)
    - **What this is:** `target_w := end_col - start_col` is assigned and discarded with `_ = target_w`.
    - **Problem:** No behavior, just noise.
    - **Fix:** Delete both lines.
    - **If we skip it:** Nothing breaks.

15. **Partial escape sequences survive paste timeout** (`internal/tui/input_decoder.odin:545-575, 600-625`)
    - **What this is:** `decoder_timeout` flushes partial `PASTE_TERMINATOR` bytes into `d.paste`, and `emit_paste` drops single bytes `< 0x20` except `\n` and `\t`.
    - **Problem:** If bracketed paste ends mid-sequence (for example `\x1b[20` before a timeout), the ESC byte is removed but `[20` is kept and inserted into the prompt.
    - **Fix:** In `emit_paste`, skip a whole CSI/OSC sequence when its leading ESC is dropped.
    - **If we skip it:** Pasting text that contains ANSI escape codes can leave `[20`-like fragments in the input.

---

**Verdict:** The `tui` architecture (ring, diff, Markdown, renderer, input decoder) is sound. Fix 1, 2, 3, 4, 6 first — they directly corrupt display or end input; then 5, 7, 8.

**Lean: -340 lines, -0 dependencies possible** (mostly findings 11 and 14).

**Not checked:** `internal/lineedit` (unused by the host); `internal/omf` and `internal/omf-acp` were scanned at entry points only, not audited line by line. No end-to-end interactive terminal session (real mouse drag, window resize, Ctrl-L) was run; rendering and input findings were reproduced with temporary Odin probes.
