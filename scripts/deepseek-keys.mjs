#!/usr/bin/env node
// DeepSeek platform API key routing and staged rollover.
//
// Usage:
//   scripts/deepseek-keys.mjs status [--json]
//   scripts/deepseek-keys.mjs usage [--days N] [--context ID]
//   scripts/deepseek-keys.mjs rollout [--context ID ...] [--force]
//   scripts/deepseek-keys.mjs rotate [--context ID ...]
//   scripts/deepseek-keys.mjs prune [--grace-days N] [--yes]
//   scripts/deepseek-keys.mjs delete-key TRACKING_ID [--yes]
//   scripts/deepseek-keys.mjs reencrypt
//   scripts/deepseek-keys.mjs add-context ID --key-name NAME --sops-file FILE --sops-key KEY
//
// Authentication is the logged-in DeepSeek platform browser session: the script
// drives the page over CDP (default 127.0.0.1:9222; starts a persistent-profile
// Chrome if none is running) and calls the platform endpoints from inside the
// page with the session token. Only log in in the browser once; the persistent
// profile keeps the session. Passwords/tokens/keys never reach the terminal.
//
// The manifest (deepseek-keys/manifest.json) mirrors ssh-keys/manifest.json:
// every context has an `active` platform key and `previous` keys kept for a
// grace period. `rollout` creates a new key, writes it into the context's own
// SOPS file via stdin, and moves the old key to `previous`; `prune` deletes
// expired `previous` keys on the platform. Existing host keys are untouched
// until `prune --yes` is run.
//
// shortcut: the platform key-management API is the internal web endpoint, not
// an officially documented API; if the endpoint changes, update callApi()
// paths/fields. There is no official key-management API yet.

import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync, renameSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const MANIFEST = join(REPO, "deepseek-keys", "manifest.json");
const PLATFORM = "https://platform.deepseek.com";
const HOST = "127.0.0.1";
const PORT = Number(process.env.DEEPSEEK_CDP_PORT || "9222");
const CDP = `http://${HOST}:${PORT}`;
const PROFILE = process.env.DEEPSEEK_CHROME_PROFILE || join(homedir(), ".config", "deepseek-keys-chrome");
const LOGIN_TIMEOUT = Number(process.env.DEEPSEEK_LOGIN_TIMEOUT || "300");

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const nowSec = () => Math.floor(Date.now() / 1000);

class Cdp {
  constructor(token, ws) {
    this.token = token;
    this.ws = ws;
    this.id = 1;
    this.pending = new Map();
    ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(typeof ev.data === "string" ? ev.data : String(ev.data));
      if (typeof msg.id !== "number") return;
      const p = this.pending.get(msg.id);
      if (!p) return;
      this.pending.delete(msg.id);
      if (msg.error) p.reject(new Error(msg.error.message || "CDP error"));
      else p.resolve(msg.result);
    });
    ws.addEventListener("close", () => {
      for (const p of this.pending.values()) p.reject(new Error("CDP connection closed"));
      this.pending.clear();
    });
  }
  send(method, params = {}) {
    const id = this.id++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }
  async eval(expression, awaitPromise = true) {
    const res = await this.send("Runtime.evaluate", {
      expression,
      awaitPromise,
      returnByValue: true,
      userGesture: true,
    });
    if (res.exceptionDetails) {
      const ex = res.exceptionDetails.exception;
      throw new Error(ex?.description || res.exceptionDetails.text || "page evaluation failed");
    }
    return res.result?.value;
  }
  close() {
    try { this.ws.close(); } catch {}
  }
}

async function cdpVersion() {
  try {
    const res = await fetch(`${CDP}/json/version`, { signal: AbortSignal.timeout(1500) });
    return res.ok ? await res.json() : null;
  } catch {
    return null;
  }
}

function findChrome() {
  const candidates = [
    process.env.CHROME_BIN,
    "google-chrome-stable",
    "google-chrome",
    "chromium",
    "chromium-browser",
  ].filter(Boolean);
  for (const bin of candidates) {
    if (bin.includes("/") && existsSync(bin)) return bin;
    if (!bin.includes("/") && spawnSync("bash", ["-lc", `command -v ${bin}`], { stdio: "ignore" }).status === 0) return bin;
  }
  return null;
}

