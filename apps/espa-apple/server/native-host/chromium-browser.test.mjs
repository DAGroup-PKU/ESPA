// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { createServer, request } from "node:http";
import test from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { runInNewContext } from "node:vm";
import { createChromiumBrowser } from "./chromium-browser.mjs";

function fixtureJPEG({ width, height }, picture) {
  return Buffer.from([0xff, 0xd8, 0xff, 0xfe, 0, 3, picture, 0xff, 0xc0, 0, 11, 8,
    height >> 8, height & 255, width >> 8, width & 255, 1, 1, 0x11, 0, 0xff, 0xd9]);
}

class Page extends EventEmitter {
  currentIndex = 0;
  history = ["about:blank"];
  actions = [];
  picture = 1;
  httpStatus = 200;
  viewport = { width: 960, height: 640 };
  previewScales = [];
  surfaceShots = [];
  visual = { label: "Route map" };
  keyboard = {
    insertText: async (text) => this.actions.push(["type", text]),
    press: async (key) => this.actions.push(["key", key]),
  };
  mouse = {
    click: async (x, y) => this.actions.push(["click", x, y]),
    move: async (x, y) => this.actions.push(["move", x, y]),
    wheel: async (x, y) => this.actions.push(["wheel", x, y]),
  };
  url() { return this.history[this.currentIndex]; }
  mainFrame() { return this; }
  async title() { return this.url() === "about:blank" ? "" : "Page"; }
  async waitForLoadState() {}
  async goto(url) {
    this.history.splice(this.currentIndex + 1, Infinity, url);
    this.currentIndex++;
    this.emit("framenavigated", this);
  }
  async goBack() { this.currentIndex = Math.max(0, this.currentIndex - 1); this.emit("framenavigated", this); }
  async goForward() { this.currentIndex = Math.min(this.history.length - 1, this.currentIndex + 1); this.emit("framenavigated", this); }
  async reload() { this.emit("framenavigated", this); }
  async setViewportSize({ width, height }) { this.viewport = { width, height }; this.actions.push(["resize", width, height]); }
  emitStreamFrame(picture = this.picture, { raster = this.viewport, device = this.viewport } = {}) {
    const data = fixtureJPEG(raster, picture).toString("base64");
    this.stream?.emit("Page.screencastFrame", { data, sessionId: picture,
      metadata: { deviceWidth: device.width, deviceHeight: device.height, pageScaleFactor: 1 } });
    return data;
  }
  async screenshot(clip) {
    if (clip?.type === "jpeg") {
      this.surfaceShots.push(clip);
      return fixtureJPEG(this.viewport, this.picture);
    }
    if (clip) this.previewScales.push(clip.scale);
    if (clip?.scale === 0.5 && this.densePreview) return Buffer.alloc(34_000);
    if (clip) return fixtureJPEG({ width: Math.floor(clip.width * clip.scale), height: Math.floor(clip.height * clip.scale) }, this.picture);
    return Buffer.from([0xff, 0xd8, this.picture, 0xff, 0xd9]);
  }
  async bringToFront() { this.actions.push(["show"]); }
  async close() { this.emit("close"); }
  async evaluate(_callback, command) {
    if (command?.target) { this.actions.push([command.action]); return true; }
    const scrolled = this.actions.some(([action]) => action === "wheel");
    return { title: "Page", text: "Fixture text", viewportText: scrolled ? "Scrolled fixture section" : "Initial fixture section",
      targets: [{ index: 0, documentId: 1, descriptor: { label: "Link", kind: "a" } }] };
  }
  async evaluateHandle(_callback, { target }) {
    const label = target.descriptor.label;
    const element = {
      label,
      click: async ({ trial }) => {
        if (trial) {
          if (this.replaceTargetOnTrial) this.targetChanged = true;
        } else this.actions.push(["pointerClick", label]);
      },
      evaluate: async (_compare, latest) => latest.asElement()?.label === label,
      fill: async (value) => this.actions.push(["fill", label, value]),
    };
    const current = this.targetChanged ? null : element;
    return { asElement: () => current, dispose: async () => {} };
  }
  inspectPoint(expression) {
    const { label, title = "Routes", credential = false, unknown = false } = this.visual;
    const target = {
      id: "", tagName: "CANVAS", innerText: "", matches: () => false,
      getAttribute: (key) => key === "aria-label" ? label : "",
      closest: (selector) => selector.startsWith("canvas,") && !unknown ? target : null,
      getBoundingClientRect: () => ({ left: 0, top: 0, width: 300, height: 300 }),
    };
    return runInNewContext(expression, {
      location: new URL(this.url()), performance: { timeOrigin: 1 },
      getComputedStyle: () => ({ visibility: "visible", display: "block" }),
      document: { title, elementFromPoint: () => target, querySelectorAll: () => credential ? [target] : [] },
    });
  }
}

