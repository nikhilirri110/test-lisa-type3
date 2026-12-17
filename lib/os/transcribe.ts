// (server-only) Speech to text for intake. The audio is streamed through and
// never stored. TRANSCRIBE_PROVIDER picks the service:
//   gemini       Gemini 3.5 Transcribe on Vertex AI (about 0.005 USD a minute).
//                Names already known (client, parties, people at the firm) go
//                in as custom vocabulary, so they come back spelled right.
//                Vertex serves it from the "global" endpoint only (no India
//                region yet). Uses the key file when one is configured, and
//                the VM's attached service account (ADC) otherwise.
//   whisper-asr  the local Whisper service in docker-compose.v5.yml (default in
//                development), so audio never leaves the machine.
//   openai       any OpenAI-compatible /v1/audio/transcriptions endpoint
//                (TRANSCRIBE_URL / TRANSCRIBE_KEY / TRANSCRIBE_MODEL).
//   openai-diarize  OpenAI's diarizing model (gpt-4o-transcribe-diarize by
//                default, TRANSCRIBE_URL defaults to api.openai.com,
//                TRANSCRIBE_KEY): the fallback for listening mode.
//
// transcribeDiarized() is listening mode (conversations): who spoke when, in
// Telugu, Hindi, English or a mix. Gemini is asked for JSON speaker turns
// (TRANSCRIBE_DIARIZE_MODEL, default gemini-3.5-flash on Vertex); the Whisper
// and plain OpenAI providers have no speakers, so everything is speaker A.
import { spawn } from 'node:child_process';
import { mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { gcpConfigured, gcpKey, gcpToken } from './gcp';

const PROVIDER = (process.env.TRANSCRIBE_PROVIDER || 'whisper-asr').toLowerCase();
const URL_ = (process.env.TRANSCRIBE_URL || 'http://127.0.0.1:9002').replace(/\/$/, '');

export interface Transcript { text: string; segments: { start: number; end: number; text: string }[]; language?: string; duration?: number }

export class TranscribeUnavailable extends Error {}

/** Where audio is transcribed, for the audit trail and the intake screen. */
export function transcribeWhere(): string {
  if (PROVIDER === 'gemini') return 'Gemini on Google Cloud';
  if (PROVIDER === 'openai') return 'the configured transcription service';
  return 'on this machine';
}

/** `prompt` biases spelling toward names already known (client, parties, people at the firm). */
export async function transcribe(audio: Blob, filename: string, opts: { prompt?: string; language?: string; timeoutMs?: number } = {}): Promise<Transcript> {
  if (PROVIDER === 'gemini') return geminiTranscribe(audio, filename, opts);
  if (PROVIDER === 'openai-diarize') {
    const d = await transcribeDiarized(audio, filename, opts);
    return { text: d.text, segments: d.segments.map((x) => ({ start: x.start, end: x.end, text: x.text })), language: d.languages[0], duration: d.duration };
  }
  const signal = AbortSignal.timeout(opts.timeoutMs ?? 30 * 60 * 1000);
  const prompt = (opts.prompt || '').slice(0, 800);
  let res: Response;
  try {
    if (PROVIDER === 'openai') {
      const fd = new FormData();
      fd.append('file', audio, filename);
      fd.append('model', process.env.TRANSCRIBE_MODEL || 'whisper-1');
      fd.append('response_format', 'verbose_json');
      if (prompt) fd.append('prompt', prompt);
      if (opts.language) fd.append('language', opts.language);
      res = await fetch(`${URL_}/v1/audio/transcriptions`, { method: 'POST', body: fd, headers: process.env.TRANSCRIBE_KEY ? { Authorization: `Bearer ${process.env.TRANSCRIBE_KEY}` } : {}, signal });
    } else {
      const q = new URLSearchParams({ task: 'transcribe', output: 'json', encode: 'true', vad_filter: 'true' });
      if (opts.language) q.set('language', opts.language);
      if (prompt) q.set('initial_prompt', prompt);
      const fd = new FormData();
      fd.append('audio_file', audio, filename);
      res = await fetch(`${URL_}/asr?${q}`, { method: 'POST', body: fd, signal });
    }
  } catch (err: any) {
    if (err?.name === 'TimeoutError') throw new Error('Transcription took too long. Try a shorter recording.');
    throw new TranscribeUnavailable('The transcription service is not running. Start it with: docker compose -f docker-compose.v5.yml up -d whisper');
  }
  if (!res.ok) throw new Error(`Transcription failed (${res.status})`);
  const j: any = await res.json();
  const segments = (Array.isArray(j.segments) ? j.segments : []).map((s: any) => ({ start: Number(s.start) || 0, end: Number(s.end) || 0, text: String(s.text || '').trim() })).filter((s: any) => s.text);
  return { text: String(j.text || '').trim(), segments, language: j.language, duration: j.duration ?? segments.at(-1)?.end };
}

// ── Gemini 3.5 Transcribe (Vertex AI) ──────────────────────────────────────
const G_MODEL = process.env.TRANSCRIBE_MODEL || 'gemini-3.5-transcribe-preview';
const G_LOCATION = process.env.TRANSCRIBE_GCP_LOCATION || 'global';
const INLINE_MAX = 18 * 1024 * 1024;          // stay under the request size limit
const CHUNK_SECONDS = 50 * 60;                 // the model takes up to an hour per request
const AUDIO_TOKENS_PER_SECOND = 25;

/** Known names and terms, one per entry (the model takes up to 1,000; about 100 works best). */
export function vocabularyFrom(hint: string): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const raw of String(hint || '').split(/[,;\n|]+/)) {
    const t = raw.replace(/\s+/g, ' ').trim().replace(/^(client|parties|people|matter|firm)\s*:\s*/i, '');
    if (t.length < 2 || t.length > 80) continue;
    const k = t.toLowerCase();
    if (seen.has(k)) continue;
    seen.add(k);
    out.push(t);
    if (out.length >= 100) break;
  }
  return out;
}

