#!/usr/bin/env node
// PC-side producer for the zwa-deploy.zip GitHub Release asset. Uses only the
// already-installed archiver/yauzl dependencies plus Node built-ins.
import { createWriteStream, mkdirSync } from 'node:fs';
import { existsSync, readdirSync, statSync } from 'node:fs';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { ZipArchive } from 'archiver';
import yauzl from 'yauzl';

const GITHUB_REPO_URL = 'https://github.com/aka-vn/pub-tools';

const REQUIRED = [
  'package.json',
  'package-lock.json',
  'vendor/node-sqlite-shim/package.json',
  'scripts/env-init.mjs',
  'scripts/installer-port.mjs',
  'scripts/launcher.sh',
  'scripts/launcher.ps1',
  'dist/ui/index.html',
  'dist/server/index.js',
  'dist/shared/zaloReactions.js',
];
const BUNDLE_ROOTS = ['package.json', 'package-lock.json', 'vendor/node-sqlite-shim', 'scripts', 'dist'];
const SKIP_DIRS = new Set(['node_modules', 'data', '.git', '.planning', 'src', 'test']);

/** Accept only relative, forward-slash, traversal-free names. */
export function isSafeEntry(name) {
  return (
    typeof name === 'string' &&
    name.length > 0 &&
    !name.includes('\\') &&
    !name.includes('\0') &&
    !name.startsWith('/') &&
    !name.startsWith('./') &&
    !/^[A-Za-z]:/.test(name) &&
    !name.split('/').some((part) => part === '' || part === '.' || part === '..')
  );
}

const isAllowedFile = (name) =>
  name === 'package.json' ||
  name === 'package-lock.json' ||
  name.startsWith('vendor/node-sqlite-shim/') ||
  name.startsWith('scripts/') ||
  name.startsWith('dist/');

const isForbiddenName = (name) =>
  name === '.env' ||
  name.startsWith('.env.') ||
  name.endsWith('.zip') ||
  name.split('/').some((part) => SKIP_DIRS.has(part));

/** Deterministically list the exact files that belong in the deploy bundle. */
export function planBundleEntries(root) {
  const base = resolve(root);
  const entries = [];

  const walk = (relativeDir) => {
    const directory = relativeDir ? join(base, ...relativeDir.split('/')) : base;
    const children = readdirSync(directory, { withFileTypes: true }).sort((a, b) =>
      a.name < b.name ? -1 : a.name > b.name ? 1 : 0,
    );
    for (const child of children) {
      const name = relativeDir ? `${relativeDir}/${child.name}` : child.name;
      if (!isSafeEntry(name)) {
        throw new Error(`Unsafe bundle entry name rejected: ${name}`);
      }
      if (child.isSymbolicLink()) {
        throw new Error(`Symlink entries are not allowed in the bundle: ${name}`);
      }
      if (child.isDirectory()) {
        if (SKIP_DIRS.has(child.name)) continue;
        walk(name);
      } else if (child.isFile()) {
        if (isForbiddenName(name)) continue;
        if (isAllowedFile(name)) entries.push(name);
      }
    }
  };

  for (const rootName of BUNDLE_ROOTS) {
    const target = join(base, ...rootName.split('/'));
    if (!existsSync(target)) continue;
    const stat = statSync(target);
    if (stat.isSymbolicLink()) throw new Error(`Symlink entries are not allowed in the bundle: ${rootName}`);
    if (stat.isDirectory()) walk(rootName);
    else if (isAllowedFile(rootName) && !isForbiddenName(rootName)) entries.push(rootName);
  }
  return entries.sort();
}

/** Fail before writing if the documented prebuilt inputs are incomplete. */
export function assertRequiredEntries(entries) {
  const present = new Set(entries);
  const missing = REQUIRED.filter((name) => !present.has(name));
  if (missing.length > 0) {
    throw new Error(`Missing required bundle input(s): ${missing.join(', ')}; run npm run build:phone first.`);
  }
}

async function writeBundle(root, entries, outPath) {
  mkdirSync(dirname(outPath), { recursive: true });
  const output = createWriteStream(outPath);
  const archive = new ZipArchive({ zlib: { level: 9 } });
  const finished = new Promise((resolveDone, rejectDone) => {
    output.on('close', resolveDone);
    output.on('error', rejectDone);
    archive.on('error', rejectDone);
    archive.on('warning', rejectDone);
  });
  archive.pipe(output);
  // Fixed timestamp/mode keep the archive reproducible across hosts.
  const metadata = { date: new Date('1980-01-01T00:00:00Z'), mode: 0o644 };
  for (const name of entries) {
    archive.file(join(root, ...name.split('/')), { name, ...metadata });
  }
  await archive.finalize();
  await finished;
}

function inspectBundle(outPath) {
  return new Promise((resolveInspect, rejectInspect) => {
    yauzl.open(outPath, { lazyEntries: true, validateEntrySizes: true }, (error, zip) => {
      if (error) {
        rejectInspect(error);
        return;
      }
      const names = [];
      zip.on('entry', (entry) => {
        if (!isSafeEntry(entry.fileName) || !isAllowedFile(entry.fileName) || isForbiddenName(entry.fileName)) {
          zip.close();
          rejectInspect(new Error(`Unsafe or forbidden entry in written archive: ${entry.fileName}`));
          return;
        }
        names.push(entry.fileName);
        zip.readEntry();
      });
      zip.on('end', () => resolveInspect(names));
      zip.on('error', rejectInspect);
      zip.readEntry();
    });
  });
}

function parseArgs(argv) {
  const options = { root: process.cwd(), out: undefined, list: false };
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === '--list') {
      options.list = true;
    } else if (arg === '--root' || arg === '--out') {
      const value = argv[index + 1];
      if (!value || value.startsWith('--')) throw new Error(`Missing value for ${arg}`);
      if (arg === '--root') options.root = value;
      else options.out = value;
      index += 1;
    } else {
      throw new Error('Unknown argument (expected --root <dir>, --out <file>, --list)');
    }
  }
  return options;
}

async function main(argv) {
  const options = parseArgs(argv);
  const root = resolve(options.root);
  const entries = planBundleEntries(root);
  assertRequiredEntries(entries);
  if (options.list) {
    process.stdout.write(`${entries.join('\n')}\n`);
    return;
  }
  const outPath = resolve(options.out ?? join(root, 'releases', 'zwa-deploy.zip'));
  await writeBundle(root, entries, outPath);
  const written = await inspectBundle(outPath);
  assertRequiredEntries(written);
  if (written.length !== entries.length) throw new Error('Written archive entry count does not match the plan.');
  const size = statSync(outPath).size;
  process.stdout.write(`${basename(outPath)}: ${written.length} files, ${size} bytes\n`);
  process.stdout.write(`Release repo: ${GITHUB_REPO_URL}\n`);
}

function isDirectInvocation() {
  const entry = process.argv[1];
  return Boolean(entry) && resolve(entry) === resolve(fileURLToPath(import.meta.url));
}

if (isDirectInvocation()) {
  main(process.argv.slice(2)).catch((error) => {
    const message = error instanceof Error ? error.message : 'Packaging failed';
    process.stderr.write(`${message}\n`);
    process.exitCode = 1;
  });
}
