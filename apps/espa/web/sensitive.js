// Adapted from the ESPA 0.4.0 Rakazo workbench. See LICENSE-sensitive-text.
const PRIORITY = {
    email: 0,
    private: 2,
    "long-number": 0,
    phone: 1,
    identity: 2,
    secret: 3
};
function detectionText(text) {
    return text.replace(/[０-９]/g, (digit)=>String.fromCharCode(digit.charCodeAt(0) - 0xfee0)).replace(/＋/g, "+").replace(/[‐‑‒–—－]/g, "-").replace(/[\u00a0\u202f\u3000]/g, " ");
}
function onlyDates(text) {
    return !/\d/.test(text.replace(/\b(?:19|20)\d{2}-(?:0?[1-9]|1[0-2])-(?:0?[1-9]|[12]\d|3[01])\b/g, ""));
}
export function sensitiveTextRanges(text) {
    const normalized = detectionText(text);
    const found = [];
    const add = (start, end, kind)=>{
        if (end > start) found.push({
            start,
            end,
            kind
        });
    };
    for (const match of normalized.matchAll(/(?:\+?86[ \t-]*)?1[ \t-]*[3-9](?:[ \t-]*\d){9}/g)){
        const start = match.index;
        const end = start + match[0].length;
        if (!/\d/.test(normalized[start - 1] ?? "") && !/\d/.test(normalized[end] ?? "")) {
            add(start, end, "phone");
        }
    }
    for (const match of normalized.matchAll(/\d(?:[ \t-]*\d)*(?:[ \t-]*[Xx](?![A-Za-z0-9]))?/g)){
        const compact = match[0].replace(/[ \t-]/g, "");
        const digitCount = compact.replace(/[Xx]$/, "").length;
        const identity = /^\d{15}$|^\d{17}[\dXx]$/.test(compact);
        if (identity || digitCount >= 12 && !onlyDates(match[0])) {
            add(match.index, match.index + match[0].length, identity ? "identity" : "long-number");
        }
    }
    const keys = [
        /\b(?:sk-|sk_|rk_|gh[pousr]_|github_pat_|glpat-|xox[baprs]-)[A-Za-z0-9_-]{12,}\b/g,
        /\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/g,
        /\bAIza[A-Za-z0-9_-]{30,}\b/g,
        /\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b/g,
        /-----BEGIN ((?:RSA |EC |DSA |OPENSSH |ENCRYPTED )?PRIVATE KEY)-----[\s\S]*?(?:-----END \1-----|$)/g
    ];
    for (const pattern of keys){
        for (const match of normalized.matchAll(pattern)){
            add(match.index, match.index + match[0].length, "secret");
        }
    }
    const assignment = /(?:api[_-]?key|access[_-]?token|secret|token|密钥|令牌)["']?[ \t]*[=:：][ \t]*(?:["']([^"'\r\n]{8,})["']|([A-Za-z0-9_./+=:-]{8,}))/gi;
    for (const match of normalized.matchAll(assignment)){
        const value = match[1] ?? match[2];
        if (!value) continue;
        const offset = match[1] === undefined ? match[0].length - value.length : match[0].length - value.length - 1;
        add(match.index + offset, match.index + offset + value.length, "secret");
    }
    for (const match of normalized.matchAll(/\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b/gi)){
        add(match.index, match.index + match[0].length, "email");
    }
    for (const match of normalized.matchAll(/https?:\/\/[^\s<>"']+\/(?:join|invite|dm|j)\/[^\s<>"'，。；]+/gi)){
        add(match.index, match.index + match[0].length, "private");
    }
    const privateAssignments = [
        /(?:password|passwd|pwd)["']?[ \t]*[=:：][ \t]*["']?([^\s"'，。；;,]{1,120})/gi,
        /(?:密码|家庭住址|详细住址|身份证号|银行卡号|病历|诊断结果|私密内容|隐私内容|保密内容)[ \t]*(?:是|为|[=:：])[ \t]*["']?([^\r\n"'，。；;]{1,200})/g
    ];
    for (const pattern of privateAssignments)for (const match of normalized.matchAll(pattern)){
        const value = match[1];
        if (!value) continue;
        const start = match.index + match[0].lastIndexOf(value);
        add(start, start + value.length, "private");
    }
    found.sort((a, b)=>a.start - b.start || b.end - a.end);
    const merged = [];
    for (const range of found){
        const previous = merged.at(-1);
        if (previous && range.start < previous.end) {
            previous.end = Math.max(previous.end, range.end);
            if (PRIORITY[range.kind] > PRIORITY[previous.kind]) previous.kind = range.kind;
        } else merged.push({
            ...range
        });
    }
    return merged;
}
export function sensitiveTextRangeParts(text, ranges = sensitiveTextRanges(text), offset = 0) {
    const parts = [];
    let cursor = 0;
    let lo = 0;
    let hi = ranges.length;
    while(lo < hi){
        const middle = lo + hi >>> 1;
        if ((ranges[middle]?.end ?? 0) <= offset) lo = middle + 1;
        else hi = middle;
    }
    for(let index = lo; index < ranges.length; index++){
        const range = ranges[index];
        if (range.start >= offset + text.length) break;
        const start = Math.max(0, range.start - offset);
        const end = Math.min(text.length, range.end - offset);
        if (end <= start) continue;
        if (start > cursor) parts.push({
            text: text.slice(cursor, start)
        });
        parts.push({
            text: text.slice(start, end),
            kind: range.kind
        });
        cursor = end;
    }
    if (cursor < text.length) parts.push({
        text: text.slice(cursor)
    });
    return parts;
}
