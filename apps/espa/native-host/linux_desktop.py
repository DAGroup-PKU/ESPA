# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
"""Linux desktop adapter for ESPA's reviewed application actions."""
import base64
from collections import deque
import hashlib
import json
import os
from pathlib import Path
import re
import platform
import shutil
import subprocess
import sys
import tempfile
import time
import zlib

import gi
gi.require_version("Atspi", "2.0")
from gi.repository import Atspi as A, Gio, GLib


class AppError(Exception):
    pass


DESKTOP_APPS = {
    "wechat": ("wechat.desktop", {"/opt/wechat/wechat"}),
    "zoom": ("Zoom.desktop", {"/opt/zoom/zoom", "/opt/zoom/zoom.real"}),
    "tencent_meeting": ("wemeetapp.desktop", {"/opt/wemeet/bin/wemeetapp"}),
}


def launch_desktop_app(desktop):
    context = Gio.AppLaunchContext()
    context.setenv("QT_LINUX_ACCESSIBILITY_ALWAYS_ON", "1")
    if desktop.get_id() == APPS["wechat"][0] and os.environ.get("DISPLAY"):
        context.setenv("QT_QPA_PLATFORM", "xcb")
    return desktop.launch([], context)


APPS = {**DESKTOP_APPS, "notepad": ("org.gnome.TextEditor.desktop", {"/usr/bin/gnome-text-editor", "/usr/bin/gedit", "/usr/bin/kate"})}
BROWSERS = {"/opt/google/chrome/chrome", "/usr/lib/chromium/chromium", "/usr/lib/firefox/firefox", "/opt/microsoft/msedge/msedge"}


def has(node, state):
    return node.get_state_set().contains(state)


def children(node):
    for index in range(min(node.get_child_count(), 180)):
        child = node.get_child_at_index(index)
        if child:
            yield child


def controls(root):
    queue = deque([root])
    seen = set()
    while queue and len(seen) < 900:
        node = queue.popleft()
        if node.path in seen or node.get_role() == A.Role.PASSWORD_TEXT:
            continue
        seen.add(node.path)
        if has(node, A.StateType.SHOWING):
            yield node
        queue.extend(children(node))


def windows(browsers=False):
    for app in children(A.get_desktop(0)):
        pid = app.get_process_id()
        try:
            binary = os.readlink(f"/proc/{pid}/exe")
        except OSError:
            continue
        kind = next((name for name, (_, paths) in APPS.items() if binary in paths), None)
        if not (binary in BROWSERS if browsers else kind):
            continue
        for frame in children(app):
            if frame.get_role() in (A.Role.FRAME, A.Role.WINDOW, A.Role.DIALOG, A.Role.FILE_CHOOSER) and has(frame, A.StateType.SHOWING):
                yield f"{pid}:{zlib.crc32(frame.path.encode())}", kind, frame


def unique(rows, error):
    items = list(rows)
    if len(items) != 1:
        raise AppError(error)
    return items[0]


def activate(node):
    action = node.get_action_iface()
    if action and has(node, A.StateType.ENABLED):
        for idx in range(action.get_n_actions()):
            if action.get_action_name(idx).lower() in ("click", "press", "activate", "open"):
                if action.do_action(idx):
                    return
    raise AppError("客户端未提供可验证的点击操作。")


def value(node):
    text = node.get_text_iface()
    return A.Text.get_text(text, 0, -1) if text else ""


def set_value(node, text):
    editable = node.get_editable_text_iface()
    if not editable or not editable.set_text_contents(text) or value(node) != text:
        raise AppError("客户端未确认输入的内容。")


def wait_for(read, message, timeout=3):
    deadline = time.monotonic() + timeout
    while True:
        context = GLib.MainContext.default()
        while context.pending():
            context.iteration(False)
        result = read()
        if result:
            return result
        if time.monotonic() >= deadline:
            raise AppError(message)
        time.sleep(0.12)


def name(node):
    return (node.get_name() or "").strip()


def exact(nodes, labels, roles=None):
    return [n for n in nodes if name(n) in labels and (roles is None or n.get_role() in roles)]


