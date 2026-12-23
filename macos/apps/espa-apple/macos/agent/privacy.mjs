// SPDX-License-Identifier: MIT
export const privacyVersion = 1;
export const privacyCategories = Object.freeze([
  "credential", "verificationCode", "cardSecurityCode", "nationalID", "passport", "travelPermit",
  "driverLicense", "bankCard", "bankAccount", "socialSecurity",
  "email", "mobile", "landline", "account", "username", "privateInfo", "medicalID",
  "taxID", "creditCode", "employeeID", "studentID", "memberID", "customerID",
  "orderID", "trackingID", "invoiceID", "contractID", "policyID", "meetingID", "licensePlate", "vin",
]);

const sources = new Set([
  "draft", "message", "history", "quote", "attachmentName", "attachmentText", "image",
  "system", "bot", "memory", "toolArguments", "toolResult", "recipient", "model", "workspace",
]);

const fieldHints = new Map();
for (const [category, labels] of Object.entries({
  credential: "password pin passcode passwd pwd apikey secret token accesstoken refreshtoken privatekey clientsecret authtoken 密码 口令 令牌 密钥",
  verificationCode: "otp verificationcode 验证码",
  cardSecurityCode: "cvv cvv2 cvc cvc2 cardsecuritycode 银行卡安全码",
  nationalID: "nationalid 身份证号",
  passport: "passport passportnumber 护照号",
  travelPermit: "visanumber 签证号 travelpermit 通行证号",
  driverLicense: "驾驶执照号 driverlicense 驾驶证号",
  bankCard: "bankcard cardnumber 银行卡号",
  bankAccount: "bankaccount 银行账号 银行账户",
  socialSecurity: "ssn 社保卡号 socialsecuritynumber 社保号",
  mobile: "mobile mobilephone 手机号",
  landline: "landline 固定电话",
  account: "account 账号",
  username: "username 登录名 loginid 用户名",
  privateInfo: "mailingaddress 私密内容 隐私内容 保密内容 homeaddress streetaddress healthinfo invitelink 家庭住址 健康信息 邀请链接",
  medicalID: "medicalrecordnumber medicalid 医疗识别号",
  taxID: "taxid 税号",
  creditCode: "工商注册号 creditcode 统一社会信用代码",
  employeeID: "employeeid 工号",
  studentID: "学籍号 studentid 学号",
  memberID: "memberid 会员号",
  customerID: "customerid 客户号",
  orderID: "orderid 订单号",
  trackingID: "trackingid trackingnumber 运单号",
  invoiceID: "发票代码 invoiceid 发票号",
  contractID: "contractid 合同号",
  policyID: "policyid 保单号",
  meetingID: "meetingcode meetingid 会议号",
  licensePlate: "车辆号牌 licenseplate 车牌号",
  vin: "vin 车辆识别代码",
  email: "email emailaddress 邮箱",
})) {
  for (const label of labels.split(" ")) fieldHints.set(label, category);
}

const recipients = new Set(["recipient", "recipients", "to", "cc", "bcc", "contact", "attendees", "收件人", "接收方"]);

function fieldKey(name) {
  return name.toLowerCase().replaceAll(/[-_]/g, "");
}

export function privacyFieldCategory(name) {
  return fieldHints.get(fieldKey(name));
}

export function isRecipientField(name) {
  return recipients.has(fieldKey(name));
}

function checkSource(source) {
  if (!sources.has(source)) throw new TypeError("Unknown privacy source");
}

export function missingPrivacy(source) {
  checkSource(source);
  return { version: privacyVersion, coverage: "unchecked", count: 0, categories: {}, sources: [source], unchecked: 1 };
}

