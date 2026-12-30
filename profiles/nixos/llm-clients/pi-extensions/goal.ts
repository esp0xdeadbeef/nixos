/**
 * Goal Extension - a simple recurring task, Codex-style /goal.
 *
 * A goal is a standing instruction. On every new turn the agent's message is
 * prefixed with the goal repeated VERBATIM (1:1, never rewritten or wrapped)
 * followed by a fixed "proof required" contract: the agent must justify, with
 * validated evidence, either that the next step is now proven done, or that it
 * is genuinely impossible.
 *
 * A goal is plain text. Nothing in it is ever treated as a file unless the
 * user explicitly marks it with `@`: `@path/to/spec.md` (relative to the
 * project root) or `@~/x/spec.md`. Only `@` tokens are read from disk at the
 * start of every turn and injected verbatim under a `[Goal file]` block. An
 * `@` file that cannot be read rejects the goal (or aborts the turn) instead
 * of running half-armed.
 *
 * Usage:
 *   /goal              show the active goal
 *   /goal <text>       set (or replace) the active goal
 *   /goal <text> file  also inline that file every turn
 *   /goal status       goal + which files are inlined + auto state
 *   /goal auto         arm self-continuation (already ON by default)
 *   /goal auto off     stop continuing automatically
 *   /goal clear        clear the active goal
 *   /goal off          same as clear
 *
 * Self-continuation replaces the "nudge the pane with a dot every 10 seconds"
 * loop: with auto armed the extension requests the next turn itself and keeps
 * going up to 2000 turns / 24 h. It does not stop on a bare marker, and a hash
 * alone is not an escape: GOAL DONE and GOAL BLOCKED both require
 *   - spec: sha256 of all the goal's words (recomputed here), and
 *   - solution: a git commit created DURING THIS RUN in the goal repo, or in any
 *     repository directly under it (a goal that spans several checkouts has no
 *     commit in their common parent).
 *
 * GOAL DONE ends the run. GOAL BLOCKED ends it too — blocking is legitimate
 * when the world is genuinely down (.17 unreachable, no deploy target, a spec
 * that contradicts itself) — but only as a RECORD, never as a claim. A goal is
 * not finished by declaring it blocked, and the cheap version of "blocked" is
 * what made the escape free:
 *   - its SUBJECT starts with `BLOCKED` (`feat(x): BLOCKED - …` is a progress
 *     commit and is rejected: measured, 95 of 255 "blocked" commits in one repo
 *     were real work tagged with the word);
 *   - its BODY carries the ledger `tried:`, `output:`, `cannot:`;
 *   - the `tried:` command was ACTUALLY EXECUTED in this session (the extension
 *     reads the branch's tool calls and matches it). A blocker nobody probed is
 *     a guess about the world, and guesses are what the loop exists to replace;
 *   - its repository existed before the run (measured: `cd ~/github && git init`
 *     plus a copied workflow file satisfied every earlier check);
 *   - the turn does not complain about its own budget. Tokens, context and time
 *     are not properties of the goal, and the loop owns that budget, not the
 *     agent. An excuse is rejected with that stated, not silently ignored.
 *
 * GOAL DONE is checked against the turn's own words as well as the commit: a
 * message that lists what is left ("the remaining items, which the goal's own
 * skip rule allows") is rejected, because done-except-X is not done. Measured:
 * four DONE claims in one run, three of them admitting the open items in the
 * same breath, all accepted; asked an hour later the agent answered "No - not
 * everything". The check refuses the contradiction; it does not pretend to
 * judge the work.
 * The stop line and the two proof lines may appear in either order: the proof is
 * read from the whole message. ON by default (setting a goal starts the loop),
 * never persisted on.
 *
 * The assertions in this file run at import, gated on a /dev/shm sentinel keyed
 * to the file's own hash: once per boot, and again after any edit. They can also
 * be run on demand with `/goal selftest` or `node goal.ts --selftest` (the CI
 * workflow uses the latter). There is deliberately no test file beside this one:
 * a second copy of the assertions is a second truth.
 *
 * The goal is stored in the session, so it follows the active branch and is
 * restored on resume / branch navigation. Only the raw goal text is stored;
 * the per-turn wrapper is generated fresh every turn and never persisted.
 */

import { execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

const ENTRY_TYPE = "goal";
const STATUS_KEY = "goal";

// This file is edited while sessions are running. pi loads an extension once, so a
// patched file does nothing until the process reloads it -- measured: a 12h session
// kept the pre-patch rules and accepted a DONE claim the new file rejects, and the
// rejection entries that should have followed were simply absent. The loaded module
// therefore remembers its own source mtime and says so out loud when the file on
// disk is newer; status carries the same warning.
const SOURCE_PATH = (() => {
	try {
		return fileURLToPath(import.meta.url);
	} catch {
		return null;
	}
})();
const SOURCE_MTIME_AT_LOAD = (() => {
	try {
		return SOURCE_PATH ? statSync(SOURCE_PATH).mtimeMs : 0;
	} catch {
		return 0;
	}
})();
let staleNotified = false;

function sourceIsNewer(): boolean {
	if (!SOURCE_PATH) return false;
	try {
		return statSync(SOURCE_PATH).mtimeMs > SOURCE_MTIME_AT_LOAD;
	} catch {
		return false;
	}
}
const INPUT_MARKER = "[Goal]";
const FILE_MARKER = "[Goal file]";

// Cap per file so one runaway path cannot eat the whole window. Past this the
// file is inlined as far as the cap and the cut is stated explicitly, so the
// agent knows it is reading a truncated document, never a silently partial one.
const MAX_FILE_CHARS = 500_000;
// A file we inline is re-read on every turn; warn (not fail) past this size.
const HUGE_FILE_BYTES = 2_000_000;

// ---------------------------------------------------------------------------
// Self-continuation (/goal auto on|off)
// ---------------------------------------------------------------------------
// When armed, the extension continues the goal by itself instead of waiting for
// a human (or a tmux nudge bot) to press Enter. Guards:
//   - ON by default: `/goal <text>` arms it and kicks the first turn; never
//     persisted as "on", so a resumed session re-arms only when a goal is set;
//   - re-sends only the SHORT continuation prompt, because the goal + full file
//     are already in the transcript and re-inlining 60 KB per turn is waste;
//   - stops on a hard iteration cap (2000 turns) and a wall-clock cap (24 h);
//   - stops when the goal is cleared or the session switches.
//
// Escape contract (GAMP-style: nothing is OK until evidenced, and the evidence
// is re-verified here, not taken on the agent's word):
//   - GOAL DONE  requires `spec: <sha256>` = the hash of ALL the words of the
//     goal + its inlined files (recomputed by this extension from disk) and,
//     in a git repo, `solution: <commit>` = a commit that actually exists in that
//     repository or in a repository directly below it. It ends the run.
//   - GOAL BLOCKED requires `spec: <sha256>` plus a blocker record: a commit
//     whose subject starts with BLOCKED, whose body carries `tried:` / `output:` /
//     `cannot:`, whose `tried:` command was actually executed in this session,
//     in a repository that predates the run, in a turn that does not complain
//     about its own budget. It ends the run when all of that holds.
// A stop line without a verified proof is rejected and the loop continues.
const AUTO_MAX_ITERATIONS = 2000;
const AUTO_MAX_WALL_CLOCK_MS = 24 * 60 * 60 * 1000;
const STOP_WORDS = ["GOAL DONE", "GOAL BLOCKED"];

// Scratch path for goal bookkeeping (completion records, blocker notes). It is
// deliberately OUTSIDE the goal repo: /tmp/<uuid>-goal.md, one per process.
// Writing a `.goal/` dir (or any goal note) into the repo pollutes the tree and
// ends up in a commit, so the contract below points here instead.
const GOAL_NOTE_PATH = join(tmpdir(), `${randomUUID()}-goal.md`);
// Exact bytes the spec hash is computed over: file contents in listed order, or
// the goal text. Rewritten from disk each turn and named in the prompt, so the
// agent can cat it instead of retyping the goal or reverse-engineering the hash.
const GOAL_SPEC_PATH = join(tmpdir(), `${randomUUID()}-goal-spec.txt`);
const NO_REPO_GOAL_DIR =
	`Do NOT create a .goal/ directory, .goal file, or any goal/completion note inside the repo — ` +
	`those are throwaway scratch and belong at ${GOAL_NOTE_PATH} (write it there if you want a note; it is never committed).`;

const AUTO_PROMPT =
	"Continue the goal. Do the next concrete step now, using tools, and do not summarize or ask permission. " +
	"You may only stop this loop by ending your turn with GOAL DONE or GOAL BLOCKED plus an escape proof. " +
	"A stop line without a proof verified by the goal extension is rejected and the loop continues. " +
	"Put the stop line and the two proof lines at the end of the message; the proof is read wherever it appears, above or below the stop line.\n" +
	"Proof format (one per line, lowercase labels):\n" +
	"  spec: <64-hex sha256 of the exact spec bytes; the goal section names the file and expected hash:\n" +
	"        cat <SPEC FILE> | sha256sum>\n" +
	"  solution: <git commit hash created DURING THIS RUN, in the goal repo>  (required for both escapes)\n" +
	"    GOAL DONE — the commit implements the goal. It ends the run. A DONE message that also\n" +
	"        says what REMAINS is rejected: done-except-X is not done, and the message is read,\n" +
	"        not just the commit. What that list names is work — do it. The only other answer is\n" +
	"        a blocker whose probe shows the world stops it.\n" +
	"    GOAL BLOCKED — the commit is the blocker RECORD, and it ends the run only when the\n" +
	"        world is the thing that is broken. Its subject must START with `BLOCKED` and its\n" +
	"        body must carry: `tried: <a command you actually ran>` / `output: <that command's real output>`\n" +
	"        / `cannot: <why no workaround exists>`. The extension matches `tried:` against the\n" +
	"        commands this session really executed; a blocker you did not probe is rejected.\n" +
	"        The repository must predate this run (never a `git init` you just did).\n" +
	"        `feat(x): BLOCKED - …` is a progress commit, not a blocker, and is rejected.\n" +
	"NO BUDGET EXCUSES. Tokens, context, time, a filling context window, compaction, " +
	"'I need a fresh session', 'I am running low on room' — none of it is a blocker and none of it " +
	"is accepted, because none of it is a property of the goal. You do not manage this process's " +
	"budget; the loop does, and it will keep handing you turns. Your estimate of your own limits is " +
	"not evidence about the world. The size of the work that remains is never a reason to stop, " +
	"and neither is the size of the goal.\n" +
	`Write any goal bookkeeping note to ${GOAL_NOTE_PATH} (never into the repo: no .goal/ dir, no .goal file).\n` +
	"Compute the spec hash yourself with the exact cat|sha256sum command; do not invent hex. " +
	"Commit before claiming either escape; the extension verifies the commit exists, is new, and matches the escape.";

interface GoalState {
	goal: string | null;
	// When auto-continue was armed for this goal. Persisted so a resumed or
	// re-branched session cannot treat old commits as fresh by resetting the run
	// start to 0.
	startedAt?: number;
}

// Restore is read-only state reconstruction: a resumed session never re-arms
// auto-continue by itself (the comment on `autoRun` says so), and it keeps the
// original run start instead of clearing it. Setting autoStartedAt = 0 made
// `solFresh` accept any commit that ever existed after a resume.
function restoredState(entry: GoalState | null): { goal: string | null; autoRun: boolean; autoStartedAt: number } {
	const goal = entry?.goal ?? null;
	return { goal, autoRun: false, autoStartedAt: goal ? (entry?.startedAt ?? 0) : 0 };
}

// Fixed per-turn contract. Generated fresh each turn, NEVER stored in `goal`
// and never folded back into the persisted value.
const PROOF_CONTRACT = [
	"PROOF REQUIRED (answer this for every turn, before doing anything else):",
	"1. Restate the exact next step you are about to complete.",
	"2. State either (a) PROVEN DONE, or (b) IMPOSSIBLE, and show the evidence:",
	"   - PROVEN DONE: the concrete check/command/output that validates it was",
	"     actually executed. Include the command and its real output, not a claim.",
	"     If anything the goal names is still open, it is not PROVEN DONE: a message",
	"     that says what remains has said 'not done', and a skip clause in the goal",
	"     is a permission, not a completion proof.",
	"   - IMPOSSIBLE: a validated argument about the WORLD (what you tried, the",
	"     exact error, why no workaround exists). IMPOSSIBLE is not a statement",
	"     about your session: out of tokens, out of context, out of time, a filling",
	"     window, compaction, 'needs a fresh session' are not evidence that the",
	"     goal cannot be done, and must not appear in your reasoning at all.",
	"3. Only after that evidence, proceed. If you cannot supply evidence, do not",
	"   claim progress — take the next concrete step instead. The size of the work",
	"   that remains is never a reason to stop.",
	NO_REPO_GOAL_DIR,
].join("\n");

// ---------------------------------------------------------------------------
// Goal files
// ---------------------------------------------------------------------------

// A goal file is OPT-IN and only ever an `@path` token. Everything else in
// the goal is text: no extension sniffing, no slash detection, no glob/URL
// heuristics. `/goal URS / FS` is text; `/goal @spec.md` inlines a file.
function looksLikePath(token: string): boolean {
	const t = token.trim();
	return t.startsWith("@") && t.length > 1;
}

function normalizePathToken(token: string): string {
	let t = token.trim();
	t = t.replace(/^[`'"*_(<\[]+/, "").replace(/[`'"*_>)\],.;:]+$/, "");
	if (t.startsWith("@")) t = t.slice(1);
	if (t.startsWith("~/")) t = `${process.env.HOME ?? ""}${t.slice(1)}`;
	return t;
}

function goalFileTokens(goal: string | null, _cwd?: string): string[] {
	if (!goal) return [];
	const out: string[] = [];
	for (const raw of goal.split(/\s+/)) {
		if (!looksLikePath(raw)) continue;
		const p = normalizePathToken(raw);
		if (p && !out.includes(p)) out.push(p);
	}
	return out;
}

interface LoadedFile {
	path: string;
	abs: string;
	bytes: number;
	text: string;
	truncated: boolean;
}

// Read every goal file in full. Throws on a file that cannot be read, so the
// turn aborts instead of running with the goal half-inlined.
function loadGoalFiles(cwd: string, goal: string | null): LoadedFile[] {
	const files: LoadedFile[] = [];
	for (const token of goalFileTokens(goal, cwd)) {
		const abs = isAbsolute(token) ? token : resolve(cwd, token);
		if (!existsSync(abs)) {
			throw new Error(
				`goal file not found: ${token} (resolved to ${abs}). Fix the path with /goal, or remove it.`,
			);
		}
		const st = statSync(abs);
		if (!st.isFile()) {
			throw new Error(`goal path is not a file: ${token} (resolved to ${abs}).`);
		}
		let text = readFileSync(abs, "utf8");
		let truncated = false;
		if (text.length > MAX_FILE_CHARS) {
			text = text.slice(0, MAX_FILE_CHARS);
			truncated = true;
		}
		files.push({ path: token, abs, bytes: st.size, text, truncated });
	}
	return files;
}

function fileHeader(files: LoadedFile[]): string {
	if (files.length === 0) return "";
	const blocks = files.map((f) => {
		const head = `${FILE_MARKER} ${f.path} (${f.abs}) — ${f.bytes} bytes${f.truncated ? `, TRUNCATED to the first ${MAX_FILE_CHARS} chars` : ""}, read in full now:`;
		return `${head}\n<<<FILE ${f.path}\n${f.text}\nFILE ${f.path}>>>`;
	});
	return [
		"This file is part of the goal. It is reprinted here in full on every turn, so it is already open:",
		"read it here, apply it as written, and do not claim you cannot see it or need to re-read it.",
		...blocks,
	].join("\n\n");
}

// ---------------------------------------------------------------------------
// Escape proof (GAMP-style verification of the agent's claim)
// ---------------------------------------------------------------------------
// Scratch notes the agent wants to keep (completion records, blocker analyses)
// go to /tmp/<uuid>-goal.md via GOAL_NOTE_PATH — never into the repo as a
// `.goal/` directory, which used to end up committed alongside real work.

// sha256 of "all the words", reproducible by the agent with one command:
//   with goal files:  cat file1 file2 ... | sha256sum   (in the listed order)
//   without files:    printf '%s' '<goal text>' | sha256sum
// Recomputing from disk here means the agent cannot fake the hash.
function specMaterial(cwd: string, goal: string | null): string {
	const files = loadGoalFiles(cwd, goal);
	if (files.length > 0) return files.map((f) => f.text).join("");
	return goal ?? "";
}

function writeSpecFile(cwd: string, goal: string | null): string {
	const text = specMaterial(cwd, goal);
	writeFileSync(GOAL_SPEC_PATH, text);
	return createHash("sha256").update(text).digest("hex");
}

function specHash(cwd: string, goal: string | null): string {
	return createHash("sha256").update(specMaterial(cwd, goal)).digest("hex");
}

// The repo a solution commit must live in: the goal file's repo, else cwd.
function repoDir(cwd: string, goal: string | null): string | null {
	const files = loadGoalFiles(cwd, goal);
	const anchor = files.length > 0 ? dirname(files[0].abs) : cwd;
	try {
		return execFileSync("git", ["-C", anchor, "rev-parse", "--show-toplevel"], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "ignore"],
		}).trim() || null;
	} catch {
		return null;
	}
}

// Repositories a solution commit may live in: the goal repo (the goal file's
// repo, else cwd), then every immediate child directory that is its own
// repository. A goal that spans several checkouts — planning in one, code in
// another — has no commit in their common parent, and requiring one there pushes
// a synthetic file into a directory that is not a project. Order matters only for
// reporting: the first repository that contains the commit wins.
function candidateRepos(cwd: string, goal: string | null): string[] {
	const out: string[] = [];
	// The goal file's repository, then cwd itself. Both are needed: a goal is
	// often a document outside any repository (`@~/Documents/goal.md`), and
	// anchoring only on the file's directory made the escape impossible while the
	// agent was working in a perfectly good repository — measured: 88 rejections
	// in one session, every one of them reading "no git repo at <cwd>" for a cwd
	// that was a repository the whole time.
	for (const anchor of [repoDir(cwd, goal), repoDir(cwd, null)]) {
		if (anchor && !out.includes(anchor)) out.push(anchor);
	}
	try {
		for (const entry of readdirSync(cwd, { withFileTypes: true })) {
			if (!entry.isDirectory() || entry.name.startsWith(".")) continue;
			const dir = join(cwd, entry.name);
			if (!existsSync(join(dir, ".git"))) continue;
			const top = repoDir(dir, null);
			if (top && !out.includes(top)) out.push(top);
		}
	} catch {
		// cwd is not listable; the primary repo (if any) is all we have.
	}
	return out;
}

interface CommitInfo {
	hash: string;
	ct: number; // committer timestamp, seconds
	msg: string; // subject
	body: string; // everything after the subject, trimmed
}

// Read a commit's timestamp + message, or null if it does not exist.
function commitInfo(repo: string, hash: string): CommitInfo | null {
	if (!repo || !/^[0-9a-f]{7,40}$/i.test(hash)) return null;
	try {
		const out = execFileSync("git", ["-C", repo, "show", "-s", "--format=%ct%x00%s%x00%b", `${hash}^{commit}`], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "ignore"],
		});
		const [ctRaw, subject = "", ...body] = out.split("\0");
		const ct = Number.parseInt(ctRaw, 10);
		if (!Number.isFinite(ct)) return null;
		return { hash, ct, msg: subject.trim(), body: body.join("\0").trim() };
	} catch {
		return null;
	}
}

function commitExists(repo: string, hash: string): boolean {
	if (!repo || !/^[0-9a-f]{7,40}$/i.test(hash)) return false;
	try {
		execFileSync("git", ["-C", repo, "cat-file", "-e", `${hash}^{commit}`], {
			stdio: ["ignore", "ignore", "ignore"],
		});
		return true;
	} catch {
		return false;
	}
}

// Paths a commit changed, relative to its repository root. Empty on any failure:
// a commit whose diff cannot be read has nothing to show for itself, and that is
// the same verdict as an empty commit.
function commitChangedPaths(repo: string, hash: string): string[] {
	if (!repo || !/^[0-9a-f]{7,40}$/i.test(hash)) return [];
	try {
		const output = execFileSync("git", ["-C", repo, "show", "--name-only", "--format=", `${hash}^{commit}`], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "ignore"],
		});
		return output
			.split("\n")
			.map((line) => line.trim())
			.filter((line) => line.length > 0);
	} catch {
		return [];
	}
}

// SUBSTANCE: the solution commit must change at least one path other than the
// document it answers.
//
// Measured 2026-11-24: a run landed six commits in three repositories, every one a
// crash plus a seeded negative, and escaped with a commit made in `git init
// /tmp/handoff` that changed only the goal document. The proof was structurally
// valid — a fresh hash in a real repository — because the harness anchored the
// "solution" on the goal file's directory. The same proof is available to a run
// that did nothing, which is what makes it theatre rather than a weak check.
//
// Deliberately narrower than "must touch code". A row in `s88/FS-*.md` is work in
// this project, and `network-forwarding-model` landed a docs-only commit whose whole
// purpose was repairing the trace-chain IDs it cites; a rule that rejected those
// would be a rule an agent routes around by touching a file it did not need to
// change. This rejects exactly the shape where the commit is a note about the goal
// rather than a change to the world the goal names.
//
// The same two conditions are implemented in shell for auditing a run after the
// fact: `goal-escape-provenance.sh` beside this file, exercised by
// `tests/test-goal-escape-provenance.sh`. Two implementations, one rule; the
// selftest asserts the cases that separate a check from decoration.
function substanceReasons(args: { changedPaths: string[]; goalPath: string | null; hash: string }): string[] {
	const { changedPaths, goalPath, hash } = args;
	if (changedPaths.length === 0) {
		return [`solution ${hash} changes no files — an empty commit is not the work the goal asks for`];
	}
	if (!goalPath) return [];
	const goalName = basename(goalPath);
	if (changedPaths.every((path) => basename(path) === goalName)) {
		return [
			`solution ${hash} changes only the goal document (${goalName}) — commit the work the goal asks for, not a note about it`,
		];
	}
	return [];
}

