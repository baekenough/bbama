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

export function slimXlsxBuffer(buf) {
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
  if (total === 0 || total > SLIM_MAX_ENTRIES || cdOffset + cdSize > eocd) return null;

  const locals = [];
  const ranges = [];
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
    if (pos + recLen > cdOffset + cdSize) return null;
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
      // A reduced archive must be a subset of non-overlapping local records.
      // Reject invalid ranges before allocating any large output buffers.
      if (compSize === 0xffffffff || end > cdOffset || locals.length >= KORDOC_MAX_ZIP_ENTRIES) return null;
      if (outPos + (end - localOff) > cdOffset) return null;
      if (lName !== nameLen || !buf.subarray(localOff + 30, localOff + 30 + lName)
        .equals(buf.subarray(pos + 46, pos + 46 + nameLen))) return null;
      ranges.push([localOff, end]);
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

  if (pos !== cdOffset + cdSize || outPos + cdSize + 22 > len) return null;
  ranges.sort((a, b) => a[0] - b[0]);
  for (let i = 1; i < ranges.length; i++) {
    if (ranges[i][0] < ranges[i - 1][1]) return null;
  }
  const cd = Buffer.concat(centrals);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(centrals.length, 8);
  end.writeUInt16LE(centrals.length, 10);
  end.writeUInt32LE(cd.length, 12);
  end.writeUInt32LE(outPos, 16);
  return { buffer: Buffer.concat([...locals, cd, end]), kept: centrals.length, dropped: total - centrals.length };
}