export function combinePrivacy(parts) {
  const categories = {};
  const seen = new Set();
  let count = 0, unchecked = 0, checked = false;
  for (const part of parts) {
    if (part.version !== privacyVersion || !["checked", "partial", "unchecked"].includes(part.coverage)
        || !Number.isSafeInteger(part.count) || part.count < 0 || !Number.isSafeInteger(part.unchecked) || part.unchecked < 0) {
      throw new TypeError("Invalid privacy summary");
    }
    for (const source of part.sources) {
      checkSource(source);
      seen.add(source);
    }
    for (const [name, amount] of Object.entries(part.categories)) {
      if (!privacyCategories.includes(name) || !Number.isSafeInteger(amount) || amount < 1 || amount > part.count) {
        throw new TypeError("Invalid privacy category");
      }
      categories[name] = (categories[name] ?? 0) + amount;
    }
    count += part.count;
    unchecked += part.unchecked;
    checked ||= part.coverage !== "unchecked";
  }
  const coverage = checked ? (unchecked ? "partial" : "checked") : "unchecked";
  return { version: privacyVersion, coverage, count, categories, sources: [...seen].sort(), unchecked };
}

// Cuts through a hit are backed up to its original UTF-16 boundary.
export function prefixEnd(scan, limit) {
  return scan.hits.find(({ start, end }) => start < limit && limit < end)?.start ?? Math.max(0, limit);
}

function fold(character) {
  const unit = character.charCodeAt(0);
  const ascii = unit === 0x3000 ? 32 : unit >= 0xff01 ? unit - 0xfee0 : unit;
  return String.fromCharCode(ascii).toLowerCase();
}

