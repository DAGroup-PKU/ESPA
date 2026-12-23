// SPDX-License-Identifier: MIT
// Native Bot roster: profiles, sections, ordering, avatars and lifecycle, stored in NativeHost/profiles.
import { createHash, randomUUID } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { crc32, inflateSync } from "node:zlib";

export function fail(status, code) {
  throw Object.assign(new Error(code), { status });
}
const hash = (value) => createHash("sha256").update(value).digest();
// Per-bot tool switches the ESPA app shows (same ids as v1, so saved "disabledBuiltinTools" keep their meaning).
export const availableTools = [
  { id: "datetime", name: "Mac 日期与时间", available: true },
  { id: "calculator", name: "计算器", available: true },
  { id: "computer_act", name: "操作工作台电脑", available: false, requires: "workbench" },
  { id: "browser_navigate", name: "打开工作台浏览器", available: false, requires: "workbench" },
  { id: "read_file", name: "读取工作台文件", available: false, requires: "workbench" },
  { id: "shell", name: "工作台终端", available: false, requires: "workbench" },
];
const toolIDs = availableTools.filter(tool => tool.available).map(tool => tool.id);
const profileKeys = ["name", "description", "instructions", "color", "avatarSet", "pinned", "enabledTools", "defaultModelId"];
export function linkedWorkbenchBotId(workspaceId, botId) {
  return "c" + createHash("sha256").update(`${workspaceId}\0${botId}`).digest("hex").slice(0, 24);
}

function profileOf(bot) {
  return {
    name: bot.name,
    description: bot.description ?? "",
    instructions: bot.instructions ?? "",
    color: bot.color ?? "#FF781C",
    avatarSet: bot.avatarSet === "rakazo" ? "rakazo" : "organic",
    pinned: Boolean(bot.pinned),
    enabledTools: toolIDs.filter((id) => !bot.disabledBuiltinTools?.includes(id)),
    ...(bot.defaultModelId ? { defaultModelId: bot.defaultModelId } : {}),
  };
}

function revisionOf(profile) {
  return createHash("sha256").update(JSON.stringify(profile)).digest("hex");
}

function rosterEntry(bot) {
  const { id, name, color, avatarSet, description, pinned, position, sectionId } = bot;
  return { id, name, color, avatarSet, description, pinned, position, sectionId, archived: Boolean(bot.archived),
    ...(bot.workbenchLinked === true ? { workbenchLinked: true } : {}),
    ...(bot.defaultModelId ? { defaultModelId: bot.defaultModelId } : {}),
    tools: availableTools.filter((tool) => !bot.disabledBuiltinTools?.includes(tool.id)) };
}

export function botProfileStore(directory) {
  const pathFor = (workspaceId) => join(directory, hash(workspaceId).toString("hex") + ".json");
  return {
    read(workspaceId) {
      try {
        const stored = JSON.parse(readFileSync(pathFor(workspaceId), "utf8"));
        if (stored.workspaceId === workspaceId) return stored;
        throw new Error("invalid_profile_scope");
      } catch (error) {
        if (error.code !== "ENOENT") throw error;
      }
      return { workspaceId, overrides: {}, created: [] };
    },
    write(value) {
      mkdirSync(directory, { recursive: true, mode: 0o700 });
      const path = pathFor(value.workspaceId);
      const temporary = path + "." + randomUUID() + ".tmp";
      try {
        writeFileSync(temporary, JSON.stringify(value), { mode: 0o600, flag: "wx" });
        renameSync(temporary, path);
      } finally {
        rmSync(temporary, { force: true });
      }
    },
  };
}

function applyProfile(bot, patch) {
  const { enabledTools, ...fields } = patch;
  return { ...bot, ...fields, ...(enabledTools === undefined ? {} : {
    disabledBuiltinTools: [...(bot.disabledBuiltinTools ?? []).filter((id) => !toolIDs.includes(id)),
      ...toolIDs.filter((id) => !enabledTools.includes(id))],
  }) };
}

function effectiveSections(workspace, local) {
  const hidden = new Set(local?.removedSections);
  return [...(workspace.sections ?? []), ...(local?.createdSections ?? [])]
    .filter((section) => !hidden.has(section.id))
    .map(({ id, name }) => ({ id, name: Object.hasOwn(local?.renamedSections ?? {}, id) ? local.renamedSections[id] : name }));
}