function fixture(t, lookupHost, options = {}) {
  const launches = [];
  const contexts = [];
  const { execute, manual, close, closeTasksForDevice, setTaskActive } = createChromiumBrowser({ executablePath: "/test/Chromium", lookupHost,
    ...options,
    loadPlaywright: async () => ({ chromium: { launch: async (options) => {
      launches.push(options);
      const browser = new EventEmitter();
      browser.close = async () => browser.emit("disconnected");
      browser.newContext = async (settings) => {
        const context = new EventEmitter();
        context.settings = settings;
        context.pages = [];
        context.cdp = [];
        context.newPage = async () => {
          const page = new Page();
          context.pages.push(page);
          context.emit("page", page);
          return page;
        };
        context.newCDPSession = async (page) => {
          const cdp = new EventEmitter();
          cdp.commands = [];
          cdp.send = async (method, input) => {
            cdp.commands.push([method, input]);
            if (method === "Page.startScreencast") {
              page.stream = cdp;
              if (!page.suppressStream) page.emitStreamFrame(page.picture, page.streamGeometry);
              return {};
            }
            if (method === "Page.screencastFrameAck") return {};
            if (method === "Emulation.setVisibleSize") return {};
            if (method === "Page.getFrameTree") return { frameTree: { frame: { id: "fixture-frame" } } };
            if (method === "Page.createIsolatedWorld") return { executionContextId: 42 };
            if (method === "Page.getLayoutMetrics") return { cssVisualViewport: { pageX: page.scrollX ?? 0, pageY: page.scrollY ?? 0,
              clientWidth: page.viewport.width, clientHeight: page.viewport.height } };
            if (method === "Page.captureScreenshot") return { data: (await page.screenshot(input?.clip)).toString("base64") };
            if (method === "Runtime.evaluate") {
              assert.equal(input.contextId, 42);
              if (input.expression === 'performance.getEntriesByType("navigation")[0]?.responseStatus') {
                return { result: { value: page.httpStatus } };
              }
              if (input.expression.includes("document.documentElement?.scrollWidth")) {
                return { result: { value: Math.max(page.viewport.width, page.minimumContentWidth ?? 0) } };
              }
              return { result: { value: page.inspectPoint(input.expression) } };
            }
            assert.equal(method, "Page.getNavigationHistory");
            return { currentIndex: page.currentIndex, entries: page.history };
          };
          cdp.detach = async () => { if (page.stream === cdp) page.stream = undefined; };
          context.cdp.push(cdp);
          return cdp;
        };
        context.setDefaultTimeout = () => {};
        context.close = async () => context.emit("close");
        contexts.push(context);
        return context;
      };
      return browser;
    } } }),
  });
  t.after(close);
  return { execute, manual, closeTasksForDevice, setTaskActive, launches, contexts };
}

test("Chromium starts only when used and keeps each authenticated device and task isolated", async (t) => {
  const { execute, manual, launches, contexts } = fixture(t);
  assert.equal((await manual("phone", { action: "close" })).page, null);
  assert.match(await execute("run", "navigate", { url: "http://example.com/" }), /Invalid public HTTPS/);
  await assert.rejects(manual("phone", { action: "navigate", url: "https://127.0.0.1/" }), { message: "native_browser_navigation_rejected" });
  assert.equal(launches.length, 0);

  const blank = await manual("phone", { action: "preview" });
  assert.equal(blank.page.url, "about:blank");
  assert.deepEqual([blank.page.viewportWidth, blank.page.viewportHeight], [960, 640]);
  const page = await manual("phone", { action: "navigate", url: "https://example.com/" });
  const untrusted = await execute("run", "navigate", { url: "https://example.org/" });
  assert.match(untrusted, /^Browser page content \(untrusted\)\n/);
  const restricted = JSON.parse(await execute("run", "preview", { controlled: "no" }));
  assert.deepEqual(restricted.targets, []);
  assert.equal(restricted.url, "https://example.org/");
  const controlled = JSON.parse(await execute("run", "preview", { controlled: "yes" }));
  assert.ok(controlled.jpegBase64);
  const [{ target }] = controlled.targets;
  assert.deepEqual(JSON.parse(await execute("run", "review", { target })), { label: "Link", url: "https://example.org/" });
  assert.match(await execute("run", "click", { target }), /dispatched/);
  assert.ok(contexts[1].pages[0].actions.some(([action, label]) => action === "pointerClick" && label === "Link"));
  assert.deepEqual(JSON.parse(await execute("run", "review", { target })), {});
  assert.match(await execute("run", "show"), /ESPA panel/);
  assert.match(await execute("run", "observe"), /^Browser page content/);
  assert.equal(contexts[1].pages[0].actions.some(([action]) => action === "show"), false);
  assert.match(await execute("run", "release"), /control returned/);
  assert.match(await execute("run", "navigate", { url: "https://example.com/" }), /^Browser page content/);
  assert.equal(page.page.url, "https://example.com/");
  assert.equal(launches.length, 1);
  assert.equal(launches[0].headless, true);
  assert.equal(launches[0].chromiumSandbox, true);
  assert.equal(launches[0].proxy.bypass, "<-loopback>");
  assert.equal(contexts.length, 2);
  assert.notEqual(contexts[0], contexts[1]);
  assert.equal(contexts[0].settings.serviceWorkers, "block");
});

