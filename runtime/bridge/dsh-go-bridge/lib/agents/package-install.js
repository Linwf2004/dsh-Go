// Package-manager processes shared by local SDK and global CLI installation.
import { execFile, spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { accessSync, chmodSync, constants, existsSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, resolve, sep } from 'node:path';
import { gunzipSync } from 'node:zlib';
import { promisify } from 'node:util';
import { dedupePathEntries, injectNodeDir, pathKeyOf, splitPathEnv } from './cli-env.js';
import { cleanAgentDiagnostic } from './diagnostics.js';

const NPMJS = 'https://registry.npmjs.org/';
const MIRROR = 'https://registry.npmmirror.com/';
const NETWORK_ERRORS = new Set(['ETIMEDOUT', 'ESOCKETTIMEDOUT', 'ECONNRESET', 'ECONNREFUSED', 'ENOTFOUND', 'EAI_AGAIN', 'ENETUNREACH']);
const DOWNLOAD_ERRORS = new Set([...NETWORK_ERRORS, 'E502', 'E503', 'E504', 'ERR_PNPM_FETCH_502', 'ERR_PNPM_FETCH_503', 'ERR_PNPM_FETCH_504', 'ERR_SSL_WRONG_VERSION_NUMBER']);
const STOP_GRACE_MS = 1000;

/** Prefer JS entry points so Windows paths never pass through cmd.exe. */
export function managerCommand(name, { env = process.env } = {}) {
  const entries = name === 'npm' ? ['npm-cli.js'] : ['pnpm.mjs', 'pnpm.cjs'];
  const bin = dirname(process.execPath);
  const entryAt = directory => entries.map(entry => join(directory, 'node_modules', name, 'bin', entry)).find(existsSync);
  const bundled = entryAt(join(bin, '..', 'lib')) ?? entryAt(bin);
  // The Mac app carries its own Node and npm. Nothing may be installed into a signed bundle, and an
  // npm the person already has knows where its own globals go: that one comes first. npm takes that
  // place from the Node it runs on, so it must not run on ours.
  const inApp = /\.app\/Contents\//.test(bin);
  const outside = ['--prefix', join(homedir(), '.local')];
  if (bundled && !inApp) return { name, file: process.execPath, args: [bundled] };
  const rawPath = env[pathKeyOf(env)] ?? '';
  const pathDirs = splitPathEnv(rawPath);
  const home = homedir();
  const fallbackDirs = rawPath === '' ? [] : (process.platform === 'win32'
    ? [
      env.APPDATA && join(env.APPDATA, 'npm'),
      env.PNPM_HOME,
      env.LOCALAPPDATA && join(env.LOCALAPPDATA, 'pnpm'),
      env.VOLTA_HOME && join(env.VOLTA_HOME, 'bin'),
      join(home, '.volta', 'bin'),
      'C:\\Program Files\\nodejs',
    ]
    : [
      join(home, '.local', 'share', 'pnpm'),
      join(home, 'Library', 'pnpm'),
      join(home, '.volta', 'bin'),
      '/opt/homebrew/bin',
      '/usr/local/bin',
    ]).filter(Boolean);
  for (const directory of dedupePathEntries([...pathDirs, ...fallbackDirs])) {
    for (const suffix of process.platform === 'win32' ? ['.exe', '.cmd', '.bat', ''] : ['']) {
      const file = join(directory, `${name}${suffix}`);
      try {
        if (!statSync(file).isFile()) continue;
        accessSync(file, process.platform === 'win32' ? constants.F_OK : constants.X_OK);
        const target = realpathSync(file);
        if (/\.[cm]?js$/.test(target)) {
          if (!inApp) return { name, file: process.execPath, args: [target] };
          const node = join(directory, 'node');
          return existsSync(node)
            ? { name, file: node, args: [target] }
            : { name, file: process.execPath, args: [target, ...(name === 'npm' ? outside : [])] };
        }
        if (suffix === '.cmd' || suffix === '.bat') {
          const cli = entryAt(directory) ?? (name === 'pnpm' && join(directory, 'node_modules', 'corepack', 'dist', 'pnpm.js'));
          if (cli && existsSync(cli)) return { name, file: process.execPath, args: [cli] };
          continue;
        }
        return { name, file, args: [] };
      } catch { /* Another PATH entry may contain the command. */ }
    }
  }
  if (bundled) return { name, file: process.execPath, args: [bundled, ...outside] };
  return undefined;
}

const run = promisify(execFile);

async function stopWindowsManager(child, keep) {
  // Killing only the wrapper first loses the tree and can leave inherited pipes open.
  if (child.pid && child.exitCode === null && child.signalCode === null) {
    try {
      await run(join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'taskkill.exe'), ['/PID', String(child.pid), '/T', '/F'],
        { windowsHide: true, timeout: 5000 });
    } catch (error) {
      if (child.exitCode === null && child.signalCode === null) {
        keep(error.message);
        child.kill('SIGKILL');
      }
    }
  }
  child.stdout.destroy();
  child.stderr.destroy();
}