const MIME: Record<string, string> = {
  webm: 'audio/webm', weba: 'audio/webm', wav: 'audio/wav', mp3: 'audio/mpeg', m4a: 'audio/mp4', mp4: 'audio/mp4', aac: 'audio/aac',
  ogg: 'audio/ogg', oga: 'audio/ogg', opus: 'audio/ogg', flac: 'audio/flac', aiff: 'audio/aiff', aif: 'audio/aiff',
};

function mimeFor(audio: Blob, filename: string) {
  const ext = filename.toLowerCase().split('.').pop() || '';
  if (MIME[ext]) return MIME[ext];
  if (audio.type?.startsWith('audio/')) return audio.type.split(';')[0];
  return '';
}

async function geminiTranscribe(audio: Blob, filename: string, opts: { prompt?: string; language?: string; timeoutMs?: number }): Promise<Transcript> {
  if (!gcpConfigured()) throw new TranscribeUnavailable('Transcription is not configured on this server (no Google credentials).');
  const vocabulary = vocabularyFrom(opts.prompt || '');
  const deadline = Date.now() + (opts.timeoutMs ?? 30 * 60 * 1000);
  const mime = mimeFor(audio, filename);

  // Small, supported files go as they are. Video, unknown formats and long
  // recordings are converted to mono Opus (about 11 MB an hour) and split.
  let parts: { data: Buffer; mime: string }[];
  if (mime && audio.size <= INLINE_MAX) {
    parts = [{ data: Buffer.from(await audio.arrayBuffer()), mime }];
  } else {
    parts = await toOpusChunks(audio, filename);
  }

  const texts: string[] = [];
  let seconds = 0;
  for (const p of parts) {
    const left = deadline - Date.now();
    if (left <= 0) throw new Error('Transcription took too long. Try a shorter recording.');
    const r = await geminiOnce(p.data, p.mime, vocabulary, opts.language, left, gcpProject());
    texts.push(r.text);
    seconds += r.seconds;
  }
  const text = texts.filter(Boolean).join('\n\n').trim();
  return { text, segments: [], language: opts.language, duration: Math.round(seconds) };
}

