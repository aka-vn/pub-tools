#!/usr/bin/env node
// Dependency-free free-port selection for the device installers.
// Imported as pure functions by tests; invoked as a CLI by install.ps1 and the
// bash installers. The CLI reads/writes only the PORT line of .env and never
// prints file contents, tokens or stack traces.

import { chmodSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const PORT_RANGE_ERROR = 'PORT must be an integer between 1 and 65535';
const DEFAULT_START = 3000;
const DEFAULT_MAX_PROBES = 1000;

/** Parse a TCP port from a number or numeric string. */
export function parsePort(value) {
  const numeric = typeof value === 'string' && value.trim() !== '' ? Number(value) : value;
  if (typeof numeric !== 'number' || !Number.isInteger(numeric) || numeric < 1 || numeric > 65535) {
    throw new TypeError(PORT_RANGE_ERROR);
  }
  return numeric;
}

function scanFrom(first, budget, isPortInUse, candidate, probes) {
  while (candidate <= 65535 && probes < budget) {
    const busy = isPortInUse(candidate);
    if (busy && typeof busy.then === 'function') {
      // The CLI probes with node:net, which is asynchronous; pure callers use
      // a synchronous predicate and get a synchronous number back.
      return busy.then((isBusy) => {
        if (!isBusy) return candidate;
        return scanFrom(first, budget, isPortInUse, candidate + 1, probes + 1);
      });
    }
    if (!busy) return candidate;
    candidate += 1;
    probes += 1;
  }
  throw new Error(
    `No free port found from ${first} after probing ${probes} port(s); set PORT manually in .env`,
  );
}

/**
 * Return the first free port at or above `start`, calling the injected
 * predicate once per candidate. The predicate makes the core pure and testable;
 * a Promise-returning predicate yields a Promise of the port (CLI use).
 */
export function selectPort({ start = DEFAULT_START, maxProbes = DEFAULT_MAX_PROBES, isPortInUse } = {}) {
  const first = parsePort(start);
  const budget = parsePort(maxProbes);
  if (typeof isPortInUse !== 'function') {
    throw new TypeError('isPortInUse must be a function');
  }
  return scanFrom(first, budget, isPortInUse, first, 0);
}

/** Replace every PORT= line; leave every other byte (including secrets) intact. */
export function withPort(envText, port) {
  const value = parsePort(port);
  const line = `PORT=${value}`;
  if (/^PORT=/m.test(envText)) {
    return envText.replace(/^PORT=[^\r\n]*/gm, line);
  }
  const separator = envText.length === 0 || envText.endsWith('\n') ? '' : '\n';
  return `${envText}${separator}${line}\n`;
}

function probePort(port) {
  return new Promise((resolveProbe, rejectProbe) => {
    const server = createServer();
    let settled = false;
    const finish = (busy) => {
      if (settled) return;
      settled = true;
      resolveProbe(busy);
    };
    server.once('error', (error) => {
      if (settled) return;
      settled = true;
      if (error && error.code === 'EADDRINUSE') resolveProbe(true);
      else rejectProbe(error);
    });
    server.once('listening', () => {
      server.close(() => finish(false));
    });
    server.listen({ host: '127.0.0.1', port, exclusive: true });
  });
}

function parseArgs(argv) {
  const options = { start: DEFAULT_START, json: false, env: undefined };
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === '--json') {
      options.json = true;
    } else if (arg === '--start' || arg === '--env') {
      const value = argv[index + 1];
      if (value === undefined || value.startsWith('--')) {
        throw new Error(`Missing value for ${arg}`);
      }
      if (arg === '--start') options.start = value;
      else options.env = value;
      index += 1;
    } else {
      throw new Error('Unknown argument (expected --start N, --env <path>, --json)');
    }
  }
  return options;
}

function readPortFromEnv(envPath) {
  let envText;
  try {
    envText = readFileSync(envPath, 'utf8');
  } catch (error) {
    if (error && error.code === 'ENOENT') return undefined;
    throw new Error('Unable to read .env file');
  }
  const match = envText.match(/^PORT=([^\r\n]*)$/m);
  return match ? parsePort(match[1]) : undefined;
}

function persistPort(envPath, port) {
  let envText;
  let mode = 0o600;
  try {
    envText = readFileSync(envPath, 'utf8');
    mode = statSync(envPath).mode & 0o777;
  } catch (error) {
    if (error && error.code === 'ENOENT') return;
    throw new Error('Unable to read .env file');
  }
  writeFileSync(envPath, withPort(envText, port), { mode });
  try {
    chmodSync(envPath, mode);
  } catch {
    // Best effort on platforms that do not implement chmod semantics.
  }
}

async function runCli(argv) {
  const options = parseArgs(argv);
  const fallback = parsePort(options.start);
  const envPath = options.env ? resolve(options.env) : undefined;
  const envPort = envPath ? readPortFromEnv(envPath) : undefined;
  const candidate = envPort ?? fallback;

  const selected = await selectPort({ start: candidate, isPortInUse: probePort });

  // Only rewrite .env when the resolved port moved; the PORT line is the only
  // line touched and the original file mode is retained.
  if (envPath && envPort !== undefined && selected !== envPort) {
    persistPort(envPath, selected);
  }

  process.stdout.write(`${options.json ? JSON.stringify({ port: selected }) : selected}\n`);
}

function isDirectInvocation() {
  const entry = process.argv[1];
  return Boolean(entry) && resolve(entry) === resolve(fileURLToPath(import.meta.url));
}

if (isDirectInvocation()) {
  runCli(process.argv.slice(2)).catch((error) => {
    const message = error instanceof Error ? error.message : 'Port selection failed';
    process.stderr.write(`${message}\n`);
    process.exitCode = 1;
  });
}
