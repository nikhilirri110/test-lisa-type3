// Gemini Live on Vertex AI (enterprise), server side only.
// ZDR posture enforced here: no session resumption (it stores the session for
// up to 24 h), no Google Search grounding, no request logging. The provider
// never logs audio, transcripts or tool payloads.
import WebSocket from 'ws';
import type { LiveEvent, LiveProvider, LiveSetup } from './provider.js';
import { config } from './config.js';
import { accessToken } from './auth.js';

function endpoint(location: string): string {
  const host =
    location === 'global' ? 'aiplatform.googleapis.com'
      : location === 'us' || location === 'eu' ? `aiplatform.${location}.rep.googleapis.com`
        : `${location}-aiplatform.googleapis.com`;
  return `wss://${host}/ws/google.cloud.aiplatform.v1.LlmBidiService/BidiGenerateContent`;
}

export class GeminiLiveProvider implements LiveProvider {
  readonly name = 'gemini-live';
  private ws: WebSocket | null = null;
  private ready = false;
  private queue: string[] = [];

  async connect(setup: LiveSetup, onEvent: (e: LiveEvent) => void): Promise<void> {
    const token = await accessToken();
    const model = `projects/${config.gcpProject}/locations/${config.gcpLocation}/publishers/google/models/${config.liveModel}`;
    const ws = new WebSocket(endpoint(config.gcpLocation), { headers: { Authorization: `Bearer ${token}` } });
    this.ws = ws;

    const speechConfig: Record<string, unknown> = { voiceConfig: { prebuiltVoiceConfig: { voiceName: setup.voice } } };
    if (setup.languageCode) speechConfig.languageCode = setup.languageCode;
    const inputTranscription: Record<string, unknown> = {};
    if (setup.languageHints.length) inputTranscription.languageCodes = setup.languageHints;

    const msg: Record<string, unknown> = {
      setup: {
        model,
        generationConfig: { responseModalities: ['AUDIO'], speechConfig },
        systemInstruction: { parts: [{ text: setup.systemInstruction }] },
        tools: setup.tools.length ? [{ functionDeclarations: setup.tools }] : [],
        inputAudioTranscription: inputTranscription,
        outputAudioTranscription: {},
        contextWindowCompression: { triggerTokens: setup.triggerTokens, slidingWindow: { targetTokens: setup.targetTokens } },
        ...(setup.recap?.length ? { historyConfig: { initialHistoryInClientContent: true } } : {}),
      },
    };

    await new Promise<void>((resolve, reject) => {
      const fail = (err: Error) => { reject(err); };
      ws.once('error', fail);
      ws.once('unexpected-response', (_req, res) => fail(new Error(`Vertex Live refused the connection (HTTP ${res.statusCode})`)));
      ws.once('open', () => {
        ws.off('error', fail);
        ws.send(JSON.stringify(msg));
        resolve();
      });
    });

    ws.on('message', (raw) => {
      let m: any;
      try { m = JSON.parse(raw.toString()); } catch { return; }
      if (m.setupComplete) {
        this.ready = true;
        if (setup.recap?.length) {
          ws.send(JSON.stringify({ clientContent: { turns: setup.recap.map((t) => ({ role: t.role, parts: [{ text: t.text }] })), turnComplete: false } }));
        }
        for (const q of this.queue.splice(0)) ws.send(q);
        onEvent({ type: 'ready' });
      }
      const sc = m.serverContent;
      if (sc) {
        for (const p of sc.modelTurn?.parts ?? []) {
          if (p.inlineData?.data) onEvent({ type: 'audio', pcm24k: Buffer.from(p.inlineData.data, 'base64') });
        }
        if (sc.inputTranscription?.text) onEvent({ type: 'input_transcript', text: sc.inputTranscription.text });
        if (sc.outputTranscription?.text) onEvent({ type: 'output_transcript', text: sc.outputTranscription.text });
        if (sc.interrupted) onEvent({ type: 'interrupted' });
        if (sc.turnComplete) onEvent({ type: 'turn_complete' });
      }
      if (m.toolCall?.functionCalls?.length) {
        onEvent({ type: 'tool_call', calls: m.toolCall.functionCalls.map((c: any) => ({ id: c.id, name: c.name, args: c.args || {} })) });
      }
      if (m.toolCallCancellation?.ids?.length) onEvent({ type: 'tool_cancel', ids: m.toolCallCancellation.ids });
      if (m.goAway) onEvent({ type: 'go_away', timeLeftMs: parseDuration(m.goAway.timeLeft) });
      if (m.usageMetadata) {
        const u = m.usageMetadata;
        onEvent({ type: 'usage', usage: { promptTokens: u.promptTokenCount || 0, responseTokens: u.responseTokenCount || u.candidatesTokenCount || 0, totalTokens: u.totalTokenCount || 0 } });
      }
      if (m.error) onEvent({ type: 'error', message: String(m.error.message || 'Vertex Live error').slice(0, 300) });
    });
    ws.on('close', (code, reason) => { this.ready = false; onEvent({ type: 'closed', code, reason: reason.toString().slice(0, 300) }); });
    ws.on('error', (err) => onEvent({ type: 'error', message: err.message.slice(0, 300) }));
  }

  private send(obj: unknown) {
    const s = JSON.stringify(obj);
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) return;
    if (!this.ready) { this.queue.push(s); return; }
    this.ws.send(s);
  }

  sendAudio(pcm16k: Buffer) {
    if (!this.ready) return; // drop mic audio until the session is up
    this.send({ realtimeInput: { audio: { mimeType: 'audio/pcm;rate=16000', data: pcm16k.toString('base64') } } });
  }

  sendImage(jpeg: Buffer) {
    this.send({ realtimeInput: { video: { mimeType: 'image/jpeg', data: jpeg.toString('base64') } } });
  }

  sendText(text: string) {
    this.send({ realtimeInput: { text } });
  }

  sendContext(text: string) {
    // turnComplete=false: added to the conversation without starting a reply.
    this.send({ clientContent: { turns: [{ role: 'user', parts: [{ text }] }], turnComplete: false } });
  }

  sendToolResults(results: { id: string; name: string; response: Record<string, unknown> }[]) {
    this.send({ toolResponse: { functionResponses: results } });
  }

  close() {
    try { this.ws?.close(1000, 'closed'); } catch { /* ignore */ }
    this.ws = null;
    this.ready = false;
  }
}

function parseDuration(d: unknown): number {
  const s = String(d ?? '');
  const n = parseFloat(s);
  return Number.isFinite(n) ? Math.round(n * 1000) : 60_000;
}