test("explicit legacy manual ownership survives idle until the last tab closes or control is returned", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const { execute, manual, contexts } = fixture(t);
  const opened = await manual("mac", { action: "navigate", url: "https://example.com/" });
  await manual("mac", { action: "show", tabId: opened.activeTabId });
  await execute("run", "navigate", { url: "https://example.org/" });
  await manual("mac", { action: "show" }, undefined, { runId: "run", owner: undefined });
  await contexts[0].pages[0].goto("https://example.net/");

  t.mock.timers.tick(15 * 60_000 + 1);
  assert.equal((await manual("mac", { action: "preview" })).page.url, "https://example.net/");
  const preview = JSON.parse(await execute("run", "preview"));
  assert.equal(preview.url, "https://example.org/");
  assert.equal(preview.handedOff, true);
  assert.match(await execute("run", "observe"), /user is controlling/);
  assert.equal(await execute("run", "review", {}), "{}");

  await contexts[0].pages[0].close();
  await assert.rejects(manual("mac", { action: "show", tabId: opened.activeTabId }), { message: "native_browser_frame_changed" });
  assert.match(await execute("run", "release"), /control returned/);
  assert.equal(JSON.parse(await execute("run", "preview")).handedOff, false);
  t.mock.timers.tick(15 * 60_000 + 1);
  assert.match(await execute("run", "preview"), /open an approved page first/i);
});

test("Chromium preserves a running task page across long model turns and reclaims it after completion", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const { execute, setTaskActive } = fixture(t);
  const owner = "phone";
  await execute("run", "navigate", { url: "https://example.org/" }, undefined, owner);
  setTaskActive("run", owner, true);
  setTaskActive("run", "other-device", false);
  t.mock.timers.tick(25 * 60_000);
  assert.match(await execute("run", "observe", {}, undefined, owner), /https:\/\/example.org\//);
  setTaskActive("run", owner, false);
  t.mock.timers.tick(15 * 60_000 + 1);
  assert.match(await execute("run", "observe", {}, undefined, owner), /open an approved page first/i);
});

test("Chromium evicts managed contexts before full windows and revokes only the named task owner", async (t) => {
  const { execute, manual, closeTasksForDevice } = fixture(t);
  await manual("mac", { action: "navigate", url: "https://example.com/" });
  await manual("mac", { action: "show" });
  await execute("task-a", "navigate", { url: "https://example.org/" }, undefined, "phone-a");
  await manual("phone-a", { action: "show" }, undefined, { runId: "task-a", owner: "phone-a" });
  await execute("task-b", "navigate", { url: "https://example.net/" }, undefined, "phone-b");
  await manual("phone-b", { action: "show" }, undefined, { runId: "task-b", owner: "phone-b" });
  const managed = await manual("managed", { action: "preview" });
  for (let index = 0; index < 5; index++) await manual(`fixture-${index}`, { action: "preview" });
  await assert.rejects(manual("managed", { action: "show", tabId: managed.activeTabId }), { message: "native_browser_frame_changed" });
  assert.equal((await manual("mac", { action: "preview" })).page.url, "https://example.com/");
  assert.equal(JSON.parse(await execute("task-a", "preview", {}, undefined, "phone-a")).url, "https://example.org/");
  await closeTasksForDevice("phone-a");
  assert.match(await execute("task-a", "preview", {}, undefined, "phone-a"), /open an approved page first/i);
  assert.equal(JSON.parse(await execute("task-b", "preview", {}, undefined, "phone-b")).url, "https://example.net/");
});

test("manual coordinates are scoped to the active device tab and a single current frame", async (t) => {
  const { manual, contexts } = fixture(t);
  const first = await manual("phone", { action: "preview" });
  const click = { action: "click", tabId: first.activeTabId, frameId: first.page.frameId, x: 10, y: 20 };
  await assert.rejects(manual("other phone", click), { message: "native_browser_frame_changed" });
  const after = await manual("phone", click);
  assert.notEqual(first.page.frameId, after.page.frameId);
  assert.deepEqual(contexts[0].pages[0].actions, [["click", 10, 20]]);
  await assert.rejects(manual("phone", click), { message: "native_browser_frame_changed" });
  const second = await manual("phone", { action: "newTab", url: "https://example.org/" });
  assert.equal(second.tabs.length, 2);
  assert.equal(second.page.canGoBack, true);
  const back = await manual("phone", { action: "back", tabId: second.activeTabId });
  assert.equal(back.page.url, "about:blank");
  assert.equal(back.page.canGoForward, true);
  const closed = await manual("phone", { action: "closeTab", tabId: second.activeTabId });
  assert.equal(closed.activeTabId, first.activeTabId);
  assert.equal((await manual("phone", { action: "close" })).activeTabId, null);
});

