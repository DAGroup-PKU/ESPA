// SPDX-License-Identifier: MIT
import { providers } from "../tools/web/providers.mjs";
import { execFile } from "node:child_process";
import { request } from "node:http";
import { Agent } from "node:https";
import { isIP } from "node:net";
import tls from "node:tls";
import { promisify } from "node:util";
import { isPublicAddress, searchEndpoint, tlsFailure } from "../tools/web/transport.mjs";

export function validateProxy(host, port) {
  if (!["127.0.0.1", "::1"].includes(host) || !Number.isInteger(port) || port < 1 || port > 65535)
    throw Error("local_https_proxy_required");
  return { host, port };
}

export function sameMacNetwork(left, right) {
  if (left === null || right === null) return left === right;
  try {
    const { host, port } = validateProxy(left?.host, left?.port);
    return right?.host === host && right.port === port;
  } catch { return false; }
}

// scutil can also report per-interface settings inside nested dictionaries.
export function parseSystemNetwork(text, { smtp = false } = {}) {
  const values = new Map();
  let depth = 0;
  let scopedProxy = false;
  const lines = text.trim().split(/\r?\n/);
  if (lines.shift() !== "<dictionary> {" || lines.pop()?.trim() !== "}") throw Error("invalid_proxy_settings");
  for (const line of lines) {
    if (line.trim() === "}") {
      if (--depth < 0) throw Error("invalid_proxy_settings");
      continue;
    }
    const match = /^\s*(HTTPSEnable|HTTPSProxy|HTTPSPort|HTTPEnable|SOCKSEnable|ProxyAutoConfigEnable|ProxyAutoDiscoveryEnable)\s*:\s*(.*?)\s*$/.exec(line);
    if (/<(?:dictionary|array)> \{\s*$/.test(line)) {
      if (match) throw Error("invalid_proxy_settings");
      depth++;
      continue;
    }
    if (depth) {
      if (match?.[1].endsWith("Enable") && match[2] !== "0") scopedProxy = true;
      if (smtp && ["HTTPSProxy", "HTTPSPort"].includes(match?.[1])) scopedProxy = true;
      continue;
    }
    if (!match && line.trim() && !/^\s*\S+\s*:/.test(line)) throw Error("invalid_proxy_settings");
    if (!match) continue;
    if (values.has(match[1])) throw Error("invalid_proxy_settings");
    values.set(match[1], match[2]);
  }
  if (depth || ["ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"].some(k => values.has(k) && values.get(k) !== "0"))
    throw Error("local_https_proxy_required");
  // SMTP must bind a single proxy across verification, approval and submission.
  if (smtp && (scopedProxy || ["HTTPEnable", "SOCKSEnable"].some(k => values.has(k) && !["0", "1"].includes(values.get(k)))))
    throw Error("local_https_proxy_required");
  const enabled = values.get("HTTPSEnable");
  if (enabled === "0" || (enabled === undefined && !values.has("HTTPSProxy") && !values.has("HTTPSPort"))) {
    if (scopedProxy || ["HTTPEnable", "SOCKSEnable"].some(k => values.has(k) && values.get(k) !== "0"))
      throw Error("local_https_proxy_required");
    return null;
  }
  if (enabled !== "1" || !/^[1-9]\d{0,4}$/.test(values.get("HTTPSPort"))) throw Error("local_https_proxy_required");
  const host = values.get("HTTPSProxy");
  return validateProxy(host === "localhost" ? "127.0.0.1" : host, Number(values.get("HTTPSPort")));
}

export function parseSystemProxy(text) {
  const proxy = parseSystemNetwork(text);
  if (!proxy) throw Error("local_https_proxy_required");
  return proxy;
}

export async function systemNetwork({ signal, smtp }) {
  signal.throwIfAborted();
  let result;
  try {
    result = await promisify(execFile)("/usr/sbin/scutil", ["--proxy"], {
      signal, timeout: 2000, maxBuffer: 65536, env: { LC_ALL: "C" },
    });
  } catch {
    signal.throwIfAborted();
    throw Error("proxy_settings_unavailable");
  }
  signal.throwIfAborted();
  return parseSystemNetwork(result.stdout, { smtp });
}

export async function systemProxy(options) {
  const proxy = await systemNetwork(options);
  if (!proxy) throw Error("local_https_proxy_required");
  return proxy;
}

const searchEndpoints = new Set([
  "https://api.tavily.com/search", "https://mcp.exa.ai/mcp",
  "https://search.parallel.ai/mcp", "https://mcp.firecrawl.dev/v2/mcp",
]);

export function allowedProxyTarget(url, { document, method } = {}) {
  const href = url instanceof URL ? url.href : url;
  if (document === false && method === "GET" && typeof href === "string") {
    const parsed = URL.parse(href);
    const query = parsed?.searchParams.get(parsed.hostname === "api.mwmbl.org" ? "s" : parsed.hostname === "www.sogou.com" ? "query" : "q");
    return !!query && query.length <= 1024 && !/[\p{Cc}]/u.test(query) &&
      ([providers.bing, providers.so360, providers.sogou, providers.mwmbl].some(provider => provider.request(query).url === href) ||
        searchEndpoint(providers.mwmbl.request(query).url) === href);
  }
  if (document === false && method === "POST") return searchEndpoints.has(href);
  return document === true && method === "GET" && typeof href === "string" &&
    /^https:\/\/(?:huggingface\.co|opencode\.ai)(?::443)?(?:[/?#]|$)/i.test(href) &&
    !/[\p{Cc}\\]/u.test(href) && URL.canParse(href);
}

// Some Mac proxies synthesize benchmark DNS records. Never connect to those IPs.
function syntheticAddress({ address }) {
  if (isIP(address) === 4) return /^198\.(?:18|19)\./.test(address);
  return isIP(address) === 6 && !address.includes("%") && /^2001:2:(?:0:|:)/.test(address);
}

function documentRoute(proxy, url, answers) {
  const { hostname, href } = url;
  if (url.protocol !== "https:" || url.port || url.username || url.password || isIP(hostname) ||
      hostname.length > 253 || !/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/.test(hostname) ||
      /\.(?:local|localhost|internal|lan|home|corp|arpa|test|example|invalid|onion)$/.test(hostname) ||
      !answers.length || !answers.every(syntheticAddress)) return;
  const approveDomain = (target, request) => request.document === true && request.method === "GET" &&
    (target instanceof URL ? target.href : target) === href;
  return Object.freeze({ approveDomain,
    agent: input => createAgent({ ...input, proxy, delegated: true }, approveDomain) });
}

export function macWebConnection(proxy) {
  return Object.freeze({
    approveDomain: allowedProxyTarget,
    agent: input => proxyAgent({ ...input, proxy, delegated: true }),
    pinnedDocument: Object.freeze({ agent: input => proxyAgent({ ...input, proxy }) }),
    syntheticDocument: (url, answers) => documentRoute(proxy, url, answers),
  });
}

export function proxyAgent(options) {
  return createAgent(options, allowedProxyTarget);
}

function createAgent({ proxy, address, url, signal, delegated = false, document, method,
  onTraffic = () => {}, onTunnel = () => {} }, approveDomain) {
  signal.throwIfAborted();
  const local = validateProxy(proxy?.host, proxy?.port);
  const href = url instanceof URL ? url.href : url;
  if (typeof delegated !== "boolean" ||
      delegated && (address !== undefined || !approveDomain(href, { document, method })))
    throw Error("invalid_proxy_target");
  const target = new URL(href);
  const name = target.hostname.replace(/^\[|\]$/g, "");
  const port = Number(target.port || 443);
  if (target.protocol !== "https:" || target.username || target.password || ![443, 8443].includes(port) ||
      !delegated && (!isPublicAddress(address) || (isIP(name) && name !== address))) throw Error("invalid_proxy_target");
  const host = delegated ? name : address;
  const authority = (isIP(host) === 6 ? "[" + host + "]" : host) + ":" + port;
  const agent = new Agent({ keepAlive: false, maxCachedSessions: 0 });
  if (delegated) {
    // Check the actual request because a caller can override URL fields in request options.
    const addRequest = agent.addRequest.bind(agent);
    agent.addRequest = (req, options) => {
      if (req.method !== method || req.path !== target.pathname + target.search || req.getHeader("host") !== name ||
          ["authorization", "proxy-authorization", "cookie"].some(header => req.hasHeader(header)))
        throw Error("invalid_proxy_target");
      return addRequest(req, options);
    };
  }
  let used = false;
  agent.createConnection = (options, callback) => {
    if (used || signal.aborted || options.host !== name || Number(options.port) !== port) {
      callback(Error("invalid_proxy_target"));
      return;
    }
    used = true;
    let raw, secure, done = false, metered = false;
    const req = request({
      ...local, agent: false, method: "CONNECT", path: authority, maxHeaderSize: 8192,
      headers: { Host: authority, Connection: "keep-alive" },
    });
    function meter(status = null) {
      if (metered) return;
      metered = true;
      try {
        onTraffic({ up: raw?.bytesWritten ?? null, down: raw?.bytesRead ?? null, status,
          ...(delegated && { mode: "domain", site: name }) });
      } catch { fail(); }
    }
    function fail(tlsCode) {
      if (done) return;
      done = true;
      signal.removeEventListener("abort", abort);
      meter();
      req.destroy();
      secure?.destroy();
      raw?.destroy();
      // TLS errors can carry certificates and peer metadata. Keep only the diagnostic code.
      const details = !signal.aborted && tlsFailure(tlsCode) ? { cause: { code: tlsCode } } : undefined;
      const code = signal.aborted ? "ABORT_ERR" : "ERR_PROXY_CONNECT";
      callback(Object.assign(Error("proxy_connection_failed", details), { code }));
    }
    function abort() {
      if (done) secure?.destroy();
      else fail();
    }
    signal.addEventListener("abort", abort, { once: true });
    req.once("socket", socket => { raw = socket; });
    req.once("error", () => fail());
    req.once("close", () => { if (!secure) fail(); });
    req.once("connect", (response, socket, head) => {
      if (done) return socket.destroy();
      meter(response.statusCode);
      if (done || response.statusCode !== 200 || head.length || signal.aborted ||
          response.headers["transfer-encoding"] !== undefined || Number(response.headers["content-length"] ?? 0) !== 0) return fail();
      // Both routes require the original HTTPS origin to authenticate the TLS peer.
      try {
        onTunnel();
        signal.throwIfAborted();
        secure = tls.connect({
          socket, host: name, servername: isIP(name) ? undefined : name.replace(/\.$/, ""),
          rejectUnauthorized: true, ALPNProtocols: ["http/1.1"],
        });
      } catch { return fail(); }
      secure.once("error", error => fail(error.code));
      secure.once("close", () => {
        signal.removeEventListener("abort", abort);
        fail();
      });
      secure.once("secureConnect", () => {
        if (done) return;
        if (signal.aborted || !secure.authorized) return fail(secure.authorizationError);
        done = true;
        callback(null, secure);
      });
    });
    req.end();
  };
  return agent;
}