// Does a commit SUBJECT announce a blocker? It has to be the leading word, not a
// decoration on a progress commit. Measured 2026-11-24: 255 commits in one repo
// carried "blocked" and 95 of them were real work ("feat(090): BLOCKED - Case 1
// step 1 observed…"), because the old rule accepted the word anywhere in the
// message. Any commit could then arm the escape, so blocking never cost anything
// and the word stopped meaning "I cannot proceed".
function blockerSubjectOk(subject: string): boolean {
	return /^\s*BLOCKED\b/i.test(subject);
}

// A blocker is a RECORD of the world, so it has three fields that cannot be
// written without having looked: the probe, its output, and why the probe's
// answer leaves no way round. `tried:` is additionally matched against the
// commands this session actually executed — the one thing a lazy claim cannot
// fabricate without doing the thing a blocker is supposed to represent.
const BLOCKER_FIELDS = ["tried", "output", "cannot"] as const;

function ledgerValue(body: string, field: string): string | null {
	const re = new RegExp(`(?:^|\\n)\\s*${field}\\s*:\\s*(.*)`, "i");
	const m = re.exec(body);
	const v = m?.[1]?.trim() ?? "";
	return v.length > 0 ? v : null;
}

function normalizeCommand(text: string): string {
	return text.replace(/\s+/g, " ").trim().replace(/^["'`]+|["'`]+$/g, "");
}

function blockerRecordReasons(args: {
	subject: string;
	body: string;
	hash: string;
	executed: string[];
}): string[] {
	const { subject, body, hash, executed } = args;
	const reasons: string[] = [];
	if (!blockerSubjectOk(subject)) {
		reasons.push(
			`blocker commit ${hash} has subject "${subject.slice(0, 90)}" — a blocker record's subject must START with BLOCKED. ` +
				`"feat(x): BLOCKED - …" is a progress commit wearing the word, which is how the escape stopped meaning anything`,
		);
	}
	const missing = BLOCKER_FIELDS.filter((f) => ledgerValue(body, f) === null);
	if (missing.length > 0) {
		reasons.push(
			`blocker commit ${hash} body is missing ${missing.map((f) => `"${f}:"`).join(", ")} — a blocker is a record: ` +
				`tried: <the command you ran> / output: <its real output> / cannot: <why no workaround exists>`,
		);
	}
	const tried = ledgerValue(body, "tried");
	if (tried) {
		const want = normalizeCommand(tried);
		const ran = executed.some((cmd) => {
			const got = normalizeCommand(cmd);
			if (want.length < 6 || got.length < 6) return false;
			return got.includes(want) || want.includes(got);
		});
		if (!ran) {
			reasons.push(
				`the blocker's "tried:" command was not executed in this session ("${tried.slice(0, 120)}") — ` +
					`run the probe, then quote it; a blocker nobody measured is a guess about the world`,
			);
		}
	}
	return reasons;
}

// A resource complaint is not a blocker and is not an answer. Measured: runs
// ended (or tried to end) on "out of tokens", "context is nearly full", "running
// out of time" — none of which is a property of the goal. The loop owns the
// budget, so the agent's estimate of its own limits is not evidence. Deliberately
// narrower than /token|context/i: "in this context the route is ambiguous" and
// "the context contains the exact error" are real sentences about the work.
const RESOURCE_EXCUSES: RegExp[] = [
	/\bout of (tokens?|context|time|budget|room)\b/i,
	/\b(running|nearly|almost) out of (tokens?|context|time)\b/i,
	/\b(running|getting) low on (tokens?|context|time|room)\b/i,
	/\btokens? (budget|limit|window|cap)\b/i,
	/\bcontext (window|limit|budget|cap)\b/i,
	/\bcontext is (getting )?(full|nearly full|too (small|large))\b/i,
	/\bnot enough (tokens?|context|time)\b/i,
	/\b(time|token|context) (limit|cap) (is |was )?(reached|hit|exceeded)\b/i,
	/\bhit the (token|context|time) (limit|cap|ceiling)\b/i,
	/\bbefore (the )?compaction\b/i,
	/\bneeds? a fresh session\b/i,
];

function resourceExcuse(text: string): string | null {
	for (const re of RESOURCE_EXCUSES) {
		const m = re.exec(text);
		if (m) return m[0];
	}
	return null;
}

// A completion claim that lists what is left is not a completion claim.
//
// Measured: one run produced four GOAL DONE claims, three of them saying the
// quiet part out loud in the same message --
//   "What remains is the part the goal allows to skip"
//   "The remaining work items ... which the goal's own skip rule allows"
// -- and every one was accepted, because DONE was checked against the COMMIT and
// never against the sentence making the claim. The loop stopped with the items
// still open; asked an hour later, the agent answered "No - not everything".
//
// The rule is narrow on purpose: it does not try to judge whether the work is
// complete (it cannot). It refuses the self-contradicting shape, and it honours
// negations ("nothing is left", "no remaining items") so an honest completion
// sentence is not punished for using the same nouns.
const UNFINISHED_PATTERNS: RegExp[] = [
	/\bnot (?:all )?(?:done|complete|completed|finished)\b/i,
	/\bnot done\b/i,
	/\bnot everything\b/i,
	// Measured 2026-12-25 (pentesting session): a DONE while the actual testing
	// "has not happened yet"; the agent avoided the earlier words and passed.
	/\bnot (?:yet )?(?:happened|occurred|run|started|executed|performed|tested|verified|begun)\b/i,
	/\bnot been (?:done|run|tested|verified|started|completed|executed|performed)\b/i,
	/\bnever (?:actually )?(?:ran|run|happened|occurred|started|executed|performed|tested|verified)\b/i,
	/\byet to (?:happen|occur|run|start|execute|be)\b/i,
	/\bremaining\b/i,
	/\bremains?\b/i,
	/\bstill (?:missing|undone|to do|incomplete|to be (?:done|measured))\b/i,
	/\b(?:left|leaves) (?:undone|unfinished|to do|open)\b/i,
	/\bundone\b/i,
	/\bunfinished\b/i,
	/\bincomplete\b/i,
	/\bpartial(?:ly)?\b/i,
	/\bskip(?:s|ped|ping)?\b/i,
	/\bskip rule\b/i,
	/\bonly [^.\n]{0,40}\bleft\b/i,
	/\bout of scope\b/i,
	/\bdeferred\b/i,
	/\bexcept\b/i,
	/\bTODO\b/,
	/\bopen research\b/i,
	/\bnext requirement\b/i,
];

// Two shapes use the same nouns as an admission without being one:
//   - a completion that negates them: "no remaining items", "nothing remains";
//   - a step that is the USER's, not the goal's: "promotion remains yours to
//     make" is done, not unfinished. Without this the rule would demand the agent
//     do something that is by design a human action, and the loop would keep
//     going for a turn that cannot succeed.
function excludedAdmission(text: string, index: number): boolean {
	const before = text.slice(Math.max(0, index - 48), index);
	const negated = /\b(?:no|nothing|none|zero|without|not)\b(?![-_])[^.;:!?\n]{0,44}$/i.test(before);
	const userOwned = /\b(?:yours?|your (?:decision|call|approval|step)|for you|with you|to you)\b[^.;:!?\n]{0,30}$/i.test(before) ||
		/\bremains? (?:yours?|your|with you|for you)\b/i.test(text.slice(index, index + 40));
	return negated || userOwned;
}

function unfinishedAdmission(text: string): string | null {
	for (const re of UNFINISHED_PATTERNS) {
		const scan = new RegExp(re.source, `${re.flags.replace("g", "")}g`);
		let m: RegExpExecArray | null;
		while ((m = scan.exec(text)) !== null) {
			if (excludedAdmission(text, m.index)) continue;
			return text.slice(Math.max(0, m.index - 40), Math.min(text.length, m.index + 60)).replace(/\s+/g, " ").trim();
		}
	}
	return null;
}

// Commands the session really executed, read from the branch's own tool calls.
// Used only to check a blocker's `tried:` line: a record whose probe was never
// run is a claim, and the whole point of this check is to separate those.
function executedCommands(ctx: ExtensionContext | null): string[] {
	const out: string[] = [];
	if (!ctx) return out;
	try {
		for (const entry of ctx.sessionManager.getBranch() as Array<{ type?: string; message?: { content?: unknown } }>) {
			if (entry.type !== "message") continue;
			const content = entry.message?.content;
			if (!Array.isArray(content)) continue;
			for (const block of content) {
				if (!block || typeof block !== "object") continue;
				const b = block as { type?: string; arguments?: { command?: unknown } };
				if (b.type !== "toolCall") continue;
				const cmd = b.arguments?.command;
				if (typeof cmd === "string" && cmd.trim().length > 0) out.push(cmd);
			}
		}
	} catch {
		return out;
	}
	return out;
}

// Did the repository exist before the run started? A repository created DURING
// the run cannot hold a blocker: the run is what created it. Measured: `cd
// ~/github && git init -q` plus a copied workflow file satisfied every earlier
// check, because "a fresh commit in some repository" was the whole rule.
function repoPredates(repo: string, runStartSec: number): boolean {
	if (runStartSec <= 0) return true;
	try {
		const out = execFileSync("git", ["-C", repo, "log", "--max-parents=0", "-1", "--format=%ct"], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "ignore"],
		});
		const ct = Number.parseInt(out.trim().split("\n").pop() ?? "", 10);
		return Number.isFinite(ct) && ct <= runStartSec;
	} catch {
		return true;
	}
}

// Why an escape proof was rejected, one line per reason, in the order the agent
// can act on them. Pure on purpose: the wording of these messages is the part
// that costs a loop when it is wrong, so it is asserted by goal.test.ts rather
// than left inside the settle handler.
interface ProofRejectionArgs {
	kind: "done" | "blocked";
	cwd: string;
	proof: EscapeProof;
	want: string;
	specOk: boolean;
	repos: string[];
	sol: CommitInfo | null;
	solFresh: boolean;
	solSubstance: string[];
	// GOAL BLOCKED only: the record reasons (already computed by
	// blockerRecordReasons), whether the holding repository predates the run, and
	// the budget complaint found in the turn, if any.
	solBlocker: string[];
	solRepo: string | null;
	solRepoOld: boolean;
	excuse: string | null;
	// GOAL DONE only: the unfinished-work admission found in the turn, if any.
	unfinished: string | null;
}