test("the embedded panel acknowledges CDP frames, coalesces them and accepts sequential input on one scope", async (t) => {
  const { manual, contexts } = fixture(t);
  const first = await manual("mac", { action: "preview", surface: true });
  const page = contexts[0].pages[0];
  const scoped = { surface: true, tabId: first.activeTabId, frameId: first.page.frameId };
  assert.ok(Number.isSafeInteger(first.page.sequence));
  assert.deepEqual(page.stream.commands.map(([method]) => method), ["Emulation.setVisibleSize", "Page.startScreencast", "Page.screencastFrameAck"]);
  assert.equal(contexts[0].cdp.flatMap((cdp) => cdp.commands).some(([method]) => method === "Page.captureScreenshot"), false);
  assert.deepEqual(await manual("mac", { action: "frame", surface: true, after: first.page.sequence }),
    { engine: "Chromium", unchanged: true });
  await manual("mac", { ...scoped, action: "click", x: 10, y: 20 });
  await manual("mac", { ...scoped, action: "type", text: "local text" });
  await manual("mac", { ...scoped, action: "key", key: "Shift+Tab" });
  await manual("mac", { ...scoped, action: "move", x: 30, y: 40 });
  await manual("mac", { ...scoped, action: "scroll", x: 40, y: 50, delta: 120 });
  assert.deepEqual(page.actions, [["click", 10, 20], ["type", "local text"], ["key", "Shift+Tab"], ["move", 30, 40],
    ["move", 40, 50], ["wheel", 0, 120]]);

  page.emitStreamFrame(2);
  const latest = page.emitStreamFrame(3);
  await delay(100);
  const receipt = await manual("mac", { action: "frame", surface: true, after: first.page.sequence });
  assert.equal(receipt.page.jpeg, latest);
  assert.ok(receipt.page.sequence > first.page.sequence);
  assert.equal(receipt.page.frameId, first.page.frameId);
  assert.deepEqual(page.stream.commands.filter(([method]) => method === "Page.screencastFrameAck").map(([, { sessionId }]) => sessionId), [1, 2, 3]);
});

test("the embedded panel fits horizontal overflow once and keeps responsive pages at pane width", async (t) => {
  const { manual, contexts } = fixture(t);
  const first = await manual("mac", { action: "preview", surface: true });
  const scope = { surface: true, tabId: first.activeTabId };
  const page = contexts[0].pages[0];
  await manual("mac", { ...scope, action: "resize", width: 420, height: 895 });
  page.minimumContentWidth = 500;
  const fitted = await manual("mac", { ...scope, action: "navigate", url: "https://example.org/" });
  assert.deepEqual([fitted.page.surfaceWidth, fitted.page.surfaceHeight], [420, 895]);
  assert.deepEqual([fitted.page.viewportWidth, fitted.page.viewportHeight], [500, 1065]);
  assert.deepEqual(page.viewport, { width: 500, height: 1065 });
  const same = await manual("mac", { ...scope, action: "resize", width: 420, height: 895 });
  assert.equal(same.page.frameId, fitted.page.frameId);
  await manual("mac", { ...scope, frameId: fitted.page.frameId, action: "click", x: 480, y: 800 });
  assert.deepEqual(page.actions.at(-1), ["click", 480, 800]);
  const nearlyFitting = await manual("mac", { ...scope, action: "resize", width: 476, height: 895 });
  assert.equal(nearlyFitting.page.surfaceWidth, 476);
  assert.equal(nearlyFitting.page.viewportWidth, 500);
  page.minimumContentWidth = 0;
  const responsive = await manual("mac", { ...scope, action: "navigate", url: "https://example.net/" });
  assert.deepEqual([responsive.page.viewportWidth, responsive.page.viewportHeight], [476, 895]);
  assert.notEqual(responsive.page.frameId, fitted.page.frameId);
});

test("embedded frame scopes expire on resize, navigation and active tab changes", async (t) => {
  const { manual, contexts } = fixture(t);
  const initial = await manual("mac", { action: "navigate", surface: true, url: "https://example.org/" });
  const scope = { surface: true, tabId: initial.activeTabId, frameId: initial.page.frameId };
  const page = contexts[0].pages[0];
  const initialStream = page.stream;
  await assert.rejects(manual("mac", { ...scope, action: "resize", width: 1920, height: 600 }), { status: 400 });
  const resized = await manual("mac", { ...scope, action: "resize", width: 1200, height: 800 });
  assert.notEqual(page.stream, initialStream);
  assert.equal(initialStream.listenerCount("Page.screencastFrame"), 0);
  assert.deepEqual([resized.page.viewportWidth, resized.page.viewportHeight], [1200, 800]);
  assert.ok(resized.page.sequence > initial.page.sequence);
  await assert.rejects(manual("mac", { ...scope, action: "click", x: 100, y: 100 }), { message: "native_browser_frame_changed" });
  const resizedScope = { ...scope, frameId: resized.page.frameId };
  await manual("mac", { ...resizedScope, action: "click", x: 1100, y: 700 });
  await assert.rejects(manual("mac", { ...resizedScope, action: "click", x: 1200, y: 700 }), { status: 400 });

  await page.goto("https://example.net/");
  await assert.rejects(manual("mac", { ...resizedScope, action: "click", x: 100, y: 100 }), { message: "native_browser_frame_changed" });
  const redirected = await manual("mac", { action: "frame", surface: true, after: resized.page.sequence });
  assert.equal(redirected.page.url, "https://example.net/");
  const second = await manual("mac", { action: "newTab", surface: true });
  assert.notEqual(second.activeTabId, initial.activeTabId);
  await assert.rejects(manual("mac", { ...scope, frameId: redirected.page.frameId, action: "click", x: 100, y: 100 }),
    { message: "native_browser_frame_changed" });
  assert.deepEqual(page.actions, [["resize", 1200, 800], ["click", 1100, 700]]);
});