// A key file carries its own project. With ADC there is none, so the firm's
// project comes from the container environment (VOICE_GCP_PROJECT, which the
// firm Compose file sets to GCP_PROJECT and the Type 3 startup script pins to
// the VM's own project).
const gcpProject = () => gcpKey()?.project_id || process.env.VOICE_GCP_PROJECT || '';

async function geminiOnce(data: Buffer, mimeType: string, vocabulary: string[], language: string | undefined, timeoutMs: number, project: string, attempt = 1): Promise<{ text: string; seconds: number }> {
  if (!project) throw new TranscribeUnavailable('Transcription is not configured on this server (no Google Cloud project).');
  const host = G_LOCATION === 'global' ? 'aiplatform.googleapis.com' : `${G_LOCATION}-aiplatform.googleapis.com`;
  const audioTranscriptionConfig: Record<string, unknown> = {};
  if (vocabulary.length) audioTranscriptionConfig.customVocabulary = vocabulary;
  if (language) audioTranscriptionConfig.languageCodes = [language];
  let res: Response;
  try {
    res = await fetch(`https://${host}/v1/projects/${project}/locations/${G_LOCATION}/publishers/google/models/${G_MODEL}:generateContent`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${await gcpToken()}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ contents: [{ role: 'user', parts: [{ inlineData: { mimeType, data: data.toString('base64') } }] }], generationConfig: { audioTranscriptionConfig } }),
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch (err: any) {
    if (err?.name === 'TimeoutError') throw new Error('Transcription took too long. Try a shorter recording.');
    throw new TranscribeUnavailable('Cannot reach the transcription service right now. Try again in a minute.');
  }
  if ((res.status === 429 || res.status >= 500) && attempt < 3) {
    await new Promise((r) => setTimeout(r, 2000 * attempt));
    return geminiOnce(data, mimeType, vocabulary, language, timeoutMs, project, attempt + 1);
  }
  const j: any = await res.json().catch(() => ({}));
  if (!res.ok) {
    // The status only: the error body can echo request details.
    throw new Error(res.status === 400 ? 'This recording could not be read. Try MP3, M4A, WAV or WebM.' : `Transcription failed (${res.status})`);
  }
  const partsOut: any[] = j?.candidates?.[0]?.content?.parts || [];
  const text = partsOut.map((p) => p?.audioTranscription?.text ?? p?.text ?? '').filter(Boolean).join(' ').trim();
  const audioTokens = (j?.usageMetadata?.promptTokensDetails || []).find((d: any) => d.modality === 'AUDIO')?.tokenCount || 0;
  return { text, seconds: audioTokens / AUDIO_TOKENS_PER_SECOND };
}

/** Convert anything ffmpeg can read to mono 16 kHz Opus, in pieces of at most CHUNK_SECONDS. */
export async function toOpusChunks(audio: Blob, filename: string): Promise<{ data: Buffer; mime: string }[]> {
  const dir = await mkdtemp(join(tmpdir(), 'cgpt-audio-'));
  try {
    const input = join(dir, `in${(filename.match(/\.[a-z0-9]{1,5}$/i)?.[0] || '.bin').toLowerCase()}`);
    await writeFile(input, Buffer.from(await audio.arrayBuffer()));
    await new Promise<void>((resolve, reject) => {
      const p = spawn('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-i', input, '-vn', '-ac', '1', '-ar', '16000', '-c:a', 'libopus', '-b:a', '24k', '-f', 'segment', '-segment_time', String(CHUNK_SECONDS), join(dir, 'part%03d.ogg')]);
      p.stderr.resume();
      p.on('error', () => reject(new TranscribeUnavailable('This recording needs converting, and ffmpeg is not installed on this server.')));
      p.on('close', (code) => (code === 0 ? resolve() : reject(new Error('This recording could not be read. Try MP3, M4A, WAV or WebM.'))));
    });
    const files = (await readdir(dir)).filter((f) => /^part\d+\.ogg$/.test(f)).sort();
    if (!files.length) throw new Error('No audio found in this file.');
    const out = [];
    for (const f of files) {
      const data = await readFile(join(dir, f));
      if (data.length > INLINE_MAX) throw new Error('This recording is too large to transcribe in one go. Split it and try again.');
      out.push({ data, mime: 'audio/ogg' });
    }
    return out;
  } finally {
    await rm(dir, { recursive: true, force: true }).catch(() => {});
  }
}

