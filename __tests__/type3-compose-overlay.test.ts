import { execFileSync, spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';

// Which firm Compose files a Type 3 VM uses.
//
// Type 1 and Type 2 keep the shared firm.compose.yml exactly as it is: a
// service-account key file mounted from $NS_HOME/secrets/gcp.json. A Type 3 VM
// has no key file and must use Application Default Credentials, so it also
// applies firm.type3.compose.yml, which empties
// GOOGLE_APPLICATION_CREDENTIALS and replaces that one mount with /dev/null.
//
// The overlay is selected by lib.sh from a marker file, not by an environment
// variable, so it also applies to upgrade, rollback, suspend, resume and
// destroy, and survives reboots.

const repo = path.resolve(fileURLToPath(new URL('..', import.meta.url)));
const deploy = path.join(repo, 'deploy', 'nyayasetu');
const base = readFileSync(path.join(deploy, 'firm.compose.yml'), 'utf8');
const overlay = readFileSync(path.join(deploy, 'firm.type3.compose.yml'), 'utf8');
const lib = readFileSync(path.join(deploy, 'lib.sh'), 'utf8');
const startup = readFileSync(path.join(deploy, 'terraform', 'scripts', 'startup.sh.tftpl'), 'utf8');

const count = (text: string, pattern: RegExp) => (text.match(pattern) || []).length;

describe('Type 1 and Type 2 keep the key-file Compose setup', () => {
  it('still mounts the service-account key and points every Google service at it', () => {
    // engine, voice and app: one environment value and one mount each.
    expect(count(base, /GOOGLE_APPLICATION_CREDENTIALS: \/secrets\/gcp\.json/g)).toBe(3);
    expect(count(base, /\$\{NS_HOME\}\/secrets\/gcp\.json:\/secrets\/gcp\.json:ro/g)).toBe(3);
  });
});

describe('Type 3 overlay', () => {
  it('covers the three services that call Google', () => {
    expect(count(overlay, /GOOGLE_APPLICATION_CREDENTIALS: ""/g)).toBe(3);
    expect(count(overlay, /\/dev\/null:\/secrets\/gcp\.json:ro/g)).toBe(3);
    for (const service of ['engine', 'voice', 'app']) {
      expect(overlay).toMatch(new RegExp(`^  ${service}:`, 'm'));
    }
  });

  it('is selected by a marker file, so every firm command uses it', () => {
    expect(lib).toMatch(/if \[ -f "\$NS_HOME\/\.gcp-adc" \]; then[\s\S]{0,400}firm\.type3\.compose\.yml/);
    expect(lib).toMatch(/docker compose -p "ns-\$sub" "\$\{files\[@\]\}"/);
  });

  it('is written by the Type 3 startup script before provisioning', () => {
    expect(startup).toMatch(/printf 'adc\\n' >"\$NS_HOME\/\.gcp-adc"/);
    expect(startup.indexOf('.gcp-adc')).toBeLessThan(startup.indexOf('./ns provision'));
    // The dead host path from the old script must not come back as a setting.
    expect(startup).not.toMatch(/^export GCP_JSON_HOST_PATH=/m);
    expect(startup).not.toMatch(/^export GOOGLE_APPLICATION_CREDENTIALS=/m);
  });

  it('checks the voice gateway through the public path Traefik serves', () => {
    expect(startup).toContain('/voice/healthz');
    expect(startup).toMatch(/\.credentials == "ok"/);
    expect(startup).toMatch(/^voice=\$VOICE_HEALTH$/m);
  });
});

const bash = spawnSync('bash', ['-c', 'echo ok'], { encoding: 'utf8' });
const hasBash = bash.status === 0;
// This machine's bash may be WSL, which needs /mnt/c instead of C:.
const isWsl = spawnSync('bash', ['-c', 'test -d /mnt/c'], { encoding: 'utf8' }).status === 0;
const posix = (p: string) => {
  const forward = p.replace(/\\/g, '/');
  if (!isWsl) return forward;
  const m = /^([A-Za-z]):\/(.*)$/.exec(forward);
  return m ? `/mnt/${m[1].toLowerCase()}/${m[2]}` : forward;
};

describe.skipIf(!hasBash)('compose_firm argument list', () => {
  it('adds the overlay only when the type 3 marker exists', () => {
    const dir = mkdtempSync(path.join(tmpdir(), 'ns-compose-'));
    mkdirSync(path.join(dir, 'firms', 'demo'), { recursive: true });
    writeFileSync(path.join(dir, 'firms', 'demo', '.env'), 'NS_VERSION=test\n');
    // The fake docker is created inside the shell, in its own /tmp, so it is
    // executable even when this test runs from Windows through WSL.
    writeFileSync(path.join(dir, 'run.sh'), [
      'set -euo pipefail',
      'export NS_HOME="$2"',
      'bin="$(mktemp -d)"',
      'printf \'#!/bin/sh\\nprintf "%%s\\\\n" "$@" > "$DOCKER_ARGS"\\n\' > "$bin/docker"',
      'chmod +x "$bin/docker"',
      'export PATH="$bin:$PATH"',
      'source "$1/deploy/nyayasetu/lib.sh"',
      'DOCKER_ARGS="$2/base.txt"; export DOCKER_ARGS; compose_firm demo config',
      'touch "$NS_HOME/.gcp-adc"',
      'DOCKER_ARGS="$2/adc.txt"; export DOCKER_ARGS; compose_firm demo config',
    ].join('\n'));
    const run = spawnSync('bash', [posix(path.join(dir, 'run.sh')), posix(repo), posix(dir)], { encoding: 'utf8' });
    expect(run.status, `stdout: ${run.stdout}\nstderr: ${run.stderr}`).toBe(0);

    const withoutMarker = readFileSync(path.join(dir, 'base.txt'), 'utf8').split('\n');
    expect(withoutMarker.some((arg) => arg.endsWith('/firm.compose.yml'))).toBe(true);
    expect(withoutMarker.some((arg) => arg.endsWith('/firm.type3.compose.yml'))).toBe(false);

    const withMarker = readFileSync(path.join(dir, 'adc.txt'), 'utf8').split('\n');
    expect(withMarker.some((arg) => arg.endsWith('/firm.type3.compose.yml'))).toBe(true);
    const baseIndex = withMarker.findIndex((arg) => arg.endsWith('/firm.compose.yml'));
    const overlayIndex = withMarker.findIndex((arg) => arg.endsWith('/firm.type3.compose.yml'));
    expect(baseIndex).toBeGreaterThanOrEqual(0);
    expect(baseIndex).toBeLessThan(overlayIndex);
  });
});

const dockerCompose = spawnSync('docker', ['compose', 'version'], { encoding: 'utf8' });

describe.skipIf(dockerCompose.status !== 0)('resolved Compose configuration', () => {
  it('keeps the key-file mount for a Type 1/2 firm and replaces only that mount for Type 3', () => {
    const dir = mkdtempSync(path.join(tmpdir(), 'ns-config-'));
    const required = [...new Set([...base.matchAll(/\$\{([A-Z0-9_]+):\?/g)].map((m) => m[1]))];
    const envFile = path.join(dir, 'firm.env');
    writeFileSync(envFile, [
      ...required.map((name) => `${name}=test-value`),
      'NS_VERSION=test',
      'NS_HOME=C:/ns-home',
      'DOMAIN=acme.example.test',
      'SUB=acme',
    ].join('\n'));
    const config = (files: string[]) => execFileSync('docker', [
      'compose', '-p', 'ns-test', ...files.flatMap((f) => ['-f', f]), '--env-file', envFile,
      'config', 'engine',
    ], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });

    const shared = config([path.join(deploy, 'firm.compose.yml')]);
    expect(shared).toContain('GOOGLE_APPLICATION_CREDENTIALS: /secrets/gcp.json');
    expect(shared).toContain('target: /secrets/gcp.json');
    expect(shared).toContain('engine_state');

    const type3 = config([path.join(deploy, 'firm.compose.yml'), path.join(deploy, 'firm.type3.compose.yml')]);
    expect(type3).toContain('GOOGLE_APPLICATION_CREDENTIALS: ""');
    expect(type3).toMatch(/source: \/dev\/null\s+target: \/secrets\/gcp\.json/);
    // Compose merges volumes by container path: the engine's own volume stays.
    expect(type3).toContain('engine_state');
  });
});
