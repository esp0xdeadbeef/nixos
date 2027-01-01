/**
 * Pi Models Refresh Extension.
 *
 * Keeps the generic pi models.json loader in sync with transient Ollama
 * endpoints without restarting pi:
 *   - session_start (startup/new/resume) triggers a debounced refresh
 *   - before_agent_start triggers a debounced refresh before a run
 *   - session_shutdown reason "reload" starts the user refresh service before
 *     `/reload` replaces the runtime; session_start reason "reload" reloads the
 *     regenerated models.json into the live model registry
 *   - `/pi-models-refresh` (and the `pi-models-refresh` command) runs an
 *     explicit refresh immediately
 *
 * Run `node pi-models-refresh.ts --selftest` for the hermetic hook checks.
 */

import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const REFRESH_UNIT = "pi-models-refresh.service";

async function startRefreshService(pi: ExtensionAPI): Promise<boolean> {
	try {
		const result = await pi.exec("systemctl", ["--user", "start", REFRESH_UNIT], { timeout: 30000 });
		return result.code === 0;
	} catch {
		return false;
	}
}

async function reloadModelRegistry(ctx: any): Promise<void> {
	try {
		await ctx?.modelRegistry?.refresh?.({ allowNetwork: false });
	} catch {
		// The next restart/timer still retries; never fail a user turn on reload.
	}
}

export default function piModelsRefreshExtension(pi: ExtensionAPI) {
	const debounceMs = Number(process.env.PI_MODELS_REFRESH_DEBOUNCE_MS ?? 15000);
	let lastRefresh = 0;
	let inFlight = false;

	const refreshNow = async (ctx: any): Promise<boolean> => {
		const ok = await startRefreshService(pi);
		if (ok) await reloadModelRegistry(ctx);
		return ok;
	};

	const debounced = async (ctx: any): Promise<void> => {
		const now = Date.now();
		if (inFlight || now - lastRefresh < debounceMs) return;
		lastRefresh = now;
		inFlight = true;
		try {
			await refreshNow(ctx);
		} finally {
			inFlight = false;
		}
	};

	pi.on("session_start", async (event, ctx) => {
		if (event?.reason === "reload") {
			await reloadModelRegistry(ctx);
			return;
		}
		void debounced(ctx);
	});

	pi.on("session_shutdown", async (event) => {
		if (event?.reason === "reload") {
			// The built-in /reload awaits session_shutdown before reloading the
			// runtime, so models.json is regenerated before it is read again.
			await startRefreshService(pi);
		}
	});

	pi.on("before_agent_start", async (_event, ctx) => {
		await debounced(ctx);
	});

	pi.registerCommand("pi-models-refresh", {
		description: "Re-probe Ollama/transient endpoints and reload pi models.json",
		handler: async (_args, ctx) => {
			const ok = await refreshNow(ctx);
			ctx?.ui?.notify?.(ok ? "pi models refreshed" : "pi models refresh failed", ok ? "info" : "warning");
		},
	});
}

function assert(condition: unknown, message: string): void {
	if (!condition) throw new Error(message);
}