def wechat_control_point(frame_rect, control_rect, width, height):
    if frame_rect.width <= 0 or frame_rect.height <= 0 or control_rect.width <= 0 or control_rect.height <= 0:
        raise AppError("无法核对微信控件的位置。")
    scale = width / frame_rect.width
    if abs(height - frame_rect.height * scale) > 3:
        raise AppError("微信窗口大小已变化。")
    x = round((control_rect.x - frame_rect.x + control_rect.width / 2) * scale)
    y = round((control_rect.y - frame_rect.y + control_rect.height / 2) * scale)
    if not (0 <= x < width and 0 <= y < height):
        raise AppError("微信控件位于窗口之外。")
    return x, y


def wechat_x_window(frame):
    os.environ["GDK_BACKEND"] = "x11"
    gi.require_version("Gdk", "3.0")
    gi.require_version("GdkX11", "3.0")
    gi.require_version("Wnck", "3.0")
    from gi.repository import Gdk, GdkX11, Wnck
    screen = Wnck.Screen.get_default()
    if not screen:
        raise AppError("未连接到微信所在的 X11 显示器。")
    screen.force_update()
    matches = [w for w in screen.get_windows() if w.get_pid() == frame.get_process_id() and w.get_name() == name(frame)]
    if not matches:
        return None
    host = unique(matches, "微信窗口不唯一。")
    window = GdkX11.X11Window.foreign_new_for_display(Gdk.Display.get_default(), host.get_xid())
    return (host, window) if window else None


def wechat_click(frame, node):
    target = wechat_x_window(frame) if os.environ.get("DISPLAY") else None
    if not target:
        return activate(node)
    from gi.repository import Gdk
    host, window = target
    if not has(node, A.StateType.SHOWING):
        raise AppError("微信控件已消失。")
    # Qt's window-relative extents are malformed on scaled XWayland desktops.
    box = frame.get_component_iface().get_extents(A.CoordType.SCREEN)
    rect = node.get_component_iface().get_extents(A.CoordType.SCREEN)
    _, _, width, height = host.get_client_window_geometry()
    x, y = wechat_control_point(box, rect, width, height)
    for event in (Gdk.EventType.BUTTON_PRESS, Gdk.EventType.BUTTON_RELEASE):
        if not Gdk.test_simulate_button(window, x, y, 1, Gdk.ModifierType(0), event):
            raise AppError("微信窗口未接受点击。")


def wechat_running():
    for proc in Path("/proc").glob("[0-9]*"):
        try:
            if os.readlink(proc / "exe") in APPS["wechat"][1]:
                return True
        except OSError:
            continue
    return False


def session_row_matches(node, contact):
    if node.get_role() not in (A.Role.LIST_ITEM, A.Role.TABLE_CELL, A.Role.TREE_ITEM):
        return False
    return name(node).partition("\n")[0] == contact


def chat_frame():
    def visible_frames():
        return [w for _, kind, w in windows() if kind == "wechat" and w.get_role() in (A.Role.FRAME, A.Role.WINDOW)]

    frames = visible_frames()
    if not frames:
        app = Gio.DesktopAppInfo.new(APPS["wechat"][0])
        if not app:
            raise AppError("未找到 Linux 微信的桌面启动项。")
        running = wechat_running()
        if not launch_desktop_app(app):
            raise AppError("无法启动 Linux 微信。")
        message = ("微信已运行，但没有可访问的主窗口。请先从微信托盘显示主窗口；若仍无效，请正常退出微信，再从 ESPA 打开微信以启用辅助功能。"
                   if running else "已请求启动微信，请登录并打开主窗口后重试。")
        frames = wait_for(visible_frames, message, 4)
    if len(frames) > 1:
        frames = [w for w in frames if name(w) in {"微信", "WeChat", "Weixin"}]
    return unique(frames, "请保留一个可访问的微信主窗口后重试。")


def qt_history(frame):
    lists = exact(controls(frame), {"消息", "Messages"}, {A.Role.LIST})
    return lists[0] if len(lists) == 1 else None


def screen_box(node):
    return node.get_component_iface().get_extents(A.CoordType.SCREEN)