// ── Listening mode: who said what (diarization) ────────────────────────────

/** One speaker turn. Times are seconds from the start of the audio given (plus `offset`). */
export interface DiarizedSegment { speaker: string; start: number; end: number; text: string; lang: string }
export interface DiarizedTranscript { text: string; segments: DiarizedSegment[]; languages: string[]; duration: number }

const D_MODEL = process.env.TRANSCRIBE_DIARIZE_MODEL || 'gemini-3.5-flash';
const LANGS: Record<string, string> = {
  te: 'te', 'te-in': 'te', telugu: 'te', hi: 'hi', 'hi-in': 'hi', hindi: 'hi', en: 'en', 'en-in': 'en', 'en-us': 'en', english: 'en',
  mixed: 'mixed', 'code-mixed': 'mixed', code_mixed: 'mixed', tenglish: 'mixed', hinglish: 'mixed',
};

/** The language of a piece of text from its script: Telugu, Devanagari (Hindi), Latin (English), or mixed. */
export function scriptLanguage(text: string): string {
  const te = (text.match(/[ఀ-౿]/g) || []).length;
  const hi = (text.match(/[ऀ-ॿ]/g) || []).length;
  const la = (text.match(/[A-Za-z]/g) || []).length;
  const indic = Math.max(te, hi);
  if (!indic) return la ? 'en' : '';
  const main = te >= hi ? 'te' : 'hi';
  // A few English words in an Indic sentence (or the reverse) is code-mixed speech.
  return la >= 8 && la / (la + indic) >= 0.2 ? 'mixed' : main;
}

/** Romanised Hindi or Telugu (Latin letters), from common words; '' when it reads as English. Same words as the engine's romanisedLanguage. */
const ROMAN_HI = /\b(hai|hain|nahi|nahin|mera|meri|mere|mujhe|aap|aapka|kya|kyun|kaise|kab|tha|thi|diya|kiya|karo|kijiye|bataiye|sahab|ji|bhai|zameen|jameen|abhi|lekin|aur|wala|wali|gaya|gayi)\b/gi;
const ROMAN_TE = /\b(undi|ledu|ledhu|naa|naaku|maa|meeru|mee|cheppandi|vachindi|vachaaru|chesaru|chesindi|garu|enti|emi|ela|ekkada|eppudu|kaadu|avunu|andi|amma|nanna|abbayi|bhoomi|illu|kosam|tho|lo)\b/gi;
export function romanisedLanguage(text: string): 'hi' | 'te' | '' {
  const words = String(text || '').split(/\s+/).filter((w) => /[a-z]/i.test(w)).length;
  if (words < 3) return '';
  const hi = (text.match(ROMAN_HI) || []).length;
  const te = (text.match(ROMAN_TE) || []).length;
  const top = Math.max(hi, te);
  if (top < 2 || top / words < 0.15) return '';
  return te >= hi ? 'te' : 'hi';
}

