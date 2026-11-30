import Foundation
import QuickLook
import Testing
import UIKit
import KernirCore
@testable import Kernir

/// Repros for an owner report on iPhone: the preview doesn't swipe to the next file, or shows its
/// page blank. Part of the serialized `OpenDocumentsTests`: they host controllers in a window of the
/// app's scene.
extension OpenDocumentsTests {
    /// Polls until `condition` holds, for up to about five seconds.
    private func waitUntil(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Holds each file's extraction until the test opens its gate.
    @MainActor private final class ExtractionGates {
        private var opened: Set<String> = []
        private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

        func wait(_ path: String) async {
            guard !opened.contains(path) else { return }
            await withCheckedContinuation { waiters[path, default: []].append($0) }
        }

        func open(_ path: String) {
            opened.insert(path)
            waiters.removeValue(forKey: path)?.forEach { $0.resume() }
        }
    }

    /// A clock the test moves by hand (`FilePreview.Coordinator.now`).
    @MainActor private final class FakeClock {
        var time: TimeInterval = 1000
    }

    /// The preview of `queue` over a new window's host, from a coordinator with `clock` and no
    /// refresh due before the test says so (`refreshDelay`). The caller tears it down.
    private func presentPreview(_ queue: PreviewQueue, url: URL?, clock: FakeClock? = nil) async throws
        -> (coordinator: FilePreview.Coordinator, preview: QLPreviewController, host: UIViewController, window: UIWindow) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIViewController()
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        let coordinator = FilePreview.Coordinator()
        coordinator.refreshDelay = 3600
        if let clock { coordinator.now = { clock.time } }
        coordinator.update(url: url, host: host, makeQueue: { queue })
        let presented = try await waitUntil {
            (host.presentedViewController as? QLPreviewController).map { !$0.isBeingPresented } ?? false
        }
        #expect(presented, "the preview never came up")
        return (coordinator, try #require(host.presentedViewController as? QLPreviewController), host, window)
    }

    /// The main queue has run what was queued on it so far (the syncs Quick Look calls queue).
    private func mainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// A queue over a.txt, b.txt and c.txt in a new folder (removed by the caller), previewing b;
    /// with `gates`, a's and c's extractions wait for theirs.
    private static func threeFileQueue(gates: ExtractionGates? = nil) throws
        -> (queue: PreviewQueue, urls: [String: URL], folder: URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PreviewSwipe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var urls: [String: URL] = [:]
        for name in ["a.txt", "b.txt", "c.txt"] {
            let url = folder.appendingPathComponent(name)
            try Data("File \(name)\n".utf8).write(to: url)
            urls[name] = url
        }
        let listing = ["a.txt", "b.txt", "c.txt"].map {
            ArchiveItem(path: $0, name: $0, isDirectory: false, size: 10, kind: "", modificationDate: nil,
                        isPendingAddition: false, children: nil)
        }
        let extracts = urls
        let queue = PreviewQueue(listing: listing, previewing: "b.txt", url: try #require(urls["b.txt"]),
                                 extract: { path in
                                     await gates?.wait(path)
                                     guard let url = extracts[path] else { throw CocoaError(.fileNoSuchFile) }
                                     return url
                                 })
        return (queue, urls, folder)
    }

    /// The preview of the middle one of three files comes up on it, with all three to swipe through,
    /// and a move to the next one (as a swipe makes) stays there; its blank page is shown again
    /// after the swipe has settled, not while it settles.
    @Test(.timeLimit(.minutes(1))) func previewCoordinatorOffersEveryFileOfTheLevel() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let (queue, urls, folder) = try Self.threeFileQueue()
        defer { try? FileManager.default.removeItem(at: folder) }
        let host = UIViewController()
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        let coordinator = FilePreview.Coordinator()
        defer {
            coordinator.close()
            window.isHidden = true
            window.rootViewController = nil
        }
        // Not before the test says so: a refresh while the swipe settles left an image page blank (Bug B).
        coordinator.refreshDelay = 3600
        coordinator.update(url: urls["b.txt"], host: host, makeQueue: { queue })

        let presented = try await waitUntil {
            (host.presentedViewController as? QLPreviewController).map { !$0.isBeingPresented } ?? false
        }
        #expect(presented, "the preview never came up")
        let preview = try #require(host.presentedViewController as? QLPreviewController)
        let source = try #require(preview.dataSource)
        #expect(source.numberOfPreviewItems(in: preview) == 3)
        #expect(preview.currentPreviewItemIndex == 1, "the preview opened on \(preview.currentPreviewItemIndex)")
        let next = source.previewController(preview, previewItemAt: 2)
        #expect((next.previewItemTitle ?? nil) == "c.txt")

        // c was asked for before its file was ready (a blank page): its extraction ends first.
        await queue.settle()
        preview.currentPreviewItemIndex = 2
        _ = try await waitUntil { queue.currentIndex == 2 }
        #expect(preview.currentPreviewItemIndex == 2, "the move to the next file went back to \(preview.currentPreviewItemIndex)")
        #expect(queue.currentIndex == 2)
        #expect(queue.needsRefresh(at: 2), "c's blank page was refreshed while the swipe was settling")
        #expect(coordinator.pendingRefresh?.index == 2, "no refresh of c's blank page was scheduled")

        // The swipe settles: the move to c is made anew, its refresh now due at once.
        coordinator.refreshDelay = 0
        preview.currentPreviewItemIndex = 1
        preview.currentPreviewItemIndex = 2
        let refreshed = try await waitUntil { !queue.needsRefresh(at: 2) }
        #expect(refreshed, "c's blank page was never shown again")

        coordinator.close()
        _ = try await waitUntil { host.presentedViewController == nil }
    }

