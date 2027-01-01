import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The navigation bar's downloads button, which shows overall progress and lists downloads in a popover.
struct DownloadsButton: View {
    let downloads: DownloadManager
    @State private var isShowingList = false

    var body: some View {
        Button {
            isShowingList.toggle()
        } label: {
            ZStack {
                if downloads.isDownloading {
                    Circle()
                        .stroke(Color.primary.opacity(0.12), lineWidth: 2)
                    
                    Circle()
                        .trim(from: 0, to: max(0.02, downloads.progress))
                        .stroke(Color(nsColor: .systemBlue), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.2), value: downloads.progress)
                }
                
                Image(systemName: downloads.isDownloading ? "arrow.down" : "arrow.down.circle")
                    .font(.system(size: downloads.isDownloading ? 9 : 16, weight: .medium))
                    .symbolEffect(.bounce, value: downloads.items.count)
            }
            .frame(width: 17, height: 17)
            .frame(width: 34, height: 30)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Downloads")
        .accessibilityLabel("Downloads")
        .accessibilityValue(downloads.isDownloading ? Text(downloads.progress, format: .percent.precision(.fractionLength(0)))
                                                    : Text(""))
        .popover(isPresented: $isShowingList, arrowEdge: .bottom) {
            DownloadsList(downloads: downloads)
        }
    }
}

private struct DownloadsList: View {
    let downloads: DownloadManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Downloads")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                
                Button("Clear") {
                    downloads.clearFinished()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .disabled(
                    !downloads.items.contains {
                        $0.state != .downloading
                    }
                )
                .help("Remove finished downloads from the list")
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 6)

            ScrollView {
                VStack(spacing: 2) {
                    ForEach(downloads.items) { item in
                        DownloadRow(item: item, downloads: downloads)
                    }
                }
                .padding([.horizontal, .bottom], 6)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 420)
    }
}

private struct DownloadRow: View {
    let item: DownloadItem
    let downloads: DownloadManager
    @State private var isHovered = false
    @State private var progressStatus = " "

    var body: some View {
        HStack(spacing: 10) {
            DownloadFileIcon(
                name: item.name,
                file: item.state == .finished ? item.destinationURL : nil,
                responseType: item.responseType
            )
            .equatable()
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                
                if item.state == .downloading {
                    ProgressView(value: item.totalBytes > 0 ? item.progress : nil)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .tint(Color(nsColor: .systemBlue))
                    
                    Text(verbatim: progressStatus)
                        .lineLimit(1)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .contentTransition(.identity)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .task {
                            await refreshProgressStatus()
                        }
                } else {
                    Text(finishedStatus)
                        .font(.system(size: 11))
                        .foregroundStyle(item.state == .failed ? Color.red : Color.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if item.state == .downloading {
                Button {
                    Task {
                        await downloads.cancel(item)
                    }
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(ChromeIconButtonStyle(size: 24))
                .help("Cancel Download")
                .accessibilityLabel("Cancel \(item.name)")
            }
            
            if item.fileInFinder != nil {
                Button {
                    downloads.reveal(item)
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(ChromeIconButtonStyle(size: 24))
                .help("Show in Finder")
                .accessibilityLabel("Show \(item.name) in Finder")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(isHovered ? Color.primary.opacity(0.06) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
        .onHover {
            isHovered = $0
        }
        .onTapGesture(count: 2) {
            downloads.open(item)
        }
        .contextMenu {
            Button("Open") {
                downloads.open(item)
            }
            .disabled(item.state != .finished)
            
            Button("Show in Finder") {
                downloads.reveal(item)
            }
            .disabled(item.fileInFinder == nil)
            
            if item.state == .downloading {
                Divider()
                
                Button("Cancel Download") {
                    Task {
                        await downloads.cancel(item)
                    }
                }
            }
        }
        .help(item.state == .finished ? "Double-click to open" : "")
    }

    private func refreshProgressStatus() async {
        while !Task.isCancelled && item.state == .downloading {
            progressStatus = downloadStatus(at: .now)
            
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
        }
    }

    private func downloadStatus(at time: ContinuousClock.Instant) -> String {
        let completed = item.completedBytes.formatted(.byteCount(style: .file))
        let totalIsKnown = item.totalBytes > 0
        let total = item.totalBytes.formatted(.byteCount(style: .file))
        let size = totalIsKnown ? "\(completed) / \(total)" : completed
        guard let rate = item.transferRate.bytesPerSecond(at: time), rate > 0,
              rate < Double(Int64.max) else { return size }
        let bytesPerSecond = Int64(rate.rounded(.down)).formatted(.byteCount(style: .file))
        let speed = String(localized: "\(bytesPerSecond)/s")
        let sizeAndSpeed = "\(size) (\(speed))"
        guard totalIsKnown, item.completedBytes < item.totalBytes else { return sizeAndSpeed }
        let remainingSeconds = ceil(Double(item.totalBytes - item.completedBytes) / rate)
        let remaining = Duration.seconds(remainingSeconds)
            .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        return String(localized: "\(sizeAndSpeed) — \(remaining) remaining")
    }

    private var finishedStatus: String {
        switch item.state {
            case .downloading, .finished: return item.completedBytes.formatted(.byteCount(style: .file))
            case .failed: return String(localized: "Failed")
            case .cancelled: return String(localized: "Cancelled")
        }
    }
}

private struct DownloadFileIcon: View, Equatable {
    let name: String
    let file: URL?
    let responseType: UTType?

    var body: some View {
        let workspace = NSWorkspace.shared
        let fileExtension = (name as NSString).pathExtension
        let type = fileExtension.isEmpty ? nil : UTType(filenameExtension: fileExtension)
        let knownType = type?.isDynamic == false ? type : nil
        let icon = file.map { workspace.icon(forFile: $0.path) }
            ?? workspace.icon(for: knownType ?? responseType ?? .data)
        
        Image(nsImage: icon)
            .resizable()
            .scaledToFit()
    }
}