export function scanPrivacy(text, { source, field = 0, revision = 0, limit, category } = {}) {
  checkSource(source);
  if (category != null && !privacyCategories.includes(category)) throw new TypeError("Unknown privacy category");
  const base = { version: privacyVersion, source, field, revision };
  if (source === "image" || typeof text !== "string" || (limit != null && limit <= 0 && text.length)) {
    return { ...base, hits: [], coverage: "unchecked", summary: missingPrivacy(source) };
  }
  const input = text.slice(0, limit == null ? text.length : Math.max(0, limit)).replace(/[A-Z！-～　]/gu, fold);
  const candidates = [];
  if (category && input.trim()) candidates.push({ start: 0, end: input.length, category });
  const add = (name, regex) => {
    for (const match of input.matchAll(regex)) {
      const [start, end] = match.indices[1];
      candidates.push({ start, end, category: name });
    }
  };
  for (const [name, regex] of rules) add(name, regex);
  for (const match of input.matchAll(/[?&]([^?&=\s#]{1,96})=([^&#\s,;。！？<>"')\]}]+)/dgu)) {
    const category = privacyFieldCategory(match[1]) ?? (isRecipientField(match[1]) ? "privateInfo" : undefined);
    const [start, end] = match.indices[2];
    if (category) candidates.push({ start, end, category });
  }
  if (source === "recipient") add("privateInfo", /([^,;\s](?:[^,;\n]*[^,;\s])?)/dgu);

  const hits = [];
  for (const { start, end, category } of candidates.sort((a, b) => a.start - b.start)) {
    const previous = hits.at(-1);
    if (previous && start < previous.end) {
      previous.end = Math.max(end, previous.end);
      if (!previous.categories.includes(category)) previous.categories.push(category);
    } else {
      hits.push({ start, end, categories: [category] });
    }
  }
  const categories = {};
  for (const hit of hits) {
    for (const name of hit.categories.sort()) categories[name] = (categories[name] ?? 0) + 1;
  }
  const unchecked = Number(input.length < text.length);
  const coverage = unchecked ? "partial" : "checked";
  const summary = { version: privacyVersion, coverage, count: hits.length, categories, sources: [source], unchecked };
  return { ...base, hits, coverage, summary };
}

// Each rule captures just the original value. Labels may contain spaces or JSON key delimiters.
const raw = String.raw;
const separator = raw`["']?(?:[ \t]{0,16}(?:是|为|is(?![a-z]))[ \t]{0,16}[:=]?|[ \t]{0,16}[:=]|[ \t]{1,16})`;
const quote = raw`[ \t]{0,16}["'“‘]?`;
const idSuffix = raw`(?:[ _-]?(?:id|no\.?|number)|编号|号码|号)?`;
const identifier = raw`(?![0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}(?![0-9]))(?=[a-z_/-]{0,64}[0-9])[a-z0-9][a-z0-9_/-]{1,}[a-z0-9]`;
function tagged(name, label, value, required = false) {
  const gap = required ? separator : "(?:" + separator + ")?";
  return [name, new RegExp("(?<![a-z])(?:" + label + ")" + gap + quote + "(" + value + ")", "dgu")];
}
function id(name, label, value = identifier) {
  return tagged(name, "(?:" + label + ")" + idSuffix, value);
}

const credential = raw`密码|口令|密钥|令牌|授权码|passcode|password|passwd|pwd|(?:api|private|secret)[ _-]?key|(?:access[ _-]?|refresh[ _-]?|auth[ _-]?)?token|client[ _-]?secret|bearer`;
const privateLabel = raw`隐私内容|保密内容|私密内容|私人内容|私密信息|家庭住址|住址|地址|健康信息|健康状况|病史|病情|诊断(?:结果)?|疾病|病历|姓名|昵称|收件人|收货人|private note|confidential information|mailing address|home address|street address|diagnosis|medical history|health(?: information)?|full name`;
const northAmericanPhone = raw`(?:\+?1[ .-]?)?(?:\([2-9][0-9]{2}\)|[2-9][0-9]{2})[ .-]?[2-9][0-9]{2}[ .-]?[0-9]{4}(?![0-9])`;
const quotedCredentials = [['"', '"'], ["'", "'"], ["“", "”"], ["‘", "’"], ["`", "`"]].map(([open, close]) => [
  "credential", new RegExp("(?<![a-z])(?:" + credential + ")" + separator + "[ \\t]{0,16}" + open + "([^" + close + "\\n\\r]+)" + close, "dgu"),
]);
const rules = [
  ...quotedCredentials,
  ["credential", /(?:密码|口令|密钥|令牌)(?:是|为)[ \t]{0,16}(?!至少|必须|建议|需要|请)((?=[\u3400-\u9fff]{1,64}[a-z0-9])[\u3400-\u9fffa-z0-9!@#$%^&*+_./~=?-]+(?<!\.))/dgu],
  ["credential", new RegExp("(?<![a-z])(?:" + credential + ")" + raw`["']?[ \t]{0,16}(?:(?:是|为|is)[ \t]{0,16})?[:=][ \t]{0,16}(?!请(?:勿|设置|输入|验证)|至少|必须|需要|应当|建议|[0-9]{1,2}位)([^\s,;“”‘’"'\x60。、「」)\]}]+(?<!\.))`, "dgu")],
  tagged("credential", "pin(?:码)?", raw`(?![0-9]{4}[-/.][0-9])[0-9]{4,10}(?![0-9]|位)`),
  tagged("credential", credential, raw`(?![:=])(?!(?:not|budget|fields?|missing|invalid|optional|safety|storage|generator|again|weak|strong|secure|safe|policy|reset|must|should|security|is|requirements?|manager|count|limit|rules?|length|strength|settings?|required|incorrect|wrong|protected|updated|changed|never|to|and|for|with|file|instead|of|the|a|you|that|when|or|in|on|from|can|can\x27t|if|has|was)\b)[a-z0-9!@#$%^&*+_./~=?-]+(?<!\.)`, true),
  ["credential", /(?:密码|口令|密钥|令牌)([a-z0-9!@#$%^&*+_./~=?-]{4,})(?![a-z0-9!@#$%^&*+_./~=?-]|位)/dgu],
  ["credential", /(?<![a-z0-9])((?:sk-|(?:sk|rk)_(?:live|test)_|glpat-|gh[pousr]_|github_pat_|xox[baprs]-)[a-z0-9_-]{10,}|eyj[a-z0-9_-]{8,}\.[a-z0-9_-]{8,}\.[a-z0-9_-]{8,}|-----begin [a-z0-9 ]{0,64}private key-----(?:(?!-----begin )[\s\S])*?-----end [a-z0-9 ]{0,64}private key-----)/dgu],
  ["credential", /(?<![a-z0-9])((?:akia|asia)[a-z0-9]{16})(?![a-z0-9])/dgu],
  tagged("verificationCode", raw`验证码|校验码|动态码|动态密码|短信码|otp|one[ -]?time (?:code|password)|verification code|security code`, raw`(?![0-9]{4}[-/.][0-9])(?=[a-z]{0,7}[0-9])[a-z0-9]{4,8}(?![a-z0-9]|位)`),
  tagged("cardSecurityCode", raw`cvv2?|cvc2?|csc|银行卡安全码|信用卡安全码|卡安全码|安全码|card security code`, raw`[0-9]{3,4}(?![0-9])`),
  ["nationalID", /(?<![a-z0-9])([1-9][0-9]{5}(?:18|19|20)[0-9]{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01])[0-9]{3}[0-9x])(?![a-z0-9])/dgu],
  id("nationalID", "身份证|national id|identity card", raw`[0-9]{14,17}[0-9x](?![0-9])`),
  id("passport", "护照|passport", raw`(?=[a-z]{0,3}[0-9])[a-z0-9]{6,12}(?![a-z0-9])`),
  id("travelPermit", "通行证|台胞证|回乡证|签证|travel permit|visa"),
  id("driverLicense", raw`驾驶证|驾驶执照|驾照|driver(?:'s)? licen[cs]e`),
  id("bankCard", "银行卡|信用卡|借记卡|bank card|credit card|debit card", raw`[0-9](?:[ -]?[0-9]){11,18}(?![0-9])`),
  ["bankCard", /(?<![a-z0-9])([3-6][0-9]{3}(?:[ -]?[0-9]{4}){3})(?![a-z0-9])/dgu],
  id("bankAccount", "银行账户|银行账号|银行帐号|银行户|bank account|iban", raw`(?:[a-z]{2})?[0-9](?:[ -]?[0-9]){5,33}(?![0-9])`),
  id("socialSecurity", "社保卡?|社会保障卡?|ssn|social security", raw`(?:[a-z]{1,3}-?)?[0-9](?:-?[0-9]){5,17}`),
  ["socialSecurity", /(?<![0-9])([0-9]{3}-[0-9]{2}-[0-9]{4})(?![0-9])/dgu],
  ["email", /(?<![a-z0-9._%+-])([a-z0-9._%+-]+(?:@|%40)[a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,63})(?![a-z0-9-])/dgu],
  ["mobile", /(?<![0-9])((?:(?:\+?86|0086)[ -]?)?1[3-9][0-9][ -]?[0-9]{4}[ -]?[0-9]{4}|\+(?!86)[1-9][0-9]{0,2}(?:[ -]?[0-9]){7,12})(?![0-9])/dgu],
  ["landline", /(?<![0-9])((?:\(?0[1-9][0-9]{1,2}\)?[ -]?[0-9]{7,8})(?:[ ]*(?:转|ext\.?|#)[ ]*[0-9]{1,6})?)(?![0-9])/dgu],
  tagged("landline", "座机|固定电话|landline", raw`[0-9]{7,8}(?![0-9])`),
  tagged("landline", "(?<!mobile )(?<!cell )phone|telephone|landline|tel|电话", northAmericanPhone),
  tagged("mobile", "mobile(?: phone)?|cell(?: phone)?|手机号?", northAmericanPhone),
  tagged("account", raw`(?<!银行)(?:账号|帐号|账户)|(?<!bank )account|微信号|qq号`, raw`(?!(?:the|and|a|an|or|with|to|for|is|in|on|settings?|name|of|has|was|you|that|from|if|can)\b)[a-z0-9_.@+\-\u3400-\u9fff]+(?<!\.)`, true),
  tagged("username", raw`用户名|用户名称|登录名|user[ _-]?name|login[ _-]?(?:name|id)`, raw`(?!(?:the|and|a|an|or|with|to|for|is|in|on|settings?|name|of|has|was|you|that|from|if|can)\b)[a-z0-9_.@+\-\u3400-\u9fff]+(?<!\.)`, true),
  tagged("privateInfo", "私人备注|私密备注|内部代号|个人备注|internal codename", raw`[^,;\s。！？!"'”’]+(?<!\.)`, true),
  tagged("privateInfo", privateLabel, raw`[^,;\n\r。！？!"'”’]+(?<![ \t.])`, true),
  ["privateInfo", /(?:患有|确诊为?|诊断为)([\u3400-\u9fffa-z0-9]{2,})/dgu],
  ["privateInfo", /(?<![\u3400-\u9fff])([\u3400-\u9fff]{2,35}[市区县镇村路街道巷][0-9]+号(?:[0-9]+[室栋楼单元]*)?)/dgu],
  ["privateInfo", /(https?:\/\/(?:[a-z0-9.-]*(?:zoom\.us|teams\.microsoft\.com|meeting\.tencent\.com|meet\.google\.com)\/|[a-z0-9.-]+(?::[0-9]+)?\/(?:[^\s"'<>()]{0,512}\/)?(?:invite|join|invitation|meeting|dm)\/|[a-z0-9.-]+(?::[0-9]{1,5})?(?:[\/?](?:(?!https?:\/\/)[^\s"'<>()])*)?[?&](?:token|access_token|password|pwd|invite|key|signature|sig)=)[^\s"'<>()。！？,;]+)/dgu],
  ["privateInfo", /(?<![a-z0-9./:-])((?:\/users\/|\/home\/|\/private\/|\/tmp\/|~\/|file:\/\/\/|[a-z]:\\users\\)[^\s"'<>),;。]+)/dgu],
  id("medicalID", "医疗识别|医疗|医保卡|医保|病历|就诊卡|就诊|患者|medical(?: record)?|patient|mrn"),
  id("taxID", "税号|纳税人识别|税务登记|tax|tin"),
  id("creditCode", "统一社会信用代码|社会信用代码|unified social credit code", raw`[a-z0-9]{18}(?![a-z0-9])`),
  id("creditCode", "工商注册|企业注册|business registration"),
  id("employeeID", "工号|员工|职工|雇员|employee|staff"),
  id("studentID", "学号|学籍|学生|student"),
  id("memberID", "会员卡|会员|member(?:ship)?"),
  id("customerID", "客户|顾客|customer|client"),
  id("orderID", "订单|订单流水|order"),
  id("trackingID", "运单|快递单|物流单|物流|tracking|waybill"),
  id("invoiceID", "发票(?:代码)?|invoice(?: code)?"),
  id("contractID", "合同|contract"),
  id("policyID", "保单|保险单|policy"),
  id("meetingID", "会议|会议信息|meeting", raw`(?:[0-9]{3}[ -]?){2}[0-9]{3,5}(?![0-9])`),
  ["licensePlate", /([京津沪渝冀豫云辽黑湘皖鲁新苏浙赣鄂桂甘晋蒙陕吉闽贵粤青藏川宁琼港澳][a-z][a-hj-np-z0-9]{4,5}[a-hj-np-z0-9挂学警港澳])(?![a-z0-9])/dgu],
  id("licensePlate", "车牌|号牌|牌照|license plate"),
  ["vin", /(?<![a-z0-9])((?=[0-9]{0,12}[a-hj-npr-z])[a-hj-npr-z0-9]{13}[0-9]{4})(?![a-z0-9])/dgu],
];