    /// Counts the moves of a preview's current index, as they happen.
    @MainActor private final class IndexMoves {
        private(set) var count = 0
        private var observation: NSKeyValueObservation?
        init(_ preview: QLPreviewController) {
            observation = preview.observe(\.currentPreviewItemIndex) { [unowned self] _, _ in
                MainActor.assumeIsolated { count += 1 }
            }
        }
    }

    /// Swiped to c's blank page, back and to it again before the first refresh is due: only one
    /// refresh is left, for c, timed from the last move. (Each move's own one was never cancelled: the
    /// first fired mid-swipe after the return, took c's mark, and the one after the swipe did nothing.)
    @Test(.timeLimit(.minutes(1))) func previewRefreshesOnceAfterTheLastSwipe() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let (queue, urls, folder) = try Self.threeFileQueue()
        defer { try? FileManager.default.removeItem(at: folder) }
        let host = UIViewController()
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        let coordinator = FilePreview.Coordinator()
        defer {
            coordinator.close()
            window.isHidden = true
            window.rootViewController = nil
        }
        coordinator.refreshDelay = 3600
        coordinator.update(url: urls["b.txt"], host: host, makeQueue: { queue })

        let presented = try await waitUntil {
            (host.presentedViewController as? QLPreviewController).map { !$0.isBeingPresented } ?? false
        }
        #expect(presented, "the preview never came up")
        let preview = try #require(host.presentedViewController as? QLPreviewController)
        let source = try #require(preview.dataSource)
        _ = source.previewController(preview, previewItemAt: 2)
        await queue.settle()
        #expect(queue.needsRefresh(at: 2), "c's page wasn't a blank one")

        // None is due before the test says so (`refreshDelay`), so waiting for each move is safe.
        preview.currentPreviewItemIndex = 2
        _ = try await waitUntil { coordinator.pendingRefresh?.index == 2 }
        let first = try #require(coordinator.pendingRefresh, "no refresh scheduled for c")
        #expect(first.index == 2)
        preview.currentPreviewItemIndex = 1
        let cancelled = try await waitUntil { first.work.isCancelled && queue.currentIndex == 1 }
        #expect(cancelled, "the refresh for c stayed due after swiping away from it")
        preview.currentPreviewItemIndex = 2
        _ = try await waitUntil {
            coordinator.pendingRefresh.map { $0.index == 2 && $0.work !== first.work } ?? false
        }
        let last = try #require(coordinator.pendingRefresh, "no refresh scheduled for c on coming back")
        #expect(last.index == 2)
        #expect(first.work.isCancelled && !last.work.isCancelled)
        // The superseded refresh does nothing even if its time comes while c is on screen again.
        first.work.perform()
        #expect(coordinator.refreshedIndexes.isEmpty, "the refresh superseded by the swipe away still ran")
        #expect(queue.needsRefresh(at: 2), "c's blank page was refreshed mid-swipe")

        // Quick Look's calls for the same page (the data source's, the delegate's) keep that refresh
        // as it is: they would postpone it for good if each one timed it anew.
        // The real controller echoes the moves made above (its remote view reports them back some
        // turns later: 1, then 2) as moves of its own, and each one is a swipe away and back that
        // rightly replaces the refresh. Only a window in which the index didn't move says anything
        // about repeated calls, so one is waited for.
        let moves = IndexMoves(preview)
        var settled: (index: Int, work: DispatchWorkItem)?
        for _ in 0..<50 where settled == nil {
            _ = try await waitUntil {
                preview.currentPreviewItemIndex == 2 && coordinator.pendingRefresh?.index == 2
            }
            let baseline = try #require(coordinator.pendingRefresh, "no refresh scheduled for c")
            let before = moves.count
            _ = source.previewController(preview, previewItemAt: 2)
            _ = source.previewController(preview, previewItemAt: 2)
            await withCheckedContinuation { continuation in
                // After the syncs those calls queued (the main queue runs in order).
                DispatchQueue.main.async { continuation.resume() }
            }
            guard moves.count == before else { continue }
            settled = baseline
            #expect(coordinator.pendingRefresh?.work === baseline.work, "a repeated sync of c replaced its refresh")
            #expect(!baseline.work.isCancelled, "a repeated sync of c cancelled its refresh")
            #expect(queue.needsRefresh(at: 2))
        }
        let held = try #require(settled, "Quick Look's index never held still for the repeated calls")

