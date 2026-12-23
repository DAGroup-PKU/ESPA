// SPDX-License-Identifier: MIT
import { permitsTask } from "./extensions/execution.mjs";
import { createHash } from "node:crypto";
import { accountTools, publicBrowserInput, workspaceBotAllowsTool } from "../../server/shared/local-workspace.mjs";
import { taskToolEffect, taskToolResult } from "../tools/workspace.mjs";
import { workspaceSearchPlanner } from "../tools/workspace-web.mjs";
import { localText, assertPublic, assertBusiness } from "./privacy-masking.mjs";
import { workspaceReview, privacyPrefix } from "./privacy-review.mjs";
import { createWebPlan, declinesSearch, requestsOffline } from "./chat-plan.mjs";
import { fail } from "./bots.mjs";
import { missingWebEvidence } from "./search-evidence.mjs";
import { approvalDecision } from "./chat-approval.mjs";
import { createToolAdmission, disabledBotTools, liveToolGrant } from "./tool-admission.mjs";

export function meetingScheduleOutcome(status) {
  return status === "verified" ? "succeeded" : "uncertain";
}

export function createWorkspaceTaskPolicy({ botAccess, receiptStore, workspaceWeb, agentControl }) {
  function taskToolPolicy({ workspaceId, botId, deviceId }, submittedBot) {
    if (deviceId !== "local-mac") return () => false;
    const access = botAccess(workspaceId, botId);
    if (access?.grants.workspace !== true) return () => false;
    const disabled = disabledBotTools(submittedBot ?? access.bot);
    const profile = { disabledBuiltinTools: disabled };
    return name => {
      if (!permitsTask(agentControl, name)) return false;
      if (name === "browser_search" && disabled.includes("web_search")) return false;
      if (name.startsWith("browser_") && name !== "browser_search" &&
          ["browser_navigate", "browser_open", "web_fetch"].some(alias => disabled.includes(alias))) return false;
      return (!accountTools.has(name) || access.grants.macApps === true) && workspaceBotAllowsTool(profile, name);
    };
  }
  function normalizeCallId(callId) {
    if (typeof callId !== "string" || !callId) fail(422, "invalid_tool_call_id");
    // Reserve the hash namespace so an opaque model ID cannot alias a literal ID.
    return /^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,255}$/.test(callId) && !/^tool-[a-f0-9]{64}$/.test(callId) ?
      callId : "tool-" + createHash("sha256").update(callId).digest("hex");
  }
  async function recordTool(admission, { callId, name, args }, execute, review, mode) {
    const effect = taskToolEffect(name);
    const spec = admission.receipt({ callId, operation: "task." + name, effect, args });
    spec.review = review;
    let feedback;
    const allows = liveToolGrant(admission, name);
    async function confirm({ needsApproval, mayReuse, ask }) {
      // Navigation keeps its existing site confirmation. Scrolling records a viewport change, not a submission.
      const risk = effect === "read" || name === "browser_scroll" || name === "browser_navigate" ? "read" : "confirm";
      const { action } = approvalDecision({ risk, mode, allowed: allows(), channel: typeof ask === "function",
        needsApproval: needsApproval && !mayReuse() });
      if (action !== "confirm") return action === "auto";
      const accepted = await ask(allows);
      if (!accepted || !allows()) return false;
      if (accepted.fields) {
        review?.edit(accepted.fields);
        Object.assign(args, accepted.fields);
      }
      return true;
    }
    const envelope = await receiptStore().execute(spec, async () => {
      if (!allows()) return { status: "cancelled" };
      const outcome = await taskToolResult(name, effect, recordStatus => execute({
        callId, allows, confirm,
        report(status, reason) {
          recordStatus(status);
          if (name === "browser_search" && reason) feedback = missingWebEvidence(name, args, reason);
          if ((name === "browser_navigate" || name === "browser_observe") && reason)
            feedback = missingWebEvidence("web_fetch", args, reason);
        },
      }));
      if (name === "tencent_meeting_schedule" && ["succeeded", "accepted"].includes(outcome.status)) {
        // The meeting bridge returns "verified" only after reading back the exact booking.
        const meeting = JSON.parse(outcome.result);
        outcome.status = meetingScheduleOutcome(meeting.status);
        if (outcome.status === "succeeded") feedback = /^[0-9]{9,12}$/.test(meeting.meeting_code) ?
          "腾讯会议已预约，会议号 " + meeting.meeting_code + "。" : "腾讯会议已预约。";
      }
      return outcome;
    }, allows);
    if (envelope.replayed && !allows()) fail(403, "tool_permission_revoked");
    if (name === "mac_mail_send" && envelope.receipt.status === "cancelled") feedback = "邮件发送已取消。";
    return { ...envelope, feedback };
  }

  function forRun(owner, input, privateContext = [], review, allowed, submittedBot) {
    const confirmed = new Map();
    const initial = taskToolPolicy(owner, submittedBot);
    const mode = input.approvalMode ?? "auto";
    const revoked = new Set();
    const noSearch = declinesSearch(input.text);
    const now = workspaceWeb?.now?.() ?? new Date();
    const webPlan = input?.publicWebSearchEnabled === true ? createWebPlan(input.text,
      [input.text, ...privateContext].filter(content => typeof content === "string").map(content => ({ role: "user", content })),
      "Asia/Shanghai", +now) : null;

    async function invoke(admission, call, execute, publishReceipt) {
      review?.inspectPrompt(call.args, "toolArguments");
      let refusal = call.name.startsWith("browser_") && webPlan?.refusal(call.name, call.args);
      try {
        if (["browser_search", "browser_type", "browser_navigate"].includes(call.name) ||
            (call.name === "mac_desktop_act" && call.args?.action === "type"))
          (review?.assertPublic ?? assertPublic)(call.args);
        else if (accountTools.has(call.name) && call.name !== "mac_mail_send")
          (review?.assertBusiness ?? assertBusiness)(call.args);
      } catch (error) { refusal = error.message; }
      const { receipt, result, replayed, inFlight, feedback } = await recordTool(admission, call, refusal
        ? ({ report }) => { report("failed"); return refusal; } : execute, review?.tool(call.args), mode);
      let output;
      if (feedback && receipt.status === "succeeded") {
        confirmed.set(receipt.callId, feedback);
        output = [...confirmed.values()].join("\n");
      }
      const detail = refusal || feedback;
      if (!replayed || !call.name.startsWith("browser_")) publishReceipt(receipt, output, replayed);
      if (inFlight || !["succeeded", "accepted"].includes(receipt.status)) {
        throw Object.assign(new Error(receipt.message), { taskReceipt: receipt, inFlight, feedback: detail });
      }
      if (replayed) return "This tool call already completed. Its saved receipt: " + receipt.message;
      if (typeof result === "string") return localText(result);
      if (typeof result?.text === "string") return { ...result, text: localText(result.text) };
      return result;
    }

    function stop(error, fallback) {
      const receipt = error.taskReceipt;
      let { status, message } = fallback;
      if (error.inFlight || receipt?.status === "uncertain") {
        status = "interrupted";
        message = "工具已开始执行，结果待核对。请先检查目标应用或文件，避免重复执行。";
      } else if (receipt) {
        if (receipt.status === "cancelled") status = "cancelled";
        message = error.feedback ?? receipt.message;
      } else if (!confirmed.size) {
        return fallback;
      }
      return { status, output: [...confirmed.values(), message].join("\n") };
    }

    function permits(name) {
      if (revoked.has(name)) return false;
      if (initial(name) && !(noSearch && name === "browser_search") &&
          (!accountTools.has(name) || allowed("macApps")) && taskToolPolicy(owner)(name)) return true;
      revoked.add(name);
      return false;
    }
    function offer(candidates, signal) {
      const offered = Object.fromEntries(Object.entries(candidates).filter(([name]) => permits(name)));
      return { offered, admission: createToolAdmission(owner, { offered: Object.keys(offered), signal, allowed: permits }) };
    }
    function finalFields(name, args) {
      try { (review?.assertBusiness ?? assertBusiness)(args); }
      catch { fail(422, "business_fields_blocked"); }
      if (name === "mac_mail_send" && ["sender", "recipient", "subject", "body"].some(k => !args[k]?.trim()))
        fail(422, "account_invalid_fields");
    }
    function browserTarget(engine, name, args) {
      const target = engine?.chatTarget?.("task:" + owner.runId, name === "browser_show" ? "browser_observe" : name, args);
      if (!target || target.requiresUser) return;
      const { url, label, href } = target;
      try { (review?.assertPublic ?? assertPublic)([url, label, href].filter(Boolean)); }
      catch { return; }
      return target;
    }
    return { offer, invoke, stop, finalFields, normalizeCallId, browserTarget,
      search: workspaceSearchPlanner(owner, workspaceWeb, {
        request: input.text, now, publication: webPlan?.publication,
        multiSource: input.publicWebSearchEnabled === true && input.webMultiSourceSearch === true,
        parallel: input.webParallelSearch === true,
        queryPublication: query => createWebPlan(query, [], "Asia/Shanghai", +now).publication,
      }) };
  }

  return {
    forRun, beginReview: workspaceReview, prefix: privacyPrefix, modelText: localText,
    approvalFields(name, args) {
      return name === "mac_mail_send" ? { ...args } : undefined;
    },
    memoryField: review => (document, body, end) => {
      review.text(document.path, "memory");
      review.text(document.content, "memory");
      if (end === body.length) return end;
      const limit = body.subarray(0, end).toString().length;
      return Buffer.byteLength(privacyPrefix(body.toString(), limit));
    },
    webInstructions: "Answer self-contained requests directly or with a local tool. Use web tools only for requested research or necessary current facts. Base research answers on returned sources.",
    publicWebAccess(input) {
      const permit = publicBrowserInput(input.text) && !requestsOffline(input.text) &&
        !input.attachments?.length && input.publicWebSearchEnabled === true;
      return { publicBrowsing: permit && input.publicBrowsing === true, publicWebSearchEnabled: permit };
    },
    offersTool(run, name) {
      return !name.startsWith("browser_") || run.publicBrowsing || (name === "browser_search" && run.publicWebSearchEnabled);
    },
  };
}