async function ensureBrowser() {
  if (await cdpVersion()) return;
  const bin = findChrome();
  if (!bin) throw new Error("no Chrome/Chromium binary found; set CHROME_BIN or start a browser with remote debugging on port " + PORT);
  mkdirSync(PROFILE, { recursive: true });
  const child = spawn(
    bin,
    [
      `--remote-debugging-port=${PORT}`,
      "--remote-debugging-address=127.0.0.1",
      "--remote-allow-origins=*",
      `--user-data-dir=${PROFILE}`,
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-session-crashed-bubble",
      "--ozone-platform=x11",
      `${PLATFORM}/api_keys`,
    ],
    { detached: true, stdio: "ignore" },
  );
  child.unref();
  const deadline = Date.now() + 25000;
  while (Date.now() < deadline) {
    if (await cdpVersion()) return;
    await sleep(300);
  }
  throw new Error(`browser did not expose CDP on ${CDP}`);
}

async function openPlatformPage() {
  const list = await (await fetch(`${CDP}/json/list`)).json();
  let target = list.find((t) => t.type === "page" && (t.url || "").includes("platform.deepseek.com"));
  if (!target) {
    const res = await fetch(`${CDP}/json/new?${encodeURIComponent(PLATFORM + "/api_keys")}`, { method: "PUT" });
    if (!res.ok) throw new Error("could not open a platform.deepseek.com tab in the CDP browser");
    target = await res.json();
  }
  const ws = new WebSocket(target.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("timed out connecting to the browser tab")), 15000);
    ws.addEventListener("open", () => { clearTimeout(timer); resolve(); });
    ws.addEventListener("error", () => { clearTimeout(timer); reject(new Error("could not connect to the browser tab")); });
  });
  const page = new Cdp(target.id, ws);
  return page;
}

async function ensureLoggedIn(page) {
  let announced = false;
  const deadline = Date.now() + LOGIN_TIMEOUT * 1000;
  for (;;) {
    let state;
    try {
      state = await page.eval(`({url: location.href, hasToken: !!(localStorage.getItem('userToken')), host: location.host})`);
    } catch {
      state = null;
    }
    if (state && state.host === "platform.deepseek.com" && state.hasToken && !state.url.includes("/sign_in")) return;
    if (!state || state.host !== "platform.deepseek.com") {
      await page.eval(`location.href = ${JSON.stringify(PLATFORM + "/api_keys")}`).catch(() => {});
      await sleep(1000);
      continue;
    }
    if (!announced) {
      console.error("Log in at platform.deepseek.com in the browser window; waiting for the session...");
      announced = true;
    }
    if (Date.now() > deadline) throw new Error("login not completed before timeout");
    await sleep(2000);
  }
}

// Run a platform API call inside the logged-in page so cookies/session and WAF
// state stay in the browser, never in Node argv/logs.
async function callApi(page, method, path, body) {
  const expr = `(async () => {
    const raw = localStorage.getItem('userToken');
    const tok = raw ? JSON.parse(raw).value : null;
    if (!tok) return JSON.stringify({code: 40002, msg: 'Missing Token'});
    const init = {method: ${JSON.stringify(method)}, credentials: 'include',
      headers: {Authorization: 'Bearer ' + tok, ...(${body !== undefined} ? {'Content-Type': 'application/json'} : {})}};
    ${body !== undefined ? `init.body = JSON.stringify(${JSON.stringify(body)});` : ""}
    const res = await fetch(${JSON.stringify(path)}, init);
    return JSON.stringify({status: res.status, body: await res.text()});
  })()`;
  let outer;
  for (let attempt = 0; ; attempt++) {
    const raw = await page.eval(expr).catch(() => null);
    if (raw) {
      try {
        outer = JSON.parse(raw);
      } catch {
        outer = null;
      }
    }
    if (outer && outer.status !== 202 && outer.body) break;
    if (attempt >= 4) throw new Error(`platform API ${path}: rate-limited/challenge (HTTP ${outer?.status ?? "?"})`);
    // AWS WAF answers empty 202 challenges; reload the page so its JS refreshes
    // the token challenge, then retry.
    await sleep(3000 + attempt * 2000);
    await page.eval("location.reload()").catch(() => {});
    await sleep(4000);
  }
  if (outer.code) throw new Error(`platform API ${path}: ${outer.msg || "error " + outer.code}`);
  const resp = JSON.parse(outer.body);
  if (resp.code !== 0) throw new Error(`platform API ${path}: ${resp.msg || "code " + resp.code}${resp.toast?.content ? " (" + resp.toast.content + ")" : ""}`);
  const data = resp.data ?? {};
  if (data && typeof data === "object" && "biz_code" in data && data.biz_code !== 0) {
    const msg = data.biz_msg || data.biz_toast?.content || `biz_code ${data.biz_code}`;
    throw new Error(`platform API ${path}: ${msg}`);
  }
  return data && typeof data === "object" && "biz_data" in data ? data.biz_data : data;
}