        // Moved away and back with the delay at zero, the refresh is replaced and due at once.
        coordinator.refreshDelay = 0
        preview.currentPreviewItemIndex = 1
        preview.currentPreviewItemIndex = 2
        let refreshed = try await waitUntil { !queue.needsRefresh(at: 2) }
        #expect(refreshed, "c's blank page was never shown again")
        #expect(coordinator.pendingRefresh == nil)
        #expect(held.work.isCancelled, "the rescheduled refresh didn't replace the earlier one")
        held.work.perform()
        first.work.perform()
        await mainQueueTurn()
        #expect(coordinator.refreshedIndexes == [2], "not one refresh, for c, after the last swipe")

        coordinator.close()
        _ = try await waitUntil { host.presentedViewController == nil }
    }

    /// A refresh that c's page didn't keep for `refreshDelay` before it was swiped away from may have
    /// come while Quick Look was still paging (a finger still down) and been lost: c's page counts as
    /// blank again and is shown again on coming back. One the page kept that long is spent.
    @Test(.timeLimit(.minutes(1))) func previewRefreshesAgainAfterALostRefresh() async throws {
        let (queue, urls, folder) = try Self.threeFileQueue()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = FakeClock()
        let (coordinator, preview, host, window) = try await presentPreview(queue, url: urls["b.txt"], clock: clock)
        defer {
            coordinator.close()
            window.isHidden = true
            window.rootViewController = nil
        }
        let source = try #require(preview.dataSource)
        _ = source.previewController(preview, previewItemAt: 2)
        await queue.settle()
        #expect(queue.needsRefresh(at: 2), "c's page wasn't a blank one")

        // c refreshed, then left at once (the clock hasn't moved).
        coordinator.refreshDelay = 0
        preview.currentPreviewItemIndex = 2
        _ = try await waitUntil { coordinator.refreshedIndexes == [2] }
        #expect(coordinator.refreshedIndexes == [2], "c's blank page was never shown again")
        #expect(!queue.needsRefresh(at: 2))
        coordinator.refreshDelay = 3600
        preview.currentPreviewItemIndex = 1
        _ = try await waitUntil { queue.currentIndex == 1 }
        #expect(queue.needsRefresh(at: 2), "a refresh c's page left at once was taken as kept")

        // Back on c, it is refreshed again; kept for `refreshDelay` this time, it is spent.
        coordinator.refreshDelay = 0
        preview.currentPreviewItemIndex = 2
        _ = try await waitUntil { coordinator.refreshedIndexes == [2, 2] }
        #expect(coordinator.refreshedIndexes == [2, 2], "c wasn't shown again on coming back")
        coordinator.refreshDelay = 3600
        clock.time += 3601
        preview.currentPreviewItemIndex = 1
        _ = try await waitUntil { queue.currentIndex == 1 }
        #expect(!queue.needsRefresh(at: 2), "a refresh c's page kept was taken as lost")

        coordinator.close()
        _ = try await waitUntil { host.presentedViewController == nil }
    }

    /// A page whose file gets ready soon after the swipe to it waits out `refreshDelay` from the
    /// swipe; one on screen longer than that is shown again at once.
    @Test(.timeLimit(.minutes(1))) func previewRefreshesALateFileAtOnceOnASettledPage() async throws {
        let gates = ExtractionGates()
        let (queue, urls, folder) = try Self.threeFileQueue(gates: gates)
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = FakeClock()
        let (coordinator, preview, host, window) = try await presentPreview(queue, url: urls["b.txt"], clock: clock)
        defer {
            gates.open("a.txt")
            gates.open("c.txt")
            coordinator.close()
            window.isHidden = true
            window.rootViewController = nil
        }
        let source = try #require(preview.dataSource)

        // Swiped to c, whose file gets ready right after: its refresh waits for the swipe to settle.
        preview.currentPreviewItemIndex = 2
        _ = try await waitUntil { queue.currentIndex == 2 }
        _ = source.previewController(preview, previewItemAt: 2)
        gates.open("c.txt")
        _ = try await waitUntil { coordinator.pendingRefresh?.index == 2 }
        #expect(coordinator.pendingRefresh?.index == 2, "no refresh of c's blank page was scheduled")
        #expect(coordinator.refreshedIndexes.isEmpty, "c's blank page was refreshed while the swipe was settling")

        // On a, whose file gets ready long after the swipe: shown again at once.
        preview.currentPreviewItemIndex = 0
        _ = try await waitUntil { queue.currentIndex == 0 }
        _ = source.previewController(preview, previewItemAt: 0)
        clock.time += 3601
        gates.open("a.txt")
        let refreshed = try await waitUntil { coordinator.refreshedIndexes == [0] }
        #expect(refreshed, "a's blank page wasn't shown again at once: \(coordinator.refreshedIndexes)")

        coordinator.close()
        _ = try await waitUntil { host.presentedViewController == nil }
    }
}
