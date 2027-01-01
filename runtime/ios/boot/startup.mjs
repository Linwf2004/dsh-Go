// autodisable8: iOS engine boot timing + boot cache.
//
// The shared composition strips runtime/boot/boot-cache.mjs out of the OHOS
// local-web variant, and iOS specialization drops the local-web preload
// entirely, so the iOS engine has never had the fs probe cache Android boots
// with: the plugin loader canonicalizes and probes the same read-only runtime
// tree thousands of times with no memo. This module is injected by
// tooling/ios/specialize-runtime.py as the first preload import; it installs
// that same cache rooted at the installed runtime tree (both the /var and
// /private/var spellings, since the loader may probe either) and records
// per-import timings for the rest of the preload chain.
//
// Nothing here may break startup: the preload wraps this import in try/catch,
// the cache install is best-effort, and DSH_GO_BOOT_CACHE=0 disables the
// cache (timing lines stay). Workers inherit the preload; only the main
// thread's `web` run does anything.
import { realpathSync } from 'node:fs';
import * as nodeModule from 'node:module';
import { fileURLToPath } from 'node:url';
import { isMainThread } from 'node:worker_threads';

if (isMainThread && process.argv[2] === 'web') {
  const t0 = performance.now();
  const log = (line) => {
    try { process.stderr.write(`[dsh-app] autodisable8 jsboot ${line}\n`); } catch { /* timing only */ }
  };
  // performance.now() here covers Node/V8 init plus the worker/platform
  // preloads that ran before this one; the marks below split the rest.
  let compileCache = 'off';
  try { compileCache = nodeModule.getCompileCacheDir?.() ? 'on' : 'off'; } catch { /* older Node */ }
  log(`t=${Math.round(t0)}ms preload-start compileCache=${compileCache}`);

  globalThis.__dshBootMark = async (name, load) => {
    const start = performance.now();
    try {
      return await load();
    } finally {
      log(`t=${Math.round(performance.now())}ms ${name}=${Math.round(performance.now() - start)}ms`);
    }
  };

  if (process.env.DSH_GO_BOOT_CACHE !== '0') {
    // boot-cache.mjs auto-installs on import with Android /opt roots when
    // argv[2] is `web`; suppress that, install explicitly with iOS roots,
    // then restore the environment exactly as found.
    const previous = process.env.DSH_GO_BOOT_CACHE;
    process.env.DSH_GO_BOOT_CACHE = '0';
    try {
      const { install } = await import('./boot-cache.mjs');
      const root = fileURLToPath(new URL('../../../', import.meta.url));
      const roots = [...new Set([root, realpathSync(root) + '/'])];
      install({ roots });
      log(`t=${Math.round(performance.now())}ms boot-cache roots=${roots.length}`);
    } catch {
      // Without the cache DSH just boots slower; never fail the launch.
    } finally {
      if (previous === undefined) delete process.env.DSH_GO_BOOT_CACHE;
      else process.env.DSH_GO_BOOT_CACHE = previous;
    }
  }
}