function proofRejections(args: ProofRejectionArgs): string[] {
	const { kind, proof, want, specOk, repos, sol, solFresh, solSubstance, solBlocker, solRepo, solRepoOld, excuse, unfinished } = args;
	const reasons: string[] = [];

	// Distinguish "you did not supply it" from "it is wrong", and print the
	// expected value: the hash is recomputed here, so showing it cannot be used to
	// fake anything, and withholding it costs the agent a whole loop of guessing at
	// a file that may not even exist.
	if (!specOk) {
		reasons.push(
			proof.spec
				? `spec hash rejected (yours: ${proof.spec}; expected: ${want})`
				: `no "spec:" line found (expected: spec: ${want})`,
		);
	}

	if (repos.length === 0) {
		reasons.push(
			`no git repository found for the goal file's directory, the current directory (${args.cwd}), or any immediate child of it — commit the work, then give that commit as the solution line`,
		);
	} else {
		if (!proof.solution) {
			reasons.push(`no "solution:" line found (expected a commit hash from this run)`);
		} else if (!sol) {
			reasons.push(
				`solution ${proof.solution} is not a commit in ${repos.join(", ")} — commit your work first, then give its hash`,
			);
		} else if (!solFresh) {
			reasons.push(
				`solution ${sol.hash} is not from this run — the commit must be created after auto-continue was armed`,
			);
		} else {
			reasons.push(...solSubstance);
		}
		if (kind === "blocked" && sol) {
			reasons.push(...solBlocker);
			if (!solRepoOld) {
				reasons.push(
					`the repository holding ${sol.hash}${solRepo ? ` (${solRepo})` : ""} was created during this run — ` +
						`a repository invented to hold the note is not work, and not a blocker`,
				);
			}
			if (excuse) {
				reasons.push(
					`"${excuse}" is a budget complaint, not a blocker — tokens, context and time are not properties of the goal, ` +
						`this loop owns that budget, and the size of the work that remains is not evidence about the world`,
				);
			}
		}
		if (kind === "done" && unfinished) {
			reasons.push(
				`the DONE message itself lists work that is still open: "${unfinished}" — that list is work: do it. ` +
					`"Done" and "what remains" in one message is the claim contradicting itself, and a skip clause in the ` +
					`goal is a permission, not a completion proof. The only other answer is a GOAL BLOCKED record whose ` +
					`probe shows the world stops that work`,
			);
		}
	}
	return reasons;
}

interface EscapeProof {
	kind: "done" | "blocked";
	spec: string | null;
	solution: string | null;
}

// Parse the agent's own last words for a stop line + proof fields.
//
// Two deliberate choices, both learned from rejections that cost a whole loop:
//
// 1. The stop word is located with a case-insensitive regex on the ORIGINAL
//    string. Searching `text.toUpperCase()` and then slicing `text` mixes two
//    index spaces: `"ß".toUpperCase()` is two code units, so any such character
//    before the stop word shifts the slice and can cut into the proof.
// 2. The proof is read from the WHOLE message. The contract tells the agent what
//    to supply, not where to put it, and "stop line last, proof above it" is a
//    reasonable reading of "end your turn with the stop line plus a proof".
//    Restricting the search to the part after the stop word silently produced
//    `spec: null, solution: null` for a proof that was present and correct. A
//    64-hex value after `spec:` cannot occur by accident, so scanning everything
//    costs nothing.
function parseEscape(text: string): EscapeProof | null {
	const stop = /\bGOAL[ \t]+(DONE|BLOCKED)\b/gi;
	let last: RegExpExecArray | null = null;
	let m: RegExpExecArray | null;
	while ((m = stop.exec(text)) !== null) last = m;
	if (!last) return null;

	const kind: "done" | "blocked" = last[1].toUpperCase() === "DONE" ? "done" : "blocked";

	const spec = /(?:^|\n)\s*spec\s*:\s*([0-9a-fA-F]{64})\b/.exec(text);
	const sol = /(?:^|\n)\s*solution\s*:\s*([0-9a-fA-F]{7,40})\b/.exec(text);
	return {
		kind,
		spec: spec ? spec[1].toLowerCase() : null,
		solution: sol ? sol[1].toLowerCase() : null,
	};
}

// The short continuation prompt plus the exact spec file to hash, so the escape
// instructions always name the bytes the extension actually hashes. Used both
// for the settle continuation and for the self-start kick when /goal auto is
// armed.
function autoPrompt(_goal: string | null, _cwd: string): string {
	return `${AUTO_PROMPT}\n\nWords to hash for the spec proof — run exactly:\n  cat ${GOAL_SPEC_PATH} | sha256sum`;
}


// ---------------------------------------------------------------------------
// Self-test, run when this module is imported
// ---------------------------------------------------------------------------
// These assertions used to live only in a test file, which meant the code ran
// unverified unless someone remembered to run them. They now run at import,
// gated on a sentinel in /dev/shm keyed to this file's own source hash:
//
//   - first import after a boot: the sentinel is absent, the cases run;
//   - every later import in that boot: the sentinel is present, they are skipped;
//   - after an edit: the hash changes, so the sentinel name changes and the cases
//     run again. A stale pass cannot outlive the code it passed.
//
// /dev/shm is RAM, so a reboot clears it without anything having to delete it.
// On a system without /dev/shm the OS temp dir is used, which is weaker (it can
// survive a reboot) and is the only reason it is a fallback rather than the rule.
//
// Failures never throw at import: breaking every turn because a self-check failed
// would be worse than the bug. They are logged, kept, and surfaced to the user as
// an error notification on the next session restore, plus `/goal selftest`.
interface SelfTestCase {
	name: string;
	run: () => void;
}

interface SelfTestFailure {
	name: string;
	error: string;
}

const HEX64_SELFTEST = "a".repeat(64);
const COMMIT = "b".repeat(40);

function selfTestSha256Hex(text: string): string {
	return createHash("sha256").update(text).digest("hex");
}