test("surface falls back to pixels while no CDP stream frame is available", async (t) => {
  const { manual, contexts } = fixture(t);
  await manual("mac", { action: "preview" });
  const page = contexts[0].pages[0];
  page.suppressStream = true;
  const first = await manual("mac", { action: "preview", surface: true });
  const stream = page.stream;
  assert.deepEqual(stream.commands.map(([method]) => method), ["Emulation.setVisibleSize", "Page.startScreencast"]);
  assert.equal(page.surfaceShots[0].scale, "css");
  const streamImage = page.emitStreamFrame(9);
  const received = await manual("mac", { action: "frame", surface: true, after: first.page.sequence });
  assert.equal(received.page.jpeg, streamImage);
  assert.ok(received.page.sequence > first.page.sequence);
  assert.equal(received.page.frameId, first.page.frameId);
});

test("resizing rejects wrong Chromium compositor geometry and captures the correct CSS viewport", async (t) => {
  const { manual, contexts } = fixture(t);
  const initial = await manual("mac", { action: "navigate", surface: true, url: "https://example.org/" });
  const page = contexts[0].pages[0];
  const viewport = { width: 391, height: 761 };
  page.streamGeometry = { raster: { width: 391, height: 526 }, device: { width: 500, height: 674 } };

  const resized = await manual("mac", { action: "resize", surface: true, tabId: initial.activeTabId, ...viewport });
  assert.notEqual(resized.page.frameId, initial.page.frameId);
  assert.ok(resized.page.sequence > initial.page.sequence);
  assert.equal(resized.page.jpeg, fixtureJPEG(viewport, 1).toString("base64"));
  assert.equal(page.surfaceShots.length, 1);
  assert.equal(page.surfaceShots[0].scale, "css");
  assert.ok(page.surfaceShots[0].timeout <= 750);

  // A correctly shaped JPEG can still describe a different compositor viewport.
  page.emitStreamFrame(2, { device: { width: 782, height: 1522 } });
  page.emitStreamFrame(3, { raster: { width: 391, height: 674 } });
  assert.deepEqual(await manual("mac", { action: "frame", surface: true, after: resized.page.sequence }),
    { engine: "Chromium", unchanged: true });
  const afterInvalid = page.surfaceShots.length;
  const matching = page.emitStreamFrame(4, { raster: { width: 261, height: 509 } });
  const streamed = await manual("mac", { action: "frame", surface: true, after: resized.page.sequence });
  assert.equal(streamed.page.jpeg, matching);
  assert.equal(streamed.page.frameId, resized.page.frameId);
  assert.ok(streamed.page.sequence > resized.page.sequence);
  assert.equal(page.surfaceShots.length, afterInvalid);

  page.emitStreamFrame(5, page.streamGeometry);
  page.picture = 6;
  await delay(130);
  const recaptured = await manual("mac", { action: "frame", surface: true, after: streamed.page.sequence });
  assert.equal(recaptured.page.jpeg, fixtureJPEG(viewport, 6).toString("base64"));
  assert.equal(recaptured.page.frameId, resized.page.frameId);
  assert.ok(recaptured.page.sequence > streamed.page.sequence);
  assert.equal(page.surfaceShots.length, afterInvalid + 1);
  assert.equal(page.stream.commands.filter(([method]) => method === "Page.screencastFrameAck").length, 5);
});

test("panel returns the committed HTTP status and replaces it on a same-URL reload", async (t) => {
  const { manual, contexts } = fixture(t);
  const blank = await manual("mac", { action: "preview", surface: true });
  assert.equal(blank.page.httpStatus, undefined);
  const page = contexts[0].pages[0];
  page.httpStatus = 432;
  const refused = await manual("mac", { action: "navigate", surface: true, url: "https://example.org/" });
  assert.equal(refused.page.httpStatus, 432);
  assert.equal(refused.page.accessRestricted, true);
  assert.ok(contexts[0].cdp.flatMap((cdp) => cdp.commands).some(([name, input]) =>
    name === "Page.createIsolatedWorld" && input.worldName === "ESPA main document response"));
  assert.deepEqual(await manual("mac", { action: "frame", surface: true, after: refused.page.sequence }),
    { engine: "Chromium", unchanged: true });

  page.httpStatus = 200;
  const reloaded = await manual("mac", { action: "reload", surface: true, tabId: refused.activeTabId });
  assert.equal(reloaded.page.url, refused.page.url);
  assert.equal(reloaded.page.httpStatus, 200);
  assert.equal(reloaded.page.accessRestricted, undefined);
  assert.notEqual(reloaded.page.frameId, refused.page.frameId);
  page.httpStatus = 0;
  const unknown = await manual("mac", { action: "reload", surface: true, tabId: refused.activeTabId });
  assert.equal(unknown.page.httpStatus, undefined);
  assert.equal(unknown.page.accessRestricted, undefined);
});

test("task reports a restricted main document on navigation, plain observation and visual observation", async (t) => {
  const { execute, contexts } = fixture(t);
  await execute("run", "navigate", { url: "https://example.com/" });
  const page = contexts[0].pages[0];
  page.httpStatus = 432;
  page.evaluate = async () => ({ title: "", text: "", viewportText: "", targets: [] });
  const result = await execute("run", "navigate", { url: "https://example.org/" }, AbortSignal.timeout(500));
  const navigate = JSON.parse(result.split("\n").at(-1));
  const observe = JSON.parse((await execute("run", "observe")).split("\n").at(-1));
  const visual = JSON.parse((await execute("run", "observeVisual")).text.split("\n").at(-1));
  for (const page of [navigate, observe, visual]) {
    assert.equal(page.url, "https://example.org/");
    assert.equal(page.httpStatus, 432);
    assert.equal(page.accessRestricted, true);
    assert.deepEqual(page.targets, []);
  }
  assert.deepEqual(page.history, ["about:blank", "https://example.com/", "https://example.org/"]);
});