function linkedBackendBotId(workspaceId, bot) {
  if (!bot?.workbenchLinked || typeof bot.workbenchBotId !== "string" ||
      !/^[A-Za-z0-9_-]{1,256}$/.test(bot.workbenchBotId)) return undefined;
  if (bot.workbenchLinkKind === "existing" || bot.workbenchBotId === linkedWorkbenchBotId(workspaceId, bot.id)) {
    return bot.workbenchBotId;
  }
}

function workbenchCandidates(workspace, local, nativeBotId, bots) {
  const occupied = new Set(workspace.bots.map(({ id }) => id));
  for (const bot of local.created) {
    const backendId = linkedBackendBotId(workspace.workspaceId, bot);
    if (bot.id !== nativeBotId && backendId) occupied.add(backendId);
  }
  return bots.filter(({ id }) => !occupied.has(id));
}

function effectiveRoster(workspace, local, sections = effectiveSections(workspace, local)) {
  const linkedIds = new Set((local?.created ?? []).map((bot) => linkedBackendBotId(workspace.workspaceId, bot)));
  const originals = workspace.bots.filter((bot) => !linkedIds.has(bot.id))
    .map((bot) => ({ ...bot, workbenchLinked: workspace.imported === true }));
  if (!local) return originals;
  const known = new Set(sections.map(({ id }) => id));
  const assignments = local.sectionAssignments ?? {};
  const bots = [...originals.map((bot) => applyProfile(bot,
    Object.hasOwn(local.overrides, bot.id) ? local.overrides[bot.id] : {})), ...local.created]
    .map((bot) => {
      const sectionId = Object.hasOwn(assignments, bot.id) ? assignments[bot.id] : bot.sectionId;
      return { ...bot, sectionId: known.has(sectionId) ? sectionId : null, archived: local.archived?.includes(bot.id) ?? false };
    });
  if (!local.botOrder) return bots;
  const rank = new Map(local.botOrder.map((id, index) => [id, index]));
  return bots.sort((left, right) => (rank.get(left.id) ?? rank.size) - (rank.get(right.id) ?? rank.size));
}

function profileReceipt(bot) {
  const profile = profileOf(bot);
  return { bot: rosterEntry(bot), profile, revision: revisionOf(profile) };
}

const nativeBotID = /^native-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

function writeVerifiedProfileData(profiles, local) {
  profiles.write(local);
  const stored = profiles.read(local.workspaceId);
  if (JSON.stringify(stored) !== JSON.stringify(local)) fail(503, "bot_profile_unverified");
  return stored;
}

function manageSections(input, workspace, profiles) {
  if (!input || input.workspaceId !== workspace.workspaceId) fail(409, "workspace_changed");
  const { action, sectionId, botId, targetBotId, placement } = input;
  const local = profiles.read(workspace.workspaceId);
  const sections = effectiveSections(workspace, local);
  const current = sections.find(({ id }) => id === sectionId);
  const validID = (value) => typeof value === "string" && value.length > 0 && value.length <= 256;
  if (!["create", "rename", "remove", "move", "reorder"].includes(action) ||
      (sectionId == null ? !["move", "reorder"].includes(action) : !validID(sectionId))) fail(400, "invalid_bot_section");
  if (action !== "create" && sectionId != null && !current &&
      !(action === "remove" && local.removedSections?.includes(sectionId))) fail(404, "unknown_bot_section");
  const bots = effectiveRoster(workspace, local, sections);
  const bot = bots.find((item) => item.id === botId && !item.archived);
  if ((["move", "reorder"].includes(action) || botId !== undefined) && (!validID(botId) || !bot)) fail(404, "unknown_bot");
  if (action === "reorder") {
    if (sectionId != null || !validID(targetBotId) || targetBotId === botId || !["before", "after"].includes(placement))
      fail(400, "invalid_bot_order");
    const target = bots.find((item) => item.id === targetBotId && !item.archived);
    if (!target) fail(404, "unknown_bot");
    if (Boolean(bot.pinned) !== Boolean(target.pinned) || (!bot.pinned && bot.sectionId !== target.sectionId))
      fail(409, "bot_order_changed");
    const next = bots.map((item) => item.id).filter((id) => id !== botId);
    next.splice(next.indexOf(targetBotId) + (placement === "after" ? 1 : 0), 0, botId);
    local.botOrder = next;
  }
  if (action === "create" || action === "rename") {
    const name = typeof input.name === "string" ? input.name.trim() : "";
    if (!name || name.length > 60 || /[\u0000-\u001f]/.test(name)) fail(400, "invalid_bot_section");
    if (sections.some((section) => section.id !== sectionId && section.name.toLowerCase() === name.toLowerCase()))
      fail(409, "bot_section_name_conflict");
    if (action === "create") {
      if (!nativeBotID.test(sectionId) || local.removedSections?.includes(sectionId)) fail(400, "invalid_bot_section");
      if (current && (!local.createdSections?.some((section) => section.id === sectionId) || current.name !== name))
        fail(409, "bot_section_changed");
      if (!current) (local.createdSections ??= []).push({ id: sectionId, name });
    } else local.renamedSections = { ...local.renamedSections, [sectionId]: name };
  } else if (action === "remove" && current) {
    (local.removedSections ??= []).push(sectionId);
  }
  if (action === "move" || (action === "create" && bot)) {
    local.sectionAssignments = { ...local.sectionAssignments, [botId]: sectionId ?? null };
  }
  const stored = writeVerifiedProfileData(profiles, local);
  const updated = effectiveSections(workspace, stored);
  const ordered = effectiveRoster(workspace, stored, updated);
  return { workspaceId: workspace.workspaceId, sections: updated, order: ordered.map(({ id }) => id),
    assignments: Object.fromEntries(ordered.filter((bot) => bot.sectionId)
      .map((bot) => [bot.id, bot.sectionId])) };
}