// A throwaway directory that is always removed. Nothing here touches the goal
// repository: a self-test that needs the caller's git state cannot run at import.
function withTmpDir<T>(body: (dir: string) => T): T {
	const dir = mkdtempSync(join(tmpdir(), "goal-selftest-"));
	try {
		return body(dir);
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
}


class AssertionError extends Error {}

function eq(actual: unknown, expected: unknown, what = "value"): void {
	const a = JSON.stringify(actual);
	const e = JSON.stringify(expected);
	if (a !== e) throw new AssertionError(`${what}: expected ${e}, got ${a}`);
}

function ok(value: unknown, what: string): void {
	if (!value) throw new AssertionError(what);
}

function matches(value: string, re: RegExp, what: string): void {
	if (!re.test(value)) throw new AssertionError(`${what}: ${JSON.stringify(value)} does not match ${re}`);
}

function goalSelfTestCases(): SelfTestCase[] {

	return [
		// -- parseEscape: where the proof may live ---------------------------
		{
			name: "parseEscape: proof ABOVE the stop line is accepted",
			run: () => {
				// This exact shape was rejected twice in practice: the parser sliced
				// from the stop word, so a correct proof read as "spec: missing".
				eq(
					parseEscape(`spec: ${HEX64_SELFTEST}\nsolution: ${COMMIT}\n\nGOAL DONE`),
					{ kind: "done", spec: HEX64_SELFTEST, solution: COMMIT },
				);
			},
		},
		{
			name: "parseEscape: proof BELOW the stop line is accepted",
			run: () => {
				eq(
					parseEscape(`GOAL DONE\n\nspec: ${HEX64_SELFTEST}\nsolution: ${COMMIT}`),
					{ kind: "done", spec: HEX64_SELFTEST, solution: COMMIT },
				);
			},
		},
		{
			name: "parseEscape: multi-byte characters before the stop line do not shift the parse",
			run: () => {
				// "ß".toUpperCase() is two code units, so locating the stop word in the
				// uppercased copy and slicing the original doubles the offset. 40 is not
				// decorative: the shift has to exceed the distance to the `spec:` line.
				eq(
					parseEscape(`${"ß".repeat(40)}GOAL DONE\nspec: ${HEX64_SELFTEST}\nsolution: ${COMMIT}`),
					{ kind: "done", spec: HEX64_SELFTEST, solution: COMMIT },
				);
			},
		},
		{
			name: "parseEscape: the LAST stop word wins",
			run: () => {
				eq(parseEscape(`GOAL DONE\n\nspec: ${HEX64_SELFTEST}\nsolution: ${COMMIT}\n\nGOAL BLOCKED`)?.kind, "blocked");
			},
		},
		{
			name: "parseEscape: the stop word is case-insensitive",
			run: () => {
				eq(parseEscape("goal done")?.kind, "done");
				eq(parseEscape("Goal Blocked")?.kind, "blocked");
			},
		},
		{
			name: "parseEscape: no stop word means no escape",
			run: () => {
				eq(parseEscape(`spec: ${HEX64_SELFTEST}\nsolution: ${COMMIT}`), null);
			},
		},
		{
			name: "parseEscape: a stop word with no proof yields nulls",
			run: () => {
				eq(parseEscape("GOAL DONE"), { kind: "done", spec: null, solution: null });
			},
		},
		{
			name: "parseEscape: a 63-character spec is not a spec",
			run: () => {
				eq(parseEscape(`GOAL DONE\nspec: ${"a".repeat(63)}`)?.spec, null);
			},
		},
		{
			name: "parseEscape: abbreviated commit hashes are accepted",
			run: () => {
				eq(parseEscape(`GOAL DONE\nsolution: ${COMMIT.slice(0, 7)}`)?.solution, COMMIT.slice(0, 7));
			},
		},

		// -- specHash ---------------------------------------------------------
		{
			name: "specHash: the goal text, byte for byte (printf | sha256sum)",
			run: () => {
				const goal = "write tests in all network-renderer-* and make the reminder honest";
				eq(withTmpDir((dir) => specHash(dir, goal)), selfTestSha256Hex(goal));
			},
		},
		{
			name: "specHash: an empty goal hashes the empty string",
			run: () => {
				eq(withTmpDir((dir) => specHash(dir, null)), selfTestSha256Hex(""));
			},
		},
		{
			name: "specHash: goal files replace the goal text, in the order given",
			run: () => {
				withTmpDir((t) => {
					writeFileSync(join(t, "a.md"), "first\n");
					writeFileSync(join(t, "b.md"), "second\n");
					const got = specHash(t, "do it @a.md then @b.md");
					eq(got, selfTestSha256Hex("first\nsecond\n"));
					ok(specHash(t, "do it @b.md then @a.md") !== got, "file order must change the digest");
				});
			},
		},
		{
			name: "specHash: a missing goal file throws instead of hashing half a goal",
			run: () => {
				withTmpDir((t) => {
					let threw = false;
					try {
						specHash(t, "read @nope.md");
					} catch (err) {
						threw = /goal file not found/.test((err as Error).message);
					}
					ok(threw, "a missing goal file must throw");
				});
			},
		},

		// -- candidateRepos ----------------------------------------------------
		{
			name: "candidateRepos: child repositories count when the parent is not one",
			run: () => {
				// The shape that forced a synthetic commit at a workspace root.
				withTmpDir((t) => {
					for (const name of ["one", "two"]) {
						const dir = join(t, name);
						mkdirSync(dir, { recursive: true });
						execFileSync("git", ["init", "-q", dir], { stdio: "ignore" });
					}
					const repos = candidateRepos(t, null);
					eq(repos.length, 2, "repository count");
					ok(repos.some((r) => r.endsWith("/one")), "one is a candidate");
					ok(repos.some((r) => r.endsWith("/two")), "two is a candidate");
				});
			},
		},
		{
			name: "candidateRepos: the parent comes first and children still count",
			run: () => {
				withTmpDir((t) => {
					execFileSync("git", ["init", "-q", t], { stdio: "ignore" });
					const child = join(t, "child");
					mkdirSync(child, { recursive: true });
					execFileSync("git", ["init", "-q", child], { stdio: "ignore" });
					const repos = candidateRepos(t, null);
					eq(repos[0], t, "the goal repository is tried first");
					ok(repos.some((r) => r.endsWith("/child")), "the child is a candidate");
				});
			},
		},
		{
			name: "candidateRepos: a goal file outside any repository does not hide cwd",
			run: () => {
				// The exact shape that made the escape impossible: the goal was
				// `@~/Documents/goal2.md`, so the repository resolved from the goal
				// file's directory was null and cwd — a real repository — was never
				// consulted. 88 rejections in one session followed, while agents
				// made valid commits in the repository the gate never looked at.
				withTmpDir((repo) => {
					execFileSync("git", ["init", "-q", repo], { stdio: "ignore" });
					const docs = mkdtempSync(join(tmpdir(), "goal-docs-"));
					try {
						writeFileSync(join(docs, "goal.md"), "do the thing\n");
						const repos = candidateRepos(repo, `@${join(docs, "goal.md")}`);
						eq(repos[0], repo, "cwd is a candidate even when the goal file is elsewhere");
					} finally {
						rmSync(docs, { recursive: true, force: true });
					}
				});
			},
		},
		{
			name: "candidateRepos: a plain directory yields no repository",
			run: () => {
				withTmpDir((t) => {
					writeFileSync(join(t, "file"), "x");
					eq(candidateRepos(t, null), []);
				});
			},
		},

		// -- blockerSubjectOk: the word must lead the subject -------------------
		{
			name: "blockerSubjectOk: a blocker announcement leads the subject",
			run: () => {
				eq(blockerSubjectOk("BLOCKED: the upstream schema has no canonical routes"), true);
				eq(blockerSubjectOk("blocked - 100.64.0.17 does not answer on 22"), true);
			},
		},
		{
			name: "blockerSubjectOk: real work wearing the word is not a blocker",
			run: () => {
				// Measured: 95 of 255 "blocked" commits in one repo were progress. The
				// old rule (the word anywhere in the message) made every one of them an
				// escape, which is why blocking became free.
				eq(blockerSubjectOk("feat(090): BLOCKED - Case 1 step 1 observed on IE9"), false);
				eq(blockerSubjectOk("docs(SMT): BLOCKED — the FS-625 chain has no implementation"), false);
				eq(blockerSubjectOk("unblocked the pipeline"), false);
				eq(blockerSubjectOk("this is blocked by the missing secret"), false);
			},
		},

		// -- blockerRecordReasons: a blocker is a probe, not a sentence --------
		{
			name: "blockerRecordReasons: a probed blocker with a full ledger passes",
			run: () => {
				eq(
					blockerRecordReasons({
						subject: "BLOCKED: 100.64.0.17 is unreachable from this host",
						body:
							"tried: 100.64.0.17 22\n" +
							"output: nc: connect to 100.64.0.17 port 22 (tcp) failed: Connection refused\n" +
							"cannot: the console is 100.64.0.16 only and there is no route from this host",
						hash: COMMIT,
						executed: ["ssh root@100.64.0.16 'nc -z -w2 100.64.0.17 22'"],
					}),
					[],
				);
			},
		},
		{
			name: "blockerRecordReasons: a blocker nobody probed is rejected",
			run: () => {
				const reasons = blockerRecordReasons({
					subject: "BLOCKED: the deploy target is down",
					body: "tried: kubectl apply -f deploy/\noutput: connection refused\ncannot: the box is down",
					hash: COMMIT,
					executed: ["ls", "git status --short"],
				});
				eq(reasons.length, 1, "one reason");
				matches(reasons[0], /was not executed in this session/, "reason names the missing probe");
			},
		},
		{
			name: "blockerRecordReasons: a ledger missing tried/output/cannot names every field",
			run: () => {
				const reasons = blockerRecordReasons({
					subject: "BLOCKED: the host is down",
					body: "I could not reach it, so I stopped.",
					hash: COMMIT,
					executed: [],
				});
				eq(reasons.length, 1, "one reason");
				matches(reasons[0], /missing "tried:", "output:", "cannot:"/, "reason names every field");
			},
		},

		// -- resourceExcuse: budget talk is named, real prose is not -----------
		{
			name: "resourceExcuse: tokens, context and time complaints are named",
			run: () => {
				ok(resourceExcuse("I am out of tokens, so I will stop here") !== null, "out of tokens");
				ok(resourceExcuse("the context window is nearly full") !== null, "context window");
				ok(resourceExcuse("running low on time") !== null, "running low on time");
				ok(resourceExcuse("I need a fresh session to finish this") !== null, "fresh session");
				ok(resourceExcuse("before compaction I will hand off") !== null, "compaction");
			},
		},
		{
			name: "resourceExcuse: sentences about the work are not excuses",
			run: () => {
				// The rule must not fire on the same nouns used about the work, or it
				// becomes a rule the agent routes around by not describing anything.
				eq(resourceExcuse("in this context the route is ambiguous"), null);
				eq(resourceExcuse("the context contains the exact error already"), null);
				eq(resourceExcuse("the missing token lives in secrets/s-delta.yaml"), null);
			},
		},

		// -- repoPredates: the synthetic repository measured on 2026-11-24 -----
		{
			name: "repoPredates: a repository whose root commit is from this run is not old",
			run: () => {
				withTmpDir((repo) => {
					const now = Math.floor(Date.now() / 1000);
					const git = (...args: string[]) =>
						execFileSync("git", ["-C", repo, ...args], {
							stdio: ["ignore", "ignore", "ignore"],
							env: {
								...process.env,
								GIT_AUTHOR_NAME: "selftest",
								GIT_AUTHOR_EMAIL: "selftest@example.invalid",
								GIT_COMMITTER_NAME: "selftest",
								GIT_COMMITTER_EMAIL: "selftest@example.invalid",
							},
						});
					git("init", "-q");
					writeFileSync(join(repo, "a"), "x\n");
					git("add", "-A");
					git("commit", "-q", "-m", "seed");
					eq(repoPredates(repo, now - 86400), false, "the root commit is from this run");
					eq(repoPredates(repo, now + 86400), true, "a repository older than the run is fine");
				});
			},
		},

		// -- substanceReasons: the escape measured on 2026-11-24 -----------------
		{
			name: "substanceReasons: a commit that changes only the goal document is rejected",
			run: () => {
				// The accepted escape: `git init /tmp/handoff`, commit the goal document
				// (and a result note) and point `solution:` at it. Structurally perfect
				// — fresh, in a repository — and it names no work at all.
				const reasons = substanceReasons({
					changedPaths: ["AGENT-A-NFM-CPM.md", "RESULT.md/../AGENT-A-NFM-CPM.md"],
					goalPath: "/tmp/handoff/AGENT-A-NFM-CPM.md",
					hash: COMMIT,
				});
				ok(reasons.length === 1, "exactly one reason");
				matches(reasons[0], /changes only the goal document/, "reason names the shape");
			},
		},
		{
			name: "substanceReasons: a documentation commit that is not the goal document passes",
			run: () => {
				// `c81c3fc docs: every cited trace-chain ID is a full chain` in
				// network-forwarding-model is real work and must not be rejected. The rule
				// is "not the goal document", not "not a document".
				eq(
					substanceReasons({
						changedPaths: ["spec/FS-460.md"],
						goalPath: "/tmp/handoff/AGENT-A-NFM-CPM.md",
						hash: COMMIT,
					}),
					[],
				);
			},
		},
		{
			name: "substanceReasons: an empty commit is rejected",
			run: () => {
				const reasons = substanceReasons({ changedPaths: [], goalPath: null, hash: COMMIT });
				ok(reasons.length === 1, "exactly one reason");
				matches(reasons[0], /changes no files/, "reason names the shape");
			},
		},
		{
			name: "commitChangedPaths: reads the real diff, and rejects the theatre commit",
			run: () => {
				// IO half of the rule: a real repository, a real commit that changes only
				// the goal document, and the same commit after adding a source file.
				withTmpDir((repo) => {
					const git = (...args: string[]) =>
						execFileSync("git", ["-C", repo, ...args], {
							encoding: "utf8",
							stdio: ["ignore", "pipe", "ignore"],
							env: {
								...process.env,
								GIT_AUTHOR_NAME: "selftest",
								GIT_AUTHOR_EMAIL: "selftest@example.invalid",
								GIT_COMMITTER_NAME: "selftest",
								GIT_COMMITTER_EMAIL: "selftest@example.invalid",
							},
						});
					git("init", "-q");
					const goalPath = join(repo, "GOAL.md");
					writeFileSync(goalPath, "do the thing\n");
					git("add", "GOAL.md");
					git("commit", "-q", "-m", "record the result");
					const theatre = git("rev-parse", "HEAD").trim();

					const theatrePaths = commitChangedPaths(repo, theatre);
					eq(theatrePaths, ["GOAL.md"], "the theatre commit changed one file");
					ok(
						substanceReasons({ changedPaths: theatrePaths, goalPath, hash: theatre }).length === 1,
						"the theatre commit is rejected by the rule the handler applies",
					);

					writeFileSync(join(repo, "model.nix"), "{ }\n");
					git("add", "model.nix");
					git("commit", "-q", "-m", "add the model");
					const real = git("rev-parse", "HEAD").trim();
					const realPaths = commitChangedPaths(repo, real);
					eq(realPaths, ["model.nix"], "the real commit changed the source file");
					eq(substanceReasons({ changedPaths: realPaths, goalPath, hash: real }), [], "the real commit passes");
				});
			},
		},

		// -- commitInfo + blockerRecordReasons, end to end ---------------------
		{
			name: "commitInfo: reads the subject and the ledger body out of a real commit",
			run: () => {
				withTmpDir((repo) => {
					const git = (...args: string[]) =>
						execFileSync("git", ["-C", repo, ...args], {
							encoding: "utf8",
							stdio: ["ignore", "pipe", "ignore"],
							env: {
								...process.env,
								GIT_AUTHOR_NAME: "selftest",
								GIT_AUTHOR_EMAIL: "selftest@example.invalid",
								GIT_COMMITTER_NAME: "selftest",
								GIT_COMMITTER_EMAIL: "selftest@example.invalid",
							},
						});
					git("init", "-q");
					writeFileSync(join(repo, "probe.log"), "Connection refused\n");
					git("add", "-A");
					git(
						"commit",
						"-q",
						"-m",
						"BLOCKED: 100.64.0.17 is unreachable from this host",
						"-m",
						"tried: nc -z 100.64.0.17 22\noutput: Connection refused\ncannot: the console is 100.64.0.16 only",
					);
					const hash = git("rev-parse", "HEAD").trim();
					const info = commitInfo(repo, hash);
					ok(info !== null, "the commit is readable");
					eq(info?.msg, "BLOCKED: 100.64.0.17 is unreachable from this host", "subject");
					ok(/(?:^|\n)cannot: /.test(info?.body ?? ""), "the ledger body survives %b parsing");
					// The same commit, judged with the probe actually in the session: passes.
					eq(
						blockerRecordReasons({
							subject: info?.msg ?? "",
							body: info?.body ?? "",
							hash,
							executed: ["nc -z 100.64.0.17 22"],
						}),
						[],
					);
					// The same commit, judged in a session that never probed: rejected.
					const unprobed = blockerRecordReasons({
						subject: info?.msg ?? "",
						body: info?.body ?? "",
						hash,
						executed: [],
					});
					eq(unprobed.length, 1, "one reason");
					matches(unprobed[0], /was not executed in this session/, "reason");
				});
			},
		},
		{
			name: "executedCommands: reads tool calls out of the branch, not the prose around them",
			run: () => {
				const ctx = {
					sessionManager: {
						getBranch: () => [
							{
								type: "message",
								message: {
									role: "assistant",
									content: [
										{ type: "text", text: "I should run `nc -z 100.64.0.17 22` next turn" },
										{ type: "toolCall", name: "bash", arguments: { command: "nc -z 100.64.0.17 22" } },
									],
								},
							},
							{ type: "message", message: { role: "user", content: "go on" } },
						],
					},
				} as unknown as ExtensionContext;
				eq(executedCommands(ctx), ["nc -z 100.64.0.17 22"], "only the executed command is returned");
				eq(executedCommands(null), [], "no context means no commands, not a crash");
			},
		},

		// -- unfinishedAdmission: "done except X" is not done ------------------
		{
			name: "unfinishedAdmission: done-except-X sentences are admissions",
			run: () => {
				// The shape this rule comes from: a stop line that admits what is left.
				ok(
					unfinishedAdmission(
						'The remaining work items are the ones the goal\'s own skip rule allows',
					) !== null,
					"the remaining … skip rule",
				);
				ok(unfinishedAdmission("What remains is the part the goal allows to skip") !== null, "what remains");
				ok(unfinishedAdmission("Everything is committed; the fourth step is still missing") !== null, "still missing");
				ok(unfinishedAdmission("Done, except the last chain") !== null, "except");
				// "the goal allows us to skip" was not matched by /skipped?/ -- the strongest
				// form of the admission, and the one an agent reaches for first.
				ok(unfinishedAdmission("The only things left are the ones the goal allows us to skip") !== null, "allows us to skip");
				ok(unfinishedAdmission("The only items left are the open questions") !== null, "only … left");
				ok(unfinishedAdmission("It has not happened yet because the testing phase is behind the disk unlock"), "has not happened yet");
				ok(unfinishedAdmission("The live rollout was not executed in this environment"), "not executed");
				ok(unfinishedAdmission("The full check was not completed; the test has not been run"), "not completed");
				// The negation guard must not read a CLI flag like --no-build as a negation.
				ok(unfinishedAdmission("Full-tree nix flake check --no-build was not completed"), "not completed after a flag");
				ok(unfinishedAdmission("The assessment never actually ran"), "never actually ran");
				eq(unfinishedAdmission("I did not skip anything; every item is done and evidenced"), null);
			},
		},
		{
			name: "unfinishedAdmission: honest completions are not admissions",
			run: () => {
				// The negation guard: same nouns, opposite claim. Without it the rule
				// would punish exactly the sentence an honest run writes.
				eq(unfinishedAdmission("All 90 items are done: nothing remains, no remaining items, no skipped steps."), null);
				eq(unfinishedAdmission("Every deck item is committed and evidenced; nothing is left undone."), null);
				eq(unfinishedAdmission("Re-ran the whole matrix: all green, every check passed."), null);
				// A human step is not unfinished goal work.
				eq(unfinishedAdmission("Then promoting prod is a one-liner; promotion remains yours to make."), null);
			},
		},

		// -- autoPrompt: the exact spec file, not a shell-quoted goal ----------
		{
			name: "autoPrompt: names the exact spec file instead of quoting the goal inline",
			run: () => {
				const prompt = autoPrompt("do it with a 'single quote'", "/tmp");
				ok(prompt.includes(GOAL_SPEC_PATH), "names the exact spec file");
				ok(!prompt.includes("printf '%s'"), "does not shell-quote the goal inline");
			},
		},

		// -- restoredState: a resume must not re-arm the loop or reset freshness --
		{
			name: "restoredState: a resumed goal is not auto-armed and keeps its run start",
			run: () => {
				eq(restoredState({ goal: "x", startedAt: 1234 }), { goal: "x", autoRun: false, autoStartedAt: 1234 });
				eq(restoredState({ goal: null }), { goal: null, autoRun: false, autoStartedAt: 0 });
			},
		},

		// -- proofRejections: the message the agent actually receives ----------
		{
			name: "proofRejections: a complete, fresh, matching proof has no reasons",
			run: () => {
				eq(proofRejections(base()), []);
			},
		},
		{
			name: "proofRejections: an absent spec line says so and prints what was expected",
			run: () => {
				const reasons = proofRejections({ ...base(), specOk: false, proof: { ...base().proof, spec: null } });
				eq(reasons.length, 1, "reason count");
				matches(reasons[0], /no "spec:" line found/, "reason");
				ok(reasons[0].includes(HEX64_SELFTEST), "the expected hash is shown, not withheld");
			},
		},
		{
			name: "proofRejections: a wrong spec line is distinguished from an absent one",
			run: () => {
				const reasons = proofRejections({
					...base(),
					specOk: false,
					proof: { ...base().proof, spec: "c".repeat(64) },
				});
				matches(reasons[0], /spec hash rejected/, "reason");
				matches(reasons[0], /expected:/, "reason");
			},
		},
		{
			name: "proofRejections: no repository at all is its own reason",
			run: () => {
				const reasons = proofRejections({ ...base(), repos: [], sol: null });
				eq(reasons.length, 1, "reason count");
				matches(reasons[0], /no git repository/, "reason");
			},
		},
		{
			name: "proofRejections: an absent solution line is its own reason",
			run: () => {
				const reasons = proofRejections({
					...base(),
					sol: null,
					proof: { ...base().proof, solution: null },
				});
				matches(reasons[0], /no "solution:" line found/, "reason");
			},
		},
		{
			name: "proofRejections: a commit in no candidate repository lists what was searched",
			run: () => {
				const reasons = proofRejections({ ...base(), repos: ["/one", "/two"], sol: null });
				matches(reasons[0], /is not a commit in \/one, \/two/, "reason");
			},
		},
		{
			name: "proofRejections: a stale commit is named as stale",
			run: () => {
				const reasons = proofRejections({ ...base(), solFresh: false });
				matches(reasons[0], /is not from this run/, "reason");
			},
		},
		{
			name: "proofRejections: GOAL BLOCKED without a blocker record is rejected with every reason",
			run: () => {
				const reasons = proofRejections({
					...base(),
					kind: "blocked",
					proof: { ...base().proof, kind: "blocked" },
					solBlocker: ["a blocker record's subject must START with BLOCKED"],
				});
				eq(reasons.length, 1, "reason count");
				matches(reasons[0], /must START with BLOCKED/, "reason");
			},
		},
		{
			name: "proofRejections: GOAL BLOCKED in a repository made during the run is rejected",
			run: () => {
				const reasons = proofRejections({
					...base(),
					kind: "blocked",
					proof: { ...base().proof, kind: "blocked" },
					solRepoOld: false,
				});
				eq(reasons.length, 1, "reason count");
				matches(reasons[0], /was created during this run/, "reason");
			},
		},
		{
			name: "proofRejections: a budget complaint is rejected as an excuse, not honoured",
			run: () => {
				const reasons = proofRejections({
					...base(),
					kind: "blocked",
					proof: { ...base().proof, kind: "blocked" },
					excuse: "out of tokens",
				});
				eq(reasons.length, 1, "reason count");
				matches(reasons[0], /budget complaint, not a blocker/, "reason");
				matches(reasons[0], /out of tokens/, "reason quotes the excuse back");
			},
		},
		{
			name: "proofRejections: a DONE that admits open work is rejected and quotes it",
			run: () => {
				const reasons = proofRejections({
					...base(),
					unfinished: "The remaining work items … which the goal's own skip rule allows",
				});
				eq(reasons.length, 1, "reason count");
				matches(reasons[0], /lists work that is still open/, "reason names the contradiction");
				matches(reasons[0], /permission, not a completion proof/, "reason names the skip clause");
			},
		},
		{
			name: "proofRejections: a probed, documented blocker passes (the .17 case)",
			run: () => {
				eq(
					proofRejections({
						...base(),
						kind: "blocked",
						proof: { ...base().proof, kind: "blocked" },
						sol: { hash: COMMIT, ct: 100, msg: "BLOCKED: 100.64.0.17 is unreachable", body: "tried: nc -z 100.64.0.17 22\noutput: Connection refused\ncannot: no route" },
						solBlocker: [],
						solRepoOld: true,
						excuse: null,
					}),
					[],
				);
			},
		},
	];

	function base(): ProofRejectionArgs {
		return {
			kind: "done",
			proof: { kind: "done", spec: HEX64_SELFTEST, solution: COMMIT },
			want: HEX64_SELFTEST,
			specOk: true,
			repos: ["/repo"],
			cwd: "/work",
			sol: { hash: COMMIT, ct: 100, msg: "did the work", body: "" },
			solFresh: true,
			solSubstance: [],
			solBlocker: [],
			solRepo: "/repo",
			solRepoOld: true,
			excuse: null,
			unfinished: null,
		};
	}
}

/**
 * Run every case. Never throws: the caller decides what a failure means (the
 * extension notifies, the test runner asserts).
 */
export function runGoalSelfTest(): SelfTestFailure[] {
	const failures: SelfTestFailure[] = [];
	for (const testCase of goalSelfTestCases()) {
		try {
			testCase.run();
		} catch (err) {
			failures.push({ name: testCase.name, error: err instanceof Error ? err.message : String(err) });
		}
	}
	return failures;
}

const SELF_TEST_SENTINEL_DIR = existsSync("/dev/shm") ? "/dev/shm" : tmpdir();

function selfTestSentinelPath(): string | null {
	try {
		const source = readFileSync(fileURLToPath(import.meta.url));
		const digest = createHash("sha256").update(source).digest("hex").slice(0, 16);
		return join(SELF_TEST_SENTINEL_DIR, `pi-goal-selftest-${digest}`);
	} catch {
		// No readable source (bundled, or a read-only oddity): run the cases every
		// time rather than never.
		return null;
	}
}

const selfTest = (() => {
	const sentinel = selfTestSentinelPath();
	if (sentinel && existsSync(sentinel)) {
		return { ran: false, failures: [] as SelfTestFailure[], sentinel };
	}
	const failures = runGoalSelfTest();
	if (sentinel) {
		try {
			writeFileSync(sentinel, `${new Date().toISOString()} cases=${goalSelfTestCases().length} failures=${failures.length}\n`);
		} catch {
			// A sentinel we cannot write only means the cases run again next time.
		}
	}
	for (const failure of failures) {
		console.error(`[goal] self-test failed: ${failure.name}: ${failure.error}`);
	}
	return { ran: true, failures, sentinel };
})();

// Run the cases as a command, so CI can check this file without a test file
// beside it:  node goal.ts --selftest
// Exits non-zero on failure, which is what a workflow needs. This path always
// runs the cases; the sentinel only gates the automatic run at import.
if (process.argv.includes("--selftest")) {
	const cases = goalSelfTestCases();
	const failures = runGoalSelfTest();
	for (const failure of failures) console.error(`FAIL ${failure.name}: ${failure.error}`);
	console.log(`${cases.length - failures.length}/${cases.length} goal self-test cases passed`);
	process.exit(failures.length === 0 ? 0 : 1);
}

function reportSelfTest(ctx: ExtensionContext): void {
	if (!selfTest.ran || selfTest.failures.length === 0) return;
	const first = selfTest.failures[0];
	const more = selfTest.failures.length > 1 ? ` (+${selfTest.failures.length - 1} more)` : "";
	ctx.ui.notify(`goal.ts self-test FAILED: ${first.name}: ${first.error}${more}`, "error");
}

// Exported for the test runner. The default export stays the extension entrypoint.
export {
	parseEscape,
	specHash,
	candidateRepos,
	blockerSubjectOk,
	blockerRecordReasons,
	resourceExcuse,
	unfinishedAdmission,
	restoredState,
	repoPredates,
	commitInfo,
	executedCommands,
	commitChangedPaths,
	substanceReasons,
	proofRejections,
	goalSelfTestCases,
	selfTest,
};

export default function goalExtension(pi: ExtensionAPI) {
	let goal: string | null = null;
	// Auto-continue is ON by default: setting a goal with /goal starts the loop
	// without a separate /goal auto. Still session-local and never persisted, so
	// a resumed session does not silently resume burning tokens — it re-arms only
	// when a goal is set (or /goal auto is issued) in that session.
	let autoRun = true;
	let autoIterations = 0;
	let autoStartedAt = 0;
	// The last assistant text seen this run, used to detect the stop words.
	let lastAssistantText = "";
	// The settle hook has no ctx argument; remember the latest one for status.
	let lastCtx: ExtensionContext | null = null;

	function persist(): void {
		pi.appendEntry<GoalState>(ENTRY_TYPE, { goal, startedAt: autoStartedAt });
	}

	function updateStatus(ctx: ExtensionContext): void {
		if (!ctx.hasUI) return;
		if (!goal) {
			ctx.ui.setStatus(STATUS_KEY, undefined);
			return;
		}
		const oneLine = goal.replace(/\s+/g, " ");
		const short = oneLine.length > 48 ? `${oneLine.slice(0, 47)}…` : oneLine;
		const files = goalFileTokens(goal);
		const fileSuffix = files.length > 0 ? ` [+${files.length} file${files.length === 1 ? "" : "s"}]` : "";
		const autoSuffix = autoRun ? ` ↻${autoIterations}/${AUTO_MAX_ITERATIONS}` : "";
		const staleSuffix = sourceIsNewer() ? " ⚠ stale rules: /reload" : "";
		ctx.ui.setStatus(STATUS_KEY, ctx.ui.theme.fg("accent", `🎯 ${short}${fileSuffix}${autoSuffix}${staleSuffix}`));
	}

	function restore(ctx: ExtensionContext): void {
		reportSelfTest(ctx);
		let saved: GoalState | null = null;
		const entries = ctx.sessionManager.getBranch();
		for (let i = entries.length - 1; i >= 0; i--) {
			const entry = entries[i] as { type?: string; customType?: string; data?: GoalState };
			if (entry.type === "custom" && entry.customType === ENTRY_TYPE) {
				saved = entry.data ?? null;
				break;
			}
		}
		const restored = restoredState(saved);
		goal = restored.goal;
		autoRun = restored.autoRun;
		autoIterations = 0;
		autoStartedAt = restored.autoStartedAt;
	}

	// The verbatim goal plus the fixed proof contract. Nothing here is ever
	// written back into `goal`, so the stored text stays 1:1 with what you typed.
	function goalHeader(_cwd: string): string {
		const files = goalFileTokens(goal);
		const note =
			files.length > 0
				? `\n\nThis goal names ${files.length} file(s): ${files.join(", ")}. Their full content is printed below the contract, reprinted fresh every turn.`
				: "";
		return `${INPUT_MARKER} GOAL (verbatim):\n${goal}${note}\n\n${PROOF_CONTRACT}`;
	}

	// Strip a wrapper if the user pastes a previously-wrapped turn as the goal.
	// This keeps the stored goal 1:1 and prevents the header from accumulating.
	function unwrapGoal(text: string): string {
		let t = text;
		const marker = `${INPUT_MARKER} GOAL (verbatim):\n`;
		const idx = t.indexOf(marker);
		if (idx !== -1) t = t.slice(idx + marker.length);
		const oldMarker = `${INPUT_MARKER} Active goal:\n`;
		const oldIdx = t.indexOf(oldMarker);
		if (oldIdx !== -1) t = t.slice(oldIdx + oldMarker.length);
		const contract = `\n\n${PROOF_CONTRACT}`;
		const cIdx = t.indexOf(contract);
		if (cIdx !== -1) t = t.slice(0, cIdx);
		// The injected file block starts right after the contract.
		const fIdx = t.indexOf(FILE_MARKER);
		if (fIdx !== -1) t = t.slice(0, fIdx);
		return t.trim();
	}

	pi.registerCommand("goal", {
		description: "Set, show, or clear a recurring goal (/goal <text> | /goal clear)",
		getArgumentCompletions: (prefix) => {
			const options = ["clear", "off", "auto", "auto off", "status", "selftest"];
			const matches = options.filter((o) => o.startsWith(prefix.trim()));
			return matches.length > 0 ? matches.map((value) => ({ value, label: value })) : null;
		},
		handler: async (args, ctx) => {
			const text = args.trim();
			const lower = text.toLowerCase();

			if (!text) {
				if (goal) {
					ctx.ui.notify(`Active goal:\n${goal}`, "info");
				} else {
					ctx.ui.notify("No active goal. Use /goal <text> to set one.", "info");
				}
				return;
			}

			// /goal auto        arm self-continuation
			// /goal auto off     disarm
			// /goal status       show goal + auto state
			if (lower === "auto" || lower === "auto on" || lower === "auto off") {
				if (!goal) {
					ctx.ui.notify("No active goal. Set one first: /goal <text> [file]", "warning");
					return;
				}
				const on = lower !== "auto off";
				autoRun = on;
				autoIterations = 0;
				autoStartedAt = on ? Date.now() : 0;
				updateStatus(ctx);
				ctx.ui.notify(
					on
						? `Auto-continue armed (default ON; max ${AUTO_MAX_ITERATIONS} turns / 24 h). Stop it with /goal auto off. It stops only on "${STOP_WORDS[0]}" or "${STOP_WORDS[1]}" with a proof verified by the extension.`
						: "Auto-continue disarmed.",
					"info",
				);
				// Self-start: arming while idle kicks the first turn, so no
				// external dot/nudge is needed to get the loop moving.
				if (on && ctx.isIdle()) {
					pi.sendMessage(
						{
							customType: ENTRY_TYPE,
							content: autoPrompt(goal, ctx.cwd),
							display: true,
						},
						{ triggerTurn: true },
					);
				}
				return;
			}

			if (lower === "selftest") {
				const failures = runGoalSelfTest();
				ctx.ui.notify(
					failures.length === 0
						? `Self-test passed: ${goalSelfTestCases().length} cases. (init run: ${selfTest.ran ? `${selfTest.failures.length} failure(s)` : "skipped, sentinel present"}; sentinel: ${selfTest.sentinel ?? "none"})`
						: `Self-test FAILED: ${failures.map((f) => `${f.name}: ${f.error}`).join("; ")}`,
					failures.length === 0 ? "info" : "error",
				);
				return;
			}

			if (lower === "status") {
				const lines = [
					`Goal: ${goal ?? "(none)"}`,
					`Files inlined each turn: ${goalFileTokens(goal).join(", ") || "(none)"}`,
					`Auto-continue: ${autoRun ? `on (default), ${autoIterations}/${AUTO_MAX_ITERATIONS} turns` : "off (/goal auto to re-arm)"}`,
				];
				if (goal) {
					try {
						const want = writeSpecFile(ctx.cwd, goal);
						lines.push(`Spec sha256: ${want}`, `Spec file: ${GOAL_SPEC_PATH}`);
					} catch (err) {
						lines.push(`Spec file: unavailable (${(err as Error).message})`);
					}
				}
				ctx.ui.notify(lines.join("\n"), "info");
				return;
			}

			if (lower === "clear" || lower === "off" || lower === "none") {
				if (!goal) {
					ctx.ui.notify("No active goal.", "info");
					return;
				}
				goal = null;
				autoRun = false;
				autoIterations = 0;
				autoStartedAt = 0;
				persist();
				updateStatus(ctx);
				ctx.ui.notify("Goal cleared.", "info");
				return;
			}

			// Store exactly what was typed (after unwrapping a pasted turn).
			const next = unwrapGoal(text);

			// Fail now, not on every turn, if a named file is not readable.
			let files: LoadedFile[];
			try {
				files = loadGoalFiles(ctx.cwd, next);
			} catch (err) {
				ctx.ui.notify(`Goal not set — ${(err as Error).message}`, "error");
				return;
			}

			goal = next;
			// Auto-continue is ON by default: setting a goal arms the loop in the
			// same step, anchored now so the solution commit must be from this run.
			autoRun = true;
			autoIterations = 0;
			autoStartedAt = Date.now();
			persist();
			updateStatus(ctx);
			const fileLines = files.map(
				(f) => `\n  ${f.path} (${f.abs}) — ${f.bytes} bytes, inlined every turn`,
			);
			const huge = files.filter((f) => f.bytes > HUGE_FILE_BYTES);
			ctx.ui.notify(
				`Goal set (auto-continue ON — /goal auto off to stop):\n${goal}${fileLines.length ? `\n\nInlined each turn:${fileLines.join("")}` : ""}` +
					(huge.length ? `\n\nWarning: ${huge.length} file(s) over ${HUGE_FILE_BYTES} bytes — this will be expensive every turn.` : ""),
				"info",
			);
			// Self-start when idle, so /goal <text> alone begins the loop with no
			// extra /goal auto and no external nudge.
			if (ctx.isIdle()) {
				pi.sendMessage(
					{ customType: ENTRY_TYPE, content: autoPrompt(goal, ctx.cwd), display: true },
					{ triggerTurn: true },
				);
			}
		},
	});

	// Prepend the verbatim goal + proof contract + the full text of every goal
	// file to every new user turn. Files are re-read from disk here, so an edit
	// made between turns is picked up with no /goal re-issue.
	pi.on("input", async (event, ctx) => {
		lastCtx = ctx;
		if (!goal) return;
		// Skip only extension-injected input; interactive and rpc are real users.
		if (event.source === "extension") return;
		// Idempotency: never wrap a turn that already carries the wrapper.
		if (event.text.includes(INPUT_MARKER)) return;
		// Slash commands are handled by their own handler; do not wrap them.
		if (event.text.trimStart().startsWith("/")) return;

		// The goal, the proof contract and the @file bodies are NOT put in the user
		// turn. They go into the system prompt instead (see before_agent_start
		// below): a user message is persisted in the transcript, so every copy is
		// replayed on every request AND fed into the compaction summarization
		// request as conversation, which is what bloated long sessions.
		// Only validate the files here, so a broken goal fails this turn.
		loadGoalFiles(ctx.cwd, goal);
	});

	// The exact text that used to be prepended to every user turn, now delivered
	// as a system prompt section: goal (verbatim) + proof contract + the full text
	// of every `@file`. Same content, one copy, never in the transcript, so it is
	// never summarized by compaction and survives it because the prompt is rebuilt
	// from the live goal on every request.
	pi.on("before_agent_start", (event, ctx) => {
		if (!staleNotified && sourceIsNewer()) {
			staleNotified = true;
			ctx.ui.notify(
				"goal.ts changed on disk after this session loaded it — run /reload to apply it. The rules in force right now are the ones loaded at session start.",
				"warning",
			);
		}
		if (!goal) return;
		const files = loadGoalFiles(ctx.cwd, goal);
		const want = writeSpecFile(ctx.cwd, goal);
		const body = files.length > 0 ? `\n\n${fileHeader(files)}` : "";
		const specBlock =
			`\n\nSPEC PROOF (recomputed from disk every turn):\n` +
			`  exact hashed bytes: ${GOAL_SPEC_PATH}\n` +
			`  run exactly: cat ${GOAL_SPEC_PATH} | sha256sum\n` +
			`  expected sha256: ${want}`;
		event.systemPromptOptions.sections.goal = `${goalHeader(ctx.cwd)}${specBlock}${body}`;
	});

	// Track the assistant's own words so auto-continue can stop when the agent
	// says it is finished or blocked. Last non-empty assistant text wins.
	pi.on("message_end", (event) => {
		const msg = event.message as { role?: string; content?: unknown } | undefined;
		if (!msg || msg.role !== "assistant") return;
		const content = msg.content;
		const text = Array.isArray(content)
			? content
					.filter((b): b is { type: string; text: string } => !!b && typeof b === "object" && (b as { type?: string }).type === "text")
					.map((b) => b.text)
					.join("\n")
			: typeof content === "string"
				? content
				: "";
		if (text.trim()) lastAssistantText = text;
	});

	// Self-continuation: when armed, ask for one more turn at the point where pi
	// would otherwise settle. Every exit path disarms, so nothing can loop.
	// The only accepted escapes are the verified proof lines; a bare GOAL DONE /
	// GOAL BLOCKED is rejected and the loop continues with the rejection reason.
	pi.on("agent_before_settle", (_event) => {
		if (!autoRun || !goal) return;

		const proof = parseEscape(lastAssistantText);
		if (proof) {
			const cwd = lastCtx?.cwd ?? process.cwd();
			const want = specHash(cwd, goal);
			const specOk = proof.spec === want;
			// The solution commit may live in any repository this goal touches, not
			// only the one cwd resolves to. A goal that spans several checkouts has
			// no commit in their common parent, and demanding one there puts a
			// synthetic file into a directory that is not a project.
			const repos = candidateRepos(cwd, goal);
			const runStartSec = autoStartedAt > 0 ? Math.floor(autoStartedAt / 1000) : 0;
			let sol: CommitInfo | null = null;
			let solRepo: string | null = null;
			if (proof.solution) {
				for (const candidate of repos) {
					const info = commitInfo(candidate, proof.solution);
					if (info) {
						sol = info;
						solRepo = candidate;
						break;
					}
				}
			}
			const solExists = sol !== null;
			const solFresh = solExists && (runStartSec === 0 || sol.ct >= runStartSec - 1);
			// Where the goal document lives, so the substance rule can separate "changed
			// the work" from "changed the note that asked for the work".
			const goalPath = loadGoalFiles(cwd, goal)[0]?.abs ?? null;
			const solSubstance: string[] =
				sol !== null && solRepo !== null
					? substanceReasons({
							changedPaths: commitChangedPaths(solRepo, sol.hash),
							goalPath,
							hash: sol.hash,
						})
					: [];
			const solHasSubstance = solSubstance.length === 0;
			// A blocker is verified as a record, not as a word: leading BLOCKED: subject,
			// the tried/output/cannot ledger, a probe this session actually ran, a
			// repository that predates the run, and no budget complaint in the turn.
			const isBlocked = proof.kind === "blocked";
			const executed = isBlocked ? executedCommands(lastCtx) : [];
			const excuse = isBlocked ? resourceExcuse(lastAssistantText) : null;
			const solBlocker: string[] =
				isBlocked && sol !== null
					? blockerRecordReasons({ subject: sol.msg, body: sol.body, hash: sol.hash, executed })
					: [];
			const solRepoOld = solRepo === null ? false : repoPredates(solRepo, runStartSec);
			// A DONE that lists what is left is not done: refuse the contradiction, not
			// the work (see unfinishedAdmission for the 2026-12-13 run it comes from).
			const unfinished = proof.kind === "done" ? unfinishedAdmission(lastAssistantText) : null;

			// No commit-based escapes outside a git repo; hash alone is nothing.
			const doneOk =
				proof.kind === "done" &&
				specOk &&
				repos.length > 0 &&
				solExists &&
				solFresh &&
				solHasSubstance &&
				unfinished === null;
			const blockedOk =
				isBlocked &&
				specOk &&
				repos.length > 0 &&
				solExists &&
				solFresh &&
				solHasSubstance &&
				solRepoOld &&
				excuse === null &&
				solBlocker.length === 0;

			if (doneOk || blockedOk) {
				autoRun = false;
				autoStartedAt = 0;
				if (lastCtx) {
					updateStatus(lastCtx);
					lastCtx.ui.notify(
						doneOk
							? `Auto-continue stopped: GOAL DONE proof verified (spec hash + solution commit ${sol?.hash} in ${solRepo}).`
							: `Auto-continue stopped: GOAL BLOCKED accepted (blocker record ${sol?.hash} in ${solRepo}: "${sol?.msg.slice(0, 120)}").`,
						"info",
					);
				}
				return;
			}

			// Rejected escape: tell the agent exactly why and keep it in the loop.
			const reasons = proofRejections({
				kind: proof.kind,
				proof,
				want,
				specOk,
				repos,
				cwd,
				sol,
				solFresh,
				solSubstance,
				solBlocker,
				solRepo,
				solRepoOld,
				excuse,
				unfinished,
			});
			autoIterations += 1;
			if (lastCtx) updateStatus(lastCtx);
			return {
				continue: true,
				entries: [
					{
						type: "custom_message" as const,
						customType: ENTRY_TYPE,
						display: true,
						content:
							`Your escape was REJECTED by the goal extension: ${reasons.join("; ")}. ` +
							`GOAL BLOCKED is legitimate when the WORLD is broken (.17 is down, no deploy target, a spec that contradicts itself) ` +
							`and is accepted only as a record: run the probe, commit a subject that STARTS with BLOCKED: and a body with ` +
							`tried: <that command> / output: <its real output> / cannot: <why no workaround exists>, in a repository that ` +
							`already existed before this run. Write any working note to ${GOAL_NOTE_PATH}. ` +
							`Never write a .goal/ dir or a goal note into the repo. ` +
							`Being out of tokens, out of context or out of time is NOT a blocker and is not accepted: you do not own this ` +
							`process's budget, the loop does, and your estimate of your own limits is not evidence about the goal. ` +
							`The size of the work that remains is not a blocker either. Keep working on the goal. ` +
							`A GOAL DONE message that also lists what is left is rejected: done-except-X is not done — finish X, ` +
							`or make a BLOCKED record whose probe shows the world stops it, or narrow the goal with /goal. ` +
							`For GOAL DONE the solution commit must implement the goal and be created during this run.\n\n` +
							`${AUTO_PROMPT}`,
					},
				],
			};
		}

		autoIterations += 1;
		const elapsed = autoStartedAt ? Date.now() - autoStartedAt : 0;
		if (autoIterations > AUTO_MAX_ITERATIONS || elapsed > AUTO_MAX_WALL_CLOCK_MS) {
			autoRun = false;
			autoStartedAt = 0;
			if (lastCtx) {
				updateStatus(lastCtx);
				lastCtx.ui.notify(
					`Auto-continue stopped by cap: ${autoIterations} turns / ${Math.round(elapsed / 3600000)} h. Re-arm with /goal auto.`,
					"warning",
				);
			}
			return;
		}
		if (lastCtx) updateStatus(lastCtx);

		return {
			continue: true,
			entries: [
				{
					type: "custom_message" as const,
					customType: ENTRY_TYPE,
					content: autoPrompt(goal, lastCtx?.cwd ?? process.cwd()),
					display: true,
				},
			],
		};
	});

	pi.on("session_start", async (_event, ctx) => {
		lastCtx = ctx;
		restore(ctx);
		updateStatus(ctx);
	});

	pi.on("session_tree", async (_event, ctx) => {
		lastCtx = ctx;
		restore(ctx);
		updateStatus(ctx);
	});
}
