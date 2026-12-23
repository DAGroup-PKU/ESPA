// SPDX-License-Identifier: MIT
import { createHash } from "node:crypto";
import { gzipSync } from "node:zlib";

function fail(status, code) {
  throw Object.assign(new Error(code), { status });
}

export function reply(res, status, body) {
  const data = JSON.stringify(body);
  res.writeHead(status, { "Content-Type": "application/json", "Cache-Control": "no-store", "Content-Length": Buffer.byteLength(data) });
  res.end(data);
}

export function replyCatalog(req, res, catalog) {
  const data = Buffer.from(JSON.stringify(catalog));
  const etag = 'W/"' + createHash("sha256").update(data).digest("hex") + '"';
  const headers = { "Content-Type": "application/json", "Cache-Control": "no-store", ETag: etag, Vary: "Accept-Encoding" };
  if (req.headers["if-none-match"] === etag) { res.writeHead(304, headers); return res.end(); }
  const gzip = /\bgzip\b/i.test(req.headers["accept-encoding"] ?? "") && data.length >= 2048 ? gzipSync(data) : null;
  const body = gzip && gzip.length < data.length ? gzip : data;
  if (body === gzip) headers["Content-Encoding"] = "gzip";
  res.writeHead(200, { ...headers, "Content-Length": body.length });
  return res.end(body);
}

export async function readJSON(req, limit) {
  if ((req.headers["content-type"] ?? "").split(";")[0] !== "application/json") fail(415, "json_required");
  const chunks = [];
  let length = 0;
  for await (const chunk of req) {
    length += chunk.length;
    if (length > limit) fail(413, "request_too_large");
    chunks.push(chunk);
  }
  try { return JSON.parse(Buffer.concat(chunks)); } catch { fail(400, "invalid_json"); }
}
