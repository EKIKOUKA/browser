import AppKit
import CoreServices
import Darwin
import Observation
import OSLog
import UniformTypeIdentifiers
import WebKit

struct DownloadTransferRate {
    private var sample: (bytes: Int64, time: ContinuousClock.Instant)?
    private var lastActivity: ContinuousClock.Instant?
    private var latestBytes: Int64 = 0
    private var estimate: Double?

    mutating func record(bytes: Int64, at time: ContinuousClock.Instant) {
        guard bytes != latestBytes else { return }
        defer {
            lastActivity = time
            latestBytes = bytes
        }
        guard let sample, let lastActivity, bytes > latestBytes,
              time - lastActivity < .seconds(3) else {
            sample = (bytes, time)
            estimate = nil
            return
        }
        let elapsed = time - sample.time
        guard elapsed >= .milliseconds(500) else { return }
        let parts = elapsed.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        let rate = Double(bytes - sample.bytes) / seconds
        estimate = estimate.map { $0 * 0.6 + rate * 0.4 } ?? rate
        self.sample = (bytes, time)
    }

    func bytesPerSecond(at time: ContinuousClock.Instant) -> Double? {
        guard let lastActivity, time - lastActivity < .seconds(3) else { return nil }
        return estimate
    }
}

@MainActor
@Observable
final class DownloadItem: Identifiable {
    enum State {
        case downloading
        case finished
        case failed
        case cancelled
    }

    let id = UUID()
    fileprivate(set) var name: String
    fileprivate(set) var state = State.downloading
    fileprivate(set) var progress = 0.0
    fileprivate(set) var completedBytes: Int64 = 0
    /// Negative while the server hasn't said how large the file is.
    fileprivate(set) var totalBytes: Int64 = -1
    fileprivate(set) var transferRate = DownloadTransferRate()
    fileprivate(set) var responseType: UTType?
    fileprivate(set) var destinationURL: URL?
    fileprivate(set) var partialURL: URL?
    fileprivate(set) var packageURL: URL?
    @ObservationIgnored fileprivate var replacesDestination = false
    @ObservationIgnored fileprivate var finderProgress: Progress?
    @ObservationIgnored fileprivate let download: WKDownload
    @ObservationIgnored fileprivate var folderAccess: DownloadFolderAccess?
    @ObservationIgnored fileprivate var progressObservations: [NSKeyValueObservation] = []
    /// Asks whether a download the page started on its own may go ahead, or `nil` when the user started it.
    @ObservationIgnored fileprivate var confirmation: (@MainActor () async -> Bool)?
    /// The window the save panel opens on, when Settings ▸ Downloads asks where to save each file.
    @ObservationIgnored fileprivate weak var window: NSWindow?

    var fileInFinder: URL? {
        guard let url = state == .finished ? destinationURL : packageURL,
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    fileprivate init(download: WKDownload) {
        self.download = download
        name = download.originalRequest?.url?.lastPathComponent ?? "Download"
    }
}

/// Downloads from every window, saved to the Downloads folder or where the user chooses.
@MainActor
@Observable
final class DownloadManager: NSObject, WKDownloadDelegate {
    private(set) var items: [DownloadItem] = []
    private static let log = Logger(subsystem: "dev.athas.browser", category: "downloads")
    private static let folderKey = "downloadFolderBookmark"
    private let defaultDirectory: URL
    private let defaults: UserDefaults?
    private(set) var customDirectory: URL?
    private var folderBookmark: Data?

    override convenience init() {
        self.init(directory: .downloadsDirectory, defaults: .standard)
    }

    init(directory: URL, defaults: UserDefaults? = nil) {
        defaultDirectory = directory
        self.defaults = defaults
        folderBookmark = defaults?.data(forKey: Self.folderKey)
        super.init()
        if let folderBookmark {
            customDirectory = try? resolveFolder(folderBookmark)
        }
    }

    var directory: URL { customDirectory ?? defaultDirectory }
    var hasCustomDirectory: Bool { folderBookmark != nil }

    func setDirectory(_ url: URL) throws {
        let bookmark = try url.bookmarkData(options: .withSecurityScope,
                                            includingResourceValuesForKeys: nil, relativeTo: nil)
        saveFolderBookmark(bookmark)
        customDirectory = url
    }

    func resetDirectory() {
        saveFolderBookmark(nil)
        customDirectory = nil
    }

    private func saveFolderBookmark(_ bookmark: Data?) {
        folderBookmark = bookmark
        defaults?.set(bookmark, forKey: Self.folderKey)
    }

    private func resolveFolder(_ bookmark: Data) throws -> URL {
        var stale = false
        let folder = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                             relativeTo: nil, bookmarkDataIsStale: &stale)
        if stale {
            let access = DownloadFolderAccess(folder)
            withExtendedLifetime(access) {
                if let renewed = try? folder.bookmarkData(options: .withSecurityScope,
                                                          includingResourceValuesForKeys: nil, relativeTo: nil) {
                    saveFolderBookmark(renewed)
                }
            }
        }
        return folder
    }

    var isDownloading: Bool {
        items.contains { $0.state == .downloading }
    }

