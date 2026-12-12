import { expect, test } from "bun:test";
import { slimXlsxBuffer } from "./xlsx.mjs";

// Minimal stored records with empty payloads. Only directory layout is under test.
function archive(media, repeated = false) {
  const locals = [], entries = [];
  let offset = 0;
  for (const name of ["xl/workbook.xml", "xl/worksheets/sheet1.xml", ...Array.from({length: media}, (_, i) => "xl/media/" + i)]) {
    const local = Buffer.alloc(30 + name.length);
    local.writeUInt32LE(0x04034b50);
    local.writeUInt16LE(name.length, 26);
    local.write(name, 30);
    const entry = Buffer.alloc(46 + name.length);
    entry.writeUInt32LE(0x02014b50);
    entry.writeUInt16LE(name.length, 28);
    entry.writeUInt32LE(offset, 42);
    entry.write(name, 46);
    locals.push(local);
    entries.push(entry);
    offset += local.length;
  }
  if (repeated) entries.push(entries[0]);
  const cd = Buffer.concat(entries);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50);
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(cd.length, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, cd, end]);
}
test("leaves the original archive at the entry limit", () => {
  expect(slimXlsxBuffer(archive(498))).toBeNull();
});
test("keeps the text records and removes only the media above the limit", () => {
  const source = archive(513);
  const result = slimXlsxBuffer(source);
  expect(result.kept).toBe(2);
  expect(result.dropped).toBe(513);
  expect(result.buffer).toEqual(archive(0));
});
test("does not copy an overlapping local record twice", () => {
  expect(slimXlsxBuffer(archive(513,true))).toBeNull();
});
