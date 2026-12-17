import { mkdtemp, rm } from 'node:fs/promises';
import { createServer, type Server } from 'node:http';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from 'vitest';

// The Type 3 defect this covers: a firm VM has no service-account key file, so
// the voice gateway must obtain its Google token through Application Default
// Credentials (the metadata server of the attached VM service account). It also
// must say so in /healthz, because a gateway that answers but cannot reach
// Vertex is not a working voice agent.
//
// The metadata server is faked on loopback, and HOME/APPDATA are pointed at an
// empty directory so a developer's own gcloud ADC file cannot stand in for the
// VM. Nothing here touches a real Google project.
//
// The voice package installs its own dependencies; this test needs only
// google-auth-library. If a checkout has not installed them, skip with a reason
// instead of failing the whole suite.
const require = createRequire(import.meta.url);
const hasGoogleAuth = (() => {
  try {
    require.resolve('google-auth-library');
    return true;
  } catch {
    return false;
  }
})();

let metadata: Server;
let port = 0;
let tokenMode: 'ok' | 'denied' = 'ok';
let tokenRequests = 0;
let emptyHome = '';

beforeAll(async () => {
  emptyHome = await mkdtemp(path.join(tmpdir(), 'ns-adc-'));
  process.env.HOME = emptyHome;
  process.env.APPDATA = emptyHome;
  metadata = createServer((req, res) => {
    if ((req.url || '').includes('/service-accounts/default/token')) {
      tokenRequests += 1;
      if (tokenMode === 'denied') {
        res.writeHead(403, { 'Metadata-Flavor': 'Google', 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: 'insufficient permissions' }));
        return;
      }
      res.writeHead(200, { 'Metadata-Flavor': 'Google', 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ access_token: 'adc-test-token', expires_in: 3600, token_type: 'Bearer' }));
      return;
    }
    // Availability probe and any other metadata read. Valid JSON plus Google's
    // header is what the metadata client accepts.
    res.writeHead(200, { 'Metadata-Flavor': 'Google', 'Content-Type': 'application/json' });
    res.end('{}');
  });
  await new Promise<void>((resolve) => metadata.listen(0, '127.0.0.1', () => resolve()));
  port = (metadata.address() as { port: number }).port;
  process.env.GCE_METADATA_HOST = `127.0.0.1:${port}`;
  // gcp-metadata remembers its last availability probe for the process, and
  // another test file may have already answered "not on GCE" there. Warm it up
  // here, once, so the timed credential probe below does not pay for it.
  try {
    const gcpMetadata = require('gcp-metadata');
    gcpMetadata.resetIsAvailableCache();
    await gcpMetadata.isAvailable({ timeout: 20_000 });
  } catch {
    // Older google-auth-library bundles the helper differently; the probe below
    // still exercises the real path.
  }
}, 30_000);

afterAll(async () => {
  await new Promise<void>((resolve) => metadata.close(() => resolve()));
  delete process.env.GCE_METADATA_HOST;
  if (emptyHome) await rm(emptyHome, { recursive: true, force: true });
});

afterEach(() => {
  tokenMode = 'ok';
  vi.resetModules();
});

describe.skipIf(!hasGoogleAuth)('voice gateway Google credentials', () => {
  it('is ready through ADC when no key file is configured', async () => {
    delete process.env.GOOGLE_APPLICATION_CREDENTIALS;
    tokenRequests = 0;
    vi.resetModules();
    // Unbounded here on purpose: the health endpoint time-bounds this probe, so
    // warming the credential through the real auth module first keeps the
    // assertion about credentials rather than about how loaded the machine is.
    const auth = await import('../src/auth.js');
    expect(await auth.accessToken()).toBe('adc-test-token');
    expect(tokenRequests).toBeGreaterThan(0);
    const { healthPayload } = await import('../src/health.js');
    const body = await healthPayload(2);
    expect(body.ok).toBe(true);
    expect(body.ready).toBe(true);
    expect(body.credentials).toBe('ok');
    expect(body.active).toBe(2);
    // The token came from the metadata server, not from a key file.
    expect(tokenRequests).toBeGreaterThan(0);
  }, 30_000);

  it('stays alive but reports not ready when the metadata server refuses a token', async () => {
    delete process.env.GOOGLE_APPLICATION_CREDENTIALS;
    tokenMode = 'denied';
    tokenRequests = 0;
    vi.resetModules();
    // Same unbounded warm-up, this time expecting the refusal.
    const auth = await import('../src/auth.js');
    await expect(auth.accessToken()).rejects.toThrow();
    expect(tokenRequests).toBeGreaterThan(0);
    const { healthPayload } = await import('../src/health.js');
    const body = await healthPayload(0);
    expect(body.ok).toBe(true);
    expect(body.ready).toBe(false);
    expect(body.credentials).toBe('missing');
    expect(body.detail).toMatch(/Application Default Credentials/);
  }, 30_000);
});

