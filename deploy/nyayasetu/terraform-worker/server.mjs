import { createServer } from 'node:http';
import { pathToFileURL } from 'node:url';
import { isPocketBaseId, isType3Operation, workerConfig } from './config.mjs';
import { verifyRequest } from './auth.mjs';

const MAX_BODY_BYTES = 4_096;

export function createWorkerApi({ worker, signingKey }) {
  return async (request, response) => {
    const send = (status, data) => {
      response.writeHead(status, {
        'content-type': 'application/json',
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
      });
      response.end(JSON.stringify(data));
    };

    const url = new URL(request.url || '/', 'http://worker.invalid');
    if (request.method === 'GET' && url.pathname === '/healthz' && !url.search) {
      return send(200, { ok: true });
    }

    let body;
    try {
      body = await readBody(request);
    } catch (error) {
      return send(error.message === 'body_too_large' ? 413 : 400, { error: 'invalid_request' });
    }
    const timestamp = request.headers['x-type3-timestamp'];
    const signature = request.headers['x-type3-signature'];
    if (!verifyRequest(signingKey, timestamp, request.method, request.url, body, signature)) {
      return send(401, { error: 'unauthorized' });
    }

    if (request.method === 'POST' && url.pathname === '/jobs' && !url.search) {
      let payload;
      try {
        payload = JSON.parse(body);
      } catch {
        return send(400, { error: 'invalid_request' });
      }
      if (
        !payload
        || typeof payload !== 'object'
        || Array.isArray(payload)
        || Object.keys(payload).length !== 2
        || !isPocketBaseId(payload.job_id)
        || !isType3Operation(payload.operation)
      ) return send(400, { error: 'invalid_request' });
      try {
        const result = await worker.enqueue(payload.job_id, payload.operation);
        return send(202, { id: payload.job_id, accepted: result.accepted, status: result.status || 'queued' });
      } catch {
        return send(400, { error: 'job_not_eligible' });
      }
    }

    const match = request.method === 'GET' && !url.search && url.pathname.match(/^\/jobs\/([a-z0-9]{15})$/);
    if (match) {
      try {
        return send(200, await worker.getStatus(match[1]));
      } catch {
        return send(404, { error: 'job_not_found' });
      }
    }
    return send(404, { error: 'not_found' });
  };
}

async function readBody(request) {
  const chunks = [];
  let bytes = 0;
  for await (const chunk of request) {
    bytes += chunk.length;
    if (bytes > MAX_BODY_BYTES) throw new Error('body_too_large');
    chunks.push(chunk);
  }
  return Buffer.concat(chunks).toString('utf8');
}

async function start() {
  const config = workerConfig();
  const [{ PocketBaseClient }, { GcsLockStore }, { GcpSecretManager }, { createTerraformExecutor, ensureWorkRoot }, { createWorkerCore }] = await Promise.all([
    import('./pocketbase.mjs'),
    import('./gcs-lock.mjs'),
    import('./secret-manager.mjs'),
    import('./terraform.mjs'),
    import('./worker-core.mjs'),
  ]);
  await ensureWorkRoot(config.workRoot);
  const pocketbase = new PocketBaseClient({
    baseUrl: config.pbUrl,
    email: config.pbEmail,
    password: config.pbPassword,
  });
  const locks = new GcsLockStore({ bucket: config.stateBucket });
  const secretManager = new GcpSecretManager({});
  const terraform = createTerraformExecutor({
    terraformRoot: config.terraformRoot,
    workRoot: config.workRoot,
    stateBucket: config.stateBucket,
    letsencryptEmail: config.letsencryptEmail,
    workerServiceAccountEmail: config.workerServiceAccountEmail,
    sourceBaseEnvSecret: config.sourceBaseEnvSecret,
    gitRef: config.gitRef,
    secretManager,
  });
  const worker = createWorkerCore({
    pocketbase,
    locks,
    terraform,
    config,
    logger: (event) => console.error(JSON.stringify(event)),
  });
  const server = createServer(createWorkerApi({ worker, signingKey: config.signingKey }));
  server.listen(config.listenPort, config.listenHost, () => {
    console.log(JSON.stringify({ event: 'type3_worker_listening', port: config.listenPort }));
  });
  const poll = setInterval(() => {
    void worker.poll().catch(() => console.error(JSON.stringify({ event: 'type3_poll_failed' })));
  }, config.pollMs);
  poll.unref?.();
  void worker.poll().catch(() => console.error(JSON.stringify({ event: 'type3_poll_failed' })));
  const stop = () => {
    clearInterval(poll);
    server.close(() => process.exit(0));
  };
  process.once('SIGTERM', stop);
  process.once('SIGINT', stop);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  start().catch(() => {
    console.error(JSON.stringify({ event: 'type3_worker_start_failed' }));
    process.exitCode = 1;
  });
}
