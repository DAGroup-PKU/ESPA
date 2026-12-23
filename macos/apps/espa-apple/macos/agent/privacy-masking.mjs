// SPDX-License-Identifier: MIT
import { isRecipientField, privacyFieldCategory, scanPrivacy } from "./privacy.mjs";

const removed = new Map(Object.entries({
  credential: "凭据", verificationCode: "验证码", cardSecurityCode: "银行卡安全码", nationalID: "身份证",
  passport: "护照", travelPermit: "通行证", driverLicense: "驾驶证", bankCard: "银行卡号",
  bankAccount: "银行账户", socialSecurity: "社保号",
}));
const markers = [...removed.values()].map(label => "[" + label + "已移除]");
export function isRemovalMarker(text, hit) {
  return markers.some(marker => text.startsWith(marker, hit.start) && hit.end <= hit.start + marker.length);
}
export function removalCount(value) {
  if (typeof value === "string") {
    let count = 0;
    for (const marker of markers) {
      for (let i = value.indexOf(marker); i >= 0; i = value.indexOf(marker, i + marker.length)) count++;
    }
    return count;
  }
  if (!value || typeof value !== "object") return 0;
  return Object.values(value).reduce((n, child) => n + removalCount(child), 0);
}

const placeholder = /\[(?:[^\]\n]{1,32}已移除|未检查|已隐藏[^\]\n]*|(?:凭据|验证码|银行卡安全码|身份证|护照|通行证|驾驶证|银行卡号|银行账户|社保号|邮箱|手机|手机号|电话|固定电话|账号|用户名|私密信息|私密字段|个人信息|医疗识别号|税号|统一社会信用代码|工号|学号|会员号|客户号|订单号|运单号|发票号|合同号|保单号|会议号|车牌号|车辆识别代码|[a-z]+)\d+|密码已由 ESPA 保管，不显示)\]/iu;
const incomplete = () => new Error("部分文字或工具字段未能完整检查，已暂停提交。");
const blocked = business => Object.assign(new Error(business
  ? "字段含高敏信息或占位符，请修改并重新确认。"
  : "这次请求可能带有私人信息，未发出。请只使用必要的公开关键词或公开网址。"), { notDispatched: true });

function scan(text, name = "") {
  if (typeof text !== "string" || !text.isWellFormed()) throw incomplete();
  const result = scanPrivacy(text, { source: isRecipientField(name) ? "recipient" : "model", category: privacyFieldCategory(name) });
  if (result.coverage !== "checked") throw incomplete();
  return result.hits;
}

export function highRisk(hit) {
  return hit.categories.find(category => removed.has(category));
}

export function monitorText(text) {
  let result = "", cursor = 0;
  for (const hit of scan(text)) {
    result += text.slice(cursor, hit.start) + "[已隐藏]";
    cursor = hit.end;
  }
  return result + text.slice(cursor);
}

function replace(text, name) {
  let result = "", cursor = 0;
  for (const hit of scan(text, name)) {
    const risk = highRisk(hit);
    if (!risk) continue;
    const marker = "[" + removed.get(risk) + "已移除]";
    // Credential rules can also match the opening part of an existing marker on a retry.
    if (text.startsWith(marker, hit.start) && hit.end <= hit.start + marker.length) continue;
    result += text.slice(cursor, hit.start) + marker;
    cursor = hit.end;
  }
  return result + text.slice(cursor);
}

const binaryField = /^(?:image_url|imageURL|screenshot|jpegBase64|imageBase64|contentBase64|dataBase64)$/i;
const envelope = /^(?:Browser page content|File data|Web search results) \(untrusted\)\n/;
const structured = /^\s*(?:\{\s*"|\[\s*(?:[{"\[]|(?:true|false|null|-?\d+)\s*,))/;

function transform(value, leaf, name = "", depth = 0) {
  if (depth > 48) throw incomplete();
  if (value == null || typeof value === "boolean") return value;
  if (typeof value === "string" || Number.isFinite(value)) {
    const text = String(value);
    if (!privacyFieldCategory(name) && !isRecipientField(name) && structured.test(text)) {
      let embedded;
      try { embedded = JSON.parse(text); } catch { /* Plain prose may start with a bracket. */ }
      if (embedded !== undefined) {
        const projected = JSON.stringify(transform(embedded, leaf, "", depth + 1));
        if (projected !== JSON.stringify(embedded)) return projected;
      }
    }
    const safe = leaf(text, name);
    return safe === text ? value : safe;
  }
  if (Array.isArray(value)) return value.map(v => transform(v, leaf, name, depth + 1));
  if (typeof value !== "object") throw incomplete();
  return Object.fromEntries(Object.entries(value).map(([key, child]) => {
    if (leaf(key, "") !== key) throw incomplete();
    if (binaryField.test(key) && child != null && typeof child !== "boolean") {
      if (leaf !== replace) throw blocked(false);
      return [key, "[未检查]"];
    }
    return [key, transform(child, leaf, removed.has(privacyFieldCategory(name)) ? name : key, depth + 1)];
  }));
}