async function listKeys(page) {
  const data = await callApi(page, "GET", "/api/v0/users/get_api_keys");
  return Array.isArray(data.api_keys) ? data.api_keys : [];
}

async function createKey(page, name) {
  const data = await callApi(page, "POST", "/api/v0/users/edit_api_keys", {
    action: "create",
    name,
    redacted_key: null,
    created_at: null,
    tracking_id: null,
  });
  const key = data.api_key ?? data;
  if (!key || !key.sensitive_id || !key.tracking_id) throw new Error("create response did not include the new API key");
  return key;
}

async function deleteKey(page, entry) {
  await callApi(page, "POST", "/api/v0/users/edit_api_keys", {
    action: "delete",
    name: null,
    redacted_key: entry.redactedKey,
    created_at: entry.createdAt,
    tracking_id: entry.trackingId,
  });
}

function redact(key) {
  if (key.length <= 12) return key.slice(0, 4) + "***";
  return `${key.slice(0, 8)}*****${key.slice(-4)}`;
}

function usageRange(days) {
  const tz = -new Date().getTimezoneOffset() * 60;
  const now = nowSec();
  const dayStart = Math.floor((now + tz) / 86400) * 86400 - tz;
  const end = dayStart + 86400;
  const start = end - days * 86400;
  return { start, end, tz };
}

async function usageByKey(page, days) {
  const { start, end, tz } = usageRange(days);
  const q = `?start=${start}&end=${end}&tz=${tz}`;
  const [costRaw, amountRaw] = await Promise.all([
    callApi(page, "GET", `/api/v0/usage/by_api_key/cost${q}`),
    callApi(page, "GET", `/api/v0/usage/by_api_key/amount${q}`),
  ]);
  const byId = new Map();
  const touch = (apiKey) => {
    const id = apiKey?.tracking_id || "(unknown)";
    if (!byId.has(id)) {
      byId.set(id, {
        trackingId: id,
        name: apiKey?.name || "(unknown)",
        redactedKey: apiKey?.sensitive_id || "",
        cost: 0,
        currency: "USD",
        tokens: 0,
      });
    }
    return byId.get(id);
  };
  for (const currencyBlock of costRaw?.data || []) {
    const currency = currencyBlock.currency || "USD";
    for (const series of currencyBlock.series || []) {
      const entry = touch(series.api_key);
      entry.currency = currency;
      for (const bucket of series.buckets || []) {
        entry.cost += Number(bucket.cost || 0);
      }
    }
  }
  for (const series of amountRaw?.series || []) {
    const entry = touch(series.api_key);
    for (const bucket of series.buckets || []) {
      const usage = bucket.usage || {};
      entry.tokens += Number(usage.PROMPT_CACHE_HIT_TOKEN || 0)
        + Number(usage.PROMPT_CACHE_MISS_TOKEN || 0)
        + Number(usage.RESPONSE_TOKEN || 0);
    }
  }
  return [...byId.values()].sort((a, b) => b.cost - a.cost || a.name.localeCompare(b.name));
}

function loadManifest() {
  return JSON.parse(readFileSync(MANIFEST, "utf8"));
}

function saveManifest(manifest) {
  const tmp = MANIFEST + ".tmp";
  writeFileSync(tmp, JSON.stringify(manifest, null, 2) + "\n");
  renameSync(tmp, MANIFEST);
}

