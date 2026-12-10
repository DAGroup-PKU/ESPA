# ESPA server (OpenCode core) · `-new`

One process on `127.0.0.1:8771` replaces the v1 Native Host and the v2 gateway (both archived: tag
`espa-v1-v2-final-20261205`, local archive `ESPA-archive/2026-12-05-v1-v2-final`). Every chat turn is an OpenCode
session; ESPA keeps its own UI, approvals, transfer monitor and data.

```
ESPA-new.app ──► 127.0.0.1:8771  server.mjs ──► 127.0.0.1:18790 OpenCode 2 (engine/espa-agent)
                     │                               ├─ espa-web      (web-tools.mjs: search + page reading)
                     │                               └─ espa-browser  (browser-tools.mjs ─► back to server.mjs)
                     ├─ Chromium (chromium-browser.mjs, persistent logins in NativeHost/browser-profile)
                     ├─ bots, catalog, model downloads/trials, resources, WeChat iLink
                     └─ LUMI models via the local model manager (127.0.0.1:8767)
```

| File | Role |
|---|---|
| `server.mjs` | HTTP routes the app uses (catalog, chat, approvals, bots, resources, models, WeChat, takeover panel) |
| `chat.mjs` | ESPA turn → OpenCode session → NDJSON frames; approval mode; images; topic isolation; key-node steps |
| `harness.mjs` | Isolated OpenCode 2 instance, LUMI models, permissions, MCP servers |
| `agent-browser.mjs` / `browser-tools.mjs` | Browser tools for the agent: open, observe, click, type, press, scroll, ask the user, mail_send |
| `mail.mjs` | Mail sending: password vault, scripted login/compose (126/163/yeah, 网易企业邮箱, QQ), confirmation card, verification handoff |
| `wechat.mjs` / `wechat-helper.swift` | WeChat for Mac: confirmation card, then a small helper app (built by `install`) opens the chat, checks its title, pastes and sends |
| `smtp.mjs` | Gmail: SMTP over TLS with a Google app password, via the Mac's proxy or direct (no browser login) |
| `topic.mjs` | Does a new message continue the previous request? (rules, then a short local-model call) |
| `web-tools.mjs` | Search sources reachable in mainland China without a VPN, guarded page fetch |
| `bots.mjs`, `catalog.mjs`, `resources.mjs`, `weixin-ilink.mjs` | Moved from v1 so existing bots, logins and WeChat state keep working |

## Behaviour

- **Approval mode** (composer: 执行方式): `自动执行` (default) answers every engine permission at once; `每步确认` shows
  ESPA's card before shell commands, work outside the folder and web page actions. Passwords and verification codes
  are never typed by the model.
- **Browser**: the agent drives a real Chromium. Logins, captchas, QR codes and payments go to the takeover panel
  (live mirror with click, type, keys, scroll and drag), then the agent continues.
- **Email**: "我的邮箱是 a@126.com 我的密码是 …，给 b@qq.com 发邮件，主题是 …". The password is removed from the text the model
  sees and kept in memory for that conversation (2 h). `mail_send` logs in (126/163/yeah, QQ, Gmail, Outlook), hands any
  verification to the user, writes and sends the mail, checks for 发送成功 and replies that it was sent. If a page does
  not match the script, the user finishes that step in the same panel.
- **WeChat**: "帮我在微信上给张三发消息，内容是 …". After the card is confirmed, the helper `ESPA WeChat-new.app` opens
  that chat in the signed-in WeChat for Mac, sends only if the chat title is that contact, then looks for the message.
  It needs Accessibility and Screen Recording for "ESPA WeChat-new" (asked once).
- **Topic isolation**: an unrelated new message starts a clean engine session, so an earlier task (an email, a web
  page) is not carried into it; follow-ups and pending approvals stay in the same session.
- **Not in this step**: Bot task workbench, routines, scheduled mail, phone inference (catalog flags off).

## Use

```bash
bash server/espa/espa-new.sh install   # ~/Library/Application Support/DAPA/ESPA-new + LaunchAgent org.dapa.espa-new
bash server/espa/espa-new.sh on        # disable org.dapa.native-host / org.dapa.espa-v2, start org.dapa.espa-new
bash server/espa/espa-new.sh off       # back to the previous service
bash server/espa/espa-new.sh status
```

## Tests

```bash
node --test server/espa/*.test.mjs
```
