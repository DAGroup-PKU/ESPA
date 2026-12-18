// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { strict as assert } from 'node:assert';
import { test } from 'node:test';
import worker from './cloudflare-worker.mjs';

const hostname = 'dapa.fixture.workers.dev';
const request = new Request(`https://${hostname}/__dapa/phone-inference`, {
  headers: { Origin: `https://${hostname}`, Upgrade: 'websocket' },
});

test('rejects requests without hostname Access and other deployment hostnames', async () => {
  const env = { DAPA_PUBLIC_HOST: hostname, DAPA_GATEWAY: { fetch: assert.fail } };
  assert.equal((await worker.fetch(request, env, {})).status, 403);
  assert.equal((await worker.fetch(new Request('https://example.test'), env, { access: {} })).status, 404);
});

test('passes the configured host, origin and upgrade to the private service without touching the result', async () => {
  const upstream = new Response('data: ready\n\n', { headers: { 'Content-Type': 'text/event-stream' } });
  const env = {
    DAPA_PUBLIC_HOST: hostname,
    DAPA_GATEWAY: {
      async fetch(forwarded) {
        assert.equal(forwarded.url, `http://${hostname}/__dapa/phone-inference`);
        assert.equal(forwarded.headers.get('Origin'), `https://${hostname}`);
        assert.equal(forwarded.headers.get('Upgrade'), 'websocket');
        return upstream;
      },
    },
  };
  assert.equal(await worker.fetch(request, env, { access: {} }), upstream);
});