// Always encrypt from the plaintext key in memory with the file's target-only
// recipients. Never use `sops set`/decrypt here: l-esp is not a recipient of
// another box's key file, so rotation must not require decrypting it.
function sopsWriteSecret(file, key, value) {
  const path = join(REPO, file);
  mkdirSync(dirname(path), { recursive: true });
  const input = `${key}: ${JSON.stringify(value)}\n`;
  const res = spawnSync(
    "sops",
    ["encrypt", "--input-type", "yaml", "--output-type", "yaml", "--filename-override", file],
    { cwd: REPO, input, encoding: "utf8", stdio: ["pipe", "pipe", "pipe"] },
  );
  if (res.status !== 0) {
    // Do not add l-esp as a recipient to make encryption work. Fall back to a
    // mode-0600 temporary secret the operator can provision manually.
    const tmp = `/tmp/deepseek-${file.replace(/[^A-Za-z0-9_.-]/g, "_")}.${nowSec()}.secret`;
    writeFileSync(tmp, value + "\n", { mode: 0o600 });
    throw new Error(`sops encrypt failed for ${file}; l-esp was NOT added as recipient. Temporary secret (0600): ${tmp}`);
  }
  const tmp = path + ".tmp";
  writeFileSync(tmp, res.stdout, { mode: 0o644 });
  renameSync(tmp, path);
}

function parseArgs(argv) {
  const args = { _: [], context: [], yes: false, json: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--days") args.days = Number(argv[++i]);
    else if (a === "--context") args.context.push(argv[++i]);
    else if (a === "--grace-days") args.graceDays = Number(argv[++i]);
    else if (a === "--key-name") args.keyName = argv[++i];
    else if (a === "--sops-file") args.sopsFile = argv[++i];
    else if (a === "--sops-key") args.sopsKey = argv[++i];
    else if (a === "--yes") args.yes = true;
    else if (a === "--force") args.force = true;
    else if (a === "--json") args.json = true;
    else if (a === "-h" || a === "--help") args.help = true;
    else if (a.startsWith("-")) throw new Error(`unknown option ${a}`);
    else args._.push(a);
  }
  return args;
}

function usage() {
  console.log(`Usage:
  deepseek-keys.mjs status [--json]
  deepseek-keys.mjs usage [--days N] [--context ID]
  deepseek-keys.mjs rollout [--context ID ...] [--force]
  deepseek-keys.mjs rotate [--context ID ...]
  deepseek-keys.mjs prune [--grace-days N] [--yes]
  deepseek-keys.mjs delete-key TRACKING_ID [--yes]
  deepseek-keys.mjs reencrypt
  deepseek-keys.mjs add-context ID --key-name NAME --sops-file FILE --sops-key KEY`);
}

