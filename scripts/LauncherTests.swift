import AppKit
import Carbon
import Foundation

@MainActor
private final class TestPasteboard: ClipboardPasteboard {
    var changeCount = 0
    var reads = 0
    func readCapture() -> ClipboardCapture {
        reads += 1
        return ClipboardCapture(types: [], text: "private fixture")
    }
    func write(_ entry: ClipboardEntry) -> Bool { false }
}

@main
struct LauncherTests {
    @MainActor static func main() throws {
        let text = "café".decomposedStringWithCanonicalMapping + " report"
        let hits = PreviewHighlighter.ranges(of: ["report"], in: text)
        precondition(hits.map { (text as NSString).substring(with: $0) } == ["report"])
        precondition(TextPreviewPolicy.route(path: "/test.hwpx", ext: "hwpx", docId: 4, fileExists: true) == .text(docId: 4))
        precondition(CurrencyQueryParser.parse("1억2천원 usd")?.amount == 120_000_000)
        precondition(CurrencyQueryParser.parse("12.50 usd")?.amount == 12.5)
        let web = WebSearchMatcher.match(query: "g 한글 & #1", keywords: WebSearchKeyword.defaults)!
        precondition(URLComponents(url: web.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "한글 & #1")
        precondition(WebSearchMatcher.match(query: "g", keywords: WebSearchKeyword.defaults) == nil)
        let bad = Data(#"{"customHotkey":{"keyCode":70000,"carbonModifiers":256}}"#.utf8)
        let settings = try JSONDecoder().decode(BbamaSettings.self, from: bad)
        precondition(settings.customHotkey == nil)
        var calls: [String] = []
        let registration = HotkeyConflictCheck.register(releaseProbe: {
            calls.append("release")
            return noErr
        }) { flags in
            calls.append(flags == 0 ? "normal" : "probe")
            return noErr
        }
        precondition(calls == ["probe", "release", "normal"])
        precondition(registration.registered && !registration.exclusive)
        let folder = FileActionTarget(path: FileManager.default.temporaryDirectory.path, isApp: false)
        precondition(FileAction.actions(for: folder, fileExists: true) == [.open, .reveal, .copyPath, .largeType])
        let file = FileActionTarget(path: #filePath, isApp: false)
        precondition(file.canModify && !FileActionTarget(path: file.path, isApp: true).canModify)
        let board = TestPasteboard()
        let store = folder.url.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: store) }
        let monitor = ClipboardMonitor(pasteboard: board, storeURL: store, tracksPreviousApp: false,
                                       sourceApp: { ("test.app", "Test") })
        var opt = ClipboardHistorySettings()
        opt.enabled = true
        opt.maxAgeDays = 1
        opt.excludedBundleIDs = ["test.app"]
        monitor.apply(opt)
        board.changeCount += 1
        monitor.poll()
        precondition(board.reads == 0)
        opt.excludedBundleIDs = []
        monitor.apply(opt)
        board.changeCount += 1
        monitor.poll(now: Date().addingTimeInterval(-172800))
        precondition(monitor.entryCount == 1)
        let restart = ClipboardMonitor(pasteboard: board, storeURL: store, tracksPreviousApp: false)
        restart.apply(opt)
        let stored = try String(contentsOf: store, encoding: .utf8)
        precondition(!stored.contains("private fixture") && restart.entryCount == 0)
        monitor.poll()
        precondition(monitor.entryCount == 0)
        precondition(LauncherDragOut.operationMask(for: .outsideApplication) == .copy)
        precondition(LauncherDragOut.operationMask(for: .withinApplication).isEmpty)
        precondition(!LauncherDragOut.shouldHideAfterDrag(operation: []))
        precondition(!LauncherDragOut.exceedsThreshold(from: .zero, to: NSPoint(x: 3, y: 0)))
        precondition(LauncherDragOut.exceedsThreshold(from: .zero, to: NSPoint(x: 4, y: 0)))
        let dragBoard = NSPasteboard.withUniqueName()
        dragBoard.clearContents()
        defer { dragBoard.releaseGlobally() }
        let sample = LauncherDragOut.draggableURL(forPath: file.path)!.absoluteURL
        let item = NSDraggingItem(pasteboardWriter: sample as NSURL)
        precondition(dragBoard.writeObjects([item.item as! NSPasteboardWriting]))
        let urls = dragBoard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        precondition(urls == [sample])
        print("Launcher regressions passed")
    }
}
