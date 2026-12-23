// SPDX-License-Identifier: MIT
import { randomUUID } from "node:crypto";
import { readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";

function fail(status, code) {
  throw Object.assign(new Error(code), { status });
}

export function createLocalRoutines({ Cron, imported }) {
  function read(directory) {
    try { return JSON.parse(readFileSync(join(directory, "routines.json"), "utf8")); }
    catch (error) {
      if (error.code !== "ENOENT") throw error;
      // Resume legacy schedules only when the owner explicitly selects the local model.
      return { routines: imported(directory).map((routine) => ({
        ...routine, active: false, nextRunAt: null, nativeLumiBound: false,
      })), history: {} };
    }
  }

  function save(directory, state) {
    const target = join(directory, "routines.json");
    const temp = target + "." + randomUUID();
    try {
      writeFileSync(temp, JSON.stringify(state), { mode: 0o600, flag: "wx" });
      renameSync(temp, target);
    } finally { rmSync(temp, { force: true }); }
  }

  function validate(routine, checkSchedule = true) {
    if (typeof routine.name !== "string" || !routine.name.trim() || routine.name.length > 80 ||
        typeof routine.prompt !== "string" || !routine.prompt.trim() || routine.prompt.length > 100_000 ||
        typeof routine.timezone !== "string" || routine.timezone.length > 100 ||
        typeof routine.active !== "boolean" || typeof routine.notify !== "boolean") fail(400, "invalid_workbench_request");
    if (!checkSchedule) return;
    if (!Array.isArray(routine.crons) || !routine.crons.length || routine.crons.length > 12 ||
        routine.crons.some((pattern) => typeof pattern !== "string" || pattern.length > 128 || pattern.trim() === "@once")) {
      fail(400, "native_routine_schedule_only");
    }
    try {
      new Intl.DateTimeFormat("en", { timeZone: routine.timezone });
      for (const pattern of routine.crons) new Cron(pattern, { timezone: routine.timezone, paused: true });
    } catch {
      fail(400, "native_routine_schedule_only");
    }
  }

  function next(routine, from = new Date()) {
    if (!routine.active) return null;
    const options = { timezone: routine.timezone, paused: true };
    const dates = routine.crons.map((pattern) => new Cron(pattern, options).nextRun(from)?.toISOString()).filter(Boolean);
    return dates.sort()[0] ?? null;
  }

  function wire(routine) {
    const { owner, ...value } = routine;
    return value;
  }

  function appendHistory(state, routine, attempt) {
    const list = state.history[routine.id] ?? [];
    if (!list.some(({ id }) => id === attempt.id)) {
      state.history[routine.id] = [attempt, ...list].slice(0, 200);
    }
  }

  function dispatch(directory, operation, input, models, owner, allowed, start, readRun) {
    const state = read(directory);
    if (operation === "routines.list") return state.routines.map(wire);
    const previous = state.routines.find(({ id }) => id === input.routineId);
    if (operation !== "routines.create" && !previous) fail(404, "workbench_not_found");
    if (operation === "routines.history") {
      const limit = Number.isSafeInteger(input.limit) ? Math.max(1, Math.min(30, input.limit)) : 20;
      const all = (state.history[previous.id] ?? []).map((run) => ({
        id: run.id, createdAt: run.createdAt,
        status: run.owner === owner ? readRun(run.id) ?? run.status : run.status,
      }));
      const offset = input.before ? all.findIndex((row) => row.id === input.before.id && row.createdAt === input.before.createdAt) + 1 : 0;
      const runs = all.slice(offset, offset + limit);
      const last = runs.at(-1);
      return { runs, nextCursor: last && all.length > offset + runs.length ? { id: last.id, createdAt: last.createdAt } : null };
    }
    if (operation === "routines.remove") {
      if (previous.owner && previous.owner !== owner && owner !== "local-mac") fail(403, "automation_permission_required");
      state.routines = state.routines.filter(({ id }) => id !== previous.id);
      delete state.history[previous.id];
      save(directory, state);
      return { ok: true };
    }
    if (previous?.owner && previous.owner !== owner && owner !== "local-mac") fail(403, "automation_permission_required");
    if (input.lumiModelId && !models.some(({ id }) => id === input.lumiModelId)) fail(409, "lumi_routine_unavailable");
    if (operation === "routines.testRun") {
      if (!allowed("workspace")) fail(403, "automation_permission_required");
      const modelId = input.lumiModelId ?? (previous.nativeLumiBound ? previous.modelId : null);
      if (!modelId) fail(409, "lumi_routine_unavailable");
      const receipt = start({ clientNonce: "routine_" + previous.id + "_" + input.clientNonce, modelId, text: previous.prompt });
      appendHistory(state, previous, { id: receipt.runId, owner, createdAt: new Date().toISOString(), status: "queued" });
      save(directory, state);
      return receipt;
    }
    const { routineId: _routineId, lumiModelId: _model, ...patch } = input;
    const routine = { ...previous, ...patch, id: previous?.id ?? randomUUID(), owner: previous?.owner ?? owner };
    if (input.lumiModelId) {
      routine.modelId = input.lumiModelId;
      routine.nativeLumiBound = true;
    }
    if (routine.active && (!routine.nativeLumiBound || !allowed("workspace"))) fail(403, "automation_permission_required");
    const pause = input.active === false && Object.keys(patch).length === 1;
    validate(routine, !pause);
    routine.nextRunAt = next(routine);
    routine.editable = true;
    state.routines = [...state.routines.filter(({ id }) => id !== routine.id), routine];
    save(directory, state);
    return wire(routine);
  }

  async function scheduled(directory, run, eligible = () => true) {
    const now = new Date();
    const isDue = routine => eligible(routine) && routine.active && routine.nextRunAt && Date.parse(routine.nextRunAt) <= now.getTime();
    const due = read(directory).routines.filter(isDue).map(({ id }) => id);
    if (!due.length) return;
    for (const id of due) {
      const state = read(directory);
      const routine = state.routines.find((item) => item.id === id && isDue(item));
      if (!routine) continue;
      const scheduledAt = routine.nextRunAt;
      routine.nextRunAt = next(routine, now);
      const claim = { ...routine };
      save(directory, state);
      let receipt;
      try {
        const current = () => read(directory).routines.some(item => item.id === claim.id &&
          item.active && eligible(item) && JSON.stringify(item) === JSON.stringify(claim));
        receipt = await run(claim, "schedule_" + routine.id + "_" + Date.parse(scheduledAt), current);
      } catch {
        // Persist failed model/permission selection for the exact scheduled attempt.
      }
      const latest = read(directory);
      if (!latest.routines.some(({ id }) => id === routine.id)) continue;
      appendHistory(latest, routine, { id: receipt?.runId ?? randomUUID(), owner: routine.owner, createdAt: scheduledAt,
        status: receipt ? "queued" : "failed" });
      save(directory, latest);
    }
  }

  function pause(directory, owner) {
    const state = read(directory);
    const pending = state.routines.filter(r => r.owner === owner && r.active);
    if (!pending.length) return;
    for (const routine of pending) {
      routine.active = false;
      routine.nextRunAt = null;
    }
    save(directory, state);
  }

  return { dispatch, scheduled, pause };
}