function normLang(v: unknown, text: string): string {
  const k = String(v ?? '').trim().toLowerCase();
  const given = LANGS[k];
  // A turn in Telugu or Devanagari script is that language whatever the label says.
  const script = scriptLanguage(text);
  if (script === 'te' || script === 'hi') return script;
  // Latin letters labelled English (or not labelled) may be romanised Telugu or Hindi.
  if (!given || given === 'en' || given === 'mixed') return romanisedLanguage(text) || given || script || 'en';
  return given;
}

/** "Speaker A", "b", "speaker_0", "SPEAKER 2" -> "A", "B", "A", "C" (numbers count from 0, so none collide). */
export function speakerLabel(v: unknown): string {
  const s = String(v ?? '').trim().replace(/^speaker[\s_-]*/i, '').toUpperCase();
  if (/^[A-Z]$/.test(s)) return s;
  const n = Number(s);
  if (s && Number.isInteger(n) && n >= 0 && n < 26) return String.fromCharCode(65 + n);
  if (/^[A-Z][A-Z0-9 ]{0,19}$/.test(s)) return s;
  return 'A';
}

const num = (v: unknown): number | null => {
  if (typeof v === 'number' && Number.isFinite(v)) return v;
  if (typeof v !== 'string') return null;
  // "1:05.5", "65.5" or "65.5s"
  const m = /^(?:(\d+):)?(\d+(?:\.\d+)?)s?$/.exec(v.trim());
  return m ? (m[1] ? Number(m[1]) * 60 : 0) + Number(m[2]) : null;
};

const round = (n: number) => Math.round(n * 100) / 100;

/**
 * Speaker turns from a model reply: a JSON array, an object with `segments`
 * (Gemini, OpenAI diarized_json), or JSON inside a fenced block. Times are
 * shifted by `offset` (where this piece starts in the conversation). Turns
 * without words are dropped; a missing time continues from the last one.
 */
export function parseDiarized(raw: unknown, offset = 0): DiarizedSegment[] {
  let v: any = raw;
  if (typeof v === 'string') {
    const t = v.trim().replace(/^```(?:json)?\s*/i, '').replace(/\s*```$/, '');
    if (!t) return [];
    try { v = JSON.parse(t); } catch { return [{ speaker: 'A', start: round(offset), end: round(offset), text: t.replace(/\s+/g, ' '), lang: normLang('', t) }]; }
  }
  const list: any[] = Array.isArray(v) ? v : Array.isArray(v?.segments) ? v.segments : Array.isArray(v?.turns) ? v.turns : [];
  const out: DiarizedSegment[] = [];
  let last = 0;
  for (const s of list) {
    const text = String(s?.text ?? s?.transcript ?? '').replace(/\s+/g, ' ').trim();
    if (!text) continue;
    const start = Math.max(0, num(s?.start) ?? num(s?.start_time) ?? last);
    const end = Math.max(start, num(s?.end) ?? num(s?.end_time) ?? start);
    last = end;
    out.push({ speaker: speakerLabel(s?.speaker ?? s?.speaker_label), start: round(start + offset), end: round(end + offset), text, lang: normLang(s?.lang ?? s?.language, text) });
  }
  return out.sort((a, b) => a.start - b.start);
}

function diarized(segments: DiarizedSegment[], duration: number): DiarizedTranscript {
  const languages = [...new Set(segments.map((s) => s.lang).filter(Boolean))];
  return { text: segments.map((s) => `${s.speaker}: ${s.text}`).join('\n'), segments, languages, duration: round(Math.max(0, duration)) };
}

