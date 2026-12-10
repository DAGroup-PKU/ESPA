// SPDX-License-Identifier: MIT
const container = document.getElementById("terminal");
const terminal = new globalThis.Terminal({
  cursorBlink: true,
  fontFamily: "ui-monospace, monospace",
  fontSize: 14,
  scrollback: 2000,
  linkHandler: { activate() {} },
});
terminal.open(container);
const socketUrl = new URL("./websockify", window.location.href);
socketUrl.protocol = socketUrl.protocol === "https:" ? "wss:" : "ws:";
const socket = new WebSocket(socketUrl, "binary");
socket.binaryType = "arraybuffer";
const utf8 = new TextEncoder();

function state(rakazoScreen) {
  window.ReactNativeWebView?.postMessage(JSON.stringify({ rakazoScreen }));
}

function send(kind, bytes) {
  if (socket.readyState !== WebSocket.OPEN || bytes.length > 1024 * 1024) return;
  // PTY frames use the same u8 kind and big-endian u32 size as contracts/terminal.
  const frame = new Uint8Array(5 + bytes.length);
  const view = new DataView(frame.buffer);
  view.setUint8(0, kind);
  view.setUint32(1, bytes.length);
  frame.set(bytes, 5);
  socket.send(frame);
}

function updateSize() {
  const cell = container.querySelector(".xterm-char-measure-element")?.getBoundingClientRect();
  if (!cell?.width || !cell.height) return;
  const style = window.getComputedStyle(container);
  const width = container.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
  const height = container.clientHeight - parseFloat(style.paddingTop) - parseFloat(style.paddingBottom);
  const cols = Math.max(2, Math.min(1000, Math.floor(width / cell.width)));
  const rows = Math.max(1, Math.min(1000, Math.floor(height / cell.height)));
  if (cols !== terminal.cols || rows !== terminal.rows) terminal.resize(cols, rows);
  const payload = new Uint8Array(4);
  const view = new DataView(payload.buffer);
  view.setUint16(0, cols);
  view.setUint16(2, rows);
  send(1, payload);
}

const size = new ResizeObserver(updateSize);
size.observe(container);
terminal.onData((data) => send(0, utf8.encode(data)));
terminal.onBinary((data) => send(0, Uint8Array.from(data, (character) => character.charCodeAt(0))));
container.addEventListener("pointerdown", () => terminal.focus());
socket.addEventListener("open", () => {
  state("connected");
  updateSize();
});
socket.addEventListener("message", ({ data }) => terminal.write(new Uint8Array(data)));
socket.addEventListener("error", () => state("failed"));
socket.addEventListener("close", () => {
  terminal.options.disableStdin = true;
  state("disconnected");
});
window.addEventListener("pagehide", () => {
  size.disconnect();
  socket.close();
  terminal.dispose();
}, { once: true });
state("connecting");