    /// Combined progress of the downloads still running.
    var progress: Double {
        let running = items.filter { $0.state == .downloading }
        guard !running.isEmpty else { return 0 }
        return running.map(\.progress).reduce(0, +) / Double(running.count)
    }

    /// Pass a confirmation for a download the user didn't start. It's asked before anything is saved,
    /// and the download disappears if it's refused.
    func track(_ download: WKDownload, in window: NSWindow? = nil,
               confirmation: (@MainActor () async -> Bool)? = nil) {
        let item = DownloadItem(download: download)
        item.confirmation = confirmation
        item.window = window
        download.delegate = self
        let update: @Sendable (Progress, NSKeyValueObservedChange<Int64>) -> Void = { [weak item] _, _ in
            Task { @MainActor in
                guard let item, item.state == .downloading else { return }
                
                let progress = item.download.progress
                let completed = max(0, progress.completedUnitCount)
                item.transferRate.record(bytes: completed, at: .now)
                item.completedBytes = completed
                item.totalBytes = progress.totalUnitCount
                item.progress = item.totalBytes > 0 ? min(1, Double(completed) / Double(item.totalBytes)) : 0
                item.finderProgress?.totalUnitCount = item.totalBytes
                item.finderProgress?.completedUnitCount = completed
            }
        }
        item.progressObservations = [
            download.progress.observe(\.completedUnitCount, options: [.initial, .new], changeHandler: update),
            download.progress.observe(\.totalUnitCount, options: [.new], changeHandler: update),
        ]
        items.insert(item, at: 0)
    }

    func cancel(_ item: DownloadItem) async {
        guard item.state == .downloading else { return }
        item.state = .cancelled
        item.progressObservations.removeAll()
        stopFinderProgress(for: item)
        let activeURL = item.partialURL
        if let activeURL, FileManager.default.fileExists(atPath: activeURL.path) {
            // WebKit may unlink its destination when cancelling. Move the
            // partial file within the same folder before handing control back.
            let preserved = Self.uniqueURL(for: "Preserved.partial",
                                           in: activeURL.deletingLastPathComponent()) {
                FileManager.default.fileExists(atPath: $0.path)
            }
            if (try? FileManager.default.moveItem(at: activeURL, to: preserved)) != nil {
                item.partialURL = preserved
            }
        }
        _ = await item.download.cancel()
        
        if let activeURL, let preserved = item.partialURL, preserved != activeURL,
           (try? FileManager.default.moveItem(at: preserved, to: activeURL)) != nil {
            item.partialURL = activeURL
        }
        if let url = item.partialURL, FileManager.default.fileExists(atPath: url.path) {
            quarantine(url, from: item.download.originalRequest?.url)
        } else {
            item.partialURL = nil
            removeEmptyPackage(for: item)
        }
    }

    func open(_ item: DownloadItem) {
        guard item.state == .finished, let url = item.destinationURL else { return }
        NSWorkspace.shared.open(url)
    }

