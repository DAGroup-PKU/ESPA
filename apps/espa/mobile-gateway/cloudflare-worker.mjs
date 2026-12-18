// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// The private DAPA_GATEWAY service binding fixes the origin to the Mac gateway.
export default {
  async fetch(request, env, context) {
    const origin = new URL(request.url);
    if (origin.protocol !== 'https:' || !env.DAPA_PUBLIC_HOST || origin.host !== env.DAPA_PUBLIC_HOST) {
      return new Response('Not found', { status: 404 });
    }
    // Scope Access to the hostname. Cloudflare's Worker-level policy blocks WebSockets.
    if (!context.access) return new Response('Access required', { status: 403 });

    // VPC routes to its configured host/port. Preserve the public Host for the
    // Mac gateway's exact check, and return the SSE body or upgrade untouched.
    origin.protocol = 'http:';
    try {
      return await env.DAPA_GATEWAY.fetch(new Request(origin, request));
    } catch {
      return new Response('ESPA gateway unavailable', { status: 502 });
    }
  },
};
