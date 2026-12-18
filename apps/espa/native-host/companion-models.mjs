// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { createHash } from "node:crypto";
import { isAbsolute, normalize } from "node:path";
import { boundedJson } from "./workbench.mjs";

const modelId = path => createHash("sha256").update(path).digest("hex");
const fail = (status, message) => { throw Object.assign(new Error(message), {status}); };

function loadState(state) {
  const model = state.config?.model;
  const attaching = state.job?.state === "ready" && state.manager?.transitioning;
  return {
    active: model?.path && (state.manager?.owned || state.manager?.transitioning) ? modelId(model.path) : null,
    name: model?.name ?? null, ready: state.manager?.ready === true, visionEnabled: state.config?.enable_vision === true,
    phase: state.job?.state, error: state.job?.error || (!attaching && state.manager?.attach_error) || null,
    conversion: state.kind === "convert" ? {
      target: state.config?.target, fraction: state.job?.fraction, verified: state.job?.verified === true,
    } : null,
  };
}

export function companionModels(base) {
  const previousSettings = new Map();
  let switching = false;
  async function call(route, body, session) {
    const res = await fetch(base + "/api/companion/models/" + route, {
      method: body ? "POST" : "GET", redirect: "error", signal: AbortSignal.timeout(body?.download === true ? 600000 : 120000),
      headers: body ? {"Content-Type":"application/json","X-Lumi-Session":session,Origin:base} : {},
      body: body ? JSON.stringify(body) : undefined,
    });
    const data = await boundedJson(res, (route === "bootstrap" ? 32 : 4) * 1024 * 1024);
    if (!res.ok) fail(res.status, typeof data.detail === "string" ? data.detail : "Companion 未能完成模型操作");
    return data;
  }
  const installed = boot => boot.models.filter(m => m.format === "ftw" && m.ready === true && m.chat_ready !== false && m.name && m.path);
  const sources = boot => boot.models.filter(m => ["gguf","safetensors"].includes(m.format) && m.name && m.path);
  function getSource(boot, id) {
    const source = sources(boot).find(m => modelId(m.path) === id);
    if (!source) fail(404,"所选原始权重已不在本机模型列表中");
    return source;
  }
  const pathKey = path => process.platform === "win32" ? normalize(path).toLowerCase() : normalize(path);
  async function unload(boot, active) {
    const config = boot.state.config;
    const settings = Object.fromEntries(
      ["precision","enable_vision"]
        .filter(key => config[key] != null).map(key => [key,config[key]]));
    const workspace = config.vision_workspace_gib;
    // Older PA plans recorded the automatic 0.5/4 GiB defaults without their provenance.
    const legacyCustom = config.vision_workspace_auto == null && ![0.5,4].includes(workspace);
    if (workspace != null && (config.vision_workspace_auto === false || legacyCustom))
      settings.vision_workspace_gib = workspace;
    if (config.context_auto !== true && config.context != null) settings.context = config.context;
    if (config.acceleration_auto === false || (config.acceleration_auto == null && config.allow_lossy_decode === true))
      settings.allow_lossy_decode = config.allow_lossy_decode;
    const budgets = config.budget_overrides ?? Object.fromEntries(
      ["ram","vram"].filter(tier => config[tier+"_gib"] > 0 && config[tier+"_gib"] < config[tier+"_max_gib"])
        .map(tier => [tier+"_gib",config[tier+"_gib"]]));
    if (!config.budget_overrides && config.memory_gib != null) settings.memory_gib = config.memory_gib;
    previousSettings.set(active,{...settings,...budgets});
    const stopped = await call("unload",{},boot.session);
    if (stopped.job?.state !== "idle" || stopped.process || stopped.busy) fail(409,"原模型尚未卸载完成");
  }
  return {
    async list() {
      const boot = await call("bootstrap");
      const ftws = installed(boot);
      const converted = new Set(ftws.filter(m => m.source_path).map(m => pathKey(m.source_path)));
      const models = ftws.map(m => ({id:modelId(m.path), name:m.name, path:m.path, quantFormat:m.quant_format,
        vision:m.supports_vision === true}));
      const groups = new Map();
      for (const [i, ftw] of ftws.entries()) {
        if (!ftw.source_path || !ftw.quant_format || !ftw.family) continue;
        const key = JSON.stringify([pathKey(ftw.source_path), ftw.family, ftw.quant_format]);
        if (!groups.has(key)) groups.set(key, []);
        groups.get(key).push(models[i]);
      }
      const paired = new Set();
      for (const group of groups.values()) {
        const visual = group.find(m => m.vision), text = group.find(m => !m.vision);
        if (group.length === 2 && visual && text) {
          visual.textVariant = text;
          paired.add(text);
        }
      }
      const checkpoints = new Set(boot.models.filter(m => m.path).map(m => pathKey(m.path)));
      return {...loadState(boot.state), scanning:boot.scanning === true, volumes:(boot.volumes || []).filter(v => !checkpoints.has(pathKey(v.path))),
        models:models.filter(m => !paired.has(m)),
        sources:sources(boot).map(m => ({
          id:modelId(m.path), name:m.name, path:m.path, format:m.format, family:m.family, quantFormat:m.quant_format,
          converted:converted.has(pathKey(m.path)),
        }))};
    },
    async state() { return loadState(await call("state")); },
    async tokenizerStatus({id, assetsPath}) {
      const boot = await call("bootstrap"), source = getSource(boot,id);
      return call("convert/tokenizer",{source:source.path,assets_path:assetsPath || source.path},boot.session);
    },
    async convert({id, expectedActive, target, assetsPath, tokenizerPath, mmprojPath, visionConfigPath, downloadTokenizer}) {
      if (switching) fail(409,"正在处理模型操作，请稍候");
      switching = true;
      try {
        const boot = await call("bootstrap");
        const source = getSource(boot,id);
        if (typeof target !== "string" || !isAbsolute(target)) fail(400,"请输入完整的 FTW 输出目录");
        const current = loadState(boot.state);
        if (current.active !== expectedActive || boot.state.busy || boot.state.manager?.transitioning)
          fail(409,"模型状态已变化，请重新打开模型选择器");
        if (!boot.session) fail(503,"Companion 模型管理尚未就绪");
        const body = {source:source.path,target};
        if (source.format === "gguf" && !tokenizerPath && !mmprojPath && !visionConfigPath) {
          if (assetsPath != null && (typeof assetsPath !== "string" || !isAbsolute(assetsPath)))
            fail(400,"请输入配套文件夹的完整路径");
          body.assets_path = assetsPath ?? source.path;
        }
        if (tokenizerPath) body.tokenizer_path = tokenizerPath;
        if (mmprojPath) body.mmproj_path = mmprojPath;
        if (visionConfigPath) body.vision_config_path = visionConfigPath;
        try {
          let plan;
          try {
            plan = await call("convert/plan",body,boot.session);
          } catch (error) {
            if (error.message !== "tokenizer_required" || downloadTokenizer !== true || !body.assets_path) throw error;
            const status = await call("convert/tokenizer",{source:source.path,assets_path:body.assets_path,download:true},boot.session);
            if (!status.supported || status.missing) throw error;
            const fresh = await call("state");
            if (loadState(fresh).active !== expectedActive || fresh.busy || fresh.manager?.transitioning)
              fail(409,"模型状态已变化，请重新打开模型选择器");
            plan = await call("convert/plan",body,boot.session);
          }
          if (!plan.enough_space) fail(409,"目标磁盘空间不足，请选择其他磁盘");
        } catch (error) {
          // The owned model can occupy the RAM needed for conversion. The convert route replans after unload.
          if (!current.active || error.message !== "ram_insufficient") throw error;
        }
        if (current.active) await unload(boot,current.active);
        return loadState(await call("convert",body,boot.session));
      } finally { switching = false; }
    },
    async select({id, expectedActive, enableVision}) {
      if (switching) fail(409,"正在切换模型，请稍候");
      switching = true;
      try {
        const boot = await call("bootstrap");
        const model = installed(boot).find(m => modelId(m.path) === id);
        if (!model) fail(404,"所选 FTW 已不在本机可用模型列表中");
        const state = boot.state;
        const current = loadState(state);
        if (enableVision !== undefined && typeof enableVision !== "boolean") fail(400,"无效的视觉开关");
        const vision = enableVision ?? (model.supports_vision === true);
        if (vision && !model.supports_vision) fail(400,"此 FTW 没有可加载的视觉权重");
        if (current.active === id && current.visionEnabled === vision && (state.manager?.transitioning || current.ready))
          return current;
        if (current.active !== expectedActive || state.busy || state.manager?.transitioning)
          fail(409,"模型状态已变化，请稍后重新选择");
        if (typeof boot.session !== "string" || !boot.session) fail(503,"Companion 模型管理尚未就绪");
        if (current.active) await unload(boot,current.active);
        const body = {model_path:model.path,sidecar_action:"source",...previousSettings.get(id)};
        if (model.supports_vision) body.enable_vision = vision;
        const plan = await call("plan",body,boot.session);
        if (plan.valid === false || plan.config?.valid === false) fail(409,"所选模型的资源计划无法执行，请在模型管理中调整配置");
        const started = await call("load",body,boot.session);
        if (started.status === "sidecar_required") fail(409,"该模型需要先在模型管理中准备权重");
        return loadState(started);
      } finally { switching = false; }
    },
  };
}