/** The prompt for one piece: what to return, names to spell right, and the labels already used. */
export function diarizePrompt(vocabulary: string[], context: { speaker: string; text: string }[] = []): string {
  const earlier = context.slice(-6).map((c) => `${c.speaker}: ${c.text.slice(0, 160)}`).join('\n');
  return [
    "Transcribe this recording of a conversation in an Indian lawyer's office, split into speaker turns.",
    'People speak Telugu, Hindi, English or a mix of them in one sentence. Write every word as spoken in its own script: Telugu in Telugu script, Hindi in Devanagari, English words in Latin letters. Never translate, summarise, correct or add words.',
    'Label each distinct voice with a capital letter (A, B, C and so on) in the order they first speak. One turn per change of speaker.',
    'For each turn give: speaker, start and end in seconds from the start of this recording, text, and lang (te, hi, en, or mixed when the turn mixes languages).',
    'If there is no speech, return an empty segments list.',
    ...(vocabulary.length ? [`Names and terms that may come up (spell them like this): ${vocabulary.slice(0, 60).join(', ')}.`] : []),
    ...(earlier ? [`This recording continues a conversation. The last turns before it were:\n${earlier}\nKeep the same letter for a voice that is clearly the same person continuing; otherwise use a new letter.`] : []),
  ].join('\n');
}

const SEGMENT_SCHEMA = {
  type: 'OBJECT',
  properties: {
    segments: {
      type: 'ARRAY',
      items: {
        type: 'OBJECT',
        properties: { speaker: { type: 'STRING' }, start: { type: 'NUMBER' }, end: { type: 'NUMBER' }, text: { type: 'STRING' }, lang: { type: 'STRING', enum: ['te', 'hi', 'en', 'mixed'] } },
        required: ['speaker', 'start', 'end', 'text', 'lang'],
      },
    },
  },
  required: ['segments'],
};

export interface DiarizeOptions {
  prompt?: string;
  /** The whole budget, every attempt included. */
  timeoutMs?: number;
  offset?: number;
  context?: { speaker: string; text: string }[];
  /**
   * A live piece (about 15 s): little thinking, a capped answer, and each
   * attempt cut off after `attemptMs` and asked again while the budget lasts.
   * A piece normally comes back in a few seconds; one stuck answer used to
   * take the whole 90 s budget.
   */
  piece?: boolean;
  attemptMs?: number;
}

/** A 15 s piece is a few hundred tokens of JSON; more than this is the model repeating itself. */
export const PIECE_MAX_TOKENS = 4096;
export const PIECE_ATTEMPT_MS = 35_000;

/**
 * Speech to text with speakers, for listening mode. `offset` shifts the times
 * (where this piece starts in the conversation); `context` is the last few
 * turns already transcribed, so a voice keeps its letter across pieces.
 */
export async function transcribeDiarized(audio: Blob, filename: string, opts: DiarizeOptions = {}): Promise<DiarizedTranscript> {
  const offset = opts.offset || 0;
  if (PROVIDER === 'gemini') return geminiDiarize(audio, filename, opts, offset);
  if (PROVIDER === 'openai-diarize') return openAiDiarize(audio, filename, opts, offset);
  // Whisper and plain OpenAI-compatible services have no speakers: one voice, A.
  const t = await transcribe(audio, filename, { prompt: opts.prompt, timeoutMs: opts.timeoutMs });
  const segs = (t.segments.length ? t.segments : t.text ? [{ start: 0, end: t.duration || 0, text: t.text }] : [])
    .map((s) => ({ speaker: 'A', start: round(s.start + offset), end: round(s.end + offset), text: s.text, lang: normLang(t.language, s.text) }));
  return diarized(segs, t.duration || (segs.at(-1)?.end ?? offset) - offset);
}

