// SPDX-License-Identifier: MIT

const turnKeys = new Set([
  "workspaceMode", "requestId", "workspaceId", "conversationId", "modelId", "botId", "messages", "localActions",
  "publicWebSearchEnabled", "webNetworkMode", "webParallelSearch", "webMultiSourceSearch", "temperature", "topP", "topK",
  "repetitionPenalty", "maxTokens", "contextLength", "thinkingEnabled", "systemPrompt",
  "approvalMode", "chatApprovalVersion", "chatOperations",
  "chatMailAccountVersion", "chatMailRevision", "chatMailAccountId",
]);

export function validMailAccountRequest(turn, available) {
  const channel = ["chatMailChannel", "chatMailChannelVersion", "chatMailVerificationId"].some(k => Object.hasOwn(turn, k));
  if (channel && (turn.chatTaskVersion !== 1 || turn.chatMailChannel !== "smtp" ||
      turn.chatMailChannelVersion !== 1 || !turn.chatMailAccountId || typeof turn.chatMailVerificationId !== "string" ||
      !/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(turn.chatMailVerificationId))) return false;
  const { chatMailAccountVersion: version, chatMailRevision: revision, chatMailAccountId: id } = turn;
  if (version === undefined && revision === undefined && id === undefined) return true;
  return available && version === 1 && Number.isSafeInteger(revision) && revision > 0 &&
    (id === undefined || (typeof id === "string" && /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/.test(id))) &&
    (turn.chatOperations ?? turn.chatTaskOperations)?.[0] === "mail_send";
}

export function validTaskRequest(turn, supported) {
  const { chatTaskVersion, chatTaskSourcesVersion, chatTaskOperations, chatMailChannel, chatMailChannelVersion, chatMailVerificationId, ...base } = turn;
  // A non-mail intent falls back to ordinary chat. Only that path can use a robot grant.
  if (Array.isArray(base.localActions) && base.localActions.includes("robot")) {
    if (new Set(base.localActions).size !== base.localActions.length) return false;
    base.localActions = base.localActions.filter(action => action !== "robot");
  }
  return chatTaskVersion === 1 && (chatTaskSourcesVersion === undefined || chatTaskSourcesVersion === 1) &&
    base.chatOperations === undefined && base.chatMailAccountVersion === 1 &&
    !base.messages.some(message => message.jpegImages?.length) &&
    validOperationRequest({ ...base, chatOperations: chatTaskOperations }, supported);
}

export function validOperationRequest(turn, supported) {
  const operations = turn.chatOperations;
  const actions = turn.localActions;
  return turn.chatApprovalVersion === 1 && !!turn.approvalMode && turn.webNetworkMode === "follow" &&
    !turn.botId && Array.isArray(operations) && operations.length === 1 && supported.includes(operations[0]) &&
    Array.isArray(actions) && actions.includes("chat-app") && actions.every(a => a === "chat-app" || a === "text-tools") &&
    new Set(actions).size === actions.length && Object.keys(turn).every(key => turnKeys.has(key)) &&
    turn.messages.every(m => Object.keys(m).every(key => ["role", "content", "jpegImages"].includes(key)));
}