def chat_header(frame, contact):
    if name(frame) == contact:
        return True
    matches = exact(controls(frame), {contact})
    for n in matches:
        if n.get_role() in (A.Role.HEADING, A.Role.HEADER) or (n.get_accessible_id() or "").lower() in ("chattitle", "chat_title", "chatname", "chat_name"):
            return True
    history = qt_history(frame)
    if not history:
        return False
    box = screen_box(history)
    for n in matches:
        if n.get_role() == A.Role.LABEL:
            title = screen_box(n)
            if (title.width > 0 and title.height > 0 and box.x <= title.x < box.x + box.width
                    and 0 <= box.y - (title.y + title.height) <= 64):
                return True
    return False


def ensure_contact(contact):
    frame = chat_frame()
    login_labels = {"需在手机上完成登录", "请在手机上确认登录", "Confirm login on your phone"}
    if exact(controls(frame), login_labels):
        raise AppError("微信窗口已连接，请在手机上完成本次 Linux 登录后重试。")
    if exact(controls(frame), {"登录", "Log In", "Log in"}, {A.Role.PUSH_BUTTON}):
        raise AppError("微信窗口已连接，请先完成客户端登录。")
    if chat_header(frame, contact):
        return frame
    def contacts():
        return [n for n in controls(frame) if session_row_matches(n, contact)]
    rows = contacts()
    if not rows:
        search = unique((n for n in exact(controls(frame), {"搜索", "Search", "搜索联系人", "Search contacts"}) if n.get_editable_text_iface()),
                        "微信未公开联系人搜索控件，请登录并开启桌面辅助功能。")
        set_value(search, contact)
        rows = wait_for(contacts, "未找到完全匹配的联系人。")
    wechat_click(frame, unique(rows, "联系人不唯一，请使用唯一备注。"))
    wait_for(lambda: chat_header(frame, contact), "无法核对聊天标题，已停止。")
    return frame


def check_chat(frame, contact):
    if not chat_header(frame, contact):
        raise AppError("聊天对象发生变化，已停止。")


def composer(frame):
    editors = [n for n in controls(frame) if has(n, A.StateType.EDITABLE) and n.get_editable_text_iface()]
    named = [n for n in editors if name(n) in {"消息", "输入消息", "消息输入框", "Message", "Type a message"}
             or (n.get_accessible_id() or "").lower() in {"chatinput", "messageinput", "chat_input"}]
    if named:
        return unique(named, "微信未公开唯一的消息输入框。")
    history = qt_history(frame)
    if history:
        box = screen_box(history)
        candidates = []
        for n in editors:
            r = screen_box(n)
            if (has(n, A.StateType.MULTI_LINE) and r.width > 0 and r.height > 0 and
                    box.x <= r.x < box.x + box.width and box.y + box.height <= r.y):
                candidates.append(n)
        return unique(candidates, "微信未公开唯一的消息输入框。")
    raise AppError("微信未公开唯一的消息输入框。")


def has_sent_bubble(pixbuf):
    """Check a single Qt text row at logical resolution, excluding the avatar."""
    width, height = pixbuf.get_width(), pixbuf.get_height()
    if width < 150 or height < 12:
        return False
    pixels = memoryview(pixbuf.get_pixels())
    stride, channels = pixbuf.get_rowstride(), pixbuf.get_n_channels()

    def green(x, y):
        i = y * stride + x * channels
        r, g, b = pixels[i:i + 3]
        return g >= 100 and g - r >= 26 and g - b >= 27

    # The outgoing bubble ends just before the avatar gutter. Its top and
    # bottom padding have uninterrupted runs of green, even for long text.
    left_edges = []
    for y in range(2, height - 2, 2):
        x = width - 53
        while x >= width - 85 and not green(x, y):
            x -= 1
        if x < width - 85 or green(width - 52, y):
            continue
        end = x
        while x >= 0 and green(x, y):
            x -= 1
        if end - x >= 16:
            left_edges.append(x + 1)
    if len(left_edges) < 3:
        return False
    left = min(left_edges)
    if left < 48:
        return False

    # WeChat places the red failure badge immediately left of the bubble.
    red = 0
    for y in range(0, height, 2):
        for x in range(max(0, left - 36), left, 2):
            i = y * stride + x * channels
            r, g, b = pixels[i:i + 3]
            if r > 175 and r - g > 85 and r - b > 75:
                red += 1
                if red >= 6:
                    return False
    return True


