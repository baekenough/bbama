#!/usr/bin/env bun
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

// ── Large XLSX: drop images/drawings before parsing ─────────────────────────
// kordoc rejects an XLSX with more than 500 ZIP entries or more than 100MB uncompressed
// (zip-bomb guards). Spreadsheets with many pasted photos easily have 500-900
// `xl/media/*` entries or 100MB+ of images although the cell text is tiny. For such
// files we hand kordoc a smaller ZIP that keeps only the parts the XLSX text parser reads. Entries are copied byte-for-byte (nothing is inflated here), so
// kordoc's own size/ratio checks still run on everything that is kept.
const XLSX_TEXT_PART =
  /^(\[Content_Types\]\.xml|_rels\/\.rels|docProps\/[^/]+\.xml|xl\/(workbook\.xml|_rels\/workbook\.xml\.rels|sharedStrings\.xml|styles\.xml|worksheets\/[^/]+\.xml))$/;
const KORDOC_MAX_ZIP_ENTRIES = 500;
const KORDOC_MAX_UNCOMPRESSED = 100 * 1024 * 1024;
const SLIM_MAX_ENTRIES = 100000;

function slimXlsxBuffer(buf) {
  const len = buf.length;
  if (len < 22) return null;
  let eocd = -1;
  for (let i = len - 22; i >= Math.max(0, len - 65557); i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) return null;
  const total = buf.readUInt16LE(eocd + 10);
  const cdSize = buf.readUInt32LE(eocd + 12);
  const cdOffset = buf.readUInt32LE(eocd + 16);
  // ZIP64 or multi-disk archives: leave them to kordoc untouched.
  if (total === 0xffff || cdOffset === 0xffffffff || buf.readUInt16LE(eocd + 4) !== 0) return null;
  if (total === 0 || total > SLIM_MAX_ENTRIES || cdOffset + cdSize > len) return null;

  const locals = [];
  const centrals = [];
  let outPos = 0;
  let totalUncompressed = 0;
  let pos = cdOffset;
  for (let i = 0; i < total; i++) {
    if (pos + 46 > cdOffset + cdSize || buf.readUInt32LE(pos) !== 0x02014b50) return null;
    const flags = buf.readUInt16LE(pos + 8);
    const compSize = buf.readUInt32LE(pos + 20);
    totalUncompressed += buf.readUInt32LE(pos + 24);
    const nameLen = buf.readUInt16LE(pos + 28);
    const extraLen = buf.readUInt16LE(pos + 30);
    const commentLen = buf.readUInt16LE(pos + 32);
    const localOff = buf.readUInt32LE(pos + 42);
    const recLen = 46 + nameLen + extraLen + commentLen;
    if (pos + recLen > len) return null;
    const name = buf.toString("utf8", pos + 46, pos + 46 + nameLen);
    if (XLSX_TEXT_PART.test(name)) {
      if (localOff + 30 > len || buf.readUInt32LE(localOff) !== 0x04034b50) return null;
      const lName = buf.readUInt16LE(localOff + 26);
      const lExtra = buf.readUInt16LE(localOff + 28);
      let end = localOff + 30 + lName + lExtra + compSize;
      if (flags & 0x08) {
        // Data descriptor (optional signature + crc + sizes).
        end += end + 4 <= len && buf.readUInt32LE(end) === 0x08074b50 ? 16 : 12;
      }
      if (compSize === 0xffffffff || end > len) return null;
      const local = buf.subarray(localOff, end);
      const central = Buffer.from(buf.subarray(pos, pos + recLen));
      central.writeUInt32LE(outPos, 42);
      locals.push(local);
      centrals.push(central);
      outPos += local.length;
    }
    pos += recLen;
  }
  // Small enough for kordoc as is: keep the original file (and its behaviour) untouched.
  if (total <= KORDOC_MAX_ZIP_ENTRIES && totalUncompressed <= KORDOC_MAX_UNCOMPRESSED) return null;
  if (centrals.length === 0 || centrals.length === total || centrals.length > KORDOC_MAX_ZIP_ENTRIES) return null;

  const cd = Buffer.concat(centrals);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(centrals.length, 8);
  end.writeUInt16LE(centrals.length, 10);
  end.writeUInt32LE(cd.length, 12);
  end.writeUInt32LE(outPos, 16);
  return { buffer: Buffer.concat([...locals, cd, end]), kept: centrals.length, dropped: total - centrals.length };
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