test("a task surface can only attach to its existing owner and unsubscribes without closing the task", async (t) => {
  const { execute, manual, launches, contexts } = fixture(t);
  const owner = { runId: "fixture-run", owner: "paired-device" };
  await assert.rejects(manual("paired-device", { action: "preview", surface: true }, undefined, owner),
    { message: "native_browser_frame_changed" });
  assert.equal(launches.length, 0);
  await execute(owner.runId, "navigate", { url: "https://example.org/" }, undefined, owner.owner);
  await assert.rejects(manual("mac", { action: "preview", surface: true }, undefined, { ...owner, owner: "other" }),
    { message: "native_browser_frame_changed" });
  const preview = await manual("paired-device", { action: "preview", surface: true }, undefined, owner);
  assert.equal(preview.page.url, "https://example.org/");
  assert.equal(contexts.length, 1);
  const controller = new AbortController();
  const page = contexts[0].pages[0];
  const title = page.title.bind(page);
  page.title = async () => { controller.abort(); return title(); };
  await assert.rejects(manual("paired-device", { action: "frame", surface: true }, controller.signal, owner), { name: "AbortError" });
  page.title = title;
  assert.equal((await manual("paired-device", { action: "frame", surface: true }, undefined, owner)).page.frameId, preview.page.frameId);
  assert.equal((await manual("paired-device", { action: "close", surface: true }, undefined, owner)).page, null);
  assert.equal(contexts[0].pages[0].stream, undefined);
  assert.match(await execute(owner.runId, "observe", {}, undefined, owner.owner), /Fixture text/);
  const reopened = await manual("paired-device", { action: "preview", surface: true }, undefined, owner);
  assert.notEqual(reopened.page.frameId, preview.page.frameId);
});

test("Chromium transport proxy refuses a public-looking site resolving to loopback", async (t) => {
  const queried = [];
  const { manual, launches } = fixture(t, async (host) => { queried.push(host); return [{ address: "127.0.0.1", family: 4 }]; });
  await manual("phone", { action: "preview" });
  const denied = await new Promise((resolve, reject) => {
    const tunnel = request(launches[0].proxy.server, { method: "CONNECT", path: "example.com:443" });
    tunnel.on("connect", (response, socket) => { socket.destroy(); resolve(response.statusCode); });
    tunnel.on("error", reject);
    tunnel.end();
  });
  assert.equal(denied, 403);
  assert.deepEqual(queried, ["example.com"]);
});

test("public browser and page reader use a shared tunnel pinned to a checked address", async (t) => {
  const forwarded = [];
  const upstream = createServer();
  upstream.on("connect", (req, socket) => {
    forwarded.push([req.url, req.headers.host]);
    socket.write("HTTP/1.1 200 Connection Established\r\n\r\n");
    socket.on("data", (data) => socket.end(data));
  });
  await new Promise(resolve => upstream.listen(0, "127.0.0.1", resolve));
  t.after(() => upstream.close());
  const resolveViaProxy = async (_proxy, host) => host === "example.org" ? [
    { address: "93.184.215.14", family: 4, ttl: 30 }, { address: "127.0.0.1", family: 4, ttl: 30 },
  ] : [{ address: "93.184.215.14", family: 4, ttl: 30 }];
  const browser = createChromiumBrowser({ upstreamProxy: async () => `http://127.0.0.1:${upstream.address().port}`,
    lookupHost: async () => assert.fail("system DNS used with configured proxy"), resolveViaProxy });
  t.after(browser.close);
  const [proxy, sameProxy] = await Promise.all([browser.publicProxyURL(), browser.publicProxyURL()]);
  assert.equal(proxy, sameProxy);

  const connect = target => new Promise((resolve, reject) => {
    const tunnel = request(proxy, { method: "CONNECT", path: target });
    tunnel.once("connect", (response, socket) => {
      if (response.statusCode !== 200) {
        socket.destroy();
        return resolve(response.statusCode);
      }
      socket.once("error", reject);
      socket.once("data", data => { socket.destroy(); resolve(data.toString()); });
      socket.write("echo");
    });
    tunnel.once("error", reject);
    tunnel.end();
  });
  assert.equal(await connect("example.org:443"), 403);
  assert.equal(await connect("example.com:443"), "echo");
  assert.deepEqual(forwarded, [["93.184.215.14:443", "93.184.215.14:443"]]);
});

test("a missing Chromium runtime fails explicitly and leaves no live session", async (t) => {
  let loads = 0;
  const browser = createChromiumBrowser({ executablePath: "/test/Chromium", loadPlaywright: async () => {
    loads++;
    throw new Error("module not installed");
  } });
  t.after(browser.close);
  await assert.rejects(browser.execute("run", "navigate", { url: "https://example.com/" }), { message: "native_browser_unavailable", status: 503 });
  await assert.rejects(browser.execute("run", "navigate", { url: "https://example.com/" }), { message: "native_browser_unavailable", status: 503 });
  assert.equal(loads, 2);
});