export function runManager(manager, args, { cwd, signal, onLine, env = process.env } = {}) {
  return new Promise(resolve => {
    const tail = [];
    let stdout = '', failureCode, lifecycle = false, child, killTimer, stopping, closed;
    const keep = raw => {
      const line = cleanAgentDiagnostic(raw);
      if (!line.trim()) return;
      failureCode = /^npm (?:ERR!|error) code ([A-Z0-9_]+)/.exec(line)?.[1]
        ?? /\b(ERR_PNPM_[A-Z0-9_]+)\b/.exec(line)?.[1] ?? failureCode;
      if (line.includes('ERR_PNPM_META_FETCH_FAIL')) {
        // This wrapper also covers non-network failures; only an explicit
        // network reason on the same error line permits a mirror attempt.
        failureCode = line.match(/\bE[A-Z_]+\b/g)?.find(code => NETWORK_ERRORS.has(code)) ?? failureCode;
      }
      lifecycle ||= /^npm (?:ERR!|error) command\b/.test(line) || /\b(?:ELIFECYCLE|ERR_PNPM_RECURSIVE_RUN_FIRST_FAIL)\b/.test(line);
      tail.push(line);
      if (tail.length > 20) tail.shift();
      onLine?.(line);
    };
    if (signal?.aborted) { resolve({ code: null, tail }); return; }
    const grouped = process.platform !== 'win32';
    try {
      child = spawn(manager.file, [...manager.args, ...args], { cwd, env: injectNodeDir(env), stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true, detached: grouped });
    } catch (error) {
      keep(error.message);
      resolve({ code: null, tail });
      return;
    }
    const terminate = name => {
      if (!child.pid) return;
      try {
        process.kill(-child.pid, name);
      } catch (error) { if (error.code !== 'ESRCH') keep(error.message); }
    };
    const groupAlive = () => {
      try { process.kill(-child.pid, 0); return true; } catch (error) { return error.code !== 'ESRCH'; }
    };
    const abort = () => {
      if (!grouped) { stopping = stopWindowsManager(child, keep); return; }
      terminate('SIGTERM');
      // Await close, even when the package manager ignores graceful shutdown.
      killTimer = setTimeout(() => {
        killTimer = undefined;
        terminate('SIGKILL');
        if (closed) resolve(closed);
      }, STOP_GRACE_MS);
      killTimer.unref?.();
    };
    signal?.addEventListener('abort', abort, { once: true });
    for (const [name, stream] of [['stdout', child.stdout], ['stderr', child.stderr]]) {
      let pending = '';
      const flush = () => { if (name === 'stdout' && pending.trim()) stdout = pending.trim(); keep(pending); pending = ''; };
      stream.setEncoding('utf8');
      stream.on('data', chunk => {
        const lines = chunk.split(/\r?\n/);
        for (let i = 0; i < lines.length; i += 1) {
          pending = (pending + lines[i]).slice(0, 4096);
          if (i < lines.length - 1) flush();
        }
      });
      stream.on('end', () => { if (pending) flush(); });
    }
    child.on('error', error => keep(error.message));
    child.on('close', async code => {
      signal?.removeEventListener('abort', abort);
      if (stopping) await stopping;
      closed = { code, tail, failureCode, lifecycle, stdout };
      // A cancelled manager can exit and leave the rest of its group running: kill that at the deadline.
      if (killTimer && child.pid && groupAlive()) { killTimer.ref?.(); return; }
      clearTimeout(killTimer);
      resolve(closed);
    });
  });
}

