// SPDX-License-Identifier: MIT
import { randomUUID } from "node:crypto";
import { createPublicEvidence } from "./task-evidence.mjs";
import { createWeatherEvidence, requestsForecast } from "./weather-evidence.mjs";
import { taskContent } from "./task-content.mjs";
import { createChatContext } from "./chat-context.mjs";
import { taskMailTarget, validMailFields, mailAccepted, mailPaused, mailUncertain } from "./chat-mail.mjs";
import { createTaskExecutor } from "./task-executor.mjs";
import { createMailPlanner } from "./task-planner.mjs";
import { isNativeWeightFormat, managedModelID } from "../lumi/catalog.mjs";

const defaultEvidence = createPublicEvidence();
const weatherEvidence = createWeatherEvidence();
const planner = createMailPlanner();
const issues = {
  context_limit: "本机模型的可用上下文不足，请缩短输入或调整上下文设置。",
  memory_limit: "本机内存不足，请释放内存或切换本机模型。",
  memory_headroom: "本机剩余内存不足，已停止推理。",
  first_token_timeout: "等待本机模型的首个输出超时，请检查模型加载进度。",
  generation_idle_timeout: "本机模型输出长时间停滞，已停止生成。",
  model_load_timeout: "本机模型加载超时，请确认模型可用后重试。",
  model_queue_timeout: "等待本机模型排队超时，请稍后重试。",
  runtime_timeout: "本机推理已到时限。",
  runtime_interrupted: "本机模型输出中断。",
  runtime_offline: "本机推理服务暂不可用。",
  runtime_failed: "本机推理失败，请检查所选模型。",
  model_unavailable: "所选本机模型当前无法执行此任务。",
  output_limit: "模型输出达到长度上限，请检查输出设置。",
  plan_format: "模型未能按要求返回完整的任务格式。",
  invalid_task_plan: "模型的任务提议包含不支持的操作或字段。",
  response_format: "模型未能返回完整的结构化内容。",
  target: "无法核实本轮发件要求，请明确是仅拟稿还是现在发送，并核对收件人及时间。",
  weather: "无法核实天气。请提供一个支持的城市和明确日期，例如“明天上海的天气”。",
  horizon: "天气预报仅覆盖今天起七天，请核对所需日期。",
  evidence: "无法安全拆出或查证所需的公开资料，请补充公开主题和需要查证的内容。",
  privacy: "本轮含无法安全处理的敏感信息或引用，请检查输入。",
};
const missing = {
  date: "请说明需要哪一天的天气，例如今天或明天。",
  city: "请说明需要哪个城市的天气。",
  timing: "请说明要现在发送还是仅拟稿，并区分活动时间和发送时间。",
  topic: "请补充要查证的公开主题和资料类型。",
  intent: "请说明要完成的任务，是仅拟稿、现在发邮件还是只查询资料。",
};
const retain = (answer, taskFailure) => ({ answer, taskDraftRetained: true, ...(taskFailure && { taskFailure }) });
function failure(code) {
  const issue = Object.hasOwn(issues, code) ? code : "runtime_failed";
  return { ...retain(issues[issue] + "输入已保留，未发送。", issue),
    ...(issue.endsWith("_timeout") && { finishReason: "timeout" }),
    ...(issue === "runtime_interrupted" && { finishReason: "interrupted" }) };
}
const check = (ok, code) => { if (!ok) throw Object.assign(Error("invalid_chat_task"), { code }); };

function localCompletion({ turn, selected, privacy, tasks, progress }, text) {
  const budget = createChatContext(selected, text, turn.maxTokens, turn.contextLength);
  const model = turn.modelId.slice("lumi-managed:".length);
  // The Mac encodes automatic generation as zero, including on ordinary task turns.
  const requested = turn.maxTokens ?? 0;
  check(Number.isSafeInteger(requested) && requested >= 0, "output_limit");
  check(budget && selected.engine === "LUMI" && selected.device === "mac" && selected.supportsTools !== false &&
    isNativeWeightFormat(selected.weightFormat) && ["loaded", "prepared"].includes(selected.availability) &&
    turn.modelId.startsWith("lumi-managed:") && managedModelID.test(model), "model_unavailable");
  return async (system, content, signal) => {
    signal.throwIfAborted();
    const request = privacy.prepareModel({
      model, temperature: 0, stream: true, ...budget.runnerOptions,
      max_tokens: Math.min(budget.output, requested || 2048, 2048), chat_template_kwargs: { enable_thinking: false },
      messages: [{ role: "system", content: system }, { role: "user", content }],
    }, true);
    check(tasks.available(), "model_unavailable");
    check(request.max_tokens > 0 && budget.fits(request), "context_limit");
    const observer = progress && selected.runtimeAPI === 1 ? { version: 1, signal, progress } : undefined;
    const result = await tasks.complete(request, signal, observer);
    signal.throwIfAborted();
    const choice = result?.choices?.[0], message = choice?.message;
    check(choice?.finish_reason !== "length", "output_limit");
    check(result?.choices?.length === 1 && typeof message?.content === "string" && !message.tool_calls &&
      !message.function_call && message.content.length <= 24000, "runtime_interrupted");
    const raw = message.content.replace(/^\s*<think>[\s\S]*?<\/think>/i, "").trim();
    try { return JSON.parse(raw); }
    catch { throw Object.assign(Error("invalid_json"), { code: "response_format" }); }
  };
}

