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
| `mail.mjs` | Mail sending: password vault, scripted login/compose (126/163/yeah, NetEase Enterprise Mail, QQ), confirmation card, verification handoff |
| `wechat.mjs` / `wechat-helper.swift` | WeChat for Mac: confirmation card, then a small helper app (built by `install`) opens the chat, checks its title, pastes and sends |
| `smtp.mjs` | Gmail: SMTP over TLS with a Google app password, via the Mac's proxy or direct (no browser login) |
| `topic.mjs` | Does a new message continue the previous request? (rules, then a short local-model call) |
| `web-tools.mjs` | Search sources reachable in mainland China without a VPN, guarded page fetch |
| `bots.mjs`, `catalog.mjs`, `resources.mjs`, `weixin-ilink.mjs` | Moved from v1 so existing bots, logins and WeChat state keep working |

## Behaviour

- **Approval mode.** In the composer, open **Execution mode**. **Run automatically** grants engine permissions by default. **Confirm each step** shows an approval card before shell commands, access outside the working folder, and web page actions. Users enter passwords and verification codes themselves.
- **Browser.** The agent uses Chromium. For sign-in, CAPTCHA, QR codes, or payments, use the takeover panel to interact with the live page. The agent can resume when you finish.
- **Email.** For example, “Email Alex the meeting notes with the subject ‘Project update’.” The service strips account passwords from model input and keeps them in memory for that conversation for two hours. The `mail_send` tool signs in to the selected service (126, 163, Yeah, QQ, Gmail, or Outlook), hands verification to the user, sends the approved message, and checks for a success notice. If the page changes, the user can finish that step in the takeover panel.
- **WeChat.** For example, “Send a WeChat message to Alex saying I’ll arrive at noon.” After approval, `ESPA WeChat-new.app` opens the conversation in WeChat for Mac, checks that the title matches the contact, sends the message and looks for it in the chat. The helper requires Accessibility and Screen Recording permissions.
- **Topic isolation.** An unrelated message starts a fresh engine session. Follow-ups and pending approvals stay in the same session.
- **Scope.** The bot task workbench, routines, scheduled mail and phone inference are disabled in this version.

## Installation

The full distribution includes `server/espa/espa-new.sh` to install, enable, disable and inspect the `org.dapa.espa-new` launch agent. This source snapshot omits that installer. For packaged builds, see the [ESPA quick start](../../../../README.md#quick-start).

## Tests

Run from `apps/espa-apple` with Node.js 24.

```bash
node --test server/espa/*.test.mjs
```