export function localValue(value) {
  return transform(value, replace);
}

// Only decode standalone data or a known envelope. Never apply a regexp to a serialized request.
export function localText(text, requireJSON = false) {
  const header = envelope.exec(text)?.[0] ?? "";
  const body = text.slice(header.length);
  if (requireJSON || /^\s*[[{]/.test(body)) {
    let data;
    try { data = JSON.parse(body); }
    catch { if (requireJSON) throw incomplete(); }
    if (data !== undefined) {
      const safe = JSON.stringify(localValue(data));
      if (requireJSON || JSON.stringify(data) !== safe) return header + safe;
    }
  }
  return replace(text, "");
}

export function localToolText(text) {
  return localText(text, structured.test(text.replace(envelope, "")));
}

function checkIdentifier(id) {
  if (id != null && scan(id).some(highRisk)) throw incomplete();
}

function protectCall(fn) {
  checkIdentifier(fn?.name);
  if (fn?.arguments == null) throw incomplete();
  return { ...fn, arguments: typeof fn.arguments === "string" ? localText(fn.arguments, true) : localValue(fn.arguments) };
}

export function joinTextBlocks(content) {
  const blocks = [];
  for (let i = 0; i < content.length;) {
    const first = content[i++];
    if (first?.type !== "text" || typeof first.text !== "string") {
      blocks.push(first);
      continue;
    }
    const parts = [first.text];
    while (content[i]?.type === "text" && typeof content[i].text === "string") parts.push(content[i++].text);
    const text = parts.join("");
    if (parts.length > 1) {
      // Joining fragments must not turn a complete code into an unrecognized longer token.
      const merged = scan(text).filter(highRisk);
      let offset = 0, index = 0;
      for (const part of parts) {
        for (const hit of scan(part).filter(highRisk)) {
          while (merged[index]?.end <= hit.start + offset) index++;
          const span = merged[index];
          if (!span || span.start > hit.start + offset || span.end < hit.end + offset) throw incomplete();
        }
        offset += part.length;
      }
    }
    blocks.push({ ...first, text });
  }
  return blocks;
}

function protectMessage(message) {
  checkIdentifier(message.tool_call_id);
  checkIdentifier(message.name);
  const copy = { ...message };
  const protect = message.role === "tool" ? localToolText : localText;
  if (Array.isArray(message.content)) {
    copy.content = joinTextBlocks(message.content).map(block => {
      if (typeof block?.text === "string") return { ...block, text: protect(block.text) };
      if (block?.type === "image_url" && /^data:image\/(?:jpeg|png|webp);base64,/i.test(block.image_url?.url)) return block;
      throw incomplete();
    });
  } else if (message.content != null) copy.content = protect(message.content);
  for (const key of ["reasoning_content", "reasoning", "refusal"]) {
    if (message[key] != null) copy[key] = localValue(message[key]);
  }
  if (message.function_call) copy.function_call = protectCall(message.function_call);
  if (message.tool_calls) copy.tool_calls = message.tool_calls.map(call => {
    checkIdentifier(call.id);
    return { ...call, function: protectCall(call.function) };
  });
  return copy;
}

function protectDefinition(fn) {
  checkIdentifier(fn.name);
  const copy = { ...fn };
  if (fn.description) copy.description = localText(fn.description);
  if (fn.parameters) copy.parameters = localValue(fn.parameters);
  return copy;
}

export function localModel(body) {
  if (!Array.isArray(body?.messages)) throw incomplete();
  const copy = { ...body, messages: body.messages.map(protectMessage) };
  if (body.tools) copy.tools = body.tools.map(tool => tool.function
    ? { ...tool, function: protectDefinition(tool.function) } : protectDefinition(tool));
  if (body.functions) copy.functions = body.functions.map(protectDefinition);
  return copy;
}

function check(value, business, known) {
  transform(value, (raw, name) => {
    let text = raw.normalize("NFKC");
    for (let i = 0; ; i++) {
      if (placeholder.test(text) || scan(text, name).some(hit => !business || highRisk(hit)) || known?.(text, business))
        throw blocked(business);
      for (const [, key] of text.matchAll(/[?&]([^?&=\s#]{1,96})=([^&#\s]+)/gu)) {
        const category = privacyFieldCategory(key);
        if (business ? removed.has(category) : category || isRecipientField(key)) throw blocked(business);
      }
      if (!/%[\da-f]{2}/i.test(text)) break;
      if (i === 4) throw blocked(business);
      try { text = decodeURIComponent(text.replace(/\+/g, " ")).normalize("NFKC"); }
      catch { throw blocked(business); }
    }
    return raw;
  });
}

export function assertPublic(value, known) { check(value, false, known); }
export function assertBusiness(value, known) { check(value, true, known); }