def message_row_pixels(frame, row):
    if not os.environ.get("DISPLAY"):
        return False
    target = wechat_x_window(frame)
    if not target:
        return False
    from gi.repository import Gdk, GdkPixbuf
    _, window = target
    box, rect, history = screen_box(frame), screen_box(row), screen_box(row.get_parent())
    if (min(box.width, box.height, rect.width, rect.height) <= 0
            or rect.x != history.x or rect.width != history.width
            or rect.y < history.y or rect.y + rect.height > history.y + history.height):
        return False
    sx, sy = window.get_width() / box.width, window.get_height() / box.height
    pixbuf = Gdk.pixbuf_get_from_window(window, round((rect.x - box.x) * sx), round((rect.y - box.y) * sy),
                                        round(rect.width * sx), round(rect.height * sy))
    if not pixbuf:
        return False
    logical = pixbuf.scale_simple(rect.width, rect.height, GdkPixbuf.InterpType.BILINEAR)
    return logical


def outgoing_text_bubble(frame, row):
    logical = message_row_pixels(frame, row)
    return bool(logical) and has_sent_bubble(logical)


def matching_messages(frame, contact, expected):
    history = qt_history(frame) or unique(exact(controls(frame), {"消息列表", "聊天记录", "Messages", "Chat history"}),
                                         "微信未公开消息列表，无法核对回执。")
    matches = {}
    for row in controls(history):
        attrs = row.get_attributes() or {}
        if attrs.get("direction") in ("incoming", "received"):
            continue
        if (row.get_role() == A.Role.LIST_ITEM and row.get_parent().path == history.path
                and row.get_name() == expected):
            matches.setdefault(row.path, (row, contact == "文件传输助手"))
        if (attrs.get("direction") in ("outgoing", "sent") or
                name(row) in {"我发送的消息", "我的消息", "Outgoing message", "Sent message"} or
                (row.get_accessible_id() or "").lower() in {"outgoingmessage", "outgoing_message", "sent_message"}):
            for n in controls(row):
                if n.get_name() == expected:
                    matches[n.path] = (n, True)
    return matches


def new_message_echo(frame, contact, expected, before, *, text=True):
    current = matching_messages(frame, contact, expected)
    if len(current) <= len(before) or not before.issubset(current):
        return False
    return any(known_sent or (text and outgoing_text_bubble(frame, row))
               for path, (row, known_sent) in current.items() if path not in before)


def button(frame, labels):
    return unique(exact(controls(frame), labels, {A.Role.PUSH_BUTTON}), "客户端未公开唯一的按钮：" + " / ".join(sorted(labels)))


def attachment_card(label, filename, size):
    lines = label.splitlines()
    if lines[-1:] in (["微信电脑版"], ["WeChat for Windows"], ["WeChat for Linux"], ["WeChat Desktop"]):
        lines.pop()
    if len(lines) != 3 or lines[0] not in {"文件", "File"} or lines[1] != filename:
        return False
    match = re.fullmatch(r"(\d+(?:\.\d+)?)\s*(B|KB|K|MB|M|GB|G)", lines[2], re.I)
    if not match:
        return False
    number, unit = match.groups()
    multiplier = 1024 ** {"B": 0, "K": 1, "M": 2, "G": 3}[unit[0].upper()]
    if multiplier == 1:
        return float(number) == size
    decimals = len(number.partition(".")[2])
    return abs(float(number) - size / multiplier) < 10 ** -decimals


def attachment_image(path):
    from PIL import Image, ImageOps
    try:
        with Image.open(path) as image:
            if image.width * image.height > 40_000_000:
                return None
            image = ImageOps.exif_transpose(image)
            image.thumbnail((512, 512))
            return image.convert("RGB")
    except (OSError, Image.DecompressionBombError):
        return None


def attachment_pixels(frame, row):
    from PIL import Image
    pix = message_row_pixels(frame, row)
    if not pix:
        return None
    mode = "RGB" if pix.get_n_channels() == 3 else "RGBA"
    return Image.frombytes(mode, (pix.get_width(), pix.get_height()), pix.get_pixels(),
                           "raw", mode, pix.get_rowstride()).convert("RGB")


