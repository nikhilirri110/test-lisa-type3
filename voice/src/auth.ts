// Google credentials for the voice gateway, kept in one place so the provider
// and the health endpoint agree.
//
// A key file is used only when GOOGLE_APPLICATION_CREDENTIALS names one, which
// is how the shared site runs. A Type 3 firm VM has no key file: the variable is
// empty there, GoogleAuth falls through to Application Default Credentials and
// the metadata server of the VM's attached service account issues the token.
// Passing keyFile as an empty string would be a path, so it is left out.
import { GoogleAuth } from 'google-auth-library';
import { config } from './config.js';

const auth = new GoogleAuth({
  ...(config.gcpKeyFile ? { keyFile: config.gcpKeyFile } : {}),
  scopes: ['https://www.googleapis.com/auth/cloud-platform'],
});

export async function accessToken(): Promise<string> {
  const client = await auth.getClient();
  const { token } = await client.getAccessToken();
  if (!token) throw new Error('No Google access token (Google credentials are not configured)');
  return token;
}

/** How long a credential probe is trusted before it is repeated. */
const CREDENTIAL_CACHE_MS = 30_000;
let credentialCache: { until: number; state: { ok: boolean; detail: string } } | null = null;

/**
 * Whether this process can obtain a Google access token right now, for the
 * health endpoint. Never throws and never returns the token: a Type 3
 * deployment must be able to tell "voice credentials are broken" from
 * "the gateway is down".
 */
export async function credentialState(): Promise<{ ok: boolean; detail: string }> {
  if (credentialCache && Date.now() < credentialCache.until) return credentialCache.state;
  let state: { ok: boolean; detail: string };
  try {
    await withTimeout(accessToken(), 5_000);
    state = { ok: true, detail: 'Application Default Credentials returned a token.' };
  } catch {
    state = {
      ok: false,
      detail: config.gcpKeyFile
        ? 'The configured Google credentials could not be read.'
        : 'Application Default Credentials did not return a token. Check the VM service account and its roles/aiplatform.user grant.',
    };
  }
  credentialCache = { until: Date.now() + CREDENTIAL_CACHE_MS, state };
  return state;
}

function withTimeout<T>(promise: Promise<T>, ms: number): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('credential_probe_timeout')), ms);
    timer.unref?.();
    promise.then(
      (value) => { clearTimeout(timer); resolve(value); },
      (error) => { clearTimeout(timer); reject(error); },
    );
  });
}
