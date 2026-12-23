// SPDX-License-Identifier: MIT

// OpenCode's tool callbacks share one active permission and browser context.
export function createTurnScheduler() {
  const pending = [];
  let busy = false;

  function dispatch() {
    if (busy || !pending.length) return;
    busy = true;
    const job = pending.shift();
    job.signal.removeEventListener("abort", job.cancel);
    Promise.resolve().then(() => {
      job.signal.throwIfAborted();
      return job.execute();
    }).then(job.resolve, job.reject).finally(() => {
      busy = false;
      dispatch();
    });
  }

  return ({ signal, onQueued }, execute) => new Promise((resolve, reject) => {
    signal.throwIfAborted();
    const job = { signal, execute, resolve, reject, cancel() {
      const index = pending.indexOf(job);
      if (index < 0) return;
      pending.splice(index, 1);
      reject(signal.reason);
    } };
    if (busy) onQueued?.(() => pending.indexOf(job) + 1);
    pending.push(job);
    signal.addEventListener("abort", job.cancel, { once: true });
    dispatch();
  });
}