def attachment_bubble_matches(image, source=None):
    from PIL import Image, ImageChops, ImageStat
    if image is None:
        return False
    width, height = image.size
    if width < 150 or height < 20:
        return False
    # Qt aligns the sender's avatar and attachment against the right gutter.
    background = image.getpixel((1, 1))
    contrast = ImageChops.difference(image, Image.new("RGB", image.size, background))
    mask = contrast.convert("L").point(lambda v: 255 if v > 6 else 0)
    avatar = mask.crop((width - 58, 0, width - 12, min(height, 52))).getbbox()
    if not avatar or avatar[2] - avatar[0] < 20 or avatar[3] - avatar[1] < 18:
        return False
    content = mask.crop((0, 0, width - 65, height)).getbbox()
    if not content or not width - 82 <= content[2] <= width - 65:
        return False
    left, top, right, bottom = content
    if left < 3 or bottom - top < 8:
        return False
    # A failed transfer can retain both its bubble and its accessible label.
    status_end = width - 72 - (round((bottom - top) * source.width / source.height) if source else 247)
    if status_end > 0:
        gutter = image.crop((max(0, status_end - 30), top, min(width, status_end), bottom))
        colors = gutter.getcolors(maxcolors=gutter.width * gutter.height) or []
        if sum(count for count, (r, g, b) in colors if r > 175 and r - g > 85 and r - b > 75) >= 10:
            return False
    if source is None:
        return True
    thumb_width = round((bottom - top) * source.width / source.height)
    thumb_left = right - thumb_width
    if abs(thumb_left - left) > 8 or thumb_left < 0:
        return False
    # Ignore rounded borders and compare the actual uploaded picture to its echo.
    stamp = (24, 24)
    def fingerprint(im):
        return im.resize(stamp, Image.Resampling.BILINEAR).crop((2, 2, 22, 22))
    observed = image.crop((thumb_left, top, right, bottom))
    difference = ImageChops.difference(fingerprint(observed), fingerprint(source))
    return max(ImageStat.Stat(difference).mean) < 15


def attachment_rows(frame, filename, size):
    history = qt_history(frame)
    if not history:
        return {}
    rows = {}
    for row in children(history):
        if row.get_role() != A.Role.LIST_ITEM:
            continue
        label = name(row)
        if label in {"图片", "[图片]", "Image", "Photo", "[Photo]"}:
            rows[row.path] = (row, "image")
        elif attachment_card(label, filename, size):
            rows[row.path] = (row, "file")
    return rows


def attachment_echo(frame, contact, path, source, size, before, original_matches):
    if new_message_echo(frame, contact, path.name, original_matches, text=False):
        return True
    for key, (row, kind) in attachment_rows(frame, path.name, size).items():
        if key in before or (kind == "image" and source is None):
            continue
        if attachment_bubble_matches(attachment_pixels(frame, row), source if kind == "image" else None):
            return True
    return False


def select_wechat_file(frame, contact, path):
    labels = {"打开", "打开文件", "选择文件", "Open", "Open File", "Select File"}
    def chooser():
        choices = [w for _, k, w in windows() if k == "wechat" and w.get_process_id() == frame.get_process_id()
                   and w.get_role() in (A.Role.FILE_CHOOSER, A.Role.DIALOG) and name(w) in labels]
        return unique(choices, "微信文件选择窗口不唯一。") if choices else None

    if chooser():
        raise AppError("微信已有文件选择窗口，请先处理。")
    wechat_click(frame, button(frame, {"发送文件", "文件", "Send File", "Send file"}))
    dialog = wait_for(chooser, "无法核对微信文件选择窗口。")
    entry = unique((n for n in controls(dialog) if has(n, A.StateType.EDITABLE) and n.get_editable_text_iface()),
                   "文件选择器未公开唯一路径输入框。")
    set_value(entry, str(path))
    check_chat(frame, contact)
    wechat_click(dialog, button(dialog, {"打开", "Open", "确定", "OK"}))

    def staged():
        for _, kind, w in windows():
            if (kind == "wechat" and w.get_process_id() == frame.get_process_id() and w.path != dialog.path
                    and w.get_role() == A.Role.DIALOG and exact(controls(w), {path.name})):
                sends = exact(controls(w), {"发送", "Send"}, {A.Role.PUSH_BUTTON})
                if len(sends) == 1 and has(sends[0], A.StateType.ENABLED):
                    return w, sends[0]
        if value(composer(frame)) == "\ufffc":
            send = button(frame, {"发送", "Send"})
            if has(send, A.StateType.ENABLED):
                return frame, send
        return None
    return wait_for(staged, "文件已选择，但微信未公开可核对的待发送附件。", 5)


