import { beforeEach, describe, expect, it, vi } from 'vitest';

// Why a 15 s piece took more than 90 s, and the fix (pilot feedback round 1):
// each Gemini retry used to start a fresh full-length timeout, so one stuck
// answer (or a busy service) could eat the whole budget and more. Now a live
// piece asks for little thinking and a capped answer, every attempt gets only
// the time left (a stuck one is cut off after PIECE_ATTEMPT_MS and asked
// again), and the deadline holds.
vi.hoisted(() => { process.env.TRANSCRIBE_PROVIDER = 'gemini'; });
vi.mock('@/lib/os/gcp', () => ({ gcpConfigured: () => true, gcpKey: () => ({ project_id: 'proj', client_email: 'x', private_key: 'y' }), gcpToken: async () => 'token' }));

import { PIECE_MAX_TOKENS, resetDiarizeState, transcribeDiarized } from '@/lib/os/transcribe';

const OK = (segments: unknown[] = [{ speaker: 'A', start: 0, end: 3, text: 'నోటీసు ఎప్పుడు వచ్చింది?', lang: 'te' }], finishReason = 'STOP') =>
  new Response(JSON.stringify({ candidates: [{ finishReason, content: { parts: [{ text: JSON.stringify({ segments }) }] } }], usageMetadata: { promptTokensDetails: [{ modality: 'AUDIO', tokenCount: 375 }] } }), { status: 200 });
/** A request that never answers until it is cut off. */
const stuck = (_u: unknown, init: RequestInit) => new Promise<Response>((_res, rej) => init.signal!.addEventListener('abort', () => rej(init.signal!.reason)));
const piece = () => new Blob([new Uint8Array([1, 2, 3])], { type: 'audio/mp4' });

let bodies: any[] = [];
function fetchSeq(...steps: ((u: unknown, init: RequestInit) => Promise<Response> | Response)[]) {
  let n = 0;
  vi.stubGlobal('fetch', vi.fn(async (u: unknown, init: RequestInit) => {
    bodies.push(JSON.parse(String(init.body)));
    const step = steps[Math.min(n++, steps.length - 1)];
    return step(u, init);
  }));
}

beforeEach(() => {
  bodies = [];
  resetDiarizeState();
});

describe('a live piece', () => {
  it('asks for little thinking and a capped answer, at the default temperature; the final pass keeps its settings', async () => {
    fetchSeq(() => OK(), () => OK());
    const t = await transcribeDiarized(piece(), 'piece-3.m4a', { piece: true, offset: 45, timeoutMs: 90_000 });
    expect(t.segments).toEqual([{ speaker: 'A', start: 45, end: 48, text: 'నోటీసు ఎప్పుడు వచ్చింది?', lang: 'te' }]);
    expect(t.duration).toBe(15);
    expect(bodies[0].generationConfig).toMatchObject({ maxOutputTokens: PIECE_MAX_TOKENS, thinkingConfig: { thinkingLevel: 'low' }, responseMimeType: 'application/json' });
    expect(bodies[0].generationConfig.temperature).toBeUndefined();
    await transcribeDiarized(piece(), 'conversation.m4a', { timeoutMs: 90_000 });
    expect(bodies[1].generationConfig.temperature).toBe(0);
    expect(bodies[1].generationConfig.thinkingConfig).toBeUndefined();
    expect(bodies[1].generationConfig.maxOutputTokens).toBeUndefined();
  });

  it('a stuck answer is cut off and asked again within the budget', async () => {
    fetchSeq(stuck, () => OK());
    const started = Date.now();
    const t = await transcribeDiarized(piece(), 'p.m4a', { piece: true, timeoutMs: 8_000, attemptMs: 60 });
    expect(t.segments).toHaveLength(1);
    expect(bodies).toHaveLength(2);
    expect(Date.now() - started).toBeLessThan(2_000);
  });

  it('the deadline holds: a retry after a busy answer gets only the time left (it used to get the whole budget again)', async () => {
    fetchSeq(() => new Response('{}', { status: 503 }), stuck);
    const started = Date.now();
    await expect(transcribeDiarized(piece(), 'p.m4a', { timeoutMs: 4_000 })).rejects.toThrow('Transcription took too long. Try a shorter recording.');
    const took = Date.now() - started;
    // 503, a 2 s wait, then the stuck attempt is cut off at the 4 s deadline (before: 2 s + a fresh 4 s).
    expect(took).toBeGreaterThanOrEqual(3_900);
    expect(took).toBeLessThan(5_000);
    expect(bodies).toHaveLength(2);
  }, 10_000);

  it('a busy service (503) is retried only when there is time for the wait', async () => {
    fetchSeq(() => new Response('{}', { status: 503 }), () => OK());
    await expect(transcribeDiarized(piece(), 'p.m4a', { piece: true, timeoutMs: 1_500 })).rejects.toThrow('Transcription failed (503)');
    expect(bodies).toHaveLength(1);
  });

  it('a service that refuses the thinking setting is asked again without it, and not sent it again', async () => {
    fetchSeq(() => new Response('{}', { status: 400 }), () => OK(), () => OK());
    await transcribeDiarized(piece(), 'p.m4a', { piece: true, timeoutMs: 10_000 });
    expect(bodies[0].generationConfig.thinkingConfig).toBeTruthy();
    expect(bodies[1].generationConfig.thinkingConfig).toBeUndefined();
    await transcribeDiarized(piece(), 'p.m4a', { piece: true, timeoutMs: 10_000 });
    expect(bodies[2].generationConfig.thinkingConfig).toBeUndefined();
  });

  it('an answer cut off at the cap is an error, not a transcript', async () => {
    fetchSeq(() => OK(undefined, 'MAX_TOKENS'));
    await expect(transcribeDiarized(piece(), 'p.m4a', { piece: true, timeoutMs: 10_000 })).rejects.toThrow('The transcription came back incomplete.');
  });
});