async function selftest(): Promise<void> {
	const handlers = new Map<string, Array<(event: any, ctx: any) => Promise<void> | void>>();
	const commands = new Map<string, any>();
	const calls: string[] = [];
	const seenModels: string[] = [];
	const dir = mkdtempSync(join(tmpdir(), "pi-models-refresh-"));
	const modelsFile = join(dir, "models.json");
	writeFileSync(modelsFile, JSON.stringify({ providers: { old: { models: [{ id: "old" }] } } }));

	const fakePi: any = {
		on: (name: string, fn: any) => {
			const list = handlers.get(name) ?? [];
			list.push(fn);
			handlers.set(name, list);
		},
		registerCommand: (name: string, opts: any) => commands.set(name, opts),
		exec: async (cmd: string, args: string[]) => {
			calls.push(`${cmd} ${args.join(" ")}`);
			if (cmd === "systemctl" && args.includes("start") && args.includes(REFRESH_UNIT)) {
				writeFileSync(
					modelsFile,
					JSON.stringify({ providers: { fresh: { models: [{ id: "fresh-model" }] } } }),
				);
			}
			return { code: 0, stdout: "", stderr: "" };
		},
	};

	const notifications: string[] = [];
	const reloads: string[] = [];
	const ctx: any = {
		ui: { notify: (message: string, level: string) => notifications.push(`${level}:${message}`) },
		modelRegistry: {
			refresh: async (opts: any) => {
				reloads.push(JSON.stringify(opts));
				const parsed = JSON.parse(readFileSync(modelsFile, "utf8"));
				seenModels.length = 0;
				for (const provider of Object.values(parsed.providers) as any[]) {
					for (const model of provider.models ?? []) seenModels.push(model.id);
				}
			},
		},
	};

	process.env.PI_MODELS_REFRESH_DEBOUNCE_MS = "100000";
	piModelsRefreshExtension(fakePi);
	assert(commands.has("pi-models-refresh"), "explicit refresh command registered");
	assert(handlers.has("session_shutdown"), "reload shutdown hook registered");
	assert(handlers.has("session_start"), "session start hook registered");
	assert(handlers.has("before_agent_start"), "before_agent_start hook registered");

	// Built-in /reload sequence: shutdown starts the user service, then start
	// refreshes the live registry and picks up the new models.json file.
	await handlers.get("session_shutdown")![0]({ reason: "reload" }, ctx);
	assert(
		calls.some((call) => call === `systemctl --user start ${REFRESH_UNIT}`),
		"reload starts pi-models-refresh.service",
	);
	await handlers.get("session_start")![0]({ reason: "reload" }, ctx);
	assert(reloads.length === 1 && reloads[0] === '{"allowNetwork":false}', "reload refreshes model registry");
	assert(seenModels.includes("fresh-model") && !seenModels.includes("old"), "reload picks up regenerated models.json");

	// A non-reload shutdown must not start the refresh service.
	const beforeQuit = calls.length;
	await handlers.get("session_shutdown")![0]({ reason: "quit" }, ctx);
	assert(calls.length === beforeQuit, "quit shutdown does not refresh");

	// Explicit command starts the service and reloads the registry.
	const beforeCommand = calls.length;
	await commands.get("pi-models-refresh").handler("", ctx);
	assert(calls.length === beforeCommand + 1, "explicit refresh starts the service");
	assert(notifications.length === 1, "explicit refresh notifies");
	assert(reloads.length === 2, "explicit refresh reloads registry");

	// before_agent_start is debounced: two quick calls run one service start.
	const debounceCalls: string[] = [];
	let debounceReloads = 0;
	const fakePi2: any = {
		on: (name: string, fn: any) => {
			const list = new Map<string, any[]>();
			void list;
			if (name === "before_agent_start") debounceHandlers.push(fn);
		},
		registerCommand: () => {},
		exec: async (cmd: string, args: string[]) => {
			debounceCalls.push(`${cmd} ${args.join(" ")}`);
			return { code: 0, stdout: "", stderr: "" };
		},
	};
	const debounceHandlers: any[] = [];
	const ctx2: any = { modelRegistry: { refresh: async () => { debounceReloads += 1; } } };
	piModelsRefreshExtension(fakePi2);
	await debounceHandlers[0]({}, ctx2);
	await debounceHandlers[0]({}, ctx2);
	assert(debounceCalls.length === 1, "before_agent_start is debounced");
	assert(debounceReloads === 1, "debounced refresh reloads once");

	rmSync(dir, { recursive: true, force: true });
}

if (process.argv.includes("--selftest")) {
	selftest()
		.then(() => {
			console.log("pi-models-refresh.ts selftest: PASS");
		})
		.catch((error) => {
			console.error(error instanceof Error ? error.stack : String(error));
			process.exit(1);
		});
}
