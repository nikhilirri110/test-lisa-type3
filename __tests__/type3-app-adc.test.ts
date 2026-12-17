import { generateKeyPairSync } from 'node:crypto';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from 'vitest';

// Google credentials for the app container, both ways round:
//   - a key file, which is how Type 1 and Type 2 run and must keep working;
//   - Application Default Credentials from the metadata server, which is the
//     only source on a Type 3 firm VM (no key file exists there).
// lib/os/gcp.ts is loaded fresh for each test because it caches the key and token.

let dir = '';

beforeAll(async () => {
  dir = await mkdtemp(path.join(tmpdir(), 'ns-gcp-'));
});

afterAll(async () => {
  await rm(dir, { recursive: true, force: true });
});

afterEach(() => {
  vi.unstubAllGlobals();
  vi.resetModules();
  delete process.env.GOOGLE_APPLICATION_CREDENTIALS;
});

describe('app Google credentials', () => {
  it('uses Application Default Credentials when no key file is configured', async () => {
    delete process.env.GOOGLE_APPLICATION_CREDENTIALS;
    const calls: { url: string; headers: Record<string, string> }[] = [];
    vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
      calls.push({ url: String(url), headers: (init?.headers || {}) as Record<string, string> });
      return new Response(JSON.stringify({ access_token: 'adc-token', expires_in: 3600 }), {
        status: 200,
        headers: { 'content-type': 'application/json' },
      });
    });

    const { gcpConfigured, gcpCredentialsMode, gcpToken } = await import('@/lib/os/gcp');
    expect(gcpCredentialsMode()).toBe('adc');
    expect(gcpConfigured()).toBe(true);
    expect(await gcpToken()).toBe('adc-token');
    expect(calls).toHaveLength(1);
    expect(calls[0].url).toContain('metadata.google.internal');
    expect(calls[0].url).toContain('/instance/service-accounts/default/token');
    expect(calls[0].headers['Metadata-Flavor']).toBe('Google');

    // The token is cached, so a second call does not hit the metadata server.
    expect(await gcpToken()).toBe('adc-token');
    expect(calls).toHaveLength(1);
  });

  it('keeps using a key file when one is configured, as Type 1 and Type 2 do', async () => {
    const { privateKey } = generateKeyPairSync('rsa', {
      modulusLength: 2048,
      privateKeyEncoding: { type: 'pkcs8', format: 'pem' },
      publicKeyEncoding: { type: 'spki', format: 'pem' },
    });
    const keyPath = path.join(dir, 'gcp.json');
    await writeFile(keyPath, JSON.stringify({ client_email: 'firm@example.test', private_key: privateKey, project_id: 'firm-project' }));
    process.env.GOOGLE_APPLICATION_CREDENTIALS = keyPath;

    const bodies: string[] = [];
    vi.stubGlobal('fetch', async (_url: string, init: RequestInit) => {
      bodies.push(String(init?.body || ''));
      return new Response(JSON.stringify({ access_token: 'key-token', expires_in: 3600 }), {
        status: 200,
        headers: { 'content-type': 'application/json' },
      });
    });

    const { gcpCredentialsMode, gcpKey, gcpToken } = await import('@/lib/os/gcp');
    expect(gcpCredentialsMode()).toBe('key');
    expect(gcpKey()?.project_id).toBe('firm-project');
    expect(await gcpToken()).toBe('key-token');
    expect(bodies).toHaveLength(1);
    expect(bodies[0]).toContain('grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer');
    expect(decodeURIComponent(bodies[0]).match(/assertion=([\w-]+\.[\w-]+\.[\w-]+)/)?.[1].split('.')).toHaveLength(3);
  });

  it('reports no credentials when the configured key file cannot be read', async () => {
    process.env.GOOGLE_APPLICATION_CREDENTIALS = path.join(dir, 'missing.json');
    const { gcpConfigured, gcpCredentialsMode, gcpToken } = await import('@/lib/os/gcp');
    expect(gcpCredentialsMode()).toBe('none');
    expect(gcpConfigured()).toBe(false);
    await expect(gcpToken()).rejects.toThrow(/could not be read/);
  });

  it('reports no credentials when the metadata server refuses', async () => {
    delete process.env.GOOGLE_APPLICATION_CREDENTIALS;
    vi.stubGlobal('fetch', async () => new Response('denied', { status: 403 }));
    const { gcpToken } = await import('@/lib/os/gcp');
    await expect(gcpToken()).rejects.toThrow(/metadata server answered 403/);
  });
});
