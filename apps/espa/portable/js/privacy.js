// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Local sensitive information detector — parity with DAPA-main ChatTransferPrivacy.swift.
// Password values are removed before chat persistence or inference.

const TEXT_BUDGET = 256 * 1024;

export const PRIVACY_TITLES = {
  credential: "密码、密钥或令牌",
  personal: "私密字段或链接",
  email: "邮箱",
  phone: "手机号",
  account: "账号",
  username: "用户名",
  landline: "固定电话",
  identity: "身份证号",
  passport: "护照号",
  travelPermit: "通行证号",
  driverLicense: "驾驶证号",
  bankCard: "银行卡号",
  bankAccount: "银行账户号",
  verificationCode: "验证码",
  cardSecurityCode: "银行卡安全码",
  taxID: "税号",
  companyID: "统一社会信用代码",
  employeeID: "工号",
  studentID: "学号",
  socialSecurity: "社保号",
  medicalID: "医疗识别号",
  membership: "会员号",
  customerID: "客户号",
  order: "订单号",
  shipment: "运单号",
  invoice: "发票号",
  contract: "合同号",
  insurance: "保单号",
  meetingID: "会议号",
  vehiclePlate: "车牌号",
  vehicleID: "车辆识别代码",
};

const NAMED_FIELDS = [
  ["account", "邮箱账号|邮箱账户|账号|帐号|账户|\\baccount\\b|(?:login|account)[_ -]?(?:id|number|name)"],
  ["username", "登录名|登陆名|用户名|用户名称|username|user[_ -]?name"],
  ["landline", "固定电话|座机(?:号码)?|办公电话|landline"],
  ["identity", "身份证(?:件)?(?:号|号码)|公民身份号码|national[_ -]?id"],
  ["passport", "护照(?:号码|号|编号)|passport(?:[ _-]?(?:number|no\\.?|id))?"],
  ["travelPermit", "港澳通行证(?:号码|号)|台湾通行证(?:号码|号)|回乡证(?:号码|号)|签证(?:号码|号)|visa[_ -]?(?:number|no\\.?)"],
  ["driverLicense", "驾驶证(?:号码|号)|驾驶执照(?:号码|号)|driver'?s? license (?:number|no\\.?)"],
  ["bankCard", "银行卡(?:号码|号)|信用卡(?:号码|号)|借记卡(?:号码|号)|card[_ -]?number"],
  ["bankAccount", "银行(?:账号|帐号|账户号)|IBAN|bank[_ -]?account(?:[_ -]?number)?"],
  ["verificationCode", "短信验证码|动态验证码|验证码|一次性验证码|one[_ -]?time[_ -]?(?:code|password)|OTP"],
  ["cardSecurityCode", "银行卡安全码|信用卡安全码|CVV2?|CVC2?"],
  ["taxID", "纳税人识别号|个人税号|税号|tax[_ -]?(?:id|number)|TIN"],
  ["companyID", "统一社会信用代码|工商注册号|企业注册号|company[_ -]?registration[_ -]?(?:number|no\\.?)"],
  ["employeeID", "员工(?:编号|号)|工号|employee[_ -]?(?:id|number)"],
  ["studentID", "学籍号|学号|student[_ -]?(?:id|number)"],
  ["socialSecurity", "社会保障(?:号码|号)|社保(?:号码|号|卡号)|SSN|social[_ -]?security[_ -]?(?:number|no\\.?)"],
  ["medicalID", "医保(?:卡号|号)|就诊(?:卡号|号)|病历号|patient[_ -]?id|medical[_ -]?record[_ -]?number"],
  ["membership", "会员号|会员编号|membership[_ -]?(?:id|number)"],
  ["customerID", "客户(?:编号|号)|customer[_ -]?(?:id|number)"],
  ["order", "订单(?:号码|编号|号)|order[_ -]?(?:id|number|no\\.?)"],
  ["shipment", "快递单号|物流单号|运单(?:号码|号)|tracking[_ -]?(?:number|no\\.?)"],
  ["invoice", "发票号码|发票代码|发票号|invoice[_ -]?(?:number|no\\.?|id)"],
  ["contract", "合同(?:编号|号)|contract[_ -]?(?:number|no\\.?|id)"],
  ["insurance", "保险单号|保单号|policy[_ -]?(?:number|no\\.?)"],
  ["meetingID", "会议(?:号码|号)|meeting[_ -]?(?:id|number)"],
  ["vehiclePlate", "车牌号|车辆号牌|license[_ -]?plate"],
  ["vehicleID", "车辆识别(?:代码|号)|车架号|VIN"],
];