async function geminiDiarize(audio: Blob, filename: string, opts: DiarizeOptions, offset: number): Promise<DiarizedTranscript> {
  if (!gcpConfigured()) throw new TranscribeUnavailable('Transcription is not configured on this server (no Google credentials).');
  const project = gcpProject();
  if (!project) throw new TranscribeUnavailable('Transcription is not configured on this server (no Google Cloud project).');
  const deadline = Date.now() + (opts.timeoutMs ?? 10 * 60 * 1000);
  const mime = mimeFor(audio, filename);
  const parts = mime && audio.size <= INLINE_MAX ? [{ data: Buffer.from(await audio.arrayBuffer()), mime }] : await toOpusChunks(audio, filename);
  const prompt = diarizePrompt(vocabularyFrom(opts.prompt || ''), opts.context);
  const all: DiarizedSegment[] = [];
  let seconds = 0;
  for (const p of parts) {
    if (deadline - Date.now() <= 0) throw new Error(TOO_LONG);
    const r = await geminiDiarizeOnce(p.data, p.mime, prompt, project, { deadline, piece: !!opts.piece, attemptMs: opts.attemptMs ?? (opts.piece ? PIECE_ATTEMPT_MS : undefined) });
    const segs = parseDiarized(r.json, offset + seconds);
    all.push(...segs);
    seconds += r.seconds || (parts.length > 1 ? CHUNK_SECONDS : Math.max(0, (segs.at(-1)?.end ?? offset) - offset));
  }
  return diarized(all, seconds);
}

const TOO_LONG = 'Transcription took too long. Try a shorter recording.';
/** Set when the service refuses the thinking setting (a model without it): pieces go without it from then on. */
let thinkingRefused = false;
/** For tests. */
export function resetDiarizeState() { thinkingRefused = false; }

/**
 * One request, retried within the caller's deadline: a busy service (429,
 * 5xx) after a short wait, and a stuck answer (no reply within `attemptMs`)
 * at once. Every attempt gets only the time that is left, so the deadline
 * holds; before, each retry started a fresh full-length timeout.
 */
async function geminiDiarizeOnce(data: Buffer, mimeType: string, prompt: string, project: string, o: { deadline: number; piece: boolean; attemptMs?: number }, attempt = 1): Promise<{ json: unknown; seconds: number }> {
  const left = o.deadline - Date.now();
  if (left <= 0) throw new Error(TOO_LONG);
  const host = G_LOCATION === 'global' ? 'aiplatform.googleapis.com' : `${G_LOCATION}-aiplatform.googleapis.com`;
  const thinking = o.piece && !thinkingRefused;
  // A live piece: Gemini 3's default temperature (below 1 it can loop), little
  // thinking (a 15 s piece took 6 to 11 s with the default thinking, 2 to 3 s
  // with low, the same words), and a capped answer.
  const generationConfig = o.piece
    ? { responseMimeType: 'application/json', responseSchema: SEGMENT_SCHEMA, maxOutputTokens: PIECE_MAX_TOKENS, ...(thinking ? { thinkingConfig: { thinkingLevel: 'low' } } : {}) }
    : { temperature: 0, responseMimeType: 'application/json', responseSchema: SEGMENT_SCHEMA };
  let res: Response;
  try {
    res = await fetch(`https://${host}/v1/projects/${project}/locations/${G_LOCATION}/publishers/google/models/${D_MODEL}:generateContent`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${await gcpToken()}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        contents: [{ role: 'user', parts: [{ inlineData: { mimeType, data: data.toString('base64') } }, { text: prompt }] }],
        generationConfig,
      }),
      signal: AbortSignal.timeout(Math.min(left, o.attemptMs || left)),
    });
  } catch (err: any) {
    if (err?.name === 'TimeoutError') {
      // One stuck answer: ask again while there is time for it.
      if (attempt < 3 && o.deadline - Date.now() > 5_000) return geminiDiarizeOnce(data, mimeType, prompt, project, o, attempt + 1);
      throw new Error(TOO_LONG);
    }
    throw new TranscribeUnavailable('Cannot reach the transcription service right now. Try again in a minute.');
  }
  if (res.status === 400 && thinking) {
    thinkingRefused = true;
    return geminiDiarizeOnce(data, mimeType, prompt, project, o, attempt);
  }
  if ((res.status === 429 || res.status >= 500) && attempt < 3) {
    const wait = 2000 * attempt;
    if (o.deadline - Date.now() - wait > 1_000) {
      await new Promise((r) => setTimeout(r, wait));
      return geminiDiarizeOnce(data, mimeType, prompt, project, o, attempt + 1);
    }
  }
  const j: any = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(res.status === 400 ? 'This recording could not be read. Try MP3, M4A, WAV or WebM.' : `Transcription failed (${res.status})`);
  // A capped answer is cut off mid-JSON: not a transcript.
  if (j?.candidates?.[0]?.finishReason === 'MAX_TOKENS') throw new Error('The transcription came back incomplete.');
  const text = (j?.candidates?.[0]?.content?.parts || []).filter((p: any) => !p?.thought).map((p: any) => p?.text ?? '').join('').trim();
  const audioTokens = (j?.usageMetadata?.promptTokensDetails || []).find((d: any) => d.modality === 'AUDIO')?.tokenCount || 0;
  return { json: text, seconds: audioTokens / AUDIO_TOKENS_PER_SECOND };
}