def send_wechat(data):
    args = data["args"]
    contact = args["contact"]
    revision = hashlib.sha256(json.dumps(args, ensure_ascii=False, sort_keys=True).encode()).hexdigest()
    if data.get("preview"):
        return {"ok": True, "revision": revision, "message": "确认后将核对微信聊天标题和发送回显。"}
    if data.get("reviewed") != revision:
        raise AppError("发送内容已变化，请重新确认。")
    frame = ensure_contact(contact)
    parts = []
    if args.get("text"):
        parts.append(("text", args["text"], None))
    if data.get("image"):
        image = base64.b64decode(data["image"], validate=True)
        parts.append(("file", "ESPA-" + hashlib.sha256(image).hexdigest()[:12] + ".jpg", image))
    for f in data.get("files", []):
        filename = f["name"]
        if Path(filename).name != filename or filename in ("", ".", ".."):
            raise AppError("附件文件名无效。")
        parts.append(("file", filename, base64.b64decode(f["contentBase64"], validate=True)))
    if any(kind == "file" for kind, _, _ in parts):
        try:
            from PIL import Image
        except ImportError:
            raise AppError("请为系统 Python 安装 Pillow 后再发送微信附件。")
    submitted = verified = 0
    try:
        with tempfile.TemporaryDirectory(prefix="espa-wechat-") as tmp:
            for index, (kind, expected, payload) in enumerate(parts):
                check_chat(frame, contact)
                draft = composer(frame)
                if value(draft):
                    raise AppError("微信有待发送草稿，请先处理。")
                before = set(matching_messages(frame, contact, expected))
                if kind == "text":
                    set_value(draft, expected)
                    send = button(frame, {"发送", "Send"})
                else:
                    folder = Path(tmp) / str(index)
                    folder.mkdir()
                    path = folder / expected
                    path.write_bytes(payload)
                    source = attachment_image(path)
                    previous_rows = set(attachment_rows(frame, expected, len(payload)))
                    send_window, send = select_wechat_file(frame, contact, path)
                check_chat(frame, contact)
                submitted += 1
                print("ESPA_WECHAT_SUBMITTED " + str(index), file=sys.stderr, flush=True)
                wechat_click(frame if kind == "text" else send_window, send)

                def echoed():
                    check_chat(frame, contact)
                    if value(composer(frame)):
                        return False
                    if kind == "text":
                        return new_message_echo(frame, contact, expected, before)
                    return attachment_echo(frame, contact, path, source, len(payload), previous_rows, before)

                wait_for(echoed, "未取得对应消息回显。", 5 if kind == "text" else 30)
                verified += 1
        return {"ok": True, "verified": True, "message": f"已在微信「{contact}」聊天中核对新增的 {len(parts)} 项回显。"}
    except Exception as exc:
        reason = str(exc) if isinstance(exc, AppError) else "微信辅助功能未完成操作。"
        return {"ok": False, "submitted": bool(submitted), "partial": bool(verified),
                "message": reason + (" 请在微信中核对后再操作。" if submitted else " 未点击发送。")}


