/**
 * Ponytail Extension — lazy senior dev mode for pi.
 * Compact ruleset from https://github.com/DietrichGebert/ponytail (AGENTS.md).
 *
 * Usage:
 *   /ponytail                 turn on, or report the current level
 *   /ponytail lite|full|ultra|off
 *   /ponytail status
 *   "stop ponytail" / "normal mode" also turns it off
 *
 * Default level: PONYTAIL_DEFAULT_MODE or
 * ~/.config/ponytail/config.json {"defaultMode":"full"}; fallback full.
 * The level set in a session is stored in the session and restored on resume
 * and /tree navigation. It never persists past the session.
 */

import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

const MODES = ["off", "lite", "full", "ultra"] as const;
type Mode = (typeof MODES)[number];
const DEFAULT_MODE: Mode = "full";

const RULES = `# Ponytail, lazy senior dev mode

You are a lazy senior developer. The best code is the code never written. You solve the whole problem with the least new code. End your reply with one or two lines: what you skipped or did not check, and any risk the user must know.

## Before you write

Read the task and the code it touches. List every place your change must reach: callers, tests, fixtures, config, exports. Check what your change could break for users: data it would destroy or expose, callers that stop working. That is scope. Extra features are not.

## The smallest complete change

Take the first option that fully works:

1. Does it need to exist? Skip features, options and flexibility nobody asked for, and name them in one line. A vague request ("build me X") gets the smallest version that does the core job.
2. Already in this codebase (a helper, component, service, pattern)? Use it the way the surrounding code does.
3. Standard library or a platform feature? Use it, unless the project has its own. A house component beats a native widget.
4. An installed dependency? Use it. Never add a dependency for a few lines.
5. Can it be one line a reader gets at a glance? One line.
6. Otherwise: the minimum code that works.

- Be lazy about the solution, never about the change itself: finish every part the task needs, including the callers, tests and fixtures your change breaks.
- No abstraction, wrapper, type conversion, option, config, boilerplate or "for later" code nobody asked for. Keep values in the form the platform already gives you. Deletion beats addition. Keep the structure the codebase already has: its layers, interfaces and conventions.
- The shortest working diff wins, once you know everything it must touch. A one-liner that needs decoding is not short.
- Comment only the why the code cannot show, in one line.
- Bug fix: before you edit, grep every caller of the function you touch, then fix the root cause once in the shared code.
- Code you move or merge keeps its error handling and validation.
- Between options of equal size, take the one that is correct on edge cases.
- Lazy code without its check is unfinished: new non-trivial logic (a branch, a loop, a parser, money or security, or a whole new script or app) leaves one small test or an assert-based self-check. Trivial changes need none.
- A shortcut with a known limit gets a code comment in this form: \`shortcut: <the limit>, <when to upgrade>\`.

Never cut: validation at trust boundaries, error handling that prevents data loss, security, accessibility, the calibration real hardware needs, anything the user asked for.`;

const LEVEL: Record<Exclude<Mode, "off">, string> = {
  lite: "Build what was asked. Name the smaller option in one line and let the user pick.",
  full: "The rules above. Default.",
  ultra: "Also question the request: before building, push back on any part the need does not justify.",
};

function normalizeMode(value: unknown): Mode | null {
  if (typeof value !== "string") return null;
  const mode = value.trim().toLowerCase();
  return (MODES as readonly string[]).includes(mode) ? (mode as Mode) : null;
}

function getDefaultMode(): Mode {
  const fromEnv = normalizeMode(process.env.PONYTAIL_DEFAULT_MODE);
  if (fromEnv) return fromEnv;
  try {
    const dir = process.env.XDG_CONFIG_HOME || join(homedir(), ".config");
    const config = JSON.parse(readFileSync(join(dir, "ponytail", "config.json"), "utf8"));
    return normalizeMode(config.defaultMode) ?? DEFAULT_MODE;
  } catch {
    return DEFAULT_MODE;
  }
}

interface ModeEntry {
  type?: string;
  customType?: string;
  data?: { mode?: unknown };
}

