// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { createVault, usesMailSMTP, providerFor, sendMail } from "../../espa-apple/server/espa/mail.mjs";

export function createPortableMail({browser, deliver = sendMail} = {}) {
  const vault = createVault();
  function configure({conversationId, email, password, authorizationCode = false, forget}) {
    if (typeof conversationId !== "string" || !conversationId || conversationId.length > 256)
      throw Error("无效的对话");
    if (forget === true) {
      vault.forget(conversationId);
      return;
    }
    if (typeof email !== "string" || !/^[A-Z0-9._%+-]+@[A-Z0-9.-]+$/i.test(email) || !providerFor(email))
      throw Error("发件邮箱格式或服务商不受支持");
    if (typeof password !== "string" || !password.length || password.length > 512 || /[\r\n\0]/.test(password))
      throw Error("请输入邮箱密码或应用专用密码");
    vault.put(conversationId, {email:email.toLowerCase(), password, authorizationCode:authorizationCode === true});
  }

  async function send(conversationId, mail, {review, step, signal}) {
    const account = vault.get(conversationId);
    if (!account) return {ok:false, message:"请提供发件邮箱和密码，也可以在当前聊天的「邮箱账号」中填写。账号设置有效期为两小时。"};
    const smtp = usesMailSMTP(providerFor(account.email), account);
    if (!smtp && !browser?.openMailWindow) return {ok:false, message:"网页邮箱登录需要本机 Chromium 和 Playwright。Gmail 可使用应用专用密码通过 SMTP 发送。"};
    let window;
    const close = () => window?.close().catch(() => {});
    const withPage = async fn => {
      signal.throwIfAborted();
      window ??= await browser.openMailWindow();
      signal.throwIfAborted();
      return fn(window.page);
    };
    const handoff = async (reason, page = window.page) => {
      await page.bringToFront();
      return review(reason.replaceAll("下方页面","邮箱窗口").replaceAll("交还并允许读取当前页","我已完成，继续"), "我已完成，继续");
    };
    let approved = false;
    signal.addEventListener("abort", close, {once:true});
    try {
      const result = await deliver({account, withPage, withGooglePage:withPage, handoff, googleSignIn:() => handoff("请在邮箱窗口完成 Google 登录，再回到 ESPA 继续。"),
        step, confirm:async summary => {
          approved = await review(summary, "确认发送邮件");
          signal.throwIfAborted();
          return approved;
        }}, mail);
      if (result.sent === true) return {ok:true, message:"邮件已发送至 " + mail.to + "，主题「" + mail.subject + "」。"};
      const message = result.text.replaceAll("下方页面", "邮箱窗口").replaceAll("发给 ESPA，ESPA 会直接发送", "填入「邮箱账号」后再发送");
      return {ok:false, message, ...((result.uncertain || !result.isError) && {deliveryStatus:"待核实"})};
    } catch {
      signal.throwIfAborted();
      return {ok:false, message: approved ? "邮件提交后未取得回执，请查看已发送邮件，避免重发。" : "无法完成邮箱登录或填写，请检查本机浏览器和邮箱账号。",
        ...(approved && {deliveryStatus:"待核实"})};
    } finally {
      signal.removeEventListener("abort", close);
      await close();
    }
  }
  return {configure, send};
}
