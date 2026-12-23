---
name: espa-webmail
description: How ESPA sends email through the user's webmail (QQ 邮箱 / Foxmail, 126/163, 网易企业邮箱, Gmail) — the right tool, the login and verification hand-offs, and the page facts mail.mjs relies on. Use when sending mail, when mail_send fails, or when changing mail.mjs.
---

# ESPA 网页邮箱发信手册

## 给模型：怎么发

1. 发邮件 **只用 `mail_send`**（to、subject、body；用户指定了发件邮箱就填 `from`）。
   不要用 `browser_*` 工具去写信、登录邮箱，也不要在 `mail_send` 失败后改用浏览器重试。
2. ESPA 会先弹出可编辑的确认卡；用户确认后才填写并发送。不要在聊天里再问一遍“确定要发吗”。
3. 请用户通过当前平台的账号设置或登录界面完成验证。不要在聊天中索要、复述或使用密码、验证码或授权码。
   Mac 普通对话仅可使用当前任务获准的账号和发送渠道。遇到扫码、滑块或安全验证时，请用户按界面提示操作。
4. 根据回执告知结果。邮件服务受理提交后，收件人仍可能没有收到邮件。
   任何结果不确定时，请用户核对「已发送」，不要自动重试。

## QQ 邮箱新版（wx.mail.qq.com，2026-12 实测）

| 项目 | 事实 | mail.mjs 的做法 |
|---|---|---|
| 是否已登录 | 会话过期时，地址先显示 `wx.mail.qq.com/home/index?sid=…`，随后跳回扫码页 | 以侧栏 `div.frame-sidebar-compose-btn`（写信）可见为准，不看 URL |
| 写信页 | 点「写信」后约 **8 秒** 才出现表单 | 等收件人框最多 25 秒 |
| 收件人 | `input.cmp-account-input[aria-label="收件人"]`，React 标签式输入 | 逐字输入地址，再输入 `;`，然后点主题框，失焦时生成标签 |
| 回车陷阱 | 回车会选中 **联想列表第一项**，不是输入的地址（输入自己的 QQ 地址会变成「发表到我的Qzone」） | 永远不用回车提交收件人 |
| 标签内容 | 标签只显示昵称，真实地址在标签元素的 React props 里 | `qqRecipients()` 读 props 核对地址；对不上就返回 `bad_recipient`，不发送 |
| 主题 | `input.subject-input` | `fill` |
| 正文 | `#contentDiv_0`（contenteditable，aria-label=输入正文） | 点击后 `insertText` |
| 发送 | 写信工具栏里文字恰为「发送」的 `div.xmail-ui-btn`（不是「已发送」「分别发送」） | 只点这个按钮 |
| 发送成功 | 回到收件箱，底部弹出「邮件已发送 查看邮件」提示（2026-12-07 实发确认） | `SENT` 正则匹配「邮件已发送」 |
| 失败兜底 | 通用填表会把主题打进收件人框（「以下收件人地址格式错误」） | QQ 不走通用填表，交给用户在接管面板里补全 |

经典版（`frame_html`、`iframe#mainFrame`、`#composebtn`）仍按旧选择器处理。

## Gmail

- Google 拒绝在自动化浏览器里登录（“This browser or app may not be secure”）。ESPA 会打开一个**普通 Chromium 窗口**
  （Gmail 专用配置）让用户登录。仅在已授权的邮箱操作中打开。
- 这个窗口必须和自动化浏览器使用同一把 Cookie 密钥（`--use-mock-keychain --password-store=basic`），
  关闭时要发 SIGINT（会先写盘），否则登录会“丢失”。
- 窗口按进程 pid 激活（打包的 Chromium 的 bundle id 是 `io.ungoogled-software.ungoogled-chromium`）。
- 支持 SMTP 的平台仅可使用已授权的账号设置。

## 126 / 163 / 网易企业邮箱

- 登录可能要求滑块或「网易邮箱大师」点数字验证：交给用户在接管面板完成。
- 公司域名的邮箱按 MX 记录识别是否为网易企业邮箱；识别不出时，让用户说明，或用 `provider: "netease_qiye"`。

## 改 mail.mjs 时

- 每个服务商的 `fill` 必须只在**确认过真实页面**之后再改，并用 `readBack` 读回核对：
  收件人用真实地址（不是昵称），主题和正文要完全一致。
- 测试使用隔离的模拟邮箱和合成数据，只填写、读回。未经用户明确授权，不发送真实邮件。