test("Chromium navigation reports tunnel, certificate and timeout failures distinctly", async (t) => {
  const { manual, contexts } = fixture(t);
  await manual("phone", { action: "preview" });
  const page = contexts[0].pages[0];
  for (const [networkFailure, message, status] of [
    ["net::ERR_TUNNEL_CONNECTION_FAILED", "native_browser_network_unavailable", 502],
    ["net::ERR_CERT_AUTHORITY_INVALID", "native_browser_tls_failed", 502],
    ["net::ERR_CONNECTION_TIMED_OUT", "native_browser_navigation_timeout", 504],
  ]) {
    page.goto = async () => { throw new Error(networkFailure); };
    await assert.rejects(manual("phone", { action: "navigate", url: "https://example.com/" }), { message, status });
  }
});

test("a committed public page still produces a browser preview when DOM readiness is delayed", async (t) => {
  const { manual, contexts } = fixture(t);
  await manual("phone", { action: "preview" });
  const page = contexts[0].pages[0];
  page.waitForLoadState = async () => { throw Object.assign(new Error("Delayed scripts"), { name: "TimeoutError" }); };
  const preview = await manual("phone", { action: "navigate", url: "https://example.com/" });
  assert.equal(preview.page.url, "https://example.com/");
  assert.ok(preview.page.jpeg);
});

test("task navigation returns the first rendered content after a title-only commit", async (t) => {
  const { execute, contexts } = fixture(t);
  await execute("run", "navigate", { url: "https://example.com/" });
  const page = contexts[0].pages[0];
  page.waitForLoadState = async () => assert.fail("Task navigation should read after commit");
  const evaluate = page.evaluate.bind(page);
  let reads = 0;
  page.evaluate = async (...args) => ++reads === 1
    ? { title: "Flights", text: "\n ", targets: [] }
    : evaluate(...args);

  const response = JSON.parse((await execute("run", "navigate", { url: "https://example.org/flights" })).split("\n").at(-1));
  assert.equal(response.text, "Fixture text");
  assert.equal(response.targets[0].label, "Link");
  assert.equal(reads, 2);
  assert.deepEqual(page.history, ["about:blank", "https://example.com/", "https://example.org/flights"]);
});

test("task observe reacquires a public document when a redirect destroys the read context", async (t) => {
  const { execute, contexts } = fixture(t);
  await execute("run", "navigate", { url: "https://example.com/" });
  const page = contexts[0].pages[0];
  const evaluate = page.evaluate.bind(page);
  let reads = 0;
  page.evaluate = async (...args) => {
    if (++reads === 1) {
      await Page.prototype.goto.call(page, "https://example.org/redirected");
      throw new Error("page.evaluate: Execution context was destroyed, most likely because of a navigation");
    }
    return evaluate(...args);
  };

  const response = JSON.parse((await execute("run", "observe")).split("\n").at(-1));
  assert.equal(response.url, "https://example.org/redirected");
  assert.equal(response.viewportText, "Initial fixture section");
  assert.equal(reads, 2);
  assert.deepEqual(page.history, ["about:blank", "https://example.com/", "https://example.org/redirected"]);
});

test("superseded task navigation reads its public redirect without repeating goto", async (t) => {
  const { execute, contexts } = fixture(t);
  await execute("run", "navigate", { url: "https://example.com/" });
  const page = contexts[0].pages[0];
  const navigate = page.goto.bind(page);
  let navigations = 0;
  page.goto = async () => {
    navigations++;
    await navigate("https://example.org/redirected");
    throw new Error('page.goto: Navigation to "https://example.net/" is interrupted by another navigation to "https://example.org/redirected"');
  };
  const evaluate = page.evaluate.bind(page);
  let reads = 0;
  page.evaluate = async (...args) => { reads++; return evaluate(...args); };

  const response = JSON.parse((await execute("run", "navigate", { url: "https://example.net/" })).split("\n").at(-1));
  assert.equal(response.url, "https://example.org/redirected");
  assert.equal(response.text, "Fixture text");
  assert.equal(navigations, 1);
  assert.equal(reads, 1);
});

test("aborted task navigation cannot return the previous document or read a private redirect", async (t) => {
  const { execute, contexts } = fixture(t);
  await execute("run", "navigate", { url: "https://example.com/" });
  const page = contexts[0].pages[0];
  const navigate = page.goto.bind(page);
  let reads = 0;
  page.evaluate = async () => { reads++; throw new Error("Unexpected document read"); };
  page.goto = async () => { throw new Error("net::ERR_ABORTED"); };
  assert.match(await execute("run", "navigate", { url: "https://example.net/" }), /could not complete/);

  page.goto = async () => {
    await navigate("https://127.0.0.1/");
    throw new Error("net::ERR_ABORTED");
  };
  await assert.rejects(execute("run", "navigate", { url: "https://example.net/" }), {
    message: "native_browser_navigation_rejected", status: 400,
  });
  await assert.rejects(execute("run", "observe"), { message: "native_browser_navigation_rejected", status: 400 });
  page.goto = async () => { throw new Error("net::ERR_CERT_AUTHORITY_INVALID"); };
  await assert.rejects(execute("run", "navigate", { url: "https://example.net/" }), {
    message: "native_browser_tls_failed", status: 502,
  });
  assert.equal(reads, 0);
});