function isNativeAvatarPNG(value) {
  const prefix = "data:image/png;base64,";
  if (!value.startsWith(prefix)) return false;
  const encoded = value.slice(prefix.length);
  const png = Buffer.from(encoded, "base64");
  if (png.toString("base64") !== encoded || png.length < 45 ||
      !png.subarray(0, 8).equals(Buffer.from("89504e470d0a1a0a", "hex")) ||
      png.readUInt32BE(8) !== 13 || png.toString("ascii", 12, 16) !== "IHDR") return false;
  const width = png.readUInt32BE(16);
  const height = png.readUInt32BE(20);
  const channels = png[25] === 6 ? 4 : png[25] === 2 ? 3 : 0;
  if (width !== height || width < 1 || width > 256 ||
      png[24] !== 8 || !channels || png[26] !== 0 || png[27] !== 0 || png[28] !== 0) return false;
  const idat = [];
  const ancillary = new Set();
  for (let offset = 8; offset + 12 <= png.length;) {
    const length = png.readUInt32BE(offset);
    const end = offset + 8 + length;
    if (end + 4 > png.length || crc32(png.subarray(offset + 4, end)) !== png.readUInt32BE(end)) return false;
    const type = png.toString("ascii", offset + 4, offset + 8);
    if (type !== "IDAT" && type !== "IEND") {
      if (ancillary.has(type) || idat.length) return false;
      ancillary.add(type);
    }
    if (type === "IDAT") idat.push(png.subarray(offset + 8, end));
    else if (type === "IEND") {
      if (length !== 0 || end + 4 !== png.length || !idat.length) return false;
      const stride = 1 + width * channels;
      try {
        const pixels = inflateSync(Buffer.concat(idat), { maxOutputLength: stride * height });
        return pixels.length === stride * height &&
          Array.from({ length: height }, (_, row) => pixels[row * stride]).every((filter) => filter <= 4);
      } catch {
        return false;
      }
    } else if (type !== "IHDR" && (type !== "sRGB" || length !== 1 || png[offset + 8] > 3)) return false;
    offset = end + 4;
  }
  return false;
}