const LABELED_VAL = `[ \\t]*(?:[是为][ \\t]*[:=]?|\\bis\\b[ \\t]*[:=]?|[:=])[ \\t]*(?:"([^"\\r\\n]{1,120})"|'([^'\\r\\n]{1,120})'|“([^”\\r\\n]{1,120})”|([^\\s"'“”‘’。，；、,;]{1,120}))`;


const hiddenPassword = "[密码已隐藏]";
const emailAddress = /(?<![A-Z0-9._%+-])[A-Z0-9._%+-]+@[A-Z0-9-]+(?:\.[A-Z0-9-]+)*\.[A-Z]{2,}/i;
const passwordLabel = /(?:应用专用|应用|客户端授权|登录|登陆|邮箱)?密码|(?:客户端|邮箱)?授权码|口令|\b(?:app[ -](?:specific[ -])?password|password|passwd|pwd|passphrase)\b/i;
const accountLabel = /(?:发件(?:人|邮箱)|(?:邮箱)?(?:账号|帐号|账户)|邮箱(?:地址)?|用户名|\b(?:e-?mail(?: address)?|mailbox|account|username|login)\b)/i;
const joinLabels = /\s*(?:和|与|以及|及|、|[,，/&＆|＋+]|\band\b|(?=密码|口令|授权码))\s*/i;
const assignment = /^["']?\s*(?:分别(?:是|为)?|是|为|如下|\b(?:are|is)\b)?\s*[:,，：=]?\s*/i;
const pairedLabels = new RegExp("(" + accountLabel.source + ")" + joinLabels.source + "(?:" + passwordLabel.source + ")|(?:" + passwordLabel.source + ")" + joinLabels.source + accountLabel.source, "gi");
const valueSeparator = /(?:\s*[,，、;；/|:：]\s*|\s+)/;
const nextValue = new RegExp("^" + valueSeparator.source);
const emailToken = new RegExp('^["“\x27\x60]?(' + emailAddress.source + '|\\[密码已隐藏\\])["”\x27\x60]?', "i");
const emailAfterValue = new RegExp(valueSeparator.source + '["“\x27\x60]?(' + emailAddress.source + ')', "i");
const passwordToken = /^(?:"([^"\r\n]+)"|'([^'\r\n]+)'|“([^”\r\n]+)”|‘([^’\r\n]+)’|\x60([^\x60\r\n]+)\x60|([a-z]{4}(?:[ \u00a0][a-z]{4}){3})(?![a-z0-9])|((?!["'“‘\x60])(?:[^\s，。；、,;]|[,;](?!\s|$|给|发邮件|收件人))+))/di;
const labeledPassword = new RegExp(passwordLabel.source, "gi");
const addressesInText = new RegExp(emailAddress.source, "gi");
const labeledPasswordPrefix = new RegExp("^(?:和|及|and\\s+)?(?:" + passwordLabel.source + ")", "i");
const attachedValue = /^(?=[a-z0-9"“\x27\x60])/i;
const afterLabel = /^(?:["']?\s*[:：=]\s*|\s*(?:是|为|\bis\b)\s*[:：=]?\s*|\s+)/i;
const senderCue = /(?:发件(?:人|邮箱|账号)|我的(?:邮箱|账号)|(?:用|使用)(?:我的)?(?:邮箱|账号)?|(?:邮箱)?(?:账号|帐号|账户)|用户名|\b(?:from|using|my (?:e-?mail|account)|sender|username|account))["']?\s*(?:是|为|is\b)?\s*[:：=]?\s*["“'\x60]?$/i;
const recipientCue = /(?:收件(?:人|邮箱)?|给|发往|寄往|发送[到至]|寄[到至]|\bto|\brecipient)\s*(?:我的|到|至)?\s*(?:的?邮[箱件](?:地址)?|地址|address|e-?mail)?["']?\s*(?:是|为|is\b)?\s*[:：=]?\s*["“'\x60]?$/i;
const loginHint = /(?:登录|登陆|发件|邮箱)(?:凭据|信息|凭证)|(?:login|mail|account) (?:credentials|details)/i;
const nextField = /^(?:发给|发送|发一|给|收件|主题|正文|密码|口令|授权码|(?:和|及)(?:密码|授权码)|请|帮我|\b(?:to|subject|body|and|send|password|pwd|with|for|is|as|about|please)\b)/i;

function passwordAt(text, start, label, email, limit = text.length) {
  const match = passwordToken.exec(text.slice(start,limit));
  if (!match) {
    if (!/^["'“‘\x60]/.test(text[start] || "")) return null;
    const value = text.slice(start,limit).split(/[\r\n]/,1)[0];
    return {start, end:start+value.length, value, email, incomplete:true, label:"密码", kind:"credential", priority:6};
  }
  const group = match.indices.slice(1).find(Boolean);
  let end = start + group[1];
  if (match.indices.at(-1)) {
    // An unquoted passphrase may contain spaces. Stop at a new field, instruction, or clause.
    const suffix = text.slice(end,limit);
    const extra = /^(?:[ \t]+(?!(?:and|to|send|please|from|with|subject|body|e-?mail|account|password)\b|(?:发件|收件|邮箱|主题|正文|账号|密码|发送|帮我|请|给))[^ \t\r\n,;，。；、"'“”]+)*/i.exec(suffix);
    end += extra[0].length;
  }
  const value = text.slice(start+group[0],end);
  if (value.startsWith(hiddenPassword)) return null;
  return {start:start+group[0], end, value, email, label:"密码", kind:"credential", priority:6,
    authorizationCode:/授权|应用|app[ -]/i.test(label)};
}

export function isCredentialDraft(text) {
  return Boolean(text && (passwordLabel.test(text) || loginHint.test(text) || passwordFields(text).length));
}

export function passwordFields(text) {
  const original = String(text || "");
  // Fullwidth label letters retain the same UTF-16 offsets in the original password.
  text = original.replace(/[Ａ-Ｚａ-ｚ＝]/g, c => String.fromCharCode(c.charCodeAt(0) - 0xfee0));
  const fields = [];
  const paired = [];
  for (const header of text.matchAll(pairedLabels)) {
    const after = header.index + header[0].length;
    const start = after + assignment.exec(text.slice(after))[0].length;
    const rest = text.slice(start);
    let field, end;
    if (header[1]) {
      // Old saved requests can have the account masked in the first slot and the password still in the second.
      const address = emailToken.exec(rest);
      if (!address) continue;
      end = start + address[0].length;
      const sep = nextValue.exec(text.slice(end));
      if (sep) field = passwordAt(text,end + sep[0].length,header[0],address[1] === hiddenPassword ? null : address[1]);
    } else {
      const address = emailAfterValue.exec(rest);
      if (!address) continue;
      field = passwordAt(text,start,header[0],address[1],start+address.index);
      end = start + address.index + address[0].length;
    }
    paired.push([header.index, Math.max(end, field?.end || 0)]);
    if (field) fields.push(field);
  }
  const withinPair = index => paired.some(([start,end]) => start <= index && index < end);
  for (const label of text.matchAll(labeledPassword)) {
    if (withinPair(label.index)) continue;
    const after = label.index + label[0].length;
    const rest = text.slice(after);
    const sep = afterLabel.exec(rest) || (/[\u3400-\u9fff]/.test(label[0]) && attachedValue.exec(rest));
    if (!sep || (/^\s+$/u.test(sep[0]) && /^(?:reset|manager|policy|recovery)\b/i.test(rest.trimStart()))) continue;
    const field = passwordAt(text, after + sep[0].length, label[0]);
    if (field && !fields.some(f => f.start <= label.index && label.index < f.end)) fields.push(field);
  }
  // Accept unlabeled login tuples in a sender clause or on their own line. A recipient may also precede a comma.
  for (const address of text.matchAll(addressesInText)) {
    const before = text.slice(0,address.index);
    if (withinPair(address.index) || recipientCue.test(before) || fields.some(f => f.start <= address.index && address.index < f.end)) continue;
    const after = address.index + address[0].length;
    const rest = text.slice(after);
    const sep = /^(?:[ \t]*[:：|,，、][ \t]*|\s+)/.exec(rest);
    if (!sep) continue;
    const standalone = /(?:^|\n)[ \t]*$/.test(before);
    const sender = senderCue.test(before);
    if (!sender && !(standalone && /[:：|,，、]/.test(sep[0]))) continue;
    const tail = rest.slice(sep[0].length);
    if (nextField.test(tail) || emailToken.test(tail) || labeledPasswordPrefix.test(tail)) continue;
    if (!sep[0].trim() && !/^\S+(?:\s*$|[，。；]|\s+(?:发给|给|send\b))/i.test(tail)) continue;
    const field = passwordAt(text,after + sep[0].length,"",address[0]);
    if (field && !fields.some(f => f.start === field.start)) fields.push(field);
  }
  for (const field of fields) field.value = original.slice(field.start,field.end);
  return fields.sort((a,b) => a.start-b.start);
}

export function needsMailAccountDetails(text, fields) {
  if (fields.some(field => field.incomplete)) return true;
  if (!emailAddress.test(text)) return false;
  return text.search(pairedLabels) !== -1 || loginHint.test(text) ||
    (fields.length > 0 && /邮箱|发件|发给|收件|邮件|e-?mail|send\b/i.test(text));
}

export function redactPasswords(text, fields = passwordFields(text)) {
  for (const {start,end} of [...fields].reverse())
    text = text.slice(0,start) + hiddenPassword + text.slice(end);
  const values = new Set(fields.map(field => field.value).filter(value => value.length >= 3 && !value.includes(hiddenPassword)));
  for (const value of values) {
    if (text.includes(value)) text = text.split(hiddenPassword).map(part => part.replaceAll(value,hiddenPassword)).join(hiddenPassword);
  }
  return text;
}

export function inlineMailAccount(text, fields) {
  if (fields.length !== 1 || fields[0].email === null || fields[0].incomplete) return null;
  const [field] = fields;
  let email = field.email;
  if (!email) {
    const addresses = [...text.matchAll(addressesInText)].filter(a =>
      !(a.index >= field.start && a.index < field.end) && !recipientCue.test(text.slice(0,a.index)));
    const explicit = addresses.filter(a => senderCue.test(text.slice(0,a.index)));
    const candidates = explicit.length ? explicit : addresses;
    if (candidates.length !== 1) return null;
    email = candidates[0][0];
  }
  return {email, password:field.value, authorizationCode:field.authorizationCode};
}

const RULES = [
  {
    kind: "credential",
    regex: /(?:密钥|令牌|passcode|secret[_ -]?key|client[_ -]?secret|api[_ -]?key|(?:access[_ -]?)?token|\bPIN\b)["']?\s*(?:[是为]\s*)?[:=]\s*(?:"([^"\r\n]{1,120})"|'([^'\r\n]{1,120})'|`([^`\r\n]{1,120})`|([^\s"'`“”‘’，。；;,]{1,120}))/gi,
    captures: [1, 2, 3, 4],
  },
  {
    kind: "credential",
    regex: /\b(?:sk[-_]|gh[pousr]_|github_pat_|glpat-|xox[baprs]-)[A-Za-z0-9_-]{12,}\b|\b(?:AKIA|ASIA)[A-Z0-9]{16}\b|-----BEGIN (?:[A-Z0-9]+ )?PRIVATE KEY-----/g,
    captures: [0],
  },
  {
    kind: "credential",
    regex: /\bBearer[ \t]+([A-Za-z0-9._~+/=-]{8,})/g,
    captures: [1],
  },
  {
    kind: "personal",
    regex: /(?:家庭住址|详细住址|病历|诊断结果|私密内容|隐私内容|保密内容|home address|mailing address|medical diagnosis|medical history)\s*(?:是|为|is\b|[:=])\s*([^\r\n;。；]{2,160})/gi,
    captures: [1],
  },
  {
    kind: "personal",
    regex: /https?:\/\/[A-Za-z0-9.-]{1,253}\/(?:join|invite|dm)\/[^\s<>"']+/gi,
    captures: [0],
  },
  {
    kind: "identity",
    regex: /(?<!\d)\d{6}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)/g,
    captures: [0],
  },
  {
    kind: "email",
    regex: /(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}(?![A-Za-z0-9-])/g,
    captures: [0],
  },
  {
    kind: "phone",
    regex: /(?<!\d)(?:\+?86[ -]*)?1[ -]*[3-9](?:[ -]*\d){9}(?!\d)/g,
    captures: [0],
  },
  {
    kind: "bankCard",
    regex: /(?:银行卡号|信用卡号|借记卡号|(?:credit |debit )?card number)\s*(?:[是为]\s*|is\s*)?[:=]?\s*(\d(?:[ -]?\d){11,18})(?!\d)/gi,
    captures: [1],
  },
  ...NAMED_FIELDS.map(([kind, label]) => ({
    kind,
    regex: new RegExp(`(?:${label})${LABELED_VAL}`, "gi"),
    captures: [1, 2, 3, 4],
  })),
];

function foldFullwidth(text) {
  let out = "";
  const limit = Math.min(text.length, TEXT_BUDGET);
  for (let i = 0; i < limit; i++) {
    const code = text.charCodeAt(i);
    if (code === 0x3000) out += " ";
    else if (code >= 0xff01 && code <= 0xff5e) out += String.fromCharCode(code - 0xfee0);
    else out += text[i];
  }
  return out;
}

function labelFor(kind, context) {
  if (kind === "credential") {
    if (/令牌|Bearer|token/i.test(context)) return ["令牌", 5];
    if (/密钥|api[_ -]?key/i.test(context)) return ["密钥", 5];
    return [context ? "密码" : "密钥或令牌", 5];
  }
  if (kind === "personal") {
    if (/住址|address/i.test(context)) return ["住址", 3];
    if (/病历|诊断|medical/i.test(context)) return ["健康信息", 3];
    if (!context) return ["私密链接", 2];
    return ["私密信息", 2];
  }
  if (kind === "email" || kind === "phone") return [PRIVACY_TITLES[kind], 1];
  if (kind === "identity") return [PRIVACY_TITLES[kind], context ? 4 : 2];
  if (["verificationCode", "cardSecurityCode", "bankCard", "bankAccount"].includes(kind)) {
    return [PRIVACY_TITLES[kind], 6];
  }
  return [PRIVACY_TITLES[kind] || "敏感信息", 4];
}

export function findSensitiveMatches(text) {
  if (!text) return [];
  const scan = foldFullwidth(text);
  const found = passwordFields(text).map(({start,end,label,kind,priority}) => ({start,end,label,kind,priority}));
  for (const match of text.matchAll(/\[密码已隐藏\]/g)) found.push({start:match.index,end:match.index+match[0].length,label:"密码",kind:"credential",priority:6});

  for (const rule of RULES) {
    rule.regex.lastIndex = 0;
    let m;
    while ((m = rule.regex.exec(scan)) !== null) {
      let value = null;
      let start = m.index;
      for (const idx of rule.captures) {
        if (m[idx]) {
          value = m[idx];
          if (idx > 0) {
            const offset = m[0].indexOf(value);
            if (offset >= 0) start = m.index + offset;
          }
          break;
        }
      }
      if (!value) continue;
      const end = start + value.length;
      const context = scan.slice(m.index, start);
      const [label, priority] = labelFor(rule.kind, context);
      found.push({ start, end, label, priority, kind: rule.kind });
      if (m[0].length === 0) rule.regex.lastIndex++;
    }
  }

  found.sort((a, b) => a.start - b.start || b.priority - a.priority);
  const merged = [];
  for (const item of found) {
    const prev = merged[merged.length - 1];
    if (prev && item.start < prev.end) {
      if (item.priority > prev.priority) {
        prev.label = item.label;
        prev.priority = item.priority;
        prev.kind = item.kind;
      }
      prev.end = Math.max(prev.end, item.end);
    } else {
      merged.push({ ...item });
    }
  }
  return merged;
}

export function inspectPrivacy(texts, { uninspectedImages = false, uninspectedAttachments = false } = {}) {
  const joined = (Array.isArray(texts) ? texts : [texts]).filter(Boolean).join("\n");
  const textScanComplete = joined.length <= TEXT_BUDGET;
  const matches = findSensitiveMatches(joined);
  const categoryTitles = [];
  for (const m of matches) {
    if (!categoryTitles.includes(m.label)) categoryTitles.push(m.label);
  }
  return {
    categoryTitles,
    matchCount: matches.length,
    textScanComplete,
    containsUninspectedImages: Boolean(uninspectedImages),
    containsUninspectedAttachments: Boolean(uninspectedAttachments),
  };
}

export function escapeHTML(str) {
  return String(str ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

export function renderSensitiveHTML(text, { hideSensitive = false, showBadges = false, limit = 0, findQuery = "" } = {}) {
  if (!text) return "";
  const matches = findSensitiveMatches(text);
  const endLimit = limit > 0 ? Math.min(text.length, limit) : text.length;
  let cursor = 0;
  let html = "";

  const decoratePlain = (segment) => {
    const escaped = escapeHTML(segment);
    if (!findQuery) return escaped;
    const safeQ = findQuery.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    return escaped.replace(new RegExp(`(${safeQ})`, "gi"), '<mark class="find-match">$1</mark>');
  };

  for (const m of matches) {
    if (m.start >= endLimit) break;
    if (cursor < m.start) html += decoratePlain(text.slice(cursor, m.start));
    const clampedEnd = Math.min(endLimit, m.end);
    const display = m.label === "密码" ? hiddenPassword : hideSensitive ? "[已隐藏]" : text.slice(m.start, clampedEnd);
    html += `<span class="sensitive-hit" title="敏感类别：${escapeHTML(m.label)}">${escapeHTML(display)}</span>`;
    if (showBadges) {
      html += `<span class="sensitive-badge">[敏感：${escapeHTML(m.label)}]</span>`;
    }
    cursor = clampedEnd;
  }
  if (cursor < endLimit) html += decoratePlain(text.slice(cursor, endLimit));
  if (endLimit < text.length) html += "…";
  return html;
}
