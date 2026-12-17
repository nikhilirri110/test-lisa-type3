// Nyaya Setu voice gateway: authenticates the Nyaya Setu pet with an app-minted ticket and
// relays audio and tool calls to the live voice model. Holds no matter data.
import { createServer } from 'node:http';
import { WebSocketServer } from 'ws';
import { config } from './config.js';
import { verifyTicket } from './ticket.js';
import { VoiceSession } from './session.js';
import { GeminiLiveProvider } from './gemini.js';
import { healthPayload } from './health.js';
import { PhoneSession, verifyPhoneTicket } from './phone.js';

let active = 0;
const UNAUTHORIZED = 'HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n';

// Liveness plus whether this gateway can actually reach Vertex. Traefik routes
// /voice/ without stripping the prefix, so the public check is /voice/healthz;
// /healthz stays for container-local probes.
const server = createServer((req, res) => {
  if (req.url === '/healthz' || req.url === '/voice/healthz') {
    void healthPayload(active).then((body) => {
      res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify(body));
    });
    return;
  }
  res.writeHead(404);
  res.end();
});

const wss = new WebSocketServer({ noServer: true, maxPayload: 1_000_000 });

server.on('upgrade', (req, socket, head) => {
  const url = new URL(req.url || '/', 'http://voice');
  // Phone line: Plivo opens the audio stream with a single-use ticket from the app's answer webhook.
  if (url.pathname === '/voice/phone') {
    const phone = verifyPhoneTicket(url.searchParams.get('t') || '', config.secret);
    if (!phone) {
      console.log('[phone] refused upgrade: bad, used or expired ticket');
      socket.write(UNAUTHORIZED);
      socket.destroy();
      return;
    }
    wss.handleUpgrade(req, socket, head, (ws) => {
      active++;
      ws.on('close', () => { active--; });
      void new PhoneSession(ws, phone.call, () => new GeminiLiveProvider()).start();
    });
    return;
  }
  const origin = String(req.headers.origin || '');
  const ticket = url.pathname === '/voice/ws' ? verifyTicket(url.searchParams.get('t') || '', config.secret) : null;
  if (!ticket || (origin && !config.allowedOrigins.includes(origin))) {
    // Origins are not personal data; logging the refusal reason makes "cannot connect" diagnosable.
    console.log(`[voice] refused upgrade: ${!ticket ? 'bad or expired ticket' : `origin ${origin.slice(0, 80)} not in VOICE_ALLOWED_ORIGINS`}`);
    socket.write('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n');
    socket.destroy();
    return;
  }
  wss.handleUpgrade(req, socket, head, (ws) => {
    active++;
    ws.on('close', () => { active--; });
    const session = new VoiceSession(ws, ticket, () => new GeminiLiveProvider());
    void session.start();
  });
});

// Last resort. A stray rejection is logged and the calls carry on; an uncaught
// exception leaves the process in an unknown state, so log it and exit for a restart.
process.on('unhandledRejection', (err: any) => console.error(`[voice] unhandled rejection: ${String(err?.stack || err?.message || err).slice(0, 500)}`));
process.on('uncaughtException', (err) => {
  console.error(`[voice] uncaught exception, exiting: ${String(err?.stack || err?.message || err).slice(0, 500)}`);
  server.close();
  setTimeout(() => process.exit(1), 1000).unref();
});

server.listen(config.port, () => {
  console.log(`[voice] gateway on :${config.port} -> ${config.liveModel} @ ${config.gcpLocation} (${config.gcpProject})`);
});