function manageBot(input, workspace, profiles, pairedEditor, availableModels) {
  if (!input || input.workspaceId !== workspace.workspaceId) fail(409, "workspace_changed");
  const { action, botId, profile, revision, sourceBotId } = input;
  if (!["read", "create", "update", "duplicate", "archive", "restore"].includes(action) ||
      typeof botId !== "string" || !botId || botId.length > 256)
    fail(400, "invalid_bot_profile");
  const local = profiles.read(workspace.workspaceId);
  const bots = effectiveRoster(workspace, local);
  const existing = bots.find((bot) => bot.id === botId);
  const save = () => {
    const stored = writeVerifiedProfileData(profiles, local);
    const saved = effectiveRoster(workspace, stored).find(bot => bot.id === botId);
    if (!saved) fail(503, "bot_profile_unverified");
    return profileReceipt(saved);
  };
  if (pairedEditor && existing?.archived) fail(409, "bot_archived");
  if (action === "duplicate") {
    if (!nativeBotID.test(botId) || typeof sourceBotId !== "string" || !sourceBotId || sourceBotId.length > 256)
      fail(400, "invalid_bot_profile");
    if (existing) {
      if (!local.created.some((bot) => bot.id === botId && bot.duplicatedFrom === sourceBotId))
        fail(409, "bot_profile_changed");
      return profileReceipt(existing);
    }
    const source = bots.find((bot) => bot.id === sourceBotId && !bot.archived);
    if (!source) fail(404, "unknown_bot");
    const copy = applyProfile({ id: botId, duplicatedFrom: sourceBotId }, {
      ...profileOf(source), name: source.name.trim().slice(0, 75) + " copy", pinned: false,
    });
    local.created.push(copy);
    return save();
  }
  if (action !== "create" && !existing) fail(404, "unknown_bot");
  if (action === "archive" || action === "restore") {
    const archived = action === "archive";
    if (existing.archived !== archived) {
      const ids = new Set(local.archived);
      if (archived) ids.add(botId);
      else ids.delete(botId);
      local.archived = [...ids];
      return save();
    }
    return profileReceipt(existing);
  }
  if (action === "read") return profileReceipt(existing);
  const original = existing && profileOf(existing);
  const validText = (value, length) => typeof value === "string" && value.length <= length && !value.includes("\u0000");
  if (!profile || Object.keys(profile).some((key) => !profileKeys.includes(key)) ||
      !validText(profile.name, 80) || !profile.name.trim() || !validText(profile.description, 4000) ||
      !validText(profile.instructions, 20000) || !["organic", "rakazo"].includes(profile.avatarSet) ||
      typeof profile.pinned !== "boolean" || !Array.isArray(profile.enabledTools) ||
      profile.enabledTools.length > toolIDs.length || profile.enabledTools.some((id) => !toolIDs.includes(id)) ||
      (profile.defaultModelId !== undefined && !validText(profile.defaultModelId, 256)) ||
      !validText(profile.color, 200_000) ||
      (profile.color !== original?.color &&
       !/^#(?:[0-9a-f]{3}|[0-9a-f]{6})(?:::shape_[0-7])?$/i.test(profile.color) && !isNativeAvatarPNG(profile.color)))
    fail(400, "invalid_bot_profile");
  // Older editors omit the field. An empty string is an explicit reset to the workspace default.
  const defaultModelId = profile.defaultModelId ?? original?.defaultModelId;
  if (defaultModelId && defaultModelId !== original?.defaultModelId && !availableModels.has(defaultModelId))
    fail(409, "bot_default_model_unavailable");
  const proposed = {
    name: profile.name.trim(), description: profile.description, instructions: profile.instructions,
    color: profile.color, avatarSet: profile.avatarSet, pinned: profile.pinned,
    enabledTools: toolIDs.filter((id) => profile.enabledTools.includes(id)),
    ...(defaultModelId ? { defaultModelId } : {}),
  };
  const version = revisionOf(proposed);
  if (action === "create") {
    if (!nativeBotID.test(botId)) fail(400, "invalid_bot_profile");
    if (existing) {
      if (!local.created.some((bot) => bot.id === botId) || revisionOf(original) !== version) fail(409, "bot_profile_changed");
      return { bot: rosterEntry(existing), profile: original, revision: version };
    }
    local.created.push(applyProfile({ id: botId }, proposed));
  } else {
    if (revisionOf(original) === version) return { bot: rosterEntry(existing), profile: original, revision: version };
    if (revision !== revisionOf(original)) fail(409, "bot_profile_changed");
    const patch = Object.fromEntries(profileKeys.filter((key) =>
      JSON.stringify(original[key]) !== JSON.stringify(proposed[key])).map((key) => [key, proposed[key] ?? ""]));
    const index = local.created.findIndex((bot) => bot.id === botId);
    if (index >= 0) local.created[index] = applyProfile(existing, patch);
    else {
      const base = profileOf(workspace.bots.find((bot) => bot.id === botId));
      const merged = { ...(Object.hasOwn(local.overrides, botId) ? local.overrides[botId] : {}), ...patch };
      const override = Object.fromEntries(Object.entries(merged).filter(([key, value]) =>
        JSON.stringify(key === "defaultModelId" ? base[key] ?? "" : base[key]) !== JSON.stringify(value)));
      Object.defineProperty(local.overrides, botId, { value: override, enumerable: true, configurable: true });
    }
  }
  return save();
}

export { rosterEntry, effectiveSections, effectiveRoster, manageSections, manageBot };
