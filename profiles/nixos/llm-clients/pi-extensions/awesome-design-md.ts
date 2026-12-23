/**
 * Awesome Design MD Extension — use a DESIGN.md from VoltAgent/awesome-design-md.
 * https://github.com/VoltAgent/awesome-design-md
 *
 * Usage:
 *   /design                 show status and usage
 *   /design list            list available designs
 *   /design <slug>          download <slug>/DESIGN.md into the project root
 *   /design <slug> --force  overwrite an existing DESIGN.md without asking
 *
 * When ./DESIGN.md exists, a short pointer is added to the system prompt so
 * the agent reads it before writing or changing UI. Delete DESIGN.md to stop.
 */

import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const REPO = "VoltAgent/awesome-design-md";
const RAW = `https://raw.githubusercontent.com/${REPO}/main/design-md`;
const API = `https://api.github.com/repos/${REPO}/contents/design-md`;
const SLUG = /^[a-z0-9._-]+$/i;
const SECTION = "design-md";

let catalog: string[] | null = null;

async function listDesigns(): Promise<string[]> {
  if (catalog) return catalog;
  const res = await fetch(API, {
    headers: { Accept: "application/vnd.github+json", "User-Agent": "pi-awesome-design-md" },
  });
  if (!res.ok) throw new Error(`GitHub ${res.status}`);
  const items = (await res.json()) as Array<{ type?: string; name?: string }>;
  catalog = items
    .filter((item) => item.type === "dir" && item.name)
    .map((item) => item.name as string)
    .sort();
  return catalog;
}

async function fetchDesign(slug: string): Promise<string> {
  const res = await fetch(`${RAW}/${encodeURIComponent(slug)}/DESIGN.md`, {
    headers: { "User-Agent": "pi-awesome-design-md" },
  });
  if (res.status === 404) throw new Error(`unknown design "${slug}" (try /design list)`);
  if (!res.ok) throw new Error(`GitHub ${res.status}`);
  const text = await res.text();
  if (!text.trim()) throw new Error(`empty DESIGN.md for "${slug}"`);
  return text;
}

function readDesignName(file: string): string {
  try {
    const match = readFileSync(file, "utf8").match(/^name:\s*(.+)$/m);
    return match ? match[1].trim() : "DESIGN.md";
  } catch {
    return "DESIGN.md";
  }
}

export default function awesomeDesignMdExtension(pi: ExtensionAPI) {
  pi.registerCommand("design", {
    description: "Install a DESIGN.md from awesome-design-md. Commands: list",
    getArgumentCompletions: (prefix) => {
      const typed = String(prefix || "").trim();
      const values = ["list", ...(catalog ?? [])].filter((value) => value.startsWith(typed));
      return values.length ? values.map((value) => ({ value, label: value })) : null;
    },
    handler: async (args, ctx) => {
      const [first, second] = String(args || "").trim().split(/\s+/);
      const slug = (first || "").toLowerCase();
      const dest = join(ctx.cwd, "DESIGN.md");

      if (!slug) {
        ctx.ui.notify(
          existsSync(dest)
            ? `DESIGN.md active: ${readDesignName(dest)} (${dest})`
            : "No DESIGN.md in this project. Usage: /design list | /design <slug>",
          "info",
        );
        return;
      }

      if (slug === "list") {
        try {
          const names = await listDesigns();
          ctx.ui.notify(`${names.length} designs: ${names.join(", ")}`, "info");
        } catch (error) {
          ctx.ui.notify(`Failed to list designs: ${(error as Error).message}`, "error");
        }
        return;
      }

      if (!SLUG.test(slug)) {
        ctx.ui.notify(`Invalid slug: ${slug}`, "warning");
        return;
      }

      const force = second === "--force";
      if (existsSync(dest) && !force) {
        const ok = ctx.hasUI
          ? await ctx.ui.confirm("Overwrite DESIGN.md?", `Replace ${dest} with ${slug}/DESIGN.md?`)
          : false;
        if (!ok) {
          ctx.ui.notify("Kept existing DESIGN.md. Use --force to overwrite.", "info");
          return;
        }
      }

      try {
        const text = await fetchDesign(slug);
        writeFileSync(dest, text);
        ctx.ui.notify(`Installed ${slug}/DESIGN.md at ${dest}.`, "info");
      } catch (error) {
        ctx.ui.notify(`Failed to install design: ${(error as Error).message}`, "error");
      }
    },
  });

  pi.on("before_agent_start", async (event, ctx) => {
    const sections = event?.systemPromptOptions?.sections;
    if (!sections) return;
    if (!existsSync(join(ctx.cwd, "DESIGN.md"))) {
      delete sections[SECTION];
      return;
    }
    sections[SECTION] =
      "DESIGN SYSTEM ACTIVE: This project defines its UI design system in DESIGN.md at the project root. Read DESIGN.md before writing or changing any UI, and follow its colors, typography, components, spacing, and do's/don'ts.";
  });
}
