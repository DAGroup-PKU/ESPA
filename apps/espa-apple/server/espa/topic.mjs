// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Does a new message continue the conversation's previous request, or is it a new, unrelated one?
// Obvious follow-ups are decided by rules; everything else by a short call to the local model. Failures count as
// "continue", so a judging problem never drops context the user meant to keep.

const SHORT_FOLLOW_UP = /^(?:好的?|行|可以|继续|然后呢?|接着|嗯+|对|是的?|不是|不对|确认|允许|总是允许|取消|不要|算了|ok(?:ay)?|yes|no|go on|continue|thanks?|谢谢)[。！!.,，\s]*$/i;
const REFERS_BACK = /刚才|刚刚|上面|上述|前面|之前|这个|那个|这封|那封|这件|那件|这些|那些|上一[封个条次]|它们?|他们?|她们?|继续|接着|再来|再发|再试|重新|改成|换成|改一下|补充|另外|还有|顺便|同样|一样的?|也(?:给|发|帮|把)|\b(?:it|that|this|them|again|also|instead)\b/i;

export function quickRelation(previous, current) {
  const text = String(current ?? "").trim();
  if (!text) return true;
  if (SHORT_FOLLOW_UP.test(text)) return true;
  if (REFERS_BACK.test(text)) return true;
  return null;
}

export function createTopicJudge({ origin = "http://127.0.0.1:8767", token, fetchImpl = fetch, timeoutMs = 15_000 }) {
  return async function relatedTo({ previous, current, modelId }) {
    const quick = quickRelation(previous, current);
    if (quick !== null) return quick;
    const model = String(modelId ?? "").replace(/^lumi-managed:/, "");
    if (!/^dapa\//.test(model)) return true;
    try {
      const response = await fetchImpl(origin + "/lumi/v1/chat/completions", {
        method: "POST", signal: AbortSignal.timeout(timeoutMs),
        headers: { Authorization: "Bearer " + token(), "Content-Type": "application/json" },
        body: JSON.stringify({
          model, stream: false, temperature: 0, max_tokens: 160, chat_template_kwargs: { enable_thinking: false },
          messages: [
            { role: "system", content: "You classify chat messages. Answer with exactly one word: CONTINUE or NEW." },
            { role: "user", content: `上一条用户请求：${String(previous).slice(0, 600)}\n新的用户消息：${String(current).slice(0, 600)}\n\n` +
              "新消息是在延续上一条请求吗（补充信息、修改要求、追问结果、对它的确认或否定）？如果是一件无关的新事情，回答 NEW；否则回答 CONTINUE。只回答一个词。" },
          ],
        }),
      });
      if (!response.ok) return true;
      const text = String((await response.json())?.choices?.[0]?.message?.content ?? "")
        .replace(/<think>[\s\S]*?<\/think>/gi, "").toUpperCase();
      return !(/\bNEW\b/.test(text) && !/\bCONTINUE\b/.test(text));
    } catch {
      return true;
    }
  };
}