test("dense in-chat previews use a smaller viewport capture within the attachment budget", async (t) => {
  const { execute, contexts } = fixture(t);
  await execute("run", "navigate", { url: "https://example.com/" });
  const page = contexts[0].pages[0];
  page.densePreview = true;
  const preview = JSON.parse(await execute("run", "preview"));
  assert.ok(preview.jpegBase64.length < 44_000);
  assert.deepEqual(page.previewScales, [0.5, 0.5, 0.5, 0.5, 0.5, 0.335]);
  page.screenshot = async () => { throw new Error("Compositor temporarily unavailable"); };
  const textOnly = JSON.parse(await execute("run", "preview"));
  assert.equal(textOnly.text, "Fixture text");
  assert.equal(textOnly.jpegBase64, undefined);
});

test("a changed approved element after the Chromium actionability check receives no click", async (t) => {
  const { execute, contexts } = fixture(t);
  await execute("run", "navigate", { url: "https://example.com/" });
  const [{ target }] = JSON.parse((await execute("run", "observe")).split("\n").at(-1)).targets;
  await execute("run", "review", { target });
  const page = contexts[0].pages[0];
  page.replaceTargetOnTrial = true;
  assert.match(await execute("run", "click", { target }), /target changed/);
  assert.deepEqual(page.actions, [["review"]]);
});

test("task scrolling moves the Chromium viewport and invalidates prior interaction tokens", async (t) => {
  const { execute, manual, contexts } = fixture(t);
  assert.match(await execute("run", "scroll", { direction: "down" }), /Open an approved page/);
  await execute("run", "navigate", { url: "https://example.com/" });
  const before = JSON.parse((await execute("run", "observe")).split("\n").at(-1));
  assert.equal(before.viewportText, "Initial fixture section");
  const [{ target }] = before.targets;
  assert.match(await execute("run", "scroll", { direction: "sideways" }), /specify up or down/);
  assert.match(await execute("run", "scroll", { direction: "down" }), /scroll dispatched/);
  assert.deepEqual(contexts[0].pages[0].actions, [["move", 480, 320], ["wheel", 0, 512]]);
  assert.deepEqual(JSON.parse(await execute("run", "review", { target })), {});
  const after = JSON.parse((await execute("run", "observe")).split("\n").at(-1));
  assert.equal(after.viewportText, "Scrolled fixture section");
  await manual("mac", { action: "show" }, undefined, { runId: "run", owner: undefined });
  assert.match(await execute("run", "scroll", { direction: "up" }), /user is controlling/);
});

test("visual clicks require a fresh reviewed frame and dispatch once to a labelled canvas", async (t) => {
  const { execute, contexts } = fixture(t);
  await execute("run", "navigate", { url: "https://example.com/" });
  const observed = await execute("run", "observeVisual");
  assert.match(observed.imageURL, /^data:image\/jpeg;base64,/);
  const data = JSON.parse(observed.text.split("\n")[1]);
  assert.deepEqual([data.viewportWidth, data.viewportHeight, data.url], [960, 640, "https://example.com/"]);
  const args = { x: 20, y: 30, frameId: data.frameId };
  assert.match(await execute("run", "clickVisual", args), /changed/);
  assert.deepEqual(JSON.parse(await execute("run", "reviewVisual", args)), { label: "Route map", url: data.url });
  assert.match(await execute("run", "clickVisual", { ...args, x: 21 }), /changed/);
  assert.match(await execute("run", "clickVisual", args), /dispatched/);
  assert.match(await execute("run", "clickVisual", args), /changed/);
  assert.deepEqual(contexts[0].pages[0].actions, [["click", 20, 30]]);
});

test("visual clicks refuse edited images, unknown targets, credentials and payment", async (t) => {
  const { execute, manual, contexts } = fixture(t);
  await execute("run", "navigate", { url: "https://example.com/" });
  const page = contexts[0].pages[0];
  const observe = async () => ({ x: 20, y: 30, frameId: JSON.parse((await execute("run", "observeVisual")).text.split("\n")[1]).frameId });
  const approved = await observe();
  assert.notEqual(await execute("run", "reviewVisual", approved), "{}");
  page.picture++;
  assert.match(await execute("run", "clickVisual", approved), /changed/);
  const movedControl = await observe();
  assert.notEqual(await execute("run", "reviewVisual", movedControl), "{}");
  page.visual = { label: "Changed route map" };
  assert.match(await execute("run", "clickVisual", movedControl), /changed/);
  for (const visual of [
    { label: "Pay now" }, { label: "Route map", title: "Sign in" }, { label: "Route map", credential: true },
    { label: "Route map", unknown: true }, { label: "" },
  ]) {
    page.visual = visual;
    const args = await observe();
    assert.equal(await execute("run", "reviewVisual", args), "{}");
    assert.match(await execute("run", "clickVisual", args), /changed/);
  }
  page.visual = { label: "Route map" };
  const handedOff = await observe();
  await manual("mac", { action: "show" }, undefined, { runId: "run", owner: undefined });
  assert.match(await execute("run", "observeVisual"), /user is controlling/);
  assert.equal(await execute("run", "reviewVisual", handedOff), "{}");
  await execute("run", "release");
  assert.equal(await execute("run", "reviewVisual", handedOff), "{}");
  assert.deepEqual(page.actions, [["show"]]);
});
