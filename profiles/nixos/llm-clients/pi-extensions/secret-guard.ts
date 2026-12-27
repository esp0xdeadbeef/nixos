/**
 * Secret Guard Extension - good-faith SOPS/age secret access watcher for Pi.
 *
 * Behavior:
 *   - Reading a SOPS/age key or decrypted secret path (read tool, or a direct
 *     shell display such as `cat /run/secrets/x` or `sops -d secrets/x.yaml`)
 *     is an ERROR and the tool call is blocked.
 *   - Piped or redirected reads (`sops -d secrets/x.yaml | jq`,
 *     `cat /run/secrets/x > /tmp/out`) are allowed with a WARNING.
 *   - Every detected read is appended to the P0 audit log. During a P0 task
 *     (AGENT_QUEUE_TASK_PRIORITY=P0 or a P0 task prompt) an email alert is sent
 *     with the `secret-alert-mail` helper.
 *
 * This assumes good-faith agents. It is visibility/guardrail, not a security
 * boundary: other processes, scripts, encoded commands, or tools can bypass it.
 *
 * Run self-test:  node profiles/nixos/llm-clients/pi-extensions/secret-guard.ts --selftest
 */

import { appendFileSync, existsSync, mkdirSync, readFileSync, rmSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { spawn, spawnSync } from "node:child_process";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

type DetectionKind = "error" | "warning";

interface Detection {
	kind: DetectionKind;
	target: string;
	reason: string;
	direct: boolean;
	command?: string;
}

interface TaskMeta {
	id: string | null;
	priority: string | null;
	repo: string | null;
}

const SECRET_PATH_PATTERNS: RegExp[] = [
	/(?:^|\/)run\/secrets(?:\/|$)/,
	/(?:^|\/)run\/secrets\.d(?:\/|$)/,
	/(?:^|\/)var\/lib\/sops-nix(?:\/|$)/,
	/(?:^|\/)\.config\/sops-nix\/secrets(?:\/|$)/,
	/(?:^|\/)\.config\/sops\/age(?:\/|$)/,
	/(?:^|\/)sops\/age(?:\/|$)/,
	/(?:^|\/)age(?:-keys?)?\.key(?:$|[^A-Za-z0-9_.-])/,
	/(?:^|\/)age-key\.txt(?:$|[^A-Za-z0-9_.-])/,
	/(?:^|\/)\.ssh\/id_(?:ed25519|rsa|ecdsa)(?!\.pub)(?:$|[^A-Za-z0-9_.-])/,
	/(?:^|\/)id_(?:ed25519|rsa|ecdsa)(?!\.pub)(?:$|[^A-Za-z0-9_.-])/,
];

const DISPLAY_COMMANDS = new Set([
	"cat",
	"head",
	"tail",
	"less",
	"more",
	"sed",
	"awk",
	"gawk",
	"grep",
	"egrep",
	"fgrep",
	"rg",
	"jq",
	"yq",
	"bat",
	"strings",
	"xxd",
	"od",
	"hexdump",
	"base64",
	"source",
	"read",
	"python",
	"python3",
	"node",
	"perl",
	"ruby",
	"bash",
	"sh",
	"zsh",
]);

const COPY_READ_COMMANDS = new Set([
	"cp",
	"install",
	"dd",
	"tar",
	"zip",
	"unzip",
	"scp",
	"rsync",
]);

function baseCommand(token: string): string {
	return token.replace(/^['"]|['"]$/g, "").split("/").pop()?.toLowerCase() ?? "";
}

function splitSegments(command: string): string[] {
	const segments: string[] = [];
	let current = "";
	let quote: "'" | '"' | null = null;
	for (let i = 0; i < command.length; i++) {
		const ch = command[i];
		const next = command[i + 1];
		if (quote) {
			current += ch;
			if (ch === "\\" && quote === '"' && next !== undefined) {
				current += next;
				i++;
			} else if (ch === quote) {
				quote = null;
			}
			continue;
		}
		if (ch === "'" || ch === '"') {
			quote = ch;
			current += ch;
			continue;
		}
		if (ch === ";" || ch === "\n") {
			if (current.trim()) segments.push(current.trim());
			current = "";
			continue;
		}
		if ((ch === "&" && next === "&") || (ch === "|" && next === "|")) {
			if (current.trim()) segments.push(current.trim());
			current = "";
			i++;
			continue;
		}
		current += ch;
	}
	if (current.trim()) segments.push(current.trim());
	return segments;
}

function tokensOf(segment: string): string[] {
	const matches = segment.match(/"[^"]*"|'[^']*'|[^\s]+/g) ?? [];
	return matches.map((t) => t.replace(/^['"]|['"]$/g, ""));
}

function hasStdoutConsumption(segment: string): boolean {
	let quote: "'" | '"' | null = null;
	for (let i = 0; i < segment.length; i++) {
		const ch = segment[i];
		const next = segment[i + 1];
		if (quote) {
			if (ch === "\\" && quote === '"' && next !== undefined) {
				i++;
			} else if (ch === quote) {
				quote = null;
			}
			continue;
		}
		if (ch === "'" || ch === '"') {
			quote = ch;
			continue;
		}
		if (ch === "|" && next !== "|" && segment[i - 1] !== "|") {
			return true;
		}
		if (ch === "&" && next === ">") {
			return true;
		}
		if (ch === ">") {
			if (next === "&" || next === ">") {
				// `2>&1` / `>>` — skip a second '>' in a redirect operator.
				if (next === ">" && segment[i + 2] !== "&") return true;
				continue;
			}
			const prev = segment[i - 1];
			if (prev === "2" && !/\d/.test(segment[i - 2] ?? "")) {
				continue; // stderr redirect does not consume stdout
			}
			return true;
		}
	}
	return false;
}

function detectSecretPath(text: string): string | null {
	for (const pattern of SECRET_PATH_PATTERNS) {
		if (pattern.test(text)) return pattern.source;
	}
	return null;
}

function isDecryptCommand(tokens: string[], commandName: string): boolean {
	const idx = tokens.findIndex((t) => baseCommand(t) === commandName);
	if (idx < 0) return false;
	const rest = tokens.slice(idx + 1);
	if (rest.some((t) => t === "decrypt" || t === "-d" || t === "--decrypt")) {
		return true;
	}
	return rest.some((t) => /^-[A-Za-z]*d[A-Za-z]*$/.test(t) && !t.startsWith("--"));
}

function analyzeShellCommand(command: string): Detection[] {
	const detections: Detection[] = [];
	for (const segment of splitSegments(command)) {
		if (!segment) continue;
		const tokens = tokensOf(segment);
		const commands = tokens.map(baseCommand);
		const sopsDecrypt = isDecryptCommand(tokens, "sops");
		const ageDecrypt = isDecryptCommand(tokens, "age");
		const secretPathMatch = detectSecretPath(segment);
		if (!sopsDecrypt && !ageDecrypt && !secretPathMatch) continue;

		const displayOp =
			sopsDecrypt ||
			ageDecrypt ||
			commands.some((c) => DISPLAY_COMMANDS.has(c)) ||
			/(?:^|\s)<\s*\S+/.test(segment) ||
			/\$\(\s*</.test(segment);
		const copyRead = commands.some((c) => COPY_READ_COMMANDS.has(c));
		if (!displayOp && !copyRead) continue;

		const target =
			segment.match(/(?:[^\s"']*(?:\/run\/secrets(?:\.d)?|\/var\/lib\/sops-nix|\/\.config\/sops-nix\/secrets|\/\.config\/sops\/age|\/sops\/age|\.ssh\/id_[a-z0-9]+|age[^/\s]*\.key)[^\s"';&|]*)/)?.[0] ??
			(sopsDecrypt ? "sops decrypt" : ageDecrypt ? "age decrypt" : "secret path");

		if (displayOp) {
			const consumed = hasStdoutConsumption(segment);
			detections.push({
				kind: consumed ? "warning" : "error",
				target,
				reason: consumed
					? "piped/redirected secret read (allowed with warning)"
					: "direct plaintext display of secret material is an ERROR",
				direct: !consumed,
				command: segment,
			});
		} else {
			detections.push({
				kind: "warning",
				target,
				reason: "secret file copy/read without direct display (allowed with warning)",
				direct: false,
				command: segment,
			});
		}
	}
	return detections;
}

function analyzeToolCall(toolName: string, input: unknown): Detection[] {
	const obj = (input && typeof input === "object" ? input : {}) as Record<string, unknown>;
	if (toolName === "read") {
		const path = typeof obj.path === "string" ? obj.path : "";
		const pattern = detectSecretPath(path);
		if (!pattern) return [];
		return [
			{
				kind: "error",
				target: path,
				reason: `direct plaintext read of secret path (${pattern}) is an ERROR`,
				direct: true,
			},
		];
	}
	if (toolName === "bash") {
		const command = typeof obj.command === "string" ? obj.command : "";
		return analyzeShellCommand(command);
	}
	return [];
}

function auditFilePath(): string {
	const configured = process.env.PI_SECRET_AUDIT_FILE;
	if (configured) return configured;
	const preferred = "/persist/agent-queue/secret-audit.jsonl";
	if (existsSync(dirname(preferred))) return preferred;
	return join(homedir(), ".pi", "agent", "secret-audit.jsonl");
}

function writeAudit(record: Record<string, unknown>): string | null {
	const candidates = [auditFilePath()];
	const fallback = join(homedir(), ".pi", "agent", "secret-audit.jsonl");
	if (!candidates.includes(fallback)) candidates.push(fallback);
	for (const path of candidates) {
		try {
			mkdirSync(dirname(path), { recursive: true, mode: 0o755 });
			appendFileSync(path, `${JSON.stringify(record)}\n`, { encoding: "utf8", mode: 0o600 });
			return path;
		} catch {
			// Try the next audit location.
		}
	}
	return null;
}

function alertCommand(): string {
	return process.env.PI_SECRET_ALERT_CMD || "secret-alert-mail";
}

function requestAlert(record: Record<string, unknown>, isP0: boolean): string {
	if (!isP0) return "skipped-non-p0";
	const args = [
		"--kind",
		String(record.kind ?? ""),
		"--tool",
		String(record.tool ?? ""),
		"--target",
		String(record.target ?? ""),
		"--reason",
		String(record.reason ?? ""),
		"--task-id",
		String(record.task_id ?? ""),
		"--priority",
		String(record.priority ?? ""),
		"--repo",
		String(record.repo ?? ""),
		"--cwd",
		String(record.cwd ?? ""),
		"--session-id",
		String(record.session_id ?? ""),
		"--audit-file",
		auditFilePath(),
	];
	if (process.env.PI_SECRET_ALERT_SYNC === "1") {
		const result = spawnSync(alertCommand(), args, { stdio: "ignore", timeout: 20000 });
		return result.status === 0 ? "sent" : `failed:${result.error?.message ?? result.status}`;
	}
	try {
		const child = spawn(alertCommand(), args, { detached: true, stdio: "ignore" });
		child.on("error", () => {});
		child.unref();
		return "queued";
	} catch (error) {
		return `failed:${(error as Error).message}`;
	}
}

function taskMeta(ctx?: ExtensionContext): TaskMeta {
	const meta: TaskMeta = {
		id: process.env.AGENT_QUEUE_TASK_ID || null,
		priority: process.env.AGENT_QUEUE_TASK_PRIORITY || null,
		repo: process.env.AGENT_QUEUE_TASK_REPO || null,
	};
	if (meta.id && meta.priority) return meta;
	try {
		const branch = ctx?.sessionManager?.getBranch?.() ?? [];
		for (const entry of branch as Array<{ type?: string; message?: { role?: string; content?: unknown } }>) {
			if (entry?.type !== "message" || entry.message?.role !== "user") continue;
			const content = entry.message.content;
			const text =
				typeof content === "string"
					? content
					: Array.isArray(content)
						? content
								.map((part) => (part && typeof part === "object" ? String((part as { text?: unknown }).text ?? "") : ""))
								.join("\n")
						: "";
			const id = text.match(/Task ID:\s*([A-Za-z0-9._-]+)/)?.[1];
			const priority = text.match(/Priority:\s*(P\d+)/i)?.[1];
			const repo = text.match(/Target repository:\s*([A-Za-z0-9._-]+)/)?.[1];
			if (id && !meta.id) meta.id = id;
			if (priority && !meta.priority) meta.priority = priority.toUpperCase();
			if (repo && !meta.repo) meta.repo = repo;
		}
	} catch {
		// Session metadata is best-effort.
	}
	return meta;
}

function isP0(meta: TaskMeta): boolean {
	const priority = (meta.priority ?? "").toUpperCase();
	if (priority) return priority === "P0" || priority.startsWith("P0-");
	return (meta.id ?? "").toLowerCase().startsWith("p0-");
}

function emitDetections(
	detections: Detection[],
	meta: TaskMeta,
	cwd: string,
	sessionId: string,
	tool: string,
): Record<string, unknown>[] {
	const records: Record<string, unknown>[] = [];
	const p0 = isP0(meta);
	for (const detection of detections) {
		const record: Record<string, unknown> = {
			timestamp: new Date().toISOString(),
			event: "secret_access",
			kind: detection.kind,
			decision: detection.kind === "error" ? "blocked" : "allowed",
			tool,
			target: detection.target,
			reason: detection.reason,
			command: detection.command ?? null,
			task_id: meta.id,
			priority: meta.priority,
			repo: meta.repo,
			cwd: cwd || null,
			session_id: sessionId || null,
		};
		record.alert = requestAlert(record, p0);
		const auditFile = writeAudit(record);
		record.audit_file = auditFile;
		records.push(record);
	}
	return records;
}

function selftest(): number {
	const failures: string[] = [];
	let total = 0;
	const check = (name: string, condition: boolean, detail: string) => {
		total++;
		if (!condition) failures.push(`${name}: ${detail}`);
	};

	// Direct reads are errors; piped/redirected reads are warnings; normal reads are clean.
	const cases: Array<[string, string, unknown, DetectionKind | "none"]> = [
		["read /run/secrets direct", "read", { path: "/run/secrets/gh-token" }, "error"],
		["read age key direct", "read", { path: "/home/deadbeef/.config/sops/age/keys.txt" }, "error"],
		["read ssh age key direct", "read", { path: "/home/deadbeef/.ssh/id_ed25519" }, "error"],
		["read public key allowed", "read", { path: "/home/deadbeef/.ssh/id_ed25519.pub" }, "none"],
		["read normal file allowed", "read", { path: "README.md" }, "none"],
		["bash cat secret direct", "bash", { command: "cat /run/secrets/gh-token" }, "error"],
		["bash cat stderr redirect still direct", "bash", { command: "cat /run/secrets/gh-token 2>/dev/null" }, "error"],
		["bash head secret direct", "bash", { command: "head -n 2 /home/deadbeef/.config/sops-nix/secrets/deepseek-api" }, "error"],
		["bash sops decrypt direct", "bash", { command: "sops -d secrets/s-agents.yaml" }, "error"],
		["bash sops decrypt long flag direct", "bash", { command: "sops --decrypt secrets/s-agents.yaml" }, "error"],
		["bash age decrypt direct", "bash", { command: "age -d -i /home/deadbeef/.config/sops/age/keys.txt secret.age" }, "error"],
		["bash cat secret piped", "bash", { command: "cat /run/secrets/gh-token | wc -c" }, "warning"],
		["bash sops decrypt piped", "bash", { command: "sops -d secrets/s-agents.yaml | jq ." }, "warning"],
		["bash sops decrypt redirected", "bash", { command: "sops -d secrets/s-agents.yaml > /tmp/decrypted.yaml" }, "warning"],
		["bash cat secret to /dev/null", "bash", { command: "cat /run/secrets/gh-token >/dev/null" }, "warning"],
		["bash cp secret warning", "bash", { command: "cp /run/secrets/gh-token /tmp/copy" }, "warning"],
		["bash grep encrypted sops allowed", "bash", { command: "grep -n foo secrets/s-agents.yaml" }, "none"],
		["bash unrelated command allowed", "bash", { command: "git status --short" }, "none"],
		["bash two segments one direct errors", "bash", { command: "sops -d secrets/x.yaml | jq . && cat /run/secrets/gh-token" }, "error"],
	];
	for (const [name, tool, input, expected] of cases) {
		const got = analyzeToolCall(tool, input);
		if (expected === "none") {
			check(name, got.length === 0, `expected no detection, got ${JSON.stringify(got)}`);
		} else {
			check(
				name,
				got.some((d) => d.kind === expected),
				`expected ${expected}, got ${JSON.stringify(got)}`,
			);
		}
	}
	// A command with both a warning pipe and a direct read must still block.
	const mixed = analyzeToolCall("bash", { command: "sops -d secrets/x.yaml | jq . && cat /run/secrets/gh-token" });
	check("mixed command includes error", mixed.some((d) => d.kind === "error"), JSON.stringify(mixed));

	// Side-effect check: P0 audit record + alert helper invocation.
	const previousEnv = {
		PI_SECRET_AUDIT_FILE: process.env.PI_SECRET_AUDIT_FILE,
		PI_SECRET_ALERT_CMD: process.env.PI_SECRET_ALERT_CMD,
		PI_SECRET_ALERT_SYNC: process.env.PI_SECRET_ALERT_SYNC,
		AGENT_QUEUE_TASK_ID: process.env.AGENT_QUEUE_TASK_ID,
		AGENT_QUEUE_TASK_PRIORITY: process.env.AGENT_QUEUE_TASK_PRIORITY,
		AGENT_QUEUE_TASK_REPO: process.env.AGENT_QUEUE_TASK_REPO,
	};
	const tmp = `/tmp/secret-guard-selftest-${process.pid}-${Date.now()}`;
	const auditFile = join(tmp, "secret-audit.jsonl");
	const marker = join(tmp, "alert-calls.log");
	const fakeAlert = join(tmp, "fake-alert.sh");
	try {
		mkdirSync(tmp, { recursive: true });
		appendFileSync(fakeAlert, `#!/bin/sh\nprintf '%s\\n' "$*" >> ${JSON.stringify(marker)}\n`, { mode: 0o700 });
		process.env.PI_SECRET_AUDIT_FILE = auditFile;
		process.env.PI_SECRET_ALERT_CMD = fakeAlert;
		process.env.PI_SECRET_ALERT_SYNC = "1";
		process.env.AGENT_QUEUE_TASK_ID = "p0-selftest";
		process.env.AGENT_QUEUE_TASK_PRIORITY = "P0";
		process.env.AGENT_QUEUE_TASK_REPO = "nixos";
		const meta = taskMeta();
		const records = emitDetections(
			[
				{ kind: "error", target: "/run/secrets/gh-token", reason: "direct read", direct: true, command: "cat /run/secrets/gh-token" },
				{ kind: "warning", target: "/run/secrets/gh-token", reason: "piped read", direct: false, command: "cat /run/secrets/gh-token | wc -c" },
			],
			meta,
			"/tmp/repo",
			"selftest-session",
			"bash",
		);
		check("P0 meta detected", meta.id === "p0-selftest" && isP0(meta), JSON.stringify(meta));
		check("audit record written", existsSync(auditFile), auditFile);
		const lines = existsSync(auditFile) ? readFileSync(auditFile, "utf8").trim().split("\n") : [];
		check("two audit lines", lines.length === 2, `got ${lines.length}`);
		check("error record blocked", records[0].decision === "blocked" && records[0].kind === "error", JSON.stringify(records[0]));
		check("warning record allowed", records[1].decision === "allowed" && records[1].kind === "warning", JSON.stringify(records[1]));
		check("P0 alert sent", records[0].alert === "sent" && records[1].alert === "sent", JSON.stringify(records.map((r) => r.alert)));
		const calls = existsSync(marker) ? readFileSync(marker, "utf8").trim().split("\n") : [];
		check("alert helper invoked twice", calls.length === 2, `got ${calls.length}`);
		check("alert includes kind/task", calls.some((c: string) => c.includes("--kind error") && c.includes("--task-id p0-selftest")), JSON.stringify(calls));
		// Non-P0 read still audits but does not email.
		process.env.AGENT_QUEUE_TASK_PRIORITY = "P2";
		const nonP0 = emitDetections(
			[{ kind: "warning", target: "/run/secrets/gh-token", reason: "piped read", direct: false }],
			taskMeta(),
			"/tmp/repo",
			"selftest-session",
			"bash",
		);
		check("non-P0 skips alert", nonP0[0].alert === "skipped-non-p0", JSON.stringify(nonP0[0]));
	} catch (error) {
		failures.push(`side-effect self-test threw: ${(error as Error).message}`);
	} finally {
		for (const [key, value] of Object.entries(previousEnv)) {
			if (value === undefined) delete process.env[key];
			else process.env[key] = value;
		}
		try {
			rmSync(tmp, { recursive: true, force: true });
		} catch {
			// ignore cleanup failure
		}
	}

	for (const failure of failures) console.error(`FAIL ${failure}`);
	console.log(`${total - failures.length}/${total} secret-guard self-test checks passed`);
	return failures.length === 0 ? 0 : 1;
}

if (process.argv.includes("--selftest")) {
	process.exit(selftest());
}

export {
	analyzeShellCommand,
	analyzeToolCall,
	detectSecretPath,
	hasStdoutConsumption,
	splitSegments,
};

export default function secretGuardExtension(pi: ExtensionAPI) {
	pi.on("tool_call", async (event, ctx) => {
		const detections = analyzeToolCall(event.toolName, event.input);
		if (detections.length === 0) return;

		const meta = taskMeta(ctx);
		const cwd = typeof ctx?.cwd === "string" ? ctx.cwd : process.cwd();
		const sessionId = (() => {
			try {
				return ctx?.sessionManager?.getSessionId?.() ?? "";
			} catch {
				return "";
			}
		})();
		const records = emitDetections(detections, meta, cwd, sessionId, event.toolName);
		const errors = records.filter((r) => r.kind === "error");
		try {
			if (errors.length > 0) {
				ctx.ui.notify(
					`Secret guard BLOCKED direct plaintext secret display (${String(errors[0].target)}). Use a piped/redirected read instead.`,
					"error",
				);
			} else {
				ctx.ui.notify(
					`Secret guard WARNING: secret read allowed as piped/redirected (${String(records[0].target)}); audit + alert recorded.`,
					"warning",
				);
			}
		} catch {
			// UI may not exist in print mode.
		}
		if (errors.length > 0) {
			return {
				block: true,
				reason:
					"secret-guard: direct plaintext display of SOPS/age keys or decrypted secret files is an ERROR. " +
					"Pipe or redirect the read instead (allowed with a WARNING and audit entry), or avoid reading secrets.",
			};
		}
	});
}
