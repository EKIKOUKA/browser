import Network
import WebKit
import XCTest
@testable import Browser

@MainActor
final class DownloadManagerTests: XCTestCase {
    func testDownloadRateSmoothsProgressAndExpiresWhenStalled() {
        var rate = DownloadTransferRate()
        let start = ContinuousClock.now
        rate.record(bytes: 500, at: start)
        rate.record(bytes: 1000, at: start + .milliseconds(250))
        XCTAssertNil(rate.bytesPerSecond(at: start + .milliseconds(250)))
        rate.record(bytes: 1500, at: start + .seconds(1))
        XCTAssertEqual(rate.bytesPerSecond(at: start + .seconds(1)), 1000)
        rate.record(bytes: 3500, at: start + .seconds(2))
        XCTAssertEqual(rate.bytesPerSecond(at: start + .seconds(2)), 1400)
        XCTAssertNil(rate.bytesPerSecond(at: start + .seconds(5)))

        rate.record(bytes: 4000, at: start + .seconds(6))
        XCTAssertNil(rate.bytesPerSecond(at: start + .seconds(6)))
        rate.record(bytes: 4500, at: start + .seconds(7))
        XCTAssertEqual(rate.bytesPerSecond(at: start + .seconds(7)), 500)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "DownloadTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testUniqueNamesNumberTakenFiles() {
        let directory = URL(filePath: "/Downloads")
        let taken: Set<String> = ["report.pdf", "report 2.pdf", "notes", ".env"]
        func name(_ filename: String) -> String {
            DownloadManager.uniqueURL(for: filename, in: directory) { taken.contains($0.lastPathComponent) }
                .lastPathComponent
        }

        XCTAssertEqual(name("report.pdf"), "report 3.pdf")
        XCTAssertEqual(name("notes"), "notes 2")
        XCTAssertEqual(name(".env"), ".env 2")
        XCTAssertEqual(name("photo.jpg"), "photo.jpg")
        XCTAssertEqual(name(""), "Download")
    }

    func testNamesCannotLeaveTheDownloadsFolder() {
        let directory = URL(filePath: "/Downloads")
        let url = DownloadManager.uniqueURL(for: "../../etc/passwd", in: directory) { _ in false }
        XCTAssertEqual(url.path, "/Downloads/passwd")
        XCTAssertEqual(DownloadManager.uniqueURL(for: "..", in: directory) { _ in false }.lastPathComponent,
                       "Download")
    }

    func testDownloadLinkSavesBesideExistingFile() async throws {
        let directory = try makeDirectory().resolvingSymlinksInPath()
        try "old".write(to: directory.appending(path: "note.txt"), atomically: true, encoding: .utf8)
        let fallbackDirectory = try makeDirectory()
        let suite = "DownloadFolderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DownloadManager(directory: fallbackDirectory, defaults: defaults)
        try settings.setDirectory(directory)

        let downloads = DownloadManager(directory: fallbackDirectory, defaults: defaults)
        XCTAssertEqual(downloads.directory.resolvingSymlinksInPath().path, directory.path)
        let browser = BrowserModel(downloads: downloads)
        let tab = try XCTUnwrap(browser.activeTab)
        let webView = try XCTUnwrap(tab.webView)
        webView.loadHTMLString("<title>Files</title><a id=file download=note.txt href='data:text/plain,hello'>Get</a>",
                               baseURL: URL(string: "https://example.com")!)
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Files" }

        _ = try await webView.evaluateJavaScript("document.getElementById('file').click(); 0")

        try await waitUntil { downloads.items.first?.state == .finished }
        let item = try XCTUnwrap(downloads.items.first)
        XCTAssertEqual(item.name, "note 2.txt")
        XCTAssertEqual(item.progress, 1)
        XCTAssertEqual(item.completedBytes, 5)
        XCTAssertEqual(item.destinationURL?.deletingLastPathComponent().resolvingSymlinksInPath().path, directory.path)
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(item.destinationURL), encoding: .utf8), "hello")
        XCTAssertEqual(try String(contentsOf: directory.appending(path: "note.txt"), encoding: .utf8), "old")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
                       ["note 2.txt", "note.txt"])
        XCTAssertFalse(downloads.isDownloading)

        downloads.clearFinished()
        XCTAssertTrue(downloads.items.isEmpty)
        downloads.resetDirectory()
        XCTAssertEqual(DownloadManager(directory: fallbackDirectory, defaults: defaults).directory,
                       fallbackDirectory)
    }

    func testCancelledDownloadKeepsVisiblePartialFile() async throws {
        let directory = try makeDirectory()
        let payload = Data(repeating: 65, count: 128 * 1024)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        var connection: NWConnection?
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n"
            + "Content-Disposition: attachment; filename=\"slow.bin\"\r\n"
            + "Content-Length: \(payload.count * 2)\r\nConnection: close\r\n\r\n"
        listener.newConnectionHandler = { incoming in
            MainActor.assumeIsolated { connection = incoming }
            incoming.start(queue: .main)
            incoming.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, error in
                if error == nil {
                    incoming.send(content: Data(header.utf8) + payload, completion: .contentProcessed { _ in })
                }
            }
        }
        listener.start(queue: .main)
        defer {
            connection?.cancel()
            listener.cancel()
        }
        try await waitUntil { (listener.port?.rawValue ?? 0) != 0 }
        let port = try XCTUnwrap(listener.port)

        let downloads = DownloadManager(directory: directory)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/slow.bin"))
        let browser = BrowserModel(downloads: downloads)
        let tab = try XCTUnwrap(browser.activeTab)
        let webView = try XCTUnwrap(tab.webView)
        webView.loadHTMLString("<title>Download</title><a id=file download=slow.bin href='\(url.absoluteString)'>Get</a>",
                               baseURL: url.deletingLastPathComponent())
        try await waitUntil { !tab.isLoading && tab.pageTitle == "Download" }
        _ = try await webView.evaluateJavaScript("document.getElementById('file').click(); 0")
        try await waitUntil { !downloads.items.isEmpty }
        let item = try XCTUnwrap(downloads.items.first)
        try await waitUntil { item.completedBytes >= payload.count || item.state == .failed }
        XCTAssertEqual(item.state, .downloading)
        let visible = try XCTUnwrap(item.fileInFinder)
        XCTAssertEqual(visible.lastPathComponent, "slow.bin.download")
        XCTAssertEqual(try visible.resourceValues(forKeys: [.isPackageKey]).isPackage, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: visible.appending(path: "Icon\r").path))
        let partial = try XCTUnwrap(item.partialURL)
        XCTAssertEqual(try Data(contentsOf: partial), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "slow.bin").path))

        let published = expectation(description: "Finder can subscribe to the package's download progress")
        let unpublished = expectation(description: "Cancelling removes the published download progress")
        let subscriber = Progress.addSubscriber(forFileURL: visible) { progress in
            XCTAssertEqual(progress.fractionCompleted, 0.5, accuracy: 0.01)
            published.fulfill()
            return { unpublished.fulfill() }
        }
        defer { Progress.removeSubscriber(subscriber) }
        await fulfillment(of: [published], timeout: 5)
        await downloads.cancel(item)
        await fulfillment(of: [unpublished], timeout: 5)
        XCTAssertEqual(item.state, .cancelled)
        let preserved = try XCTUnwrap(item.fileInFinder)
        XCTAssertEqual(preserved, visible)
        XCTAssertEqual(try Data(contentsOf: partial), payload)
        downloads.clearFinished()
        XCTAssertTrue(downloads.items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: partial), payload)
        try FileManager.default.removeItem(at: preserved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: preserved.path))
    }
}