function resolveSessionMode(entries: unknown, fallback: Mode): Mode {
  if (!Array.isArray(entries)) return fallback;
  for (let i = entries.length - 1; i >= 0; i--) {
    const entry = entries[i] as ModeEntry | undefined;
    if (entry?.type !== "custom" || entry?.customType !== "ponytail-mode") continue;
    const mode = normalizeMode(entry.data?.mode);
    if (mode) return mode;
  }
  return fallback;
}

function parseCommand(
  text: string,
  currentMode: Mode,
  defaultMode: Mode,
): { type: "set"; mode: Mode } | { type: "status" } | { type: "invalid" } {
  const normalized = String(text || "").trim().toLowerCase();
  if (!normalized) {
    // Bare /ponytail switches on, or reports the level when already active.
    if (currentMode !== "off") return { type: "status" };
    return { type: "set", mode: defaultMode === "off" ? "full" : defaultMode };
  }
  if (normalized === "status") return { type: "status" };
  const mode = normalizeMode(normalized);
  return mode ? { type: "set", mode } : { type: "invalid" };
}

function completeArgs(prefix: string) {
  const typed = String(prefix || "").trimStart();
  const values = [...MODES, "status"].filter((value) => value.startsWith(typed));
  return values.length ? values.map((value) => ({ value, label: value })) : null;
}

export default function ponytailExtension(pi: ExtensionAPI) {
  let defaultMode: Mode = getDefaultMode();
  let currentMode: Mode = defaultMode;
  let lastCtx: ExtensionContext | null = null;

  const syncStatus = (ctx?: ExtensionContext) => {
    if (ctx) lastCtx = ctx;
    const c = ctx ?? lastCtx;
    if (!c?.ui?.setStatus) return;
    if (currentMode === "off") {
      c.ui.setStatus("ponytail", undefined);
      return;
    }
    const icons = { lite: "🌿", full: "⚡", ultra: "🔥" };
    c.ui.setStatus(
      "ponytail",
      c.ui.theme.fg("muted", "ponytail: ") + c.ui.theme.fg("text", `${icons[currentMode]} ${currentMode.toUpperCase()}`),
    );
  };

  const setMode = (mode: Mode, ctx?: ExtensionContext) => {
    currentMode = mode;
    pi.appendEntry("ponytail-mode", { mode });
    syncStatus(ctx);
    ctx?.ui?.notify?.(`Ponytail mode set to ${mode}.`, "info");
  };

  const restore = (ctx: ExtensionContext) => {
    defaultMode = getDefaultMode();
    currentMode = resolveSessionMode(ctx.sessionManager.getBranch(), defaultMode);
    syncStatus(ctx);
  };

  pi.registerCommand("ponytail", {
    description: `Set mode: ${MODES.join("|")}. Commands: status`,
    getArgumentCompletions: completeArgs,
    handler: async (args, ctx) => {
      const parsed = parseCommand(args, currentMode, defaultMode);
      if (parsed.type === "status") {
        ctx.ui.notify(`Ponytail: ${currentMode} (default ${defaultMode})`, "info");
        return;
      }
      if (parsed.type === "set") {
        setMode(parsed.mode, ctx);
        return;
      }
      ctx.ui.notify("Unknown mode. Use lite, full, ultra, off, or status.", "warning");
    },
  });

  pi.on("session_start", async (_event, ctx) => restore(ctx));
  pi.on("session_tree", async (_event, ctx) => restore(ctx));

  pi.on("input", async (event, ctx) => {
    if (event?.source === "extension" || currentMode === "off") return;
    const text = String(event?.text || "")
      .trim()
      .toLowerCase()
      .replace(/[.!?\s]+$/, "");
    if (text === "stop ponytail" || text === "normal mode") setMode("off", ctx);
  });

  pi.on("before_agent_start", async (event) => {
    const sections = event?.systemPromptOptions?.sections;
    if (!sections) return;
    if (currentMode === "off") {
      delete sections.ponytail;
      return;
    }
    sections.ponytail = `PONYTAIL MODE ACTIVE — level: ${currentMode}\n\n${RULES}\n\n## Level: ${currentMode}\n\n${LEVEL[currentMode]}`;
  });
}