async function openAiDiarize(audio: Blob, filename: string, opts: { prompt?: string; timeoutMs?: number }, offset: number): Promise<DiarizedTranscript> {
  const base = (process.env.TRANSCRIBE_URL || 'https://api.openai.com').replace(/\/$/, '');
  const fd = new FormData();
  fd.append('file', audio, filename);
  fd.append('model', process.env.TRANSCRIBE_MODEL || 'gpt-4o-transcribe-diarize');
  fd.append('response_format', 'diarized_json');
  fd.append('chunking_strategy', 'auto');
  let res: Response;
  try {
    res = await fetch(`${base}/v1/audio/transcriptions`, { method: 'POST', body: fd, headers: process.env.TRANSCRIBE_KEY ? { Authorization: `Bearer ${process.env.TRANSCRIBE_KEY}` } : {}, signal: AbortSignal.timeout(opts.timeoutMs ?? 10 * 60 * 1000) });
  } catch (err: any) {
    if (err?.name === 'TimeoutError') throw new Error('Transcription took too long. Try a shorter recording.');
    throw new TranscribeUnavailable('Cannot reach the transcription service right now. Try again in a minute.');
  }
  if (!res.ok) throw new Error(`Transcription failed (${res.status})`);
  const j: any = await res.json();
  const segs = parseDiarized(j, offset);
  return diarized(segs, Number(j?.duration) || (segs.at(-1)?.end ?? offset) - offset);
}

/**
 * Join recorded pieces (any formats ffmpeg reads, in order) into one mono
 * 16 kHz Opus file, for one consistent pass over the whole conversation.
 */
export async function joinAudio(pieces: { data: Buffer; name: string }[]): Promise<Buffer> {
  if (!pieces.length) throw new Error('No audio');
  const dir = await mkdtemp(join(tmpdir(), 'cgpt-join-'));
  try {
    const inputs: string[] = [];
    for (let i = 0; i < pieces.length; i++) {
      const p = join(dir, `in${String(i).padStart(4, '0')}${(pieces[i].name.match(/\.[a-z0-9]{1,5}$/i)?.[0] || '.bin').toLowerCase()}`);
      await writeFile(p, pieces[i].data);
      inputs.push(p);
    }
    const out = join(dir, 'all.ogg');
    const args = ['-hide_banner', '-loglevel', 'error', ...inputs.flatMap((p) => ['-i', p]), '-filter_complex', `${inputs.map((_, i) => `[${i}:a]`).join('')}concat=n=${inputs.length}:v=0:a=1[a]`, '-map', '[a]', '-ac', '1', '-ar', '16000', '-c:a', 'libopus', '-b:a', '24k', out];
    await new Promise<void>((resolve, reject) => {
      const p = spawn('ffmpeg', args);
      p.stderr.resume();
      p.on('error', () => reject(new TranscribeUnavailable('Joining the recording needs ffmpeg, which is not installed on this server.')));
      p.on('close', (code) => (code === 0 ? resolve() : reject(new Error('The recording pieces could not be joined.'))));
    });
    return await readFile(out);
  } finally {
    await rm(dir, { recursive: true, force: true }).catch(() => {});
  }
}