// A second pass can repair JSON only. It cannot retry a decision, tool call or delivery.
async function interpret(complete, text, signal) {
  let instructions = planner.instructions, previous;
  for (let attempt = 0; ; attempt++) {
    try {
      const input = await complete(instructions, text, signal);
      if (previous && input?.intent === "send")
        check(previous.intent === "send" && previous.timing !== "scheduled" &&
          (!previous.recipient || previous.recipient === input.recipient), "invalid_task_plan");
      previous = input;
      return planner.parse(input);
    }
    catch (error) {
      signal.throwIfAborted();
      if (!["response_format", "plan_format"].includes(error?.code)) throw error;
      check(attempt === 0, "plan_format");
      instructions += "\n上次返回格式无效。请重新从本轮原文提取全部字段，只返回合法 JSON，不要代码围栏。";
    }
  }
}

export const taskBinding = taskStepId => ({ taskVersion: 1, taskRevision: 1, taskStepId });
const state = status => ({ succeeded: "completed", accepted: "completed", declined: "cancelled",
  revoked: "cancelled", expired: "cancelled", budget: "blocked", clarify: "blocked" })[status] ?? status;

function prepareGraph({ target, plan, text, complete, env, policy, question }) {
  const { tasks, privacy, step } = env;
  let active, outcomes, current, granted, inferenceFailure;
  const { capabilities, sources, recheck, evidence, gap, failureCode } = taskContent({
    plan, text, privacy, policy, question,
    async complete(...args) {
      try { return await complete(...args); }
      catch (error) {
        inferenceFailure = failure(error?.code);
        throw error;
      }
    },
    subjectRequired: true, privateNames: [target.from, target.to],
    dispatch: (ctx, args) => tasks.dispatch(active, ctx, args),
    receipt: id => outcomes.get(id),
    review(ids) {
      const view = { ...active, admission: { allows: name => ["web_search", "web_fetch"].includes(name) && granted(name) } };
      return active.webSession.reviewAll(view, ids);
    },
  });
  if (!target.draft) {
    sources.target = { type: "recipient", value: target.to, expiresAt: target.expiresAt };
    capabilities.mail_send = {
      effect: "write", delegatedApproval: true, output: "submission",
      inputs: { draft: { operation: "compose", type: "draft" }, to: { source: "target", type: "recipient" } },
      async execute({ draft, to }, ctx) {
        const fields = { ...draft, to };
        if (!validMailFields(fields) || !target.current() || !ctx.current()) return { status: "blocked" };
        const result = await tasks.dispatch(active, ctx, fields);
        const receipt = outcomes.get(ctx.callId);
        if (receipt?.status === "accepted" && result?.accepted === true) return { status: "accepted", evidence: ctx.callId };
        return { status: ["failed", "cancelled"].includes(receipt?.status) ? receipt.status : "uncertain" };
      },
      verify: (result, ctx) => result.evidence === ctx.callId && outcomes.get(ctx.callId)?.operation === ctx.operation,
    };
  }
  const steps = planner.bind(plan, capabilities);
  return {
    operations: Object.keys(capabilities), chatMail: target.draft ? null : target,
    allows: name => current?.operation === name,
    binding: () => current && taskBinding(current.callId),
    recheck, evidence, research: !!plan.research.length,
    async run(turn, receipts, grant) {
      active = turn;
      outcomes = receipts;
      granted = grant;
      const executor = createTaskExecutor({
        capabilities, maxSteps: 4, maxCalls: 5, maxRevisions: 1, deadline: Date.now() + 30 * 60_000,
        signal: active.signal, mode: active.approvalMode,
        allowed: ctx => tasks.available() && active.webSession?.current() && grant(ctx.operation) &&
          (target.draft || target.current()),
        onStep(event) {
          current = event.status === "running" ? event : undefined;
          step(event.callId, event.operation, state(event.status));
        },
      });
      const result = await executor.run(steps, { sources });
      if (result.status === "accepted") return { answer: mailAccepted };
      if (result.status === "uncertain") return { answer: mailUncertain };
      const draft = Object.values(result.steps).find(s => s.operation === "compose")?.value;
      if (target.draft && draft) return { answer: "草稿（未发送）\n主题　" + draft.subject + "\n\n" + draft.body };
      if (inferenceFailure) return inferenceFailure;
      const code = failureCode();
      if (result.status === "expired") return retain("任务或授权已过期，请重新核对。输入已保留，未发送。", "expired");
      return retain(gap() || (draft ? mailPaused : "未能生成符合本轮要求的草稿，输入已保留，未发送。"),
        code ?? (draft ? "delivery_stopped" : "compose"));
    },
  };
}

