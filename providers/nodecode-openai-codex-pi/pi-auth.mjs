// SPDX-License-Identifier: MIT
// Private subprocess transport. stdout carries credentials ONLY to Nodecode's
// credential resolver, never to a model or a user-facing diagnostic. Do not run
// this helper by hand against a real store. Tests use synthetic stores only.
import { open, realpath, readFile, access, lstat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, join, dirname, isAbsolute, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { createRequire } from 'node:module';

export function piAuthPath(env = process.env, home = homedir()) {
  const configured = env.PI_CODING_AGENT_DIR?.trim();
  const directory = configured === '~' ? home : configured?.startsWith('~/')
    ? join(home, configured.slice(2)) : configured || join(home, '.pi/agent');
  return join(directory, 'auth.json');
}

function token(value) {
  if (typeof value !== 'string' || !value.trim() || /[\x00-\x20\x7f]/.test(value))
    throw Error('Invalid credential');
  return value;
}

function oauthProviderForAccount(account) {
  // The suffix selects an exact multi-pass store entry. Strip it ONLY for
  // OAuth-flow/wire dispatch, never for reads, refresh persistence or fallback.
  token(account);
  if (/^openai-codex(?:-[1-9][0-9]*)?$/.test(account)) return 'openai-codex';
  throw Error('Unsupported OAuth provider');
}

async function readStore(path) {
  // Bound the read itself, not merely the decoded string. No parser error or
  // filesystem exception is allowed to escape through the CLI's diagnostics.
  const file = await open(path, 'r');
  try {
    const buffer = Buffer.alloc(1048577);
    let length = 0;
    while (length < buffer.length) {
      const { bytesRead } = await file.read(buffer, length, buffer.length - length, null);
      if (!bytesRead) break;
      length += bytesRead;
    }
    if (length > 1048576) throw Error('Store too large');
    const store = JSON.parse(buffer.subarray(0, length).toString('utf8'));
    if (!store || typeof store !== 'object' || Array.isArray(store)) throw Error('Invalid store');
    return store;
  } finally { await file.close(); }
}

// The operator chooses exactly one installation. Do not search PATH.
export async function piPackageRoot() {
  const root = process.env.NODECODE_PI_PACKAGE_DIR;
  if (!root || !isAbsolute(root)) throw Error('Set NODECODE_PI_PACKAGE_DIR');
  const dir = await realpath(root);
  // Check the package and its pinned dependency before loading any code.
  await piAuthDirectory(dir);
  return dir;
}

export async function withPiReadLock(path, fn, wait = true) {
  // Pi writes in place under proper-lockfile, so even a bounded read must
  // participate in its lock protocol. A read never creates the store.
  await access(path);
  const root = await piPackageRoot();
  const lockfile = createRequire(join(root, 'package.json'))('proper-lockfile');
  const release = await lockfile.lock(path, { realpath: false, stale: 30000,
    // A Pi refresh may hold the lock for 15 seconds; match Pi's 30-second
    // lock-wait window rather than failing during an ordinary slow refresh.
    retries: wait ? { retries: 30, factor: 1, minTimeout: 1000, maxTimeout: 1000 } : 0 });
  try { return await fn(); } finally { await release(); }
}

// pi-ai exposes import-only entry points and no package.json export.
// Stay inside the selected Pi installation. A nested SDK takes precedence
// over a hoisted sibling, and a broken nested SDK must fail closed.
export async function piAuthDirectory(root) {
  const name = '@earendil-works/pi-ai';
  const manifest = async (dir) => JSON.parse(await readFile(join(dir, 'package.json'), 'utf8'));
  const agent = await manifest(root);
  if (agent.name !== '@earendil-works/pi-coding-agent') throw Error('Invalid Pi package');
  let directory = join(root, 'node_modules', name);
  try {
    await lstat(directory);
  } catch (error) {
    if (error.code !== 'ENOENT' || basename(dirname(root)) !== '@earendil-works' ||
        basename(root) !== 'pi-coding-agent') throw error;
    directory = join(dirname(root), 'pi-ai');
  }
  const sdk = await manifest(directory);
  const pin = agent.dependencies?.[name];
  if (sdk.name !== name || typeof pin !== 'string' || !pin || sdk.version !== pin)
    throw Error('Incompatible Pi AI package');
  return join(directory, 'dist', 'auth');
}

export async function refreshWithPi(provider, path) {
  oauthProviderForAccount(provider);
  // Pi owns locking, refresh-token rotation and persistence. Never copy
  // the grant into Nodecode or independently write a refreshed auth.json.
  const root = await piPackageRoot();
  const ai = await piAuthDirectory(await realpath(root));
  const load = (file) => import(pathToFileURL(file).href);
  const [{ AuthStorage }, { refreshStoredOAuthCredential }, module] = await Promise.all([
    load(join(root, 'dist/core/auth-storage.js')),
    load(join(ai, 'resolve.js')),
    load(join(ai, 'oauth', 'openai-codex.js')),
  ]);
  // AuthStorage.create can create a missing store: explicitly refuse that here.
  await access(path);
  const oauth = module.openaiCodexOAuth;
  return refreshStoredOAuthCredential(AuthStorage.create(path), provider, oauth,
    (credential) => Date.now() + 300000 >= credential.expires,
    AbortSignal.timeout(30000));
}

function codexAccountId(entry) {
  // One identity for transport and account-scoped state. Opaque legacy tokens
  // need stored metadata; a JWT and stored metadata must not disagree.
  let claimed;
  try {
    claimed = JSON.parse(Buffer.from(entry.access.split('.')[1] || '', 'base64url')
      .toString('utf8'))['https://api.openai.com/auth']?.chatgpt_account_id;
  } catch { /* an opaque legacy access token */ }
  if (claimed) {
    token(claimed);
    if (entry.accountId !== undefined && token(entry.accountId) !== claimed)
      throw Error('Inconsistent Codex account identity');
    return claimed;
  }
  return token(entry.accountId);
}

function validateOAuth(entry, provider) {
  if (entry?.type !== 'oauth' || !Number.isFinite(entry.expires)) throw Error('Invalid OAuth');
  token(entry.access);
  token(entry.refresh);
  oauthProviderForAccount(provider);
  codexAccountId(entry);
}

export async function resolvePiCredential(request, {
  refresh = refreshWithPi, env = process.env, withLock = withPiReadLock,
} = {}) {
  const { provider, probe = false, discover = false } = request;
  if (!discover) oauthProviderForAccount(provider);
  const path = resolve(request.path || piAuthPath(env));
  const store = await withLock(path, () => readStore(path), !discover);
  if (discover) {
    // Inventory is presence only. Never return grants, email, JWT claims or
    // account IDs, refresh anything, or wait behind a long-running writer.
    return { accounts: Object.keys(store).filter((key) =>
      /^openai-codex(?:-[1-9][0-9]*)?$/.test(key) && store[key]?.type === 'oauth').sort() };
  }
  let entry = Object.hasOwn(store, provider) ? store[provider] : undefined;
  validateOAuth(entry, provider);
  if (probe) return { type: 'oauth', available: true };
  if (Date.now() + 300000 >= entry.expires) entry = await refresh(provider, path);
  validateOAuth(entry, provider);
  if (Date.now() >= entry.expires) throw Error('Expired OAuth');
  return { key: entry.access, type: 'oauth', accountId: codexAccountId(entry) };
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  try {
    let input = '';
    for await (const chunk of process.stdin) {
      input += chunk;
      if (input.length > 16384) throw Error('Request too large');
    }
    const request = JSON.parse(input);
    if (request.packageRoot !== undefined) {
      if (typeof request.packageRoot !== 'string' || !isAbsolute(request.packageRoot))
        throw Error('Invalid package directory');
      process.env.NODECODE_PI_PACKAGE_DIR = request.packageRoot;
    }
    const result = await resolvePiCredential(request);
    process.stdout.write(JSON.stringify(result));
  } catch {
    // Do NOT print exception objects, JSON snippets, key values or OAuth HTTP
    // bodies. The parent also discards stderr; this remains safe in isolation.
    process.stderr.write('Pi authentication unavailable; check the Pi login and integration setup.\n');
    process.exitCode = 1;
  }
}
