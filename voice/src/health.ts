// The body of the health endpoints, kept apart from the server so it can be
// tested without opening a port.
//
// `ok` means the process is answering. `ready` means this gateway holds usable
// Google credentials right now: on a Type 3 VM that is Application Default
// Credentials from the metadata server of the attached service account. A
// deployment must not be called finished on `ok` alone, because that is exactly
// how a voice agent with broken credentials used to look healthy.
import { config } from './config.js';
import { credentialState } from './auth.js';

export interface HealthBody {
  ok: true;
  ready: boolean;
  credentials: 'ok' | 'missing';
  detail: string;
  model: string;
  location: string;
  active: number;
}

export async function healthPayload(active: number): Promise<HealthBody> {
  let state: { ok: boolean; detail: string };
  try {
    state = await credentialState();
  } catch {
    state = { ok: false, detail: 'The credential probe failed.' };
  }
  return {
    ok: true,
    ready: state.ok,
    credentials: state.ok ? 'ok' : 'missing',
    detail: state.detail,
    model: config.liveModel,
    location: config.gcpLocation,
    active,
  };
}