def run(data):
    tool, args = data["name"], data["args"]
    if tool == "focus_review":
        marker = "ESPA · 微信发送确认 [" + args["id"] + "]"
        matches = [w for _, _, w in windows(True) if name(w).startswith(marker)]
        if len(matches) != 1:
            return {"ok": False}
        w = matches[0]
        if not args["checkOnly"] and not has(w, A.StateType.ACTIVE):
            w.get_component_iface().grab_focus()
        return {"ok": has(w, A.StateType.ACTIVE)}
    if tool == "wechat_find_contact":
        ensure_contact(args["contact"])
        return {"ok": True, "message": "已核对微信聊天标题：" + args["contact"]}
    if tool == "wechat_send_message":
        return send_wechat(data)
    if tool == "windows_terminal":
        disk = shutil.disk_usage(Path.home())
        result = {"hostname": platform.node(), "disk": f"{disk.free // (1<<30)} GiB 可用", "date": time.strftime("%Y-%m-%d %H:%M:%S %Z"),
                  "os": platform.platform(), "working_directory": os.getcwd()}
        return {"ok": True, "message": result[args["command"]]}
    if tool == "windows_open_app":
        app = args["app"]
        if app == "terminal":
            subprocess.Popen(["x-terminal-emulator"], start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        else:
            for entry in ([APPS[app][0], "org.gnome.gedit.desktop", "org.kde.kate.desktop"] if app == "notepad" else [APPS[app][0]]):
                try:
                    if launch_desktop_app(Gio.DesktopAppInfo.new(entry)):
                        break
                except (TypeError, GLib.Error):
                    continue
            else:
                raise AppError("此应用未安装或缺少桌面启动项。")
        return {"ok": True, "message": "已请求桌面启动应用。"}
    listed = list(windows())
    if tool == "windows_apps":
        items = []
        for ident, app, w in listed:
            box = w.get_component_iface().get_extents(A.CoordType.WINDOW)
            items.append(f"{app} · {name(w)} · {ident} · {box.width}×{box.height}")
        return {"ok": True, "message": "\n".join(items) or "当前没有可访问的受支持窗口。"}
    _, app, w = unique((r for r in listed if r[0] == args["window_id"]), "目标窗口已变化，请重新列出窗口。")
    box = w.get_component_iface().get_extents(A.CoordType.WINDOW)
    if tool == "windows_click":
        x, y = args["x"], args["y"]
        if not (0 <= x < box.width and 0 <= y < box.height):
            raise AppError("坐标在目标窗口之外。")
        hits = []
        for n in controls(w):
            component = n.get_component_iface()
            if component and n.get_action_iface() and component.contains(x, y, A.CoordType.WINDOW):
                hits.append(n)
        if not hits:
            raise AppError("该位置没有公开的可点击控件。")
        target = hits[-1]
    else:
        target = unique((n for n in controls(w) if has(n, A.StateType.FOCUSED)), "请先在目标窗口中选择可访问的输入控件。")
    revision = json.dumps([args["window_id"], app, name(w), target.path, name(target), args], sort_keys=True)
    if data.get("preview"):
        return {"ok": True, "revision": revision, "message": f"{app} · {name(w)} · {name(target)}"}
    if revision != data.get("reviewed"):
        raise AppError("目标窗口或控件已变化，请重新确认。")
    if tool == "windows_click":
        activate(target)
    elif tool == "windows_type":
        edit = target.get_editable_text_iface()
        text = target.get_text_iface()
        if not edit or not text or not edit.insert_text(text.get_caret_offset(), args["text"], -1):
            raise AppError("目标控件未接受文本。")
    elif tool == "windows_key":
        gi.require_version("Gdk", "3.0")
        from gi.repository import Gdk
        if not w.get_component_iface().grab_focus() or not target.get_component_iface().grab_focus():
            raise AppError("无法聚焦目标控件。")
        if not has(w, A.StateType.ACTIVE) or not has(target, A.StateType.FOCUSED):
            raise AppError("目标窗口不在前台。")
        key = {"Enter": "Return", "Backspace": "BackSpace"}.get(args["key"], args["key"])
        if not A.generate_keyboard_event(Gdk.keyval_from_name(key), None, A.KeySynthType.SYM):
            raise AppError("桌面会话未接受按键。")
    else:
        raise AppError("不支持此操作。")
    return {"ok": True, "message": "目标控件已接受操作。"}


if __name__ == "__main__":
    os.umask(0o077)
    try:
        print(json.dumps(run(json.load(sys.stdin)), ensure_ascii=False))
    except (AppError, GLib.Error, OSError, ValueError, KeyError, TypeError) as exc:
        print(json.dumps({"ok": False, "submitted": False, "message": str(exc) if isinstance(exc, AppError) else "Linux 桌面服务未完成操作，请检查会话及辅助功能。"}, ensure_ascii=False))
