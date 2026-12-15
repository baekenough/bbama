import AppKit
import SwiftUI

/// Text helpers for folder rows in the launcher (`InstantItemDTO.folder`).
enum FolderRowText {
    /// `문서 2,163개`
    static func docCountLabel(_ count: Int) -> String {
        "문서 \(max(0, count).groupedString)개"
    }
}

/// Finder's own icon for the folder (keeps special folder icons such as Downloads), or a plain
/// folder symbol when the folder no longer exists.
struct FolderRowIcon: View {
    let path: String
    let appScanner: AppBundleScanner

    var body: some View {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            return AnyView(
                Image(nsImage: appScanner.icon(for: path))
                    .resizable()
                    .frame(width: 30, height: 30)
            )
        }
        return AnyView(
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.blue.opacity(0.14))
                    .frame(width: 30, height: 30)
                Image(systemName: "folder")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.blue)
            }
        )
    }
}

/// Settings › 폴더도 검색 결과에 보여주기, mirrored by `SettingsStore` so every instant-search request
/// picks it up (`InstantSearchRequestDTO.include_folders`) without threading it through callers.
enum FolderSearchPreference {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var enabled = true

    static var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }
}

/// Decodes `InstantSearchResponseDTO` item by item: a result kind this build cannot decode (e.g. from
/// a newer core) is dropped instead of failing the whole response and leaving the launcher empty.
/// Works on the raw JSON tree, so fields added to the response or item types later need no change here.
struct TolerantInstantSearchResponse: Decodable {
    let response: InstantSearchResponseDTO

    init(from decoder: Decoder) throws {
        // The bundled core normally returns only known item kinds. Avoid
        // decoding and re-encoding the entire response on each keystroke.
        if let decoded = try? InstantSearchResponseDTO(from: decoder) {
            response = decoded
            return
        }
        var tree = try JSONValue(from: decoder)
        if case .object(var obj) = tree, case .array(let items)? = obj["items"] {
            let encoder = JSONEncoder()
            let itemDecoder = JSONDecoder()
            obj["items"] = .array(items.filter { item in
                guard let data = try? encoder.encode(item) else { return false }
                return (try? itemDecoder.decode(InstantItemDTO.self, from: data)) != nil
            })
            tree = .object(obj)
        }
        let data = try JSONEncoder().encode(tree)
        response = try JSONDecoder().decode(InstantSearchResponseDTO.self, from: data)
    }
}

/// Minimal JSON tree used by `TolerantInstantSearchResponse`.
enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}
