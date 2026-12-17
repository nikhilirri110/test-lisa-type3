import { describe, expect, it } from 'vitest';
import { waitForApplicationHealth } from '../deploy/nyayasetu/terraform-worker/terraform.mjs';
import { isRetryable, safeErrorCode } from '../deploy/nyayasetu/terraform-worker/worker-core.mjs';

// A Type 3 deployment is finished only when the app answers and the voice
// gateway reports working Google credentials. Before this check, a firm whose
// voice agent could not reach Vertex was marked ready, because only
// /api/version was polled.

const response = (status, body = {}) => ({
  status,
  json: async () => body,
});

const options = (fetchImpl) => ({
  timeoutMs: 150,
  intervalMs: 5,
  requestTimeoutMs: 100,
  fetchImpl,
});

describe('Type 3 readiness', () => {
  it('passes when the app answers and voice credentials work', async () => {
    const seen = [];
    await waitForApplicationHealth('https://acme.example.test', undefined, options(async (url) => {
      seen.push(url);
      if (url.endsWith('/api/version')) return response(200);
      if (url.endsWith('/voice/healthz')) return response(200, { ok: true, credentials: 'ok' });
      throw new Error(`unexpected ${url}`);
    }));
    expect(seen).toContain('https://acme.example.test/api/version');
    expect(seen).toContain('https://acme.example.test/voice/healthz');
  });

  it('keeps polling until both are ready', async () => {
    let appCalls = 0;
    let voiceCalls = 0;
    await waitForApplicationHealth('https://acme.example.test', undefined, options(async (url) => {
      if (url.endsWith('/api/version')) return response(++appCalls > 1 ? 200 : 503);
      voiceCalls += 1;
      return response(200, { credentials: voiceCalls > 2 ? 'ok' : 'missing' });
    }));
    expect(appCalls).toBeGreaterThan(1);
    expect(voiceCalls).toBeGreaterThan(2);
  });

  it('fails with voice_credentials_unavailable when the gateway is up but ADC is broken', async () => {
    await expect(waitForApplicationHealth('https://acme.example.test', undefined, options(async (url) => (
      url.endsWith('/api/version') ? response(200) : response(200, { credentials: 'missing' })
    )))).rejects.toThrow('voice_credentials_unavailable');
  });

  it('fails with voice_health_timeout when the voice endpoint never becomes usable', async () => {
    await expect(waitForApplicationHealth('https://acme.example.test', undefined, options(async (url) => (
      url.endsWith('/api/version') ? response(200) : response(404)
    )))).rejects.toThrow('voice_health_timeout');
  });

  it('still fails with application_health_timeout when the app never answers', async () => {
    await expect(waitForApplicationHealth('https://acme.example.test', undefined, options(async () => {
      throw new Error('connection refused');
    }))).rejects.toThrow('application_health_timeout');
  });

  it('stops when the lease is lost', async () => {
    const controller = new AbortController();
    controller.abort();
    await expect(waitForApplicationHealth('https://acme.example.test', controller.signal, options(async () => response(200))))
      .rejects.toThrow('lease_lost');
  });

  it('reports the new failure codes to PocketBase instead of a generic error', () => {
    expect(safeErrorCode(new Error('voice_health_timeout'))).toBe('voice_health_timeout');
    expect(safeErrorCode(new Error('voice_credentials_unavailable'))).toBe('voice_credentials_unavailable');
    // Both are worth another attempt: IAM and API enablement can take minutes.
    expect(isRetryable('voice_health_timeout')).toBe(true);
    expect(isRetryable('voice_credentials_unavailable')).toBe(true);
  });
});
