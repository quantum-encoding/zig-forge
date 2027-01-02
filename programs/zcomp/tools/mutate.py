#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red.

    python3 -I tools/mutate.py <zig> <empty work dir> [mutation-id ...]

Works on a copy of this program and its path dependencies in the work dir, so the tree is
never touched. Each mutation replaces one exact snippet (it must occur exactly once), runs
`zig build test -Dquick` (fewer seeds, no scale 2 session, no freestanding check) and collects the tests that failed. A mutation that
does not compile is invalid, not caught. Prints a Markdown table for MUTATIONS.md. Exit 1 if
any mutation left the suite green or did not compile.
"""
import os
import re
import shutil
import signal
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEPS = ["zcomp", "zwp", "zraster", "zfont", "zui", "zig_toml", "zig_tui", "zig-qrcode"]
C, G, I, A, K, L, P, R, H = ("src/%s.zig" % n for n in ("compositor", "gpu", "input", "access", "keymap", "login", "panel", "arrange", "chrome"))
Q = "src/question.zig"


def m(id, what, file, find, replace=""):
    return {"id": id, "what": what, "file": file, "find": find, "replace": replace}


MUTATIONS = [
    # ---- access and framing ----
    m("peer-uid", "any uid may connect", C,
      "        if (!access.peerAllowed(peer_uid, c.opts.session_uid)) return error.WrongUser;\n",
      "        if (peer_uid > 1 << 30) return error.WrongUser;\n"),
    m("peer-root", "root may connect", A, "    return peer_uid == session_uid;",
      "    return peer_uid == session_uid or peer_uid == 0;"),
    m("dir-mode", "the socket directory's mode is not checked", A,
      "    if (mode & 0o7777 != 0o700) return error.WrongMode;\n"),
    m("dir-owner", "the socket directory may be anyone's", A,
      "    if (owner != session_uid) return error.WrongOwner;\n", "    if (owner > session_uid + 5000) return error.WrongOwner;\n"),
    m("dir-symlink", "the socket directory may be a symlink", A,
      "    if (mode & s_ifmt != s_ifdir) return error.NotADirectory;\n"),
    m("fd-leak", "descriptors of a refused message stay open", C,
      "        defer if (!taken) for (fds) |fd| c.platform.close(fd);\n",
      "        defer if (!taken and !cl.doomed) for (fds) |fd| c.platform.close(fd);\n"),
    m("error-continues", "a protocol error does not disconnect", C,
      "|e| return fail(cl, zwp.errors.code(e));\n        c.request(", "return;\n        c.request("),
    # ---- buffers ----
    m("seal", "F_SEAL_SHRINK is not required", C,
      "        if (!info.shrink_sealed) return fail(cl, .buffer_not_sealed);\n"),
    m("layout", "a buffer is not checked against its memfd's size", C,
      "        zwp.validateBufferLayout(m, info.size) catch |e| return fail(cl, zwp.errors.code(e));\n"),
    m("offset-in-page", "a buffer's offset inside its page is ignored", C,
      "@as(usize, @intCast(m.offset - start))));\n", "@as(usize, @intCast((m.offset - start) * 0))));\n"),
    m("release-early", "buffer_release is sent at attach", C,
      "                if (b) |x| use(x);\n",
      "                if (b) |x| use(x);\n                if (b != null) c.send(cl, m.buffer, .buffer_release);\n"),
    m("release-never", "buffer_release is never sent", C,
      "        if (b.uses == 0 and b.named) c.send(b.client, b.id, .buffer_release);\n"),
    m("release-dead", "a destroyed buffer is released to the client", C,
      "        if (b.uses == 0 and b.named) c.send", "        if (b.uses == 0) c.send"),
    m("xrgb-alpha", "XR24's fourth byte is taken as alpha", C,
      "            .is_opaque = m.format == .xrgb8888,\n", "            .is_opaque = false,\n"),
    # ---- commits and configure ----
    m("commit-atomic", "damage takes effect before the commit", C,
      "                for (m.rects) |r| w.damage.add(Rect.init(r.x, r.y, r.width, r.height));\n",
      "                for (m.rects) |r| w.damage.add(Rect.init(r.x, r.y, r.width, r.height));\n                c.addDamage(w.content());\n"),
    m("size-mismatch", "a commit need not match the acknowledged size", C,
      "                if (a.w != 0 and (a.w != bw or a.h != bh)) return fail(cl, .configure_size_mismatch);\n",
      "                _ = a;\n"),
    m("size-unasked", "a client may change its size unasked", C,
      "            } else if (bw != w.w or bh != w.h) {\n", "            } else if (bw == 0) {\n"),
    m("not-configured", "a buffer may come before the first ack", C,
      "            } else if (w.w == 0) {\n", "            } else if (bw == 0) {\n"),
    m("ack-serial", "any serial acknowledges", C,
      "                if (s.serial != m.serial) return fail(cl, .bad_configure_serial);\n", "                _ = m;\n"),
    m("configure-flood", "a configure per pointer motion", C,
      "        if (w.sent != null or w.acked != null or !w.mapped()) return;\n", "        if (!w.mapped()) return;\n"),
    m("anchor", "a resize from the left moves the right edge", C,
      "                if (a.keep_right) w.x = right - @as(i32, @intCast(w.w));\n", "                _ = right;\n"),
    m("min-size", "the client's minimum size is ignored", C, "        const lo = @max(min, least);\n",
      "        _ = min;\n        const lo = least;\n"),
    # ---- focus and input ----
    m("focus-steal", "a new window takes the focus", C,
      "        if (!c.launched(w, now)) if (c.holder(w)) |f| if (f.client != w.client) return c.putUnder(w, f);\n", "        _ = now;\n"),
    m("cover", "a background client's new window goes on top", C, "return c.putUnder(w, f);", "return;"),
    m("raise-any", "any client may raise itself", C,
      "if (w.mapped() and w.dock == null and c.mayAct(cl, m.serial, now)) c.bring(w);", "_ = m;\n                if (w.mapped()) c.bring(w);"),
    m("serial-client", "another client's serial counts", C,
      "        return f.client == cl and c.acted(cl, serial, now);", "        return !cl.closed and c.acted(f.client, serial, now);"),
    m("serial-age", "an old serial counts for ever", C,
      "return now -| r.at <= c.opts.serial_lifetime_ns;", "return now -| r.at <= c.opts.serial_lifetime_ns * 1000;"),
    m("serial-hover", "moving the pointer in is a user action", C,
      "        c.told = .{ .x = c.localX(n), .y = c.localY(n) };\n",
      "        c.told = .{ .x = c.localX(n), .y = c.localY(n) };\n        remember(n.client, c.serial + 1, 1 << 40);\n"),
    m("keys-to-hover", "keys go to the window under the pointer", C,
      "        const f = c.focused orelse return;\n        if (!pressed and", "        const f = c.hover orelse c.focused orelse return;\n        if (!pressed and"),
    m("release-leak", "a release goes to a window that never saw the press", C,
      "        if (!pressed and !c.keys_told.isSet(code)) return;\n"),
    m("repeat-leak", "a held key goes on repeating into the next window", C,
      "        c.keys_told = .{};\n        c.repeat = null;\n", "        c.keys_told = .{};\n"),
    m("grab-lost", "a second button's release ends the pointer grab", C,
      "        if (c.buttons.count() == 0 and c.grab != .none) {\n", "        if (!pressed and c.grab != .none) {\n"),
    m("click-through", "a click reaches a covered window", C,
      "            if (w.seen().contains(x, y) or w.risen())", "            if ((w.seen().contains(x, y) and (i == 0 or c.focused != w)) or w.risen())"),
    # ---- closing ----
    m("close-anyone", "any client may answer another's close", C,
      "                if (w.close_serial == 0 or w.close_serial != m.serial) return fail(cl, .bad_close_serial);\n", "                _ = m;\n"),
    m("close-kills", "one click ends the client", C,
      "        if (w.unresponsive) return fail(w.client, .closed_by_user);\n", "        if (w.mapped()) return fail(w.client, .closed_by_user);\n"),
    m("close-timer-kills", "a client that does not answer is ended by the timer", C,
      "            w.unresponsive = true;\n            c.damageTitle(w);\n        }\n        if (c.grab",
      "            w.unresponsive = true;\n            fail(w.client, .closed_by_user);\n        }\n        if (c.grab"),
    m("close-no-timer", "a client that does not answer is never marked", C,
      "now -| w.close_at < c.opts.close_answer_ns) continue;", "now >= 0) continue;"),
    m("close-late", "a late answer does not clear the mark", C,
      "                    w.unresponsive = false;\n", ""),
    m("close-repeat", "each click asks again before the answer", C, "        // One question at a time: more clicks do not queue more.\n        if (w.close_serial != 0) return;\n"),
    m("close-v1", "version 1 clients are sent a message they do not know", C,
      "        if (w.client.session.version < p.eventSince(.close)) {", "        if (w.client.session.version < 1) {"),
    m("close-slide", "releasing off the button closes", C, "                if (g.since != null) c.closeClicked(g.win, now);\n",
      "                c.closeClicked(g.win, now);\n"),
    m("close-hold", "holding the button never ends the client", C,
      "            if (now -| since >= c.opts.hold_end_ns) return fail(g.win.client, .closed_by_user);\n"),
    m("close-hold-slide", "time off the button counts as held", C, "                g.since = if (over) now else null;\n",
      "                g.since = if (over) now -| 2 * std.time.ns_per_s else null;\n"),
    m("close-hold-gone", "a held button outlives its window", C,
      "            .close => |g| if (g.win == w) {\n                c.grab = .none;\n            },\n",
      "            .close => {},\n"),
    m("close-hover-damage", "the button stays lit after the pointer leaves", C,
      "        if (c.close_hover) |o| c.damageTitle(o);\n"),
    # ---- clipboard and cursor ----
    m("clip-read", "a client may read the clipboard without the focus", C, "if (m.serial != c.paste or !c.mayAct(cl, m.serial, now)) return;", "if (m.serial != c.paste) return;"),
    m("clip-any-key", "any key lets a client read the clipboard", C, "if (pressed and keymap.isPaste(code, c.keys.modifiers())) c.paste", "if (pressed) c.paste"),
    m("clip-any-serial", "a paste may be claimed with another serial", C, "if (m.serial != c.paste or !c.mayAct", "if (!c.mayAct"),
    m("clip-again", "one paste reads the clipboard again and again", C, "                    c.paste = 0;\n                    c.sendFd", "                    c.sendFd"),
    m("clip-altgr", "Ctrl+Alt+V is a paste", "src/keymap.zig", "    if (mods.alt or mods.super) return false;\n", ""),
    m("clip-set", "a background client may set the clipboard", C,
      "                if (!c.mayAct(cl, m.serial, now)) return;\n                c.clip_owner", "                c.clip_owner"),
    m("clip-stale", "the clipboard outlives its owner", C,
      "                if (c.clip_owner == cl) c.clearClipboard();\n",
      "                if (c.clip_owner == cl) c.clip_owner = null;\n"),
    m("cursor-anywhere", "a client may set the cursor from outside", C,
      "                if (h.client != cl) return;\n", "                _ = h;\n"),
    m("cursor-stays", "a client's cursor stays after the pointer leaves", C,
      "        if (!c.cursor_custom) return;\n", "        if (c.cursor_custom) return;\n"),
    # ---- the login screen ----
    m("kiosk-bar", "the login screen has a title bar to drag and close", C,
      "Chrome.init(allocator, opts.theme, opts.kiosk)", "Chrome.init(allocator, opts.theme, false)"),
    m("kiosk-clients", "a second program may connect to the login screen's compositor", C,
      "            c.opts.limits.max_clients = 1;\n"),
    m("kiosk-windows", "a second window may cover the login screen", C,
      "            c.opts.limits.objects.max_windows = 1;\n"),
    m("login-keeps", "the password stays in the field after it is sent", L,
      "        self.on_submit(self.ctx, self.name.text(), self.password.text());\n        self.password.setText(\"\");\n",
      "        self.on_submit(self.ctx, self.name.text(), self.password.text());\n"),
    m("login-shows", "the password is shown as typed", L,
      '.placeholder = "Password", .password = true', '.placeholder = "Password", .password = false'),
    m("login-tells", "a refusal says which part was wrong", L,
      "That name and password do not match.", "That password is wrong."),
    # ---- limits ----
    m("limit-bytes", "mapped bytes are not limited", C,
      "        if (len > c.opts.limits.mapped_bytes - cl.mapped_bytes) return fail(cl, .mapped_bytes_exceeded);\n"),
    m("limit-bytes-shown", "a shown buffer's bytes are given back when destroyed", C,
      "        b.named = false;\n        c.unref(b);", "        b.named = false;\n        if (b.refs > 1) {\n            b.client.mapped_bytes -= b.map.len;\n            b.client = b.client;\n            b.map.len = 0;\n        }\n        c.unref(b);"),
    m("limit-rate", "the message rate is not limited", C,
      "        if (!c.takeToken(cl, now)) return fail(cl, .message_rate_exceeded);\n", "        _ = c.takeToken(cl, now);\n"),
    m("limit-queue", "a client that does not read is queued for without end", C,
      "        if (cl.out.items.len >= c.opts.limits.out_queue) {\n", "        if (cl.out.items.len >= 1 << 20) {\n"),
    m("limit-turn", "one client may hold the loop", C, "while (!cl.doomed and n < messages_per_turn)", "while (!cl.doomed)"),
    # ---- frames ----
    m("age", "a two-frame-old buffer gets only the newest damage", C,
      "c.history.repaint(&c.damage, f.age, c.screen())", "c.history.repaint(&c.damage, @min(f.age, 1), c.screen())"),
    m("move-damage", "a moved window leaves its old place on screen", C,
      "        c.addDamage(c.outer(w));\n        w.x = x - g.dx;\n", "        w.x = x - g.dx;\n"),
    m("focus-damage", "a window losing the focus keeps its bright border", C,
      "            if (o.shown()) c.addDamage(c.outer(o));\n"),
    m("occlusion", "a see-through window hides what is below", C,
      "        if (w.hidden or !b.is_opaque) return .empty;", "        if (w.hidden or b.refs == 0) return .empty;"),
    m("pace", "frames are not paced", C,
      "            c.next_frame_at = now + c.opts.frame_interval_ns;\n            for", "            for"),
    m("busy-drop", "damage is dropped when the device is busy", C,
      "            error.Busy => return,\n", "            error.Busy => {\n                c.damage.clear();\n                return;\n            },\n"),
    m("frame-early", "frame_done is sent before the flip", C, "        c.flip_at = now;\n", "        c.flip_at = now;\n        defer c.flipDone(now);\n"),
    # ---- gpu ----
    m("gpu-rects", "the last damage rectangle is not transferred", G, ".nrects = n, .rects", ".nrects = @max(1, n - 1), .rects"),
    m("gpu-age", "the other buffer does not age", G,
      "        if (g.buffers[other].age != 0) g.buffers[other].age +|= 1;\n"),
    m("gpu-resize-leak", "a resize never lets go of the old buffers", G,
      "        for (old) |b| drop(g.dev, b);\n        return true;", "        _ = old;\n        return true;"),
    m("gpu-format", "scanout buffers are imported with alpha", G, "        const buffers = try pair(dev, size, abi.format_xrgb);\n", "        const buffers = try pair(dev, size, abi.format_argb);\n"),
    m("gpu-busy", "a full queue counts as a lost device", G, "            error.Again => return error.Busy,\n", "            error.Again => return error.Lost,\n"),
    # ---- input and keymap ----
    m("syn-dropped", "events after SYN_DROPPED are believed", I, "                d.dropping = true;\n"),
    m("motion-order", "a button comes before the motion it came with", I, "        d.keys[d.n_keys] = .{ .key = .{ .code = code, .pressed = pressed } };\n        d.n_keys += 1;\n        return if (d.n_keys == max_keys)", "        d.keys[d.n_keys] = .{ .key = .{ .code = code, .pressed = pressed } };\n        d.n_keys += 1;\n        return if (d.n_keys > 0)"),
    m("caps-digits", "Caps Lock shifts digits", K, "(letter and m.caps_lock)", "(m.caps_lock and (letter or c < 0x61))"),
    m("ctrl-text", "Control does not change the text", K, "    if (m.ctrl) cp = control(cp);\n", "    if (m.ctrl and cp == 0) cp = control(cp);\n"),
    # ---- the panel ----
    m("panel-anyone-docks", "any client may take the panel's place", C, "if (!cl.panel or (c.dock orelse w) != w) return fail", "if ((c.dock orelse w) != w) return fail"),
    m("panel-anyone-activates", "any client may bring another's window forward", C,
      "                if (!cl.panel) return fail(cl, .not_panel);\n                if (!c.acted(cl, m.serial, now)) return;\n", "                if (!c.acted(cl, m.serial, now)) return;\n"),
    m("panel-no-click", "the panel brings windows forward with no click behind it", C, "                if (!c.acted(cl, m.serial, now)) return;\n", ""),
    m("panel-two", "a second panel is taken in", C, "if (c.opts.kiosk or c.panel != null)", "if (c.opts.kiosk)"),
    m("panel-kiosk", "the login screen has a panel", C, "if (c.opts.kiosk or c.panel != null)", "if (c.panel != null)"),
    m("panel-second-window", "the panel docks a second window", C, "if (!cl.panel or (c.dock orelse w) != w)", "if (!cl.panel)"),
    m("panel-covered", "a raised window goes over the panel", C, "return c.stack.items.len - @intFromBool(c.dock != null);", "return c.stack.items.len;"),
    m("panel-steals-focus", "a click on the panel takes the keyboard", C, "            if (w.dock == null) {\n                c.raise(w);", "            if (w.dock == null or c.focused != null) {\n                c.raise(w);"),
    m("panel-menu-no-keys", "an open menu has no keyboard", C, "if (open) c.setFocus(w) else if", "if (open and w.h == 0) c.setFocus(w) else if"),
    m("panel-keeps-keys", "the keyboard stays with the panel when its menu closes", C, "else if (c.focused == w) c.setFocus(c.topmost(w));\n        const reserve", "else if (c.focused == w and !w.mapped()) c.setFocus(c.topmost(w));\n        const reserve"),
    m("panel-newcomer-hides", "a window that opens under a menu gets the keyboard after it", C, "if (c.holder(w)) |f| if (f.client != w.client)", "if (if (c.panelHasKeys()) null else c.focused) |f| if (f.client != w.client)"),
    m("panel-newcomer-keys", "a new window of the program in use closes the menu's hold on the keyboard", C, "        if (!c.panelHasKeys()) c.setFocus(w);\n", "        c.setFocus(w);\n"),
    m("panel-no-reserve", "windows go under the panel out of reach", C, "        return Rect.init(0, 0, s.w, @max(0, s.h - @as(i32, @intCast(@min(d.dock.?.reserve, p.max_dimension)))));", "        return s;"),
    m("panel-framed", "a click at its edge resizes the panel", C, "            if (w.dock != null) continue;\n", ""),
    m("panel-lists-itself", "the panel is told of its own window", C, "        if (!w.mapped() or w.dock != null) return false;", "        if (!w.mapped()) return false;"),
    m("panel-unpaced", "every change of a title is told at once", C, "        c.next_list_at = now + c.opts.list_interval_ns;\n", ""),
    m("panel-drowned", "a panel that does not read is sent more and more", C, "cl.session.version < p.eventSince(.panel_window) or cl.out.items.len > 0)", "cl.session.version < p.eventSince(.panel_window))"),
    m("panel-old", "a panel of an older version is sent what it does not know", C, "if (cl.doomed or cl.session.version < p.eventSince(.panel_window) or", "if (cl.doomed or cl.session.version == 0 or"),
    m("panel-menu-is-focus", "opening a menu shows as a change of the keyboard's place", C, "return if (c.panelHasKeys()) c.topmost(not) else c.focused;", "_ = not;\n        return c.focused;"),
    m("panel-gone-untold", "the panel is not told of windows that went", C, "        c.gone.append(c.allocator, w.number) catch if (c.panel) |cl| fail(cl, .no_resources);\n", ""),
    m("launch-anyone", "any client may name a process for the keyboard", C, "            .panel_launch => |m| {\n                if (!cl.panel) return fail(cl, .not_panel);\n", "            .panel_launch => |m| {\n"),
    m("launch-no-click", "the panel may do so with nothing the user did", C, "m.pid == 0 or !c.acted(cl, m.serial, now) or", "m.pid == 0 or"),
    m("launch-late-word", "what the user pressed since the choice is not looked at", C, " or m.serial -% c.pressed_at > 1 << 31) return;\n                c.launch = ", ") return;\n                c.launch = "),
    m("launch-anybody", "any program's window takes the permission", C, "if (now > l.until or cl.pid != l.pid) return false;", "if (now > l.until) return false;"),
    m("launch-unknown", "a process that is not known may be named", C, "if (m.pid == 0 or !c.acted", "if (!c.acted"),
    m("launch-again", "the permission is not used up", C, "        c.launch = null;\n        return true;", "        return true;"),
    m("launch-forever", "it never runs out", C, "        if (now > l.until) c.launch = null;\n        if (now > l.until or cl.pid", "        _ = now;\n        if (cl.pid"),
    m("launch-typed", "typing or clicking elsewhere does not end it", C, "        c.pressed_at = c.nextSerial();\n        c.launch = null;\n", "        c.pressed_at = c.nextSerial();\n"),
    m("launch-clicked", "clicking elsewhere does not end it", C, "            c.notePress();\n            // The list", "            // The list"),
    m("child-stranger", "a process that is no child of the client's may be named", C, "if (cl.parent != by.pid or cl.seen)", "if (cl.seen)"),
    m("child-second-window", "a child's later window gets the keyboard too", C, "if (cl.parent != by.pid or cl.seen)", "if (cl.parent != by.pid)"),
    m("child-lost", "a client that lost the keyboard passes it on", C, "            if (f.client != by) return false;\n", "            if (f.client != by and now == 0) return false;\n"),
    m("child-many", "one press is good for many", C, "                if (c.launch_press == c.pressed_at) return;\n", ""),
    m("child-late-word", "what the user pressed since is not looked at", C, "!c.mayAct(cl, m.serial, now) or m.serial -% c.pressed_at > 1 << 31) return;\n                if (c.launch_press", "!c.mayAct(cl, m.serial, now)) return;\n                if (c.launch_press"),
    m("child-no-focus", "a client without the keyboard may name one", C, "cl.pid == 0 or !c.mayAct(cl, m.serial, now)", "cl.pid == 0 or !c.acted(cl, m.serial, now)"),
    m("child-of-unknown", "a client that is not known may name one", C, "m.pid == 0 or cl.pid == 0 or", "m.pid == 0 or"),
    m("child-dangling", "what a client named outlives it", C, "                if (c.launch) |l| if (l.by == cl) {\n                    c.launch = null;\n                };\n", ""),
    m("menu-key-leaks", "windows see the menu's key", C, "                c.send(cl, 0, .{ .panel_menu = .{ .serial = serial } });\n            }\n            return;\n", "                c.send(cl, 0, .{ .panel_menu = .{ .serial = serial } });\n            }\n"),
    m("menu-key-combo", "the menu opens after Super with another key", C, "        c.launch = null;\n        c.menu_key = false;\n", "        c.launch = null;\n"),
    m("menu-key-drag", "the menu opens in the middle of a drag", C, "c.menu_key = c.buttons.count() == 0;", "c.menu_key = true;"),
    m("bar-key-only-opens", "the key does not close the menu", P, "        if (self.ui.isOpen(self.menu.widget())) return self.menu.close(&self.ui);\n", ""),
    m("bar-key-question", "the key opens the menu over a question", P, "if (self.ui.n_overlays == 0 and self.want == .none)", "if (self.want == .none)"),
    m("bar-ring", "the menu's button looks focused without the keyboard", P, "        if (!on) self.ui.setFocus(null);\n", "        _ = self;\n        _ = on;\n"),
    m("login-no-random", "a password is taken before there are random numbers", L, "        self.busy = true;\n        self.password.setText(\"\");\n        self.say(\"Waiting", "        self.password.setText(\"\");\n        self.say(\"Waiting"),
    m("login-stays-shut", "the login screen does not open when they come", L, "        self.busy = false;\n        self.say(if", "        self.say(if"),
    m("early-press", "a press from before the menu was shown closes it", "src/client.zig", "                if (m.state == .pressed and a.unseen()) return;\n", ""),
    m("early-key", "the key from before the menu was shown closes it", "src/client.zig", "                if (a.unseen()) return;\n", ""),
    m("early-drawn", "a menu that was drawn counts as shown", "src/client.zig", "or a.shown < a.top_since;", "or a.drawn < a.top_since;"),
    m("early-undrawn", "a question that follows the menu counts as shown before it is drawn", "src/client.zig", "return !last.eql(top) or", "return (last.eql(top) and false) or"),
    m("early-first", "the first menu counts as shown at once", "src/client.zig", "a.top orelse return true;", "a.top orelse return false;"),
    m("early-always", "no press reaches a menu", "src/client.zig", "        a.top = top;\n", ""),
    m("place-stays", "the pointer stays where it was in a window that moved", C, "        if (c.hover) |h| c.follow(h);\n", ""),
    m("place-held", "the same for one that holds the pointer", C, "        if (c.grab == .client) c.follow(c.grab.client);\n", ""),
    m("place-across", "a move straight up or down is not told", C, "if (c.told.x != c.localX(w) or c.told.y != c.localY(w))", "if (c.told.x != c.localX(w))"),
    m("bar-late-menu", "the higher window is shown without its menu first", "src/client.zig", "            if (a.opts.on_size) |f| f(a.opts.ctx);\n", ""),
    m("bar-whole", "the bar takes the whole output for its menu", P, "app.expand(if (self.want == .menu)", "app.expand(if (self.want == .ask)"),
    m("bar-anew", "the menu's memory is new each time", "src/client.zig", "        if (keep) std.mem.swap(Memories, &old, &a.spare);\n", "        std.mem.doNotOptimizeAway(keep);\n"),
    m("bar-keeps-all", "the memory of a question is kept", "src/client.zig", "s.height <= @max(a.most, a.opts.height) * a.scale", "s.height > 0"),
    m("bar-low-menu", "the menu opens in the low bar after an earlier answer", P, "app.sizing or self.ui.height <= self.bar.style.height", "app.sizing"),
    m("bar-beside", "a click beside the menu goes to the window there", C, " or w.risen()) return .{ .win = w, .part = .content };", ") return .{ .win = w, .part = .content };"),
    m("bar-no-answer", "a size the bar has already is not answered", C, "                    if (w.want) |*want| want.answer = true;\n", ""),
    m("bar-moved-press", "a press follows the button that moves under it", "src/bar/model.zig", "return std.meta.eql(@as(?Item, a), b);", "return b != null and std.meta.activeTag(a) == std.meta.activeTag(b.?);"),
    m("bar-drag-click", "letting go on another button clicks it", P, "if (at) |i| if (i.eql(was)) ", "if (at) |i| if (was != null) "),
    m("bar-no-question", "logging out never asks", P, "self.model.windows.items.len == 0) {", "self.model.windows.items.len < 1000) {"),
    m("bar-default-out", "Enter logs out when asked", P, '.buttons = &.{}, .default = 1 }', '.buttons = &.{}, .default = 0 }'),
    m("bar-power-unasked", "shutting down with nothing open is not asked", P, "if (end == .log_out and self", "if (self"),
    m("bar-power-mixed", "the answer is taken for another question", P, "                self.asked = end;\n", ""),
    m("bar-stays-open", "the panel keeps the whole screen after its menu closes", P, "                try app.collapse();\n                return true;", "                return false;"),
    m("bar-clock-room", "the clock's room is fixed", P, "        self.bar.place(&self.ui);\n        self.ui.damage(self.bar.strip());\n", "        self.ui.damage(self.bar.strip());\n"),
    # ---- arranging windows ----
    m("half-gap", "the halves leave a pixel between them", R, "area.w - half, area.h)", "half, area.h)"),
    m("switch-shifts", "a window that goes moves the choice", R, "if (s.at > i or s.at == s.n) s.at -|= 1;", "if (s.at == s.n) s.at -|= 1;"),
    m("hidden-hit", "a minimised window is clicked on", C, "            if (!w.shown()) continue;\n", "            if (!w.mapped()) continue;\n"),
    m("hidden-painted", "a minimised window is painted", C, "        if (w.hidden) return;\n        const r", "        const r"),
    m("hidden-covers", "a minimised window hides what is below it", C, "        if (w.hidden or !b.is_opaque) return .empty;", "        if (!b.is_opaque) return .empty;"),
    m("hidden-focus", "the keyboard goes to a minimised window", C, "o != not and o.shown() and", "o != not and o.mapped() and"),
    m("bring-hidden", "a minimised window that is chosen stays away", C, "        w.hidden = false;\n        c.raise(w);", "        c.raise(w);"),
    m("bring-pointer", "a window brought back under the pointer does not know of it", C, "        // It may be on top already, and the pointer over it.\n        c.pointer_stale = true;\n", ""),
    m("minimise-order", "what was minimised last comes last", C, "        while (to < i and c.stack.items[to].hidden) to += 1;\n", "        while (to < i and to > i) to += 1;\n"),
    m("activate-hidden", "a minimised window named by its number has the keyboard and stays away", C, "            c.bring(w);\n            return true;", "            c.raise(w);\n            c.setFocus(w);\n            return true;"),
    m("describe-hidden", "a minimised window tells what it would show", C, "w.number == number and w.shown() and !w.client.doomed and w.tells()", "w.number == number and w.mapped() and !w.client.doomed and w.tells()"),
    m("raise-hidden", "a program gives the keyboard to its minimised window, which stays away", C, "c.mayAct(cl, m.serial, now)) c.bring(w);", "c.mayAct(cl, m.serial, now)) {\n                    c.raise(w);\n                    c.setFocus(w);\n                }"),
    m("drag-want", "a size that is still to be asked for moves the window that is dragged", C, "        if (w.want) |*n| n.to = null;\n", ""),
    m("drag-sent", "a size that was asked for moves the window that is dragged", C, "        if (w.sent) |*n| n.to = null;\n", ""),
    m("drag-acked", "a size the program is drawing moves the window that is dragged", C, "        if (w.acked) |*n| n.to = null;\n", ""),
    m("tile-forgets", "a maximised window put in a half forgets the size it had", C, "if (w.tile == .none) w.back = w.settled();", "w.back = w.settled();"),
    m("tile-way-back", "maximised again too soon, a window forgets the size it had", C, "if (w.tile == .none) w.back = w.settled();", "if (w.tile == .none) w.back = w.content();"),
    m("tile-limits", "a window that is too wide for its half runs off the screen", C, "n.to.?.x = @min(x, @as(i32, @intCast(c.workArea().right())) - m.border - @as(i32, @intCast(n.w)));", "n.to.?.x = x;"),
    m("tile-narrow", "a narrow window in the right half stands at the middle", C, ".right => r.x + spare,", ".right => r.x,"),
    m("tile-centre", "a narrow maximised window stands in the corner", C, "r.x + @divTrunc(spare, 2)", "r.x"),
    m("half-outer", "a half is pulled at the edge of the screen", C, ".right => e = .{ .left = e.left },", ".right => {},"),
    m("edge-touched", "touching an edge undoes a size on its way", C, "        } else if (!w.told_resizing and (if (w.want) |n| !n.resizing else true)) {", "        } else if (w.told_resizing and w.tile == .full) {"),
    m("drag-below", "a window taken by its lower border is far from the pointer", C, "            if (g.dy >= 0) g.dy = -@divTrunc(c.chrome.metrics.title, 2);\n", ""),
    m("large-new", "a new window may be larger than the display", C, "            w.want = .{ .w = fits_w, .h = fits_h };\n"),
    m("large-off", "its close button is beyond the edge", C, "            w.x = @min(w.x, scr.w - m.border - @as(i32, @intCast(fits_w)));\n"),
    m("large-low", "its lower end is beyond the edge", C, "            w.y = @min(w.y, scr.h - m.border - @as(i32, @intCast(fits_h)));\n"),
    m("large-min", "it is told a size it cannot have", C, "limit(@min(w.w, scr.w - 2 * m.border), w.min.width,", "limit(@min(w.w, scr.w - 2 * m.border), 0,"),
    # ---- the seat's question ----
    m("ask-early", "what was typed before a question opened answers it", Q, "    busy: bool = true,", "    busy: bool = false,"),
    m("ask-kept", "letters typed before it are in the password", Q, "        if (self.busy) return true;\n        if (k.sym != sym.escape)", "        if (k.sym != sym.escape)"),
    m("ask-focus", "a click before it takes the keys from the password", Q, "        self.ui.setFocus(self.password.widget());\n    }\n\n    fn submit", "    }\n\n    fn submit"),
    m("ask-left", "the password stays in the field after a no", Q, "        self.password.setText(\"\");\n        self.on_cancel(self.ctx);", "        self.on_cancel(self.ctx);"),
    m("ask-sent", "the password stays in the field once it is sent", Q, "        self.password.setText(\"\");\n        self.say(\"Checking\"", "        self.say(\"Checking\""),
    m("ask-again", "there can be two noes", Q, "        if (self.busy) return;\n        self.busy = true;\n        self.password", "        self.busy = true;\n        self.password"),
    m("ask-cut", "a program's file is cut where the line ends", Q, "            if (self.fits(x[1]) != x[1].len) return error.TooLong;\n", ""),
    m("ask-text", "a program's file can look like another's", Q, "if (c < ' ' or c > '~') return false;", "if (c < ' ') return false;"),
    m("ask-control", "it can have control characters", Q, "if (c < ' ' or c > '~') return false;", "if (c > '~') return false;"),
    m("ask-empty", "no password is one", Q, "        if (self.password.text().len == 0) return ui.setFocus(self.password.widget());\n", "        _ = ui;\n"),
    # ---- the display given to another program ----
    m("pause-click", "a button that is held at a pause is let go where it is", C, "const away = -(1 << 24);", "const away = 5;"),
    m("pause-button", "a client's button stays down through a pause", C, "for (0..input_mod.key_count) |code| if (c.buttons.isSet(@intCast(code))) {\n                    const serial", "for (0..0) |code| if (c.buttons.isSet(@intCast(code))) {\n                    const serial"),
    m("pause-focus", "a client is not told of a pause", C, "        if (c.focused) |f| c.send(f.client, f.id, .focus_out);\n"),
    m("pause-mods", "Shift stays down through a pause", C, "if (c.keys_down.isSet(@intCast(code))) c.keys.update(@intCast(code), false);", "if (c.keys_down.isSet(@intCast(code))) c.keys.update(@intCast(code), true);"),
    m("pause-keys", "a key stays down through a pause", C, "        c.keys_down = .{};\n        c.buttons = .{};\n", "        c.buttons = .{};\n"),
    m("pause-switch", "the list of windows outlives a pause", C, "        _ = c.endSwitch(false);\n        switch (c.grab) {", "        switch (c.grab) {"),
    m("pause-frame", "who waits for a frame at a pause waits for ever", C, "            w.frame_flying = false;\n            w.frame_due = true;\n        };\n        c.paused = true;", "            w.frame_flying = false;\n        };\n        c.paused = true;"),
    m("pause-typed", "what is typed for another program reaches a client", C, "        if (c.paused) return;\n        defer c.sweep();\n        const s = c.screen();", "        defer c.sweep();\n        const s = c.screen();"),
    m("pause-drawn", "frames are drawn on another program's display", C, "        c.listTick(now);\n        if (c.paused) return;\n", "        c.listTick(now);\n"),
    m("pause-busy", "it does not sleep in a pause", C, "const work = !c.paused and (", "const work = ("),
    m("pause-cursor", "a cursor that has to wait keeps it awake in a pause", C, "if (!c.paused and (c.cursor_set_due", "if ((c.cursor_set_due"),
    m("pause-raised", "a window is raised in a pause", C, "        if (c.paused) return false;\n"),
    m("pause-told", "a window tells what it shows in a pause", C, "if (!c.paused) for (c.stack.items) |w| if (w.number == number and w.shown()", "for (c.stack.items) |w| if (w.number == number and w.shown()"),
    m("pause-early", "a window has the keyboard in a pause", C, "            if (!c.paused) {\n                c.send(n.client, n.id, .focus_in);", "            {\n                c.send(n.client, n.id, .focus_in);"),
    m("back-held", "the key that ended the question is typed into a window", C, "        c.ignored = held.*;\n", "        c.ignored = .{};\n        _ = held;\n"),
    m("back-forever", "a key that was held is nobody's for good", C, "c.ignored.set(k.code, k.pressed);", "c.ignored.set(k.code, true);"),
    m("back-old", "after a pause only what changed is painted", C, "        c.ignored = held.*;\n        c.outputResized();\n", "        c.ignored = held.*;\n"),
    m("back-cursor", "after a pause there is no cursor", C, "        c.outputResized();\n        c.cursor_set_due = true;\n", "        c.outputResized();\n"),
    m("back-focus", "after a pause no window has the keyboard", C, "        c.send(f.client, f.id, .focus_in);\n        c.sendSelection(f.client);\n    }\n", "        c.sendSelection(f.client);\n    }\n"),
    m("back-twice", "a second end of a pause does something", C, "        if (!c.paused) return;\n        c.paused = false;", "        c.paused = false;"),
    m("away-kept", "the display's memory is kept while another has it", G, "        if (g.away) return;\n        g.deinit();\n        g.away = true;", "        if (g.away) return;\n        g.away = true;"),
    m("away-lost", "a display that was given away is lost", G, "        if (g.away) return error.Busy;", "        if (g.away) return error.Lost;"),
    m("list-area", "the list stays where it was when the panel comes", C, "        c.reserved = reserve;\n        c.areaChanged();\n", "        c.reserved = reserve;\n"),
    m("reserve-same", "a bar that needs other room leaves the windows as they are", C, "        if (w.mapped() == was_mapped and reserve == c.reserved) return;", "        if (w.mapped() == was_mapped) return;"),
    m("tile-resize", "what is maximised keeps its size when the panel comes", C, "            if (o.tile != .none) {\n                c.retile(o);\n                continue;\n            }\n", ""),
    m("tile-edge", "the top pixel of a maximised window resizes it", C, ".full => e = .{},", ".full => {},"),
    m("snap-on-way", "a window dragged to an edge has the size back that it had there", C, "                g.win.back = g.from;\n"),
    m("snap-damage", "the preview stays on the screen", C, "        for ([_]arrange.Tile{ g.to, to }) |t| if (t != .none)", "        for ([_]arrange.Tile{to}) |t| if (t != .none)"),
    m("double-slow", "two slow clicks are a double click", C, " and now -| last.at <= double_click_ns", ""),
    m("double-far", "two clicks far apart are a double click", C, " and @abs(x - last.x) < near", ""),
    m("tool-slide", "letting go beside a button works it", C, "                if (g.over) switch (g.tool) {", "                if (g.over or c.buttons.count() == 0) switch (g.tool) {"),
    m("tool-hover-damage", "a button stays lit after the pointer leaves", C, "            c.damageTitle(h.win);\n"),
    m("keys-leak", "a window sees the desktop's keys", C, "        if (pressed and c.shortcut(code)) return;\n", "        if (pressed) _ = c.shortcut(code);\n"),
    m("keys-held", "with a button held a window sees the desktop's keys", C, "return busy or c.beginSwitch(mods.shift);", "return if (busy) false else c.beginSwitch(mods.shift);"),
    m("switch-click", "a click on the list is one on what is below it", C, "                _ = c.endSwitch(false);\n                return;\n", "                _ = c.endSwitch(false);\n"),
    m("switch-place", "the list is drawn smaller than it is said to be", C, "        c.chrome.switcher(s, clip, c.switcherBox().?, titles", "        c.chrome.switcher(s, clip, c.chrome.switchBox(c.workArea(), sw.n - 1), titles"),
    m("switch-alt", "the program left sees Alt pressed and let go", C, "        if (!pressed and c.switching != null and !c.keys.modifiers().alt) _ = c.endSwitch(true);\n", "        defer if (!pressed and c.switching != null and !c.keys.modifiers().alt) {\n            _ = c.endSwitch(true);\n        };\n"),
    m("switch-escape", "Escape takes the choice", C, "k.escape => return c.endSwitch(false)", "k.escape => return c.endSwitch(true)"),
    m("list-area-end", "the list stays where it was when the panel goes", C, "            c.dock = null;\n            c.areaChanged();\n", "            c.dock = null;\n"),
    m("switch-gone", "a window that goes stays in the list", C, "        if (c.switching) |*s| s.remove(w.number);\n", ""),
    m("bar-half-character", "a title is cut inside a character", "src/bar/style.zig", "        if (text[n] & 0xc0 == 0x80) continue;\n", ""),
    # ---- looks ----
    m("look-busy", "the bar changes under an open menu", P, "            if (self.ui.n_overlays > 0) return false;\n", "            if (self.ui.n_overlays > 0 and self.next_style == null) return false;\n"),
    m("look-shape", "beside the dock clicks are the bar's", P, "        if (g.w == self.bar.node.bounds.w or g.isEmpty()) return null;", "        if (g.h > 0) return null;"),
    m("look-menu-shape", "a menu over the dock is not drawn", P, "g.unionBounds(self.menu.node.ink()).intersect(self.ui.bounds())", "g"),
    m("look-early-shape", "the bar's place changes before its picture", C, "                w.next_shape = m;\n", "                w.next_shape = m;\n                w.shape = Rect.init(@intCast(m.x), @intCast(m.y), @intCast(m.width), @intCast(m.height));\n"),
    m("look-shape-anyone", "any client may say where it is clicked", C, "if (!cl.panel or w.dock == null) return fail", "if (w.dock == null and cl.panel) return fail"),
    m("look-untold", "open programs are not told of another theme", C, "        for (c.clients.items) |cl| c.sendTheme(cl);\n", ""),
    m("look-late", "a program that starts is not told the theme", C, "                c.sendTheme(cl);\n            },", "            },"),
    m("look-old", "a client that does not know themes is told", C, "c.opts.theme_name.len == 0 or cl.session.version < p.eventSince(.theme)", "c.opts.theme_name.len == 0"),
    m("look-back", "the background stays as it was", C, "        c.chrome.prepare(s.w, s.h);\n        c.addDamage(c.screen());", "        if (s.w == 1) c.chrome.prepare(s.w, s.h);\n        c.addDamage(c.screen());"),
    m("look-tiles", "what is maximised keeps its size in a theme with other frames", C, "            if (w.tile != .none) c.retile(w) else if (!c.opts.kiosk) c.keepReachable(w);\n", "            if (!c.opts.kiosk) c.keepReachable(w);\n"),
    m("look-corner-solid", "the rows of the round corners hide what is below", C, "        if (w.dock == null) r.h -= c.chrome", "        if (w.dock == null) r.h -= 0 * c.chrome"),
    m("look-cut-lost", "a part beside a window is not painted", C, "                c.paintFrom(s, Rect.fromEdges(right, hidden.y, r.right(), bottom), i, cuts + 1);\n", "                if (right < 0) c.paintFrom(s, r, i, cuts + 1);\n"),
    m("look-cycle", "the icon brings the window in use", "src/bar/model.zig", "all[(now + k) % all.len]", "all[(now + k - 1) % all.len]"),
    m("look-start", "the icon starts a second one", "src/bar/model.zig", "            if (last) |w| return .{ .activate = w.number };\n", "            if (last) |w| if (item == .program) return .{ .activate = w.number };\n"),
    m("look-dots", "a dot is the whole program's", "src/bar/dock.zig", "        dots(m, item, at, out);\n", ""),
    # ---- leaving ----
    m("leave-all", "all windows are asked at once", C, "            return;\n        }\n        var i = c.stack.items.len;\n        const next", "            if (l.state == .silent) return;\n        }\n        var i = c.stack.items.len;\n        const next"),
    m("leave-back", "the window at the back is asked first", C, "            i -= 1;\n            if (c.listedWindow(c.stack.items[i].number)) |w| break w;", "            i -= 1;\n            if (c.listedWindow(c.stack.items[c.stack.items.len - 1 - i].number)) |w| break w;"),
    m("leave-kills", "a window that is silent is ended unasked", C, "        l.named = true;\n        c.tellLeaving(l.window, .silent);\n", "        l.named = true;\n        c.tellLeaving(l.window, .silent);\n        if (c.listedWindow(l.window)) |w| fail(w.client, .closed_by_user);\n"),
    m("leave-end-any", "the panel may end a window that is not silent", C, "if (!l.named or l.window != m.window or", "if (l.window != m.window or"),
    m("leave-end-other", "the panel may end another window", C, "if (!l.named or l.window != m.window or", "if (!l.named or"),
    m("leave-anyone", "any client may have all windows closed", C, "                if (!cl.panel) return fail(cl, .not_panel);\n                if (!c.acted(cl, m.serial, now)) return c.tellLeaving", "                if (!c.acted(cl, m.serial, now)) return c.tellLeaving"),
    m("leave-old-click", "all windows are closed without a click", C, "if (!c.acted(cl, m.serial, now)) return c.tellLeaving(0, .kept);", "if (m.serial == 0 and now == 0) return c.tellLeaving(0, .kept);"),
    m("leave-pause", "the windows are asked on while nobody is there", C, "        c.stay(if (c.leaving) |l| l.window else 0);\n"),
    m("leave-paused", "it begins while nobody is there", C, "                if (c.paused) return c.tellLeaving(0, .kept);\n"),
    m("leave-hours", "a question left alone ends the session hours later", C, "if (now -| l.since >= c.opts.close_asking_ns) c.stay(w.number)", "if (now -| l.since >= 100 * c.opts.close_asking_ns) c.stay(w.number)"),
    m("leave-stale", "an answer to an earlier close counts", C, "                if (m.serial == 0 or m.serial != w.close_heard) return;\n"),
    m("leave-behind", "a window that asks stays where it is", C, "        c.launch = null;\n        c.bring(w);\n        c.tellLeaving(w.number, .asking);", "        c.launch = null;\n        c.tellLeaving(w.number, .asking);"),
    m("leave-early", "the session ends before the windows have closed", P, "        self.leaving = self.asked;\n        self.tell = .close_all;\n", "        self.leaving = self.asked;\n        self.tell = .close_all;\n        self.choice = .{ .end = self.asked };\n"),
    m("leave-kept-goes", "the session ends though a window was kept", P, "            .kept => {\n                self.endDead();\n                self.leaving = null;", "            .kept => {\n                self.choice = .{ .end = end };\n                self.leaving = null;"),
    m("leave-dead-default", "Enter ends a program that does not answer", P, "\"Wait\", \"Cancel\" }, .default = 2", "\"Wait\", \"Cancel\" }, .default = 0"),
    m("leave-dead-stays", "the question stays when its program has gone", P, "            if (number == self.silent) self.endDead();\n"),
    m("leave-steals", "a window takes the keyboard from the bar's question", C, "if (l.said) |said| if (!c.panelHasKeys()) {", "if (l.said) |said| if (said == .kept or said == .asking) {"),
    m("leave-no-way", "a window that keeps the session keeps it for ever", P, "        self.held = true;\n"),
    m("leave-again-default", "Enter ends all without asking", P, "                self.ask.default = self.ask.buttons.len - 1;\n", "                self.ask.default = 1;\n"),
    m("leave-start", "a program is started, and the session still ends", P, "            self.stay();\n            self.choice = .{ .start = i };\n            return;", "            self.choice = .{ .start = i };\n            return;"),
    m("leave-untold", "a program does not say that it asks", "src/client.zig", "        if (state == .going or (state == .asking and a.close_asking)) return;", "        if (state != .kept) return;"),
]


def limited(cmd, cwd, seconds):
    """Run `cmd`: its exit status, its output, and whether it took too long. Then all of it is
    stopped: `zig build` alone would leave the test it started running for ever."""
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                         encoding="utf-8", errors="replace", start_new_session=True)
    try:
        out = p.communicate(timeout=seconds)[0]
        return p.returncode, out, False
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        return -1, p.communicate()[0], True


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    zig, work, only = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3:]
    skip = shutil.ignore_patterns(".zig-cache*", "zig-out", "zig-pkg")
    for d in DEPS:
        shutil.copytree(os.path.join(os.path.dirname(HERE), d), os.path.join(work, d), ignore=skip, dirs_exist_ok=True)
    root = os.path.join(work, "zcomp")

    def run():
        code, out, hung = limited([zig, "build", "test", "-j2", "-Dquick"], root, 1200)
        if hung:
            return code, out, ["(hangs)"]
        return code, out, sorted(set(re.findall(r"error: '(?:[\w.]*\.)?test\.(.+?)' (?:failed|terminated|leaked|logged|timed)", out)))

    code, out, _ = run()
    if code != 0:
        sys.exit("the suite is red before any mutation:\n" + out[-3000:])
    print("| mutation | what breaks | tests that turned red |\n|---|---|---|", flush=True)
    bad = n = 0
    for mu in MUTATIONS:
        if only and mu["id"] not in only:
            continue
        n += 1
        path = os.path.join(root, mu["file"])
        src = open(path).read()
        if src.count(mu["find"]) != 1:
            print("| `%s` | %s | **INVALID: snippet occurs %d times** |" % (mu["id"], mu["what"], src.count(mu["find"])), flush=True)
            bad += 1
            continue
        try:
            open(path, "w").write(src.replace(mu["find"], mu["replace"]))
            try:
                code, out, red = run()
            except subprocess.TimeoutExpired:
                code, out, red = 1, "", ["(the suite hung)"]
        finally:
            open(path, "w").write(src)
        if "compilation error" in out:
            err = re.search(r"error: .*", out)
            verdict = "**INVALID: does not compile** " + (err.group(0) if err else "")
            bad += 1
        elif code == 0:
            verdict = "**NONE: survived**"
            bad += 1
        else:
            verdict = "; ".join(red[:3]) + (" (+%d)" % (len(red) - 3) if len(red) > 3 else "") if red else "(crashed)"
        print("| `%s` | %s | %s |" % (mu["id"], mu["what"], verdict), flush=True)
    print("\n%d of %d mutations red" % (n - bad, n))
    sys.exit(1 if bad else 0)


main()