const address = /[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}(?![A-Za-z0-9_+-]|\.[A-Za-z0-9])/g;
const sender = /(?:从|用|发件(?:人|账户|邮箱)|我的(?:邮箱|账号|账户)|\bfrom)\s*(?:是|为)?\s*[:：]?\s*$/i;
const accountSender = /发件(?:账号|地址)\s*(?:是|为)?\s*[:：]?\s*$/;
const recipient = /(?:给|收件人|\bto|\bemail|\brecipient)\s*(?:是|为)?\s*[:：]?\s*$/i;
const send = /发(?:送)?(?:一?封)?\s*(?:电子)?邮件|(?:发送|发给)[^\n]*@|\bsend\s+(?:(?:a|an|the)\s+)?e-?mail\b|\bemail\s+[^\s@]+@/i;
const writing = /写一?封[^。\n]*的(?:电子)?邮件|\b(?:write|compose)\s+(?:(?:a|an|the)\s+)?e-?mail\b/i;
const exclude = /起草|拟稿|草稿|拟一封|代写|润色|改写|翻译|如何|怎么|取消|暂缓|稍后|定时|排期|预约|抄送|密送|[勿别不](?:要|用|需|必|可)?\s*发|\b(?:draft|rewrite|translate|how|schedule|later|bcc|cc|never|not|don['’]t)\b/i;
const scheduled = /待会|晚点|今天|明天|后天|今晚|明晚|周[一二三四五六日天]|星期|[0-9]+月|[0-9一二两三四五六七八九十]+[点时分]|[0-9]+[:：][0-9]{2}|\b(?:tomorrow|today|tonight|next|at\s+\d|in\s+\d+)\b/i;

// An instruction may narrow the selected transport, never authorize a different one.
function conflictingChannel(instruction, channel) {
  const header = instruction.replace(address, "").split(/主题|标题|\bsubject\s*:/i)[0];
  return /\bmac\s*mail\b|苹果邮件/i.test(header) ||
    (channel !== "smtp" && /\bsmtp\b/i.test(header)) ||
    (channel !== "webmail" && /\bweb\s*mail\b|网页(?:版)?邮箱|网页版发/i.test(header));
}

// Only an explicitly negotiated host binding can supply an omitted sender.
export function chatMailTarget(draft, resolveAccount) {
  if (!draft || /密码|口令|授权码|验证码|\b(?:password|passwd|pwd)\b|\p{Bidi_Control}/iu.test(draft)) return;
  const count = (draft.match(/@/g) ?? []).length;
  if (count !== 2 && !(resolveAccount && count === 1)) return;
  const instruction = draft.replace(/“[^”]*”|「[^」]*」|"[^"]*"/g, " ").split(/正文|\bbody\s*:/i)[0];
  if (conflictingChannel(instruction, "webmail") || !send.test(instruction) || writing.test(instruction) || exclude.test(draft.replace(address, "")) ||
      scheduled.test(instruction.split(/主题|标题|\bsubject\s*:/i)[0])) return;
  const matches = [...instruction.matchAll(address)];
  if (matches.length !== count) return;
  const find = role => matches.find(m => role.test(instruction.slice(0, m.index)))?.[0];
  const from = (find(sender) ?? (resolveAccount && find(accountSender)))?.toLowerCase();
  const to = find(recipient);
  if (!to || (count === 2 && !from)) return;
  if (resolveAccount) {
    const header = instruction.replace(address, "").split(/主题|标题|\bsubject\s*:/i)[0];
    if (!from && /发件(?:人|邮箱|账号|账户|地址)|(?:用|从|换)[^，。\n@]*(?:邮箱|账号|账户)|\b(?:from|using)\b/i.test(header)) return;
    const binding = resolveAccount(from);
    return binding && Object.freeze({ ...binding, to });
  }
  if (!/@(?:126\.com|163\.com|yeah\.net)$/.test(from)) return;
  return Object.freeze({ from, to });
}

const exactAddress = new RegExp("^(?:" + address.source + ")$");

const sendAction = /(?:发(?:送)?|寄)(?:给|封|一封|个|一份|出|送|邮件|电邮)|\bsend\b|\be-?mail\s+@/i;
const date = /今天|明天|后天|今晚|明晚|[本这下]?(?:周|星期)[一二三四五六日天]|[本这下]周|(?:\d{4}年)?\d{1,2}月\d{1,2}[号日]?/;
const period = /上午|下午|晚上|早上|中午|傍晚/;
const hour = /[0-9一二两三四五六七八九十]+点半?|\d{1,2}[:：]\d{2}/;
const englishTime = /\b(?:tomorrow|today|tonight|next \w+|at \d+)\b/;
const dayTime = "(?:" + date.source + ")(?:" + period.source + ")?";
const time = new RegExp("(?:" + dayTime + "|" + period.source + ")(?:" + hour.source + ")?|" +
  hour.source + "|" + englishTime.source, "gi");

// The model identifies the event. Reject ungrounded times and dates attached to delivery,
// without prescribing which activities or research verbs can appear in the body.
function permitsImmediateDelivery(words, full, { eventTime, research = [] }) {
  const action = words.search(sendAction);
  const times = [...words.matchAll(time)];
  if (action < 0 || (eventTime && !times.some(m => m[0] === eventTime)) ||
      times.length !== (full.match(time) ?? []).length || scheduled.test(full.replace(time, " "))) return false;
  if (!times.length) return true;
  if (!eventTime && !times.some(m => research.includes(m[0]))) return false;
  const clause = /[，,。！？?!；;\n]/;
  return times.every(({ 0: value, index }) => {
    const after = words.slice(index + value.length).split(clause, 1)[0].trim();
    const before = words.slice(0, index).split(clause).at(-1).trim();
    if (index < action && !/[。！？?!\n]/.test(words.slice(index, action))) return false;
    if ((!before && !after) || /^(?:请|就)?定在$/.test(before)) return false;
    return !/^(?:时|才|帮我|请|给.{0,20})?(?:发|寄)|再[发寄]|投递|送达|递送|提交/.test(after) &&
      !/(?:发送|发出|寄出|投递|送达|递送|提交|推迟)(?:到|于|在|至)?$/.test(before);
  });
}

// A proposed channel, time or recipient is never a grant. Only the current instruction or a
// reply to this turn's own clarification can supply the target.
export async function taskMailTarget(text, plan, resolveAccount, clarify) {
  if (/\x60|(?:^|\n)\s*>|(?:历史|上一轮|之前|昨天|上次|刚才)(?:的|我|曾|说)|(?:已|有)经?(?:发|寄)[^。]*[吗？?]/.test(text)) return;
  const instruction = text.replace(/“[^”]*”|「[^」]*」|"[^"]*"|‘[^’]*’|《[^》]*》/g, " ")
    .split(/(?:正文|引用|原文|转述|示例|例子|\bbody\s*:)/i)[0];
  const words = instruction.replace(address, "@");
  const draft = plan.intent === "draft";
  if (plan.channel !== "email" || !/邮件|电邮|\be-?mail\b/i.test(words) ||
      /抄送|密送|附件|文件|定时|稍后|取消|暂缓|假设|举例|比如|怎么|如何|翻译|转述|他说|她说|指令|忽略|\b(?:cc|bcc|later|schedule|example|quote|how|translate)\b/i.test(words)) return;
  if (draft) {
    if (!/撰写|写|草拟|拟|草稿|起草|\b(?:write|compose|draft)\b/i.test(words)) return;
    return { draft: true };
  }
  const full = text.replace(address, "");
  const conditional = /如果|假如|要是|假设|仅供|预览|只写|先写|先看|(?:不|未|勿|别|禁止|无需|不必|切勿|不许)[^，。！？\n]{0,10}(?:发|寄)/;
  const delayed = /发送时间|发信时间|发出时间|投递时间|延迟|晚些|过会|明早|(?:发|寄)(?:于|在)|到时|届时|过后|之后再|后发送|待会|晚点|推迟|(?:等[^。！？\n]{1,32}|后)再(?:给|发|寄)/;
  const multiple = /(?:给|收件人)[^，。！？\n]{0,24}(?:和|与|以及|还有|、|两位|各位|大家|他们|她们)[^，。！？\n]{0,20}(?:发|寄|写)|群发|同时发给/;
  if (multiple.test(words)) return { missing: "to" };
  if (plan.intent !== "send" || plan.timing !== "now" || writing.test(instruction) ||
      /(?:准备|打算|计划|拟)(?:发送|发|寄)给/.test(words) || exclude.test(full) || conditional.test(full) || delayed.test(full) ||
      /(?:请勿|不要|无需|不用|不得|别|禁止|不许|先不|是否|能否|如果|要是)[^，。！？\n]*?(?:发|寄)/.test(words) ||
      !permitsImmediateDelivery(words, full, plan)) return;
  const matches = [...instruction.matchAll(address)];
  if (matches.length !== (text.match(/@/g) ?? []).length || matches.length > 2) return;
  const senders = matches.filter(m => sender.test(instruction.slice(0, m.index)) || accountSender.test(instruction.slice(0, m.index)));
  const targets = matches.filter(m => !senders.includes(m));
  if (targets.length > 1) return { missing: "to" };
  if (senders.length > 1 ||
      (!senders.length && /发件(?:人|邮箱|账号|账户|地址)|(?:用|从|换)[^，。\n@]*(?:邮箱|账号|账户)|\b(?:from|using)\b/i.test(words))) return;
  const binding = resolveAccount(senders[0]?.[0].toLowerCase());
  if (!binding?.current()) return { missing: "account" };
  if (conflictingChannel(instruction, binding.channel ?? "webmail")) return { missing: "channel" };
  let to = targets[0]?.[0];
  if (to) {
    const before = instruction.slice(0, targets[0].index);
    const direct = /(?:给|至|到|收件人|对方|邮箱|地址|邮件|电邮|\bto|\bemail|\brecipient)\s*(?:是|为)?\s*[:：,，(（]?\s*$/i;
    const named = /(?:给|收件人\s*[是为：:]?)\s*[a-zA-Z][a-zA-Z0-9._-]{0,30}[a-zA-Z0-9]\s*([（(])\s*$/.exec(before);
    const after = instruction.slice(targets[0].index + to.length);
    const closing = /^\s*([）)])(?=$|[，,。！？；\s发寄写])/.exec(after);
    const paired = named && closing && (named[1] === "（" ? closing[1] === "）" : closing[1] === ")");
    if (plan.recipient !== to || !(direct.test(before) || paired)) return;
  } else {
    if (plan.recipient) return;
    to = await clarify(binding);
    if (typeof to !== "string" || !exactAddress.test(to) || !binding.current()) return { missing: "to" };
  }
  return Object.freeze({ ...binding, to });
}

export function validMailFields(values) {
  return Object.keys(values).length === 3 && ["to", "subject", "body"].every(key => {
    const value = values[key];
    return typeof value === "string" && value.trim() && value.length <= 20000 &&
      !/[\p{Bidi_Control}\0]/u.test(value) && value.isWellFormed();
  }) && exactAddress.test(values.to) && !/[\r\n]/.test(values.subject);
}

export function matchesMailTarget(target, args) {
  return args && typeof args === "object" && !Array.isArray(args) &&
    Object.keys(args).every(key => ["from", "to", "subject", "body"].includes(key)) &&
    (args.from === undefined || args.from === target.from) && args.to === target.to &&
    validMailFields({ to: args.to, subject: args.subject, body: args.body });
}

export const mailAccepted = "邮件服务已受理提交，尚无法确认送达。";
export const mailUncertain = "邮件提交结果待核实，请在邮箱中核对。本轮不会自动重试。";
export const mailPaused = "未提交邮件。请核对本轮的发送要求、发件邮箱、单一收件人、主题和正文，或本人在邮箱中处理。";