    func reveal(_ item: DownloadItem) {
        guard let url = item.fileInFinder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func clearFinished() {
        items.removeAll { $0.state != .downloading }
    }

    /// A file in `directory` named after `filename` that isn't taken yet, numbered like Finder does: "file 2.pdf".
    nonisolated static func uniqueURL(for filename: String, in directory: URL,
                                      isTaken: (URL) -> Bool) -> URL {
        // Keep only the last path component so a name can't point outside the folder.
        let name = (filename as NSString).lastPathComponent
        let safeName = name.isEmpty || name == "." || name == ".." ? "Download" : name
        let base = (safeName as NSString).deletingPathExtension
        let pathExtension = (safeName as NSString).pathExtension

        var candidate = directory.appending(path: safeName)
        var number = 2
        while isTaken(candidate) {
            let numbered = pathExtension.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(pathExtension)"
            candidate = directory.appending(path: numbered)
            number += 1
        }
        return candidate
    }

    private func item(for download: WKDownload) -> DownloadItem? {
        items.first { $0.download === download }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        guard let item = item(for: download), item.state == .downloading else { return nil }
        item.responseType = response.mimeType.flatMap { UTType(mimeType: $0) }
        if let confirmation = item.confirmation {
            item.confirmation = nil
            guard await confirmation() else {
                items.removeAll { $0 === item }
                return nil
            }
            // It might have been cancelled while the user was asked.
            guard item.state == .downloading else { return nil }
        }
        if DownloadPreferences.asksWhereToSave {
            return await chooseDestination(for: item, suggestedFilename: suggestedFilename)
        }
        var directory = defaultDirectory
        if let folderBookmark {
            guard let folder = try? resolveFolder(folderBookmark) else {
                customDirectory = nil
                return await chooseDestination(for: item, suggestedFilename: suggestedFilename)
            }
            customDirectory = folder
            let access = DownloadFolderAccess(folder)
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  FileManager.default.isWritableFile(atPath: folder.path) else {
                return await chooseDestination(for: item, suggestedFilename: suggestedFilename)
            }
            item.folderAccess = access
            directory = folder
        } else {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        // Downloads that are still running haven't necessarily created their files yet.
        let reserved = Set(items.filter { $0.state == .downloading }.compactMap(\.destinationURL))
        let url = Self.uniqueURL(for: suggestedFilename, in: directory) {
            reserved.contains($0) || FileManager.default.fileExists(atPath: $0.path)
        }
        return prepareDownload(item, destination: url)
    }

    /// Asks where to save the file. Cancelling the panel cancels the download.
    private func chooseDestination(for item: DownloadItem, suggestedFilename: String) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (suggestedFilename as NSString).lastPathComponent
        panel.directoryURL = directory
        panel.canCreateDirectories = true
        let response = if let window = item.window {
            await panel.beginSheetModal(for: window)
        } else {
            await panel.begin()
        }
        guard response == .OK, let url = panel.url, item.state == .downloading else {
            items.removeAll { $0 === item }
            return nil
        }
        // Keep the original file in place until its replacement is complete.
        item.replacesDestination = FileManager.default.fileExists(atPath: url.path)
        return prepareDownload(item, destination: url)
    }

    private func prepareDownload(_ item: DownloadItem, destination url: URL) -> URL? {
        let package = Self.uniqueURL(for: url.lastPathComponent + ".download", in: url.deletingLastPathComponent()) {
            FileManager.default.fileExists(atPath: $0.path)
        }
        
        do {
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        } catch {
            Self.log.error("Could not create the download package: \(error.localizedDescription, privacy: .private)")
            item.state = .failed
            item.progressObservations.removeAll()
            return nil
        }
        
        let partial = package.appending(path: "Payload.partial")
        item.name = url.lastPathComponent
        item.destinationURL = url
        item.packageURL = package
        item.partialURL = partial

        let progress = Progress(totalUnitCount: item.totalBytes)
        progress.kind = .file
        progress.fileOperationKind = .downloading
        progress.fileURL = URL(filePath: package.path, directoryHint: .isDirectory)
        progress.completedUnitCount = item.completedBytes
        progress.isCancellable = true
        progress.isPausable = false
        progress.cancellationHandler = { [weak self, weak item] in
            Task { @MainActor in
                guard let self, let item else { return }
                await self.cancel(item)
            }
        }
        item.finderProgress = progress
        progress.publish()
        return partial
    }

    private func stopFinderProgress(for item: DownloadItem) {
        item.finderProgress?.cancellationHandler = nil
        item.finderProgress?.unpublish()
        item.finderProgress = nil
    }

    private func removeEmptyPackage(for item: DownloadItem) {
        guard let package = item.packageURL else { return }
        // Only remove an empty directory. Finder or the user may have added files.
        if rmdir(package.path) == 0 || !FileManager.default.fileExists(atPath: package.path) {
            item.packageURL = nil
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(for: download), item.state == .downloading,
              let partial = item.partialURL, var destination = item.destinationURL else { return }
        item.progressObservations.removeAll()
        stopFinderProgress(for: item)
        let files = FileManager.default
        
        do {
            if item.replacesDestination, files.fileExists(atPath: destination.path) {
                _ = try files.replaceItemAt(destination, withItemAt: partial)
            } else {
                let reserved = Set(items.filter { $0 !== item && $0.state == .downloading }.compactMap(\.destinationURL))
                destination = Self.uniqueURL(for: destination.lastPathComponent, in: destination.deletingLastPathComponent()) {
                    reserved.contains($0) || files.fileExists(atPath: $0.path)
                }
                try files.moveItem(at: partial, to: destination)
            }
            
            item.destinationURL = destination
            item.partialURL = nil
            removeEmptyPackage(for: item)
            item.name = destination.lastPathComponent
            item.completedBytes = max(item.completedBytes, download.progress.completedUnitCount)
            item.progress = 1
            item.state = .finished
            quarantine(destination, from: download.originalRequest?.url)
        } catch {
            Self.log.error("Could not move a finished download into place: \(error.localizedDescription, privacy: .private)")
            item.state = .failed
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = item(for: download), item.state == .downloading else { return }
        let failure = error as NSError
        Self.log.error("Download failed (\(failure.domain, privacy: .public) \(failure.code))")
        item.state = .failed
        item.progressObservations.removeAll()
        stopFinderProgress(for: item)
        removeEmptyPackage(for: item)
    }

    /// Marks the file as downloaded from the web, so Gatekeeper checks it before it's opened.
    private func quarantine(_ url: URL, from sourceURL: URL?) {
        var properties: [String: Any] = [
            kLSQuarantineAgentNameKey as String: Bundle.main.object(forInfoDictionaryKey: "CFBundleName") ?? "Browser",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
        ]
        if let sourceURL { properties[kLSQuarantineDataURLKey as String] = sourceURL }
        var values = URLResourceValues()
        values.quarantineProperties = properties
        var url = url
        try? url.setResourceValues(values)
    }
}


/// Keeps the selected folder accessible while a download and its Finder actions are in the list.
private final class DownloadFolderAccess {
    private let url: URL
    private let started: Bool

    init(_ url: URL) {
        self.url = url
        started = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if started { url.stopAccessingSecurityScopedResource() }
    }
}