/** An explicit scoped or private registry stays authoritative. */
async function canUseMirror(manager, packages, options) {
  const scopes = new Set(packages.filter(pkg => pkg.name.startsWith('@')).map(pkg => pkg.name.split('/')[0]));
  for (const scope of scopes) {
    const result = await runManager(manager, ['config', 'get', `${scope}:registry`], options);
    if (result.code !== 0 || !['', 'undefined', 'null'].includes(result.stdout)) return false;
  }
  const registry = await runManager(manager, ['config', 'get', 'registry'], options);
  return registry.code === 0 && registry.stdout.replace(/\/?$/, '/') === NPMJS;
}

// autodisable8: the iOS payload ships NodeMobile + the composed runtime but
// no npm (composition only carries dsh's own dependencies), and the guest
// PATH has no npm either, so agent installs died at "npm was not found".
// Bootstrap the pinned npm once into ~/.local and run it on this Node.
const BOOTSTRAP_NPM_VERSION = '11.9.0';

function extractTarGz(buffer, destination) {
  const tar = gunzipSync(buffer);
  let offset = 0, longName;
  while (offset + 512 <= tar.length) {
    const header = tar.subarray(offset, offset + 512);
    if (header.every(byte => byte === 0)) break;
    const text = (start, length) => header.subarray(start, start + length).toString('utf8').replace(/\0.*$/s, '');
    const size = parseInt(text(124, 12).trim() || '0', 8) || 0;
    const type = String.fromCharCode(header[156] || 48);
    const prefix = text(345, 155);
    let name = longName ?? (prefix ? `${prefix}/${text(0, 100)}` : text(0, 100));
    longName = undefined;
    const body = tar.subarray(offset + 512, offset + 512 + size);
    offset += 512 + Math.ceil(size / 512) * 512;
    if (type === 'L') { longName = body.toString('utf8').replace(/\0.*$/s, ''); continue; }
    if (type === 'x') { // pax extended header: "<len> path=<name>\n" records
      const pax = body.toString('utf8').match(/(?:^|\n)\d+ path=([^\n]+)/);
      if (pax) longName = pax[1];
      continue;
    }
    if (type === 'g') continue;
    // npm tarballs have one root dir, usually package/ (DefinitelyTyped uses the package name).
    name = name.replace(/^\.\//, '').replace(/^[^/]+\//, '');
    if (!name || name.endsWith('/')) continue;
    const target = resolve(destination, name);
    if (target !== destination && !target.startsWith(destination + sep)) continue;
    if (type !== '0' && type !== '\0') continue;
    mkdirSync(dirname(target), { recursive: true });
    writeFileSync(target, body);
    const mode = parseInt(text(100, 8).trim() || '644', 8);
    if (mode & 0o111) { try { chmodSync(target, 0o755); } catch { /* JS entries run via Node anyway. */ } }
  }
}

async function bootstrapNpm({ signal, onProgress }) {
  const root = join(homedir(), '.local', 'share', 'dsh-go', `npm-${BOOTSTRAP_NPM_VERSION}`);
  const cli = join(root, 'bin', 'npm-cli.js');
  const manager = () => ({ name: 'npm', file: process.execPath, args: [cli, '--prefix', join(homedir(), '.local')] });
  if (existsSync(cli)) return manager();
  const urls = [
    `${NPMJS}npm/-/npm-${BOOTSTRAP_NPM_VERSION}.tgz`,
    `${MIRROR}npm/-/npm-${BOOTSTRAP_NPM_VERSION}.tgz`,
  ];
  let lastError;
  for (const url of urls) {
    try {
      onProgress?.({ stage: 'output', manager: 'npm', text: `autodisable8 bootstrap npm ${BOOTSTRAP_NPM_VERSION} from ${new URL(url).host}` });
      const response = await fetch(url, { signal });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const staging = `${root}.tmp-${process.pid}`;
      rmSync(staging, { recursive: true, force: true });
      mkdirSync(staging, { recursive: true });
      extractTarGz(Buffer.from(await response.arrayBuffer()), staging);
      if (!existsSync(join(staging, 'bin', 'npm-cli.js'))) throw new Error('npm tarball has no bin/npm-cli.js');
      rmSync(root, { recursive: true, force: true });
      mkdirSync(dirname(root), { recursive: true });
      renameSync(staging, root);
      onProgress?.({ stage: 'output', manager: 'npm', text: `autodisable8 bootstrap npm ready at ${cli}` });
      return manager();
    } catch (error) {
      lastError = error;
      if (signal?.aborted) throw error;
    }
  }
  throw lastError ?? new Error('npm bootstrap failed');
}

// autodisable9: on iOS the guest preload replaces child_process with a thrower
// (ERR_OHOS_NO_SPAWN), so the autodisable8 npm bootstrap downloaded fine and
// then died spawning npm-cli.js. Install without any OS child process instead:
// resolve the dependency tree from registry metadata, download tarballs
// (mirror fallback), verify integrity, extract with the tar reader above, and
// link bins. No lifecycle scripts run; packages whose optional platform
// binaries have no build for this host are skipped, not downloaded.
const parseVersion = text => {
  const match = /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?/.exec(String(text).trim());
  return match ? { parts: match.slice(1, 4).map(Number), pre: match[4] } : undefined;
};
const compareVersion = (a, b) => {
  for (let i = 0; i < 3; i += 1) if (a.parts[i] !== b.parts[i]) return a.parts[i] - b.parts[i];
  if (!a.pre && !b.pre) return 0;
  if (!a.pre) return 1;
  if (!b.pre) return -1;
  return a.pre < b.pre ? -1 : a.pre > b.pre ? 1 : 0;
};
function satisfies(version, range) {
  const parsed = parseVersion(version);
  if (!parsed) return false;
  return String(range).split('||').some(alternative => alternative.trim().split(/\s+/).filter(Boolean).every(token => {
    if (token === '*' || token === 'x' || token === 'latest') return true;
    const match = /^(\^|~|>=|<=|>|<|=)?v?(\d+|[xX*])(?:\.(\d+|[xX*]))?(?:\.(\d+|[xX*]))?(?:-([0-9A-Za-z.-]+))?$/.exec(token);
    if (!match) return false;
    const [, op = '=', major, minor, patch, pre] = match;
    if (major === 'x' || major === 'X' || major === '*') return true;
    const wild = value => value === undefined || value === 'x' || value === 'X' || value === '*';
    const base = { parts: [Number(major), wild(minor) ? 0 : Number(minor), wild(patch) ? 0 : Number(patch)], pre };
    const cmp = compareVersion(parsed, base);
    if (op === '^') return cmp >= 0 && parsed.parts[0] === base.parts[0]
      && (base.parts[0] !== 0 || parsed.parts[1] === base.parts[1]);
    if (op === '~') return cmp >= 0 && parsed.parts[0] === base.parts[0] && parsed.parts[1] === base.parts[1];
    if (op === '>=') return cmp >= 0;
    if (op === '<=') return cmp <= 0;
    if (op === '>') return cmp > 0;
    if (op === '<') return cmp < 0;
    if (wild(minor)) return parsed.parts[0] === base.parts[0];
    if (wild(patch)) return parsed.parts[0] === base.parts[0] && parsed.parts[1] === base.parts[1];
    return cmp === 0;
  }));
}

async function registryJson(path, signal) {
  let lastError;
  for (const base of [NPMJS, MIRROR]) {
    try {
      const response = await fetch(base + path, { signal, headers: { accept: 'application/json' } });
      if (!response.ok) throw new Error(`HTTP ${response.status} from ${new URL(base).host}`);
      return await response.json();
    } catch (error) {
      lastError = error;
      if (signal?.aborted) throw error;
    }
  }
  throw lastError;
}

const platformAllowed = (list, value) => !Array.isArray(list) || list.length === 0
  || (list.some(entry => entry === value) && !list.some(entry => entry === `!${value}`))
  || (!list.some(entry => !entry.startsWith('!')) && !list.some(entry => entry === `!${value}`));

async function installPackagesPure(packages, { directory, global, signal, onProgress }) {
  const tail = [];
  const line = text => {
    tail.push(text);
    if (tail.length > 40) tail.shift();
    onProgress?.({ stage: 'output', manager: 'pure', text });
  };
  const rootModules = global ? join(homedir(), '.local', 'lib', 'node_modules') : join(directory, 'node_modules');
  const packuments = new Map();
  const placed = new Map(); // name -> version at rootModules
  const queue = packages.map(pkg => ({ name: pkg.name, spec: pkg.version, optional: false, parentDir: undefined, top: true }));
  const installedTops = [];
  try {
    onProgress?.({ stage: 'starting', manager: 'pure' });
    line(`autodisable9 pure install (no spawn) platform=${process.platform} arch=${process.arch} into ${rootModules}`);
    while (queue.length > 0) {
      signal?.throwIfAborted();
      const item = queue.shift();
      let { name, spec } = item;
      if (spec?.startsWith('npm:')) { // alias: npm:<real-name>@<range>
        const alias = /^npm:(@[^@/]+\/[^@/]+|[^@/]+)(?:@(.+))?$/.exec(spec);
        if (!alias) throw new Error(`unsupported alias spec ${spec} for ${name}`);
        spec = alias[2] ?? 'latest';
        item.realName = alias[1];
      }
      const realName = item.realName ?? name;
      const existing = placed.get(name);
      if (existing && satisfies(existing, spec)) continue;
      // Resolve metadata for the exact version.
      let meta;
      if (parseVersion(spec) && !/^[~^<>=]/.test(spec)) {
        meta = await registryJson(`${encodeURIComponent(realName)}/${spec}`, signal);
      } else {
        if (!packuments.has(realName)) packuments.set(realName, await registryJson(encodeURIComponent(realName), signal));
        const packument = packuments.get(realName);
        const tagged = packument['dist-tags']?.[spec];
        const candidates = Object.keys(packument.versions ?? {}).filter(version => satisfies(version, spec));
        candidates.sort((a, b) => compareVersion(parseVersion(a), parseVersion(b)));
        const chosen = tagged && satisfies(tagged, spec) ? tagged : candidates.at(-1);
        if (!chosen) throw new Error(`no version of ${realName} satisfies ${spec}`);
        meta = packument.versions[chosen];
      }
      if (!platformAllowed(meta.os, process.platform) || !platformAllowed(meta.cpu, process.arch)) {
        const why = `os=${(meta.os ?? []).join('|') || 'any'} cpu=${(meta.cpu ?? []).join('|') || 'any'}, this host ${process.platform}/${process.arch}`;
        if (item.optional) { line(`autodisable9 skip optional ${name}@${meta.version} (${why}); native binary cannot run here`); continue; }
        throw new Error(`${name}@${meta.version} has no build for this host (${why})`);
      }
      const nest = existing && item.parentDir;
      const modulesDir = nest ? join(item.parentDir, 'node_modules') : rootModules;
      const destination = join(modulesDir, ...name.split('/'));
      const already = (() => {
        try { return JSON.parse(readFileSync(join(destination, 'package.json'), 'utf8')).version; } catch { return undefined; }
      })();
      if (already !== meta.version) {
        const tarball = meta.dist?.tarball;
        if (!tarball) throw new Error(`${name}@${meta.version} has no tarball`);
        let buffer, lastError;
        for (const url of [tarball, tarball.replace(NPMJS, MIRROR)]) {
          try {
            const response = await fetch(url, { signal });
            if (!response.ok) throw new Error(`HTTP ${response.status} from ${new URL(url).host}`);
            buffer = Buffer.from(await response.arrayBuffer());
            break;
          } catch (error) { lastError = error; if (signal?.aborted) throw error; }
        }
        if (!buffer) throw lastError ?? new Error(`download failed for ${name}`);
        const integrity = meta.dist?.integrity;
        if (integrity?.startsWith('sha512-')) {
          const digest = createHash('sha512').update(buffer).digest('base64');
          if (digest !== integrity.slice('sha512-'.length)) throw new Error(`integrity mismatch for ${name}@${meta.version}`);
        }
        const staging = `${destination}.tmp-${process.pid}`;
        rmSync(staging, { recursive: true, force: true });
        mkdirSync(staging, { recursive: true });
        extractTarGz(buffer, staging);
        if (!existsSync(join(staging, 'package.json'))) { rmSync(staging, { recursive: true, force: true }); throw new Error(`${name} tarball has no package.json`); }
        rmSync(destination, { recursive: true, force: true });
        mkdirSync(dirname(destination), { recursive: true });
        renameSync(staging, destination);
        line(`autodisable9 installed ${name}@${meta.version}`);
      }
      if (!nest) placed.set(name, meta.version);
      if (item.top) installedTops.push({ name, destination });
      const scripts = Object.keys(meta.scripts ?? {}).filter(script => ['preinstall', 'install', 'postinstall', 'prepare'].includes(script));
      if (scripts.length > 0) line(`autodisable9 lifecycle scripts skipped for ${name} (no spawn on iOS): ${scripts.join(', ')}`);
      for (const [dep, depSpec] of Object.entries(meta.dependencies ?? {})) {
        queue.push({ name: dep, spec: depSpec, optional: false, parentDir: destination });
      }
      for (const [dep, depSpec] of Object.entries(meta.optionalDependencies ?? {})) {
        if (!(dep in (meta.dependencies ?? {}))) queue.push({ name: dep, spec: depSpec, optional: true, parentDir: destination });
      }
    }
    if (global) {
      const binDir = join(homedir(), '.local', 'bin');
      mkdirSync(binDir, { recursive: true });
      for (const { name, destination } of installedTops) {
        const manifest = JSON.parse(readFileSync(join(destination, 'package.json'), 'utf8'));
        const bins = typeof manifest.bin === 'string' ? { [name.split('/').at(-1)]: manifest.bin } : (manifest.bin ?? {});
        for (const [binName, binPath] of Object.entries(bins)) {
          const target = join(destination, binPath);
          const link = join(binDir, binName);
          rmSync(link, { force: true });
          try {
            symlinkSync(target, link);
          } catch {
            writeFileSync(link, `#!/usr/bin/env node\nimport(${JSON.stringify(target)}).catch(error => { console.error(error?.message ?? error); process.exit(1); });\n`);
          }
          try { chmodSync(link, 0o755); } catch { /* detection also accepts the JS target */ }
          line(`autodisable9 linked ${link} -> ${target}`);
        }
        if (name === '@openai/codex' && process.platform === 'openharmony') {
          line('autodisable9 note: Codex JS entry installed, but its native binary has no iOS build (platform packages are linux/darwin/win32 only) and OS child processes are unavailable on iOS, so Codex cannot run on this iPhone; connect a computer host to use Codex.');
        }
      }
    }
    return { code: 0, tail, manager: { name: 'pure' } };
  } catch (error) {
    if (!signal?.aborted) {
      line(`autodisable9 pure install failed: ${cleanAgentDiagnostic(error?.message ?? String(error))}`);
      line(`autodisable9 diag platform=${process.platform} arch=${process.arch} execPath=${process.execPath} home=${homedir()} root=${rootModules}`);
    }
    return { code: null, tail, manager: { name: 'pure' } };
  }
}

const spawnUnavailable = () => process.platform === 'openharmony';

/** Completion is reported by the caller after checking its installed component. */
export async function installPackages(packages, { directory, global = false, signal, onProgress, env = process.env } = {}) {
  // autodisable9: spawning npm is impossible on iOS; go straight to pure files.
  if (spawnUnavailable()) return installPackagesPure(packages, { directory, global, signal, onProgress });
  let manager = managerCommand('npm', { env }) ?? (global ? undefined : managerCommand('pnpm', { env }));
  if (!manager) {
    try {
      manager = await bootstrapNpm({ signal, onProgress });
    } catch (error) {
      return { code: null, tail: [
        global ? 'npm was not found on this host.' : 'Neither npm nor pnpm was found on this host.',
        `autodisable8 bootstrap npm failed: ${cleanAgentDiagnostic(error?.message ?? String(error))}`,
        `autodisable8 diag platform=${process.platform} arch=${process.arch} execPath=${process.execPath} home=${homedir()} path=${env[pathKeyOf(env)] ?? ''}`,
      ] };
    }
  }
  const progress = (stage, details = {}) => onProgress?.({ stage, manager: manager.name, ...details });
  progress('starting');
  const options = { cwd: directory, signal, env };
  const mirror = await canUseMirror(manager, packages, options);
  const specs = packages.map(pkg => `${pkg.name}@${pkg.version}`);
  const args = global
    ? ['install', '--global', '--no-audit', '--no-fund', '--save-exact', '--include=optional', ...specs]
    : manager.name === 'npm'
      ? ['install', '--prefix', directory, '--no-audit', '--no-fund', '--omit=dev', '--save-exact', ...specs]
      : ['add', '--dir', directory, '--prod', '--save-exact', '--reporter=append-only', ...specs];
  const run = extra => runManager(manager, [...args, ...extra], { ...options, onLine: text => progress('output', { text }) });
  let result = await run([]);
  if (result.code !== 0 && result.tail?.some(text => text.includes('ERR_OHOS_NO_SPAWN'))) {
    return installPackagesPure(packages, { directory, global, signal, onProgress });
  }
  if (result.code !== 0 && mirror && !signal?.aborted && !result.lifecycle && DOWNLOAD_ERRORS.has(result.failureCode)) {
    progress('retrying', { registry: MIRROR });
    result = await run([`--registry=${MIRROR}`]);
  }
  return { ...result, manager };
}
