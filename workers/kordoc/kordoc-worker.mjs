#!/usr/bin/env bun
import { slimXlsxBuffer } from "./xlsx.mjs";
import * as kordoc from "kordoc";
import { readFile } from "node:fs/promises";

const parseFn = kordoc.parse ?? kordoc.default?.parse ?? kordoc.parseDocument;
if (typeof parseFn !== "function") {
  console.error("kordoc parse function not found. Exports:", Object.keys(kordoc));
  process.exit(2);
}

async function readStdin() {
  const chunks = [];
  for await (const chunk of process.stdin) {
    chunks.push(typeof chunk === "string" ? Buffer.from(chunk) : chunk);
  }
  return Buffer.concat(chunks).toString("utf8");
}

function splitMarkdownSections(md, maxChars) {
  const text = (md || "").slice(0, maxChars);
  let title = null;
  const toc = [];
  const headingStack = [];
  const sections = [];

  let currentHeadingPath = "";
  let currentLines = [];
  let currentHasTable = false;
  let anyTable = false;
  let inCodeFence = false;

  for (const line of text.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (trimmed.startsWith("```")) {
      inCodeFence = !inCodeFence;
      currentLines.push(line);
      continue;
    }

    if (!inCodeFence) {
      const m = trimmed.match(/^(#{1,6})\s+(.+?)\s*#*$/);
      if (m) {
        const body = currentLines.join("\n").trim();
        if (body.length > 0 || currentHeadingPath.length > 0) {
          sections.push({
            heading_path: currentHeadingPath,
            content: body.slice(0, 8000),
            has_table: currentHasTable,
          });
        }
        currentLines = [];
        currentHasTable = false;

        const level = m[1].length;
        const headingText = m[2].trim();
        if (!title && level === 1) {
          title = headingText;
        }
        if (toc.length < 30 && headingText.length > 0) {
          toc.push(headingText);
        }
        while (headingStack.length > 0 && headingStack[headingStack.length - 1].level >= level) {
          headingStack.pop();
        }
        headingStack.push({ level, text: headingText });
        currentHeadingPath = headingStack.map((h) => h.text).join(" > ");
        continue;
      }

      if (trimmed.startsWith("|") && trimmed.endsWith("|") && (trimmed.match(/\|/g) || []).length >= 2) {
        currentHasTable = true;
        anyTable = true;
      }
    }

    currentLines.push(line);
  }

  const tail = currentLines.join("\n").trim();
  if (tail.length > 0 || sections.length === 0) {
    sections.push({
      heading_path: currentHeadingPath,
      content: tail.slice(0, 8000),
      has_table: currentHasTable,
    });
  }

  return { title, toc, has_tables: anyTable, sections };
}

function extractMarkdown(result) {
  if (!result) return "";
  if (typeof result === "string") return result;
  if (typeof result.markdown === "string") return result.markdown;
  if (typeof result.text === "string") return result.text;
  if (typeof result.content === "string") return result.content;
  return "";
}

async function parseInput(filePath) {
  if (/\.xlsx$/i.test(filePath)) {
    try {
      const slim = slimXlsxBuffer(await readFile(filePath));
      if (slim) return slim.buffer;
    } catch {
      // Fall back to letting kordoc read the file itself.
    }
  }
  return filePath;
}

// Exit if the parent app dies (crash/force-quit): we get reparented (ppid changes, typically to 1).
const initialPpid = process.ppid;
setInterval(() => {
  if (process.ppid !== initialPpid || process.ppid === 1) process.exit(0);
}, 2000).unref();

async function main() {
  const raw = await readStdin();
  if (!raw.trim()) {
    process.exit(0);
  }
  const input = JSON.parse(raw);
  const files = Array.isArray(input.files) ? input.files : [];
  const maxChars = Number.isFinite(input.maxChars) ? input.maxChars : 40000;

  for (const filePath of files) {
    try {
      const result = await parseFn(await parseInput(filePath));
      if (result && result.success === false) {
        process.stdout.write(
          JSON.stringify({
            path: filePath,
            success: false,
            error: result.error || result.message || "kordoc parse returned failure",
          }) + "\n"
        );
        continue;
      }

      const md = extractMarkdown(result);
      const { title, toc, has_tables, sections } = splitMarkdownSections(md, maxChars);
      const metaTitle = result?.metadata?.title || title || null;
      const preview = md.trim().slice(0, 800);

      process.stdout.write(
        JSON.stringify({
          path: filePath,
          success: true,
          title: metaTitle,
          toc,
          has_tables,
          preview,
          sections,
        }) + "\n"
      );
    } catch (err) {
      process.stdout.write(
        JSON.stringify({
          path: filePath,
          success: false,
          error: err instanceof Error ? err.message : String(err),
        }) + "\n"
      );
    }
  }
}

main()
  .then(() => process.exit(0))
  .catch((err) => {
    console.error(err);
    process.exit(1);
  });