export async function understandTask(env) {
  const { text, privacy, step, signal, resolveMailAccount, clarify } = env;
  const id = randomUUID();
  step(id, "understand", "running");
  let status = "blocked";
  try {
    check(text && !/密码|口令|授权码|验证码|\b(?:password|passwd|pwd)\b|\p{Bidi_Control}/iu.test(text), "privacy");
    privacy.assertBusiness(text);
    const complete = localCompletion(env, text);
    const plan = await interpret(complete, text, signal);
    if (plan.intent === "chat") {
      check(!/@|(?:发|寄|写)[^\n]*?(?:邮件|电邮)|\bsend\b.*\be-?mail\b/i.test(text), "target");
      status = "completed";
      return null;
    }
    if (plan.intent === "clarify")
      return retain(missing[plan.missing ?? "intent"] + "输入已保留，未发送。", "missing_" + (plan.missing ?? "intent"));
    if (/附件|附加文件|(?:附|发送|发给|做成|生成|保存为|导出).{0,28}(?:文件|(?:PDF|Word|Excel|docx?|xlsx?|csv)\b)/i.test(text)) return retain("目前不能添加文件附件。请确认是否改为正文内附，输入已保留。", "attachment");
    if (plan.timing === "scheduled") return retain("本轮不支持定时发送。请确认是否只需拟稿，输入已保留。", "scheduled");
    if (plan.research.length && env.turn.chatTaskSourcesVersion !== 1)
      return retain("当前客户端未协商来源展示，请更新后重新查证。输入已保留，未发送。", "sources_unavailable");
    const policy = env.tasks.evidencePolicy ?? (plan.forecast ? weatherEvidence : defaultEvidence);
    check(env.tasks.evidencePolicy || !!plan.forecast === requestsForecast(text), "weather");
    const question = policy.request(text, plan.research);
    const target = await taskMailTarget(text, plan, resolveMailAccount, binding => clarify(id, binding));
    if (target?.missing === "channel") return retain("请求的发件渠道与当前选择不一致，请核对发件渠道。输入已保留，未发送。", "channel");
    if (target?.missing === "account" && env.turn.chatMailChannel === "smtp")
      return retain("SMTP 账号尚未核验或核验已失效，请在“账号与服务”重新核验。输入已保留，未发送。", "smtp_verification");
    if (target?.missing === "account")
      return retain("请在“发件账号”选择并本人登录本次发件邮箱。输入已保留，未发送。", "account");
    if (target?.missing === "to") return retain("请补充一个收件邮箱，输入已保留，未发送。", "recipient");
    check(target, "target");
    if (target.to) privacy.assertBusiness({ to: target.to });
    const graph = prepareGraph({ target, plan, text, complete, env, policy, question });
    status = "completed";
    return graph;
  } catch (error) {
    if (signal.aborted) { status = "cancelled"; throw signal.reason; }
    if (error?.notDispatched) return failure("privacy");
    if (error?.message === "invalid_task_plan") return failure(error.code ?? "invalid_task_plan");
    if (error?.message === "invalid_task_content" ||
        (error?.message === "invalid_task_evidence" && !["weather", "horizon"].includes(error.code)))
      return failure("evidence");
    return failure(error?.code);
  } finally { step(id, "understand", status); }
}
