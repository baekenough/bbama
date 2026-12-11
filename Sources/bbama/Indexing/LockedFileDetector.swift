import Foundation

/// Recognizes password-protected documents so they are indexed by name with a clear note
/// instead of failing with a misleading parser error.
///
/// - Encrypted Office 2007+ files (`.xlsx`, `.docx`, `.pptx`, …) are not ZIPs at all but an OLE
///   compound file holding `EncryptionInfo` + `EncryptedPackage`; kordoc read them as HWP and
///   reported "FileHeader 스트림 없음".
/// - Encrypted Word 97-2003 `.doc` sets `fEncrypted` in the `WordDocument` stream header.
/// - kordoc already detects encrypted PDF / XLS / HWP(X); its message is mapped to the same note.
///
/// Only the compound-file header and directory are read (a few KB); file contents never are.
enum LockedFileDetector {
    /// Stored as the document preview, which the launcher uses to show the lock badge.
    static let previewMarker = "🔒 암호 걸린 파일 · 파일명으로만 검색"

    static func isLockedPreview(_ preview: String?) -> Bool {
        preview == previewMarker
    }

    /// Splits a batch into files known to be password-protected and the rest.
    static func partition(_ files: [String]) -> (locked: [String], other: [String]) {
        var locked: [String] = []
        var other: [String] = []
        for path in files {
            if isEncryptedCompoundFile(path: path) { locked.append(path) } else { other.append(path) }
        }
        return (locked, other)
    }

    static func lockedResult(path: String) -> KordocWorkerResult {
        KordocWorkerResult(
            path: path, success: true, title: nil, toc: [], has_tables: false,
            preview: previewMarker, sections: [], error: nil
        )
    }

    /// Turns a kordoc "this file is encrypted" failure into a name-only locked entry.
    static func relabelIfLocked(_ result: KordocWorkerResult) -> KordocWorkerResult {
        guard !result.success, let error = result.error, isEncryptionError(error) else { return result }
        return lockedResult(path: result.path)
    }

    static func isEncryptionError(_ message: String) -> Bool {
        message.hasPrefix("암호로 보호된")              // PDF, HWP, HWPX, HWP3
            || message.contains("파일이 암호화되어 있어")  // XLS
            || message.hasPrefix("배포용으로 암호화된")     // HWPX distribution documents
    }

    // MARK: - OLE compound file (CFB)

    private static let cfbSignature: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
    private static let endOfChain: UInt32 = 0xFFFF_FFFE
    private static let maxSectorsWalked = 4_096

    struct DirectoryEntry: Equatable {
        let name: String
        let type: UInt8      // 1 storage, 2 stream, 5 root
        let startSector: UInt32
        let size: UInt64
    }

    static func isEncryptedCompoundFile(path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 512), header.count == 512,
              Array(header.prefix(8)) == cfbSignature,
              let entries = directory(handle: handle, header: header)
        else { return false }

        let names = Set(entries.filter { $0.type == 2 }.map(\.name))
        if names.contains("EncryptedPackage") && names.contains("EncryptionInfo") {
            return true
        }
        if let word = entries.first(where: { $0.type == 2 && $0.name == "WordDocument" }) {
            return isEncryptedWordStream(handle: handle, header: header, entry: word)
        }
        return false
    }

    /// Reads the directory stream (a chain of regular sectors) of a CFB file.
    static func directory(handle: FileHandle, header: Data) -> [DirectoryEntry]? {
        let sectorShift = header.u16(0x1E)
        guard sectorShift == 9 || sectorShift == 12 else { return nil }
        let sectorSize = 1 << Int(sectorShift)
        var fatSectors: [UInt32] = []
        let fatCount = Int(header.u32(0x2C))
        for i in 0..<min(fatCount, 109) { fatSectors.append(header.u32(0x4C + i * 4)) }
        // Large files continue the FAT sector list in DIFAT sectors.
        var difat = header.u32(0x44)
        var hops = 0
        while fatSectors.count < fatCount, difat < 0xFFFF_FFFA, hops < maxSectorsWalked {
            guard let block = readSector(handle, difat, sectorSize) else { return nil }
            let perBlock = sectorSize / 4 - 1
            for i in 0..<perBlock where fatSectors.count < fatCount { fatSectors.append(block.u32(i * 4)) }
            difat = block.u32(perBlock * 4)
            hops += 1
        }

        var fatCache: [Int: Data] = [:]
        func next(_ sector: UInt32) -> UInt32? {
            let perSector = sectorSize / 4
            let index = Int(sector) / perSector
            guard index < fatSectors.count else { return nil }
            if fatCache[index] == nil { fatCache[index] = readSector(handle, fatSectors[index], sectorSize) }
            guard let fat = fatCache[index] else { return nil }
            return fat.u32((Int(sector) % perSector) * 4)
        }

        var entries: [DirectoryEntry] = []
        var sector = header.u32(0x30)
        var walked = 0
        while sector != endOfChain, walked < maxSectorsWalked {
            guard sector < 0xFFFF_FFFA, let block = readSector(handle, sector, sectorSize) else { return nil }
            for offset in stride(from: 0, to: sectorSize, by: 128) {
                let nameBytes = Int(block.u16(offset + 0x40))
                let type = block[block.startIndex + offset + 0x42]
                guard type != 0, nameBytes >= 2, nameBytes <= 64 else { continue }
                let raw = block.subdata(in: (block.startIndex + offset)..<(block.startIndex + offset + nameBytes - 2))
                let name = String(data: raw, encoding: .utf16LittleEndian) ?? ""
                entries.append(DirectoryEntry(
                    name: name,
                    type: type,
                    startSector: block.u32(offset + 0x74),
                    size: UInt64(block.u32(offset + 0x78)) | (sectorSize == 4096 ? UInt64(block.u32(offset + 0x7C)) << 32 : 0)
                ))
            }
            guard let following = next(sector) else { break }
            sector = following
            walked += 1
        }
        return entries
    }

    /// Word 97-2003: FIB base flags at offset 0x0A; fEncrypted (0x0100) or fObfuscated (0x8000).
    private static func isEncryptedWordStream(handle: FileHandle, header: Data, entry: DirectoryEntry) -> Bool {
        let sectorSize = 1 << Int(header.u16(0x1E))
        // Streams smaller than the mini-stream cutoff (4096) live in the mini stream; a real
        // WordDocument stream is always larger, so only regular sectors are read.
        guard entry.size >= 4096, let block = readSector(handle, entry.startSector, sectorSize) else { return false }
        guard block.u16(0) == 0xA5EC else { return false }
        let flags = block.u16(0x0A)
        return flags & 0x0100 != 0 || flags & 0x8000 != 0
    }

    private static func readSector(_ handle: FileHandle, _ sector: UInt32, _ size: Int) -> Data? {
        guard sector < 0xFFFF_FFFA else { return nil }
        do {
            try handle.seek(toOffset: UInt64(sector + 1) * UInt64(size))
            guard let data = try handle.read(upToCount: size), data.count == size else { return nil }
            return data
        } catch {
            return nil
        }
    }
}

private extension Data {
    func u16(_ offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        let i = startIndex + offset
        return UInt16(self[i]) | UInt16(self[i + 1]) << 8
    }

    func u32(_ offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        let i = startIndex + offset
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}