async function withPage(fn, { needsLogin = true } = {}) {
  await ensureBrowser();
  const page = await openPlatformPage();
  try {
    if (needsLogin) await ensureLoggedIn(page);
    return await fn(page);
  } finally {
    page.close();
  }
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  const cmd = args._[0];
  if (args.help || !cmd) return usage();
  const manifest = loadManifest();
  const contexts = manifest.contexts || {};

  if (cmd === "status") {
    const keys = await withPage((page) => listKeys(page));
    const byTracking = new Map(keys.map((k) => [k.tracking_id, k]));
    const out = { contexts: {}, unmanaged: [] };
    for (const [id, ctx] of Object.entries(contexts)) {
      const active = ctx.active ? byTracking.get(ctx.active.trackingId) || null : null;
      out.contexts[id] = {
        keyName: ctx.keyName,
        sopsFile: ctx.sopsFile,
        sopsKey: ctx.sopsKey,
        active: ctx.active ? { ...ctx.active, present: !!active } : null,
        previous: (ctx.previous || []).map((p) => ({ ...p, present: byTracking.has(p.trackingId) })),
      };
    }
    const managed = new Set(Object.values(contexts).flatMap((c) => [c.active?.trackingId, ...(c.previous || []).map((p) => p.trackingId)]).filter(Boolean));
    out.unmanaged = keys.filter((k) => !managed.has(k.tracking_id)).map((k) => ({ name: k.name, trackingId: k.tracking_id, redactedKey: k.sensitive_id, createdAt: k.created_at, lastUse: k.last_use }));
    if (args.json) return console.log(JSON.stringify(out, null, 2));
    for (const [id, c] of Object.entries(out.contexts)) {
      console.log(`${id.padEnd(18)} key=${c.keyName.padEnd(18)} sops=${c.sopsFile}#${c.sopsKey}`);
      if (c.active) console.log(`  active   ${c.active.trackingId} ${c.active.redactedKey || ""} created=${new Date(c.active.createdAt * 1000).toISOString().slice(0, 10)} present=${c.active.present}`);
      else console.log("  active   (none yet)");
      for (const p of c.previous) console.log(`  previous ${p.trackingId} ${p.redactedKey || ""} retired=${p.retiredAt ? new Date(p.retiredAt * 1000).toISOString().slice(0, 10) : "-"} present=${p.present}`);
    }
    if (out.unmanaged.length) {
      console.log("\nUnmanaged platform keys:");
      for (const k of out.unmanaged) console.log(`  ${String(k.name).padEnd(22)} ${k.trackingId} ${k.redactedKey}`);
    }
    return;
  }

  if (cmd === "usage") {
    const days = args.days || 30;
    const rows = await withPage((page) => usageByKey(page, days));
    const contextByTracking = new Map();
    for (const [id, c] of Object.entries(contexts)) {
      if (c.active) contextByTracking.set(c.active.trackingId, id);
      for (const p of c.previous || []) contextByTracking.set(p.trackingId, id);
    }
    const filtered = args.context.length
      ? rows.filter((r) => {
          const id = contextByTracking.get(r.trackingId);
          return id && args.context.includes(id);
        })
      : rows;
    if (args.json) return console.log(JSON.stringify(filtered, null, 2));
    console.log(`DeepSeek usage, last ${days} days (local time):`);
    console.log(`${"context".padEnd(18)} ${"key".padEnd(20)} ${"cost".padStart(12)} ${"tokens".padStart(14)}  tracking`);
    let total = 0;
    for (const r of filtered) {
      total += r.cost;
      const id = contextByTracking.get(r.trackingId) || "(unmanaged)";
      console.log(`${id.padEnd(18)} ${String(r.name).padEnd(20)} ${(r.cost.toFixed(4) + " " + r.currency).padStart(12)} ${String(r.tokens).padStart(14)}  ${r.trackingId}`);
    }
    console.log(`\nTotal: $${total.toFixed(4)}`);
    return;
  }

  if (cmd === "reencrypt") {
    // Migration helper: re-encrypt existing target files to the current
    // .sops.yaml recipients. Only works while l-esp can still decrypt the old
    // file; after target-only encryption it cannot.
    for (const [id, ctx] of Object.entries(contexts)) {
      const path = join(REPO, ctx.sopsFile);
      if (!existsSync(path)) continue;
      const dec = spawnSync("sops", ["decrypt", "--input-type", "yaml", "--output-type", "json", path], {
        cwd: REPO, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"],
      });
      if (dec.status !== 0) throw new Error(`cannot decrypt ${ctx.sopsFile} for reencrypt (expected if l-esp is already not a recipient)`);
      const plain = JSON.parse(dec.stdout);
      const value = plain[ctx.sopsKey];
      if (typeof value !== "string" || !value) throw new Error(`${ctx.sopsFile} has no ${ctx.sopsKey}`);
      sopsWriteSecret(ctx.sopsFile, ctx.sopsKey, value);
      console.log(`reencrypted ${id} -> ${ctx.sopsFile} (target-only recipients)`);
    }
    return;
  }

  if (cmd === "add-context") {
    const id = args._[1];
    if (!id || !args.keyName || !args.sopsFile || !args.sopsKey) throw new Error("add-context requires ID --key-name NAME --sops-file FILE --sops-key KEY");
    if (contexts[id]) throw new Error(`context ${id} already exists`);
    if (!args.sopsFile.startsWith("secrets/")) throw new Error("--sops-file must be under secrets/");
    manifest.contexts[id] = { keyName: args.keyName, sopsFile: args.sopsFile, sopsKey: args.sopsKey, active: null, previous: [] };
    saveManifest(manifest);
    console.log(`added context ${id}`);
    return;
  }

  if (cmd === "rollout" || cmd === "rotate") {
    const force = cmd === "rotate" || !!args.force;
    const selected = args.context.length ? args.context : Object.keys(contexts);
    for (const id of selected) if (!contexts[id]) throw new Error(`unknown context ${id}`);
    await withPage(async (page) => {
      for (const id of selected) {
        const ctx = contexts[id];
        if (!force && ctx.active && existsSync(join(REPO, ctx.sopsFile))) {
          console.log(`skip ${id}: already active (${ctx.active.trackingId}); use rotate or --force to replace`);
          continue;
        }
        const created = await createKey(page, ctx.keyName);
        const secret = created.sensitive_id;
        const redactedKey = redact(secret);
        const createdAt = created.created_at ?? nowSec();
        await sleep(1200);
        try {
          sopsWriteSecret(ctx.sopsFile, ctx.sopsKey, secret);
        } catch (err) {
          // A fallback temp secret keeps the created key useful; otherwise
          // delete the live key so a failed SOPS write cannot leak it.
          if (!/Temporary secret \(0600\):/.test(err.message)) {
            await deleteKey(page, { redactedKey, createdAt, trackingId: created.tracking_id }).catch(() => {});
          }
          throw err;
        }
        const record = { trackingId: created.tracking_id, redactedKey, createdAt, addedAt: nowSec() };
        if (ctx.active) {
          ctx.previous = [...(ctx.previous || []), { ...ctx.active, retiredAt: nowSec() }];
        }
        ctx.active = record;
        saveManifest(manifest);
        console.log(`rolled out ${id}: new key ${record.redactedKey} (${record.trackingId}) -> ${ctx.sopsFile}#${ctx.sopsKey}`);
      }
      const remaining = selected.flatMap((id) => (contexts[id].previous || []).length);
      if (remaining) console.log(`old keys kept in manifest previous (${remaining}); run 'prune --yes' after deployment/grace period`);
    });
    return;
  }

  if (cmd === "prune") {
    const graceDays = args.graceDays ?? 0;
    const cutoff = nowSec() - graceDays * 86400;
    const candidates = [];
    for (const [id, ctx] of Object.entries(contexts)) {
      for (const p of ctx.previous || []) {
        if (!p.retiredAt || p.retiredAt <= cutoff) candidates.push({ id, ctx, p });
      }
    }
    if (!candidates.length) return console.log("nothing to prune");
    await withPage(async (page) => {
      const keys = new Map((await listKeys(page)).map((k) => [k.tracking_id, k]));
      for (const { id, ctx, p } of candidates) {
        if (!keys.has(p.trackingId)) {
          ctx.previous = ctx.previous.filter((x) => x.trackingId !== p.trackingId);
          saveManifest(manifest);
          console.log(`forgot ${id} previous ${p.trackingId} (already absent on platform)`);
          continue;
        }
        if (!args.yes) {
          console.log(`would delete ${id} previous key ${p.redactedKey} (${p.trackingId}, retired ${p.retiredAt ? new Date(p.retiredAt * 1000).toISOString().slice(0, 10) : "-"})`);
          continue;
        }
        await deleteKey(page, p);
        ctx.previous = ctx.previous.filter((x) => x.trackingId !== p.trackingId);
        saveManifest(manifest);
        console.log(`deleted ${id} previous key ${p.trackingId}`);
        await sleep(1200);
      }
    });
    return;
  }

  if (cmd === "delete-key") {
    const target = args._[1];
    if (!target) throw new Error("delete-key requires a tracking id");
    const managed = new Set();
    for (const ctx of Object.values(contexts)) {
      if (ctx.active) managed.add(ctx.active.trackingId);
      for (const p of ctx.previous || []) managed.add(p.trackingId);
    }
    if (managed.has(target)) throw new Error("refusing to delete a manifest-managed key; use rotate/prune");
    await withPage(async (page) => {
      const key = (await listKeys(page)).find((k) => k.tracking_id === target);
      if (!key) throw new Error(`key ${target} not found on platform`);
      if (!args.yes) return console.log(`would delete unmanaged key ${key.name} ${key.sensitive_id} (${target}); pass --yes`);
      await deleteKey(page, { redactedKey: key.sensitive_id, createdAt: key.created_at, trackingId: key.tracking_id });
      console.log(`deleted unmanaged key ${key.name} ${key.sensitive_id} (${target})`);
    });
    return;
  }

  throw new Error(`unknown command ${cmd}`);
}

main().catch((err) => {
  console.error(`deepseek-keys: ${err.message}`);
  process.exit(1);
});
