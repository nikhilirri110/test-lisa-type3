// (server-only) Google Cloud access token, without a client library.
//
// Two sources, one behaviour:
//   - a service-account key file when GOOGLE_APPLICATION_CREDENTIALS points at
//     one (Type 1 and Type 2: sign a JWT with the key and exchange it, RFC 7523);
//   - otherwise Application Default Credentials from the metadata server of the
//     attached VM service account (Type 3: no key file exists on the VM).
//
// The voice service resolves credentials the same way: a key file when one is
// configured, ADC when it is not. Callers never decide which source to use.
import { createSign } from 'node:crypto';
import { readFileSync } from 'node:fs';

interface Key { client_email: string; private_key: string; project_id?: string; token_uri?: string }

const METADATA_TOKEN = 'http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token';

let key: Key | null = null;
let cached: { token: string; until: number } | null = null;

export function gcpKey(): Key | null {
  if (key) return key;
  const path = process.env.GOOGLE_APPLICATION_CREDENTIALS;
  if (!path) return null;
  try {
    key = JSON.parse(readFileSync(path, 'utf8')) as Key;
    return key;
  } catch {
    return null;
  }
}

/**
 * Where a token would come from: a configured key file, the attached service
 * account (ADC), or nowhere. A path that is set but unreadable reports 'none':
 * that is a misconfiguration, not a request to fall back to ADC.
 */
export function gcpCredentialsMode(): 'key' | 'adc' | 'none' {
  if (gcpKey()) return 'key';
  return process.env.GOOGLE_APPLICATION_CREDENTIALS ? 'none' : 'adc';
}

/** True when Google Cloud calls can be attempted from this process. */
export function gcpConfigured(): boolean {
  return gcpCredentialsMode() !== 'none';
}

const b64 = (v: string | Buffer) => Buffer.from(v).toString('base64url');

export async function gcpToken(): Promise<string> {
  if (cached && Date.now() < cached.until) return cached.token;
  const k = gcpKey();
  if (k) return keyToken(k);
  if (process.env.GOOGLE_APPLICATION_CREDENTIALS) {
    throw new Error('The Google credentials file (GOOGLE_APPLICATION_CREDENTIALS) could not be read');
  }
  return metadataToken();
}

async function keyToken(k: Key): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  const aud = k.token_uri || 'https://oauth2.googleapis.com/token';
  const body = `${b64(JSON.stringify({ alg: 'RS256', typ: 'JWT' }))}.${b64(JSON.stringify({ iss: k.client_email, scope: 'https://www.googleapis.com/auth/cloud-platform', aud, iat: now, exp: now + 3600 }))}`;
  const sig = createSign('RSA-SHA256').update(body).sign(k.private_key);
  const res = await fetch(aud, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion: `${body}.${b64(sig)}` }),
  });
  const j: any = await res.json().catch(() => ({}));
  if (!res.ok || !j.access_token) throw new Error(`Google sign-in failed (${res.status})`);
  cached = { token: j.access_token, until: Date.now() + (Number(j.expires_in || 3600) - 300) * 1000 };
  return cached.token;
}

/**
 * ADC on Compute Engine: the metadata server hands out a token for the VM's
 * attached service account. The short timeout keeps a misconfigured or
 * off-GCP host from hanging a request for minutes.
 */
async function metadataToken(): Promise<string> {
  const res = await fetch(METADATA_TOKEN, {
    headers: { 'Metadata-Flavor': 'Google' },
    signal: AbortSignal.timeout(5_000),
  });
  const j: any = await res.json().catch(() => ({}));
  if (!res.ok || !j.access_token) {
    throw new Error(`Google credentials unavailable: the metadata server answered ${res.status}`);
  }
  cached = { token: j.access_token, until: Date.now() + (Number(j.expires_in || 3600) - 300) * 1000 };
  return cached.token;
}
