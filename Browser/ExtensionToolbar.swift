import AppKit
import SwiftUI
import WebKit

/// Opens the extension controls without taking up space for each action in the toolbar.
struct ExtensionToolbar: View {
    let store: WebExtensionStore
    let browser: BrowserModel
    @Environment(\.openSettings) private var openSettings
    @State private var anchor = ViewAnchor()
    @State private var isShowingExtensions = false
    @State private var pendingActionID: String?
    private static let visibleLimit = 3

    var body: some View {
        Button { isShowingExtensions.toggle() } label: {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 15, weight: .medium))
                .frame(width: 34, height: 30)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .help("Extensions")
        .accessibilityLabel("Extensions")
        .background(ViewAnchorReader(anchor: anchor))
        .popover(isPresented: $isShowingExtensions, arrowEdge: .bottom) {
            extensionMenu
                .onDisappear {
                    if let id = pendingActionID {
                        pendingActionID = nil
                        store.performAction(of: id, in: browser, anchor: anchor.view)
                    }
                }
        }
    }

    private var extensionMenu: some View {
        // Redraw the action icons and badges when the active page's extension state changes.
        let _ = store.actionRevision
        let loaded = store.loadedContexts

        return VStack(alignment: .leading, spacing: 8) {
            if !loaded.isEmpty {
                HStack(spacing: 8) {
                    ForEach(loaded.prefix(Self.visibleLimit), id: \.record.id) { item in
                        actionTile(item.record)
                    }
                }
                if loaded.count > Self.visibleLimit {
                    Menu("More Extensions") {
                        ForEach(loaded.dropFirst(Self.visibleLimit), id: \.record.id) { item in
                            Button(item.record.name) { openAction(item.record.id) }
                                .disabled(store.action(of: item.record.id, in: browser)?.isEnabled == false)
                        }
                    }
                    .menuStyle(.borderlessButton)
                }
                Divider()
            }

            VStack(spacing: 0) {
                ExtensionMenuRow(title: "Get Extensions…") {
                    isShowingExtensions = false
                    browser.open(ChromeWebStore.home, inNewTab: true)
                }
                ExtensionMenuRow(title: "Manage Extensions…") {
                    isShowingExtensions = false
                    UserDefaults.standard.set(SettingsTab.extensions.rawValue, forKey: SettingsTab.storageKey)
                    openSettings()
                }
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func openAction(_ id: String) {
        // Let this popover close before the extension presents its own popup.
        pendingActionID = id
        isShowingExtensions = false
    }

    private func actionTile(_ record: InstalledExtension) -> some View {
        let action = store.action(of: record.id, in: browser)
        let badge = action?.badgeText ?? ""
        let iconSize: CGFloat = 24
        let icon = action?.icon(for: CGSize(width: iconSize, height: iconSize))
            ?? store.icon(for: record, size: iconSize)

        return Button {
            openAction(record.id)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                if let icon {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: iconSize, height: iconSize)
                } else {
                    Image(systemName: "puzzlepiece.extension")
                        .font(.system(size: 20))
                        .frame(width: iconSize, height: iconSize)
                }
                if !badge.isEmpty {
                    Text(badge)
                        .font(.caption2.weight(.bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 15, minHeight: 15)
                        .background(Color.accentColor, in: Capsule())
                        .offset(x: 8, y: 4)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .disabled(action?.isEnabled == false)
        .help(record.name)
        .accessibilityLabel(Text(record.name))
        .accessibilityValue(Text(badge))
    }
}

private struct ExtensionMenuRow: View {
    let title: LocalizedStringKey
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .foregroundStyle(isHovered ? Color(nsColor: .selectedMenuItemTextColor) : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(isHovered ? Color(nsColor: .selectedContentBackgroundColor) : .clear,
                            in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

/// Holds the AppKit view behind a SwiftUI view, so a popover can point at it.
@MainActor
final class ViewAnchor {
    weak var view: NSView?
}

struct ViewAnchorReader: NSViewRepresentable {
    let anchor: ViewAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}

/// Offers to add the extension a Chrome Web Store page shows, since the store only offers it to Chrome.
struct ChromeWebStoreButton: View {
    let store: WebExtensionStore
    let storeID: String
    let window: NSWindow?

    var body: some View {
        let isInstalled = store.isInstalled(storeID: storeID)
        let isInstalling = store.installingStoreIDs.contains(storeID)

        Button {
            Task { await store.installFromChromeWebStore(storeID, in: window) }
        } label: {
            HStack(spacing: 4) {
                if isInstalling {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: isInstalled ? "checkmark" : "plus")
                }
                Text(isInstalling ? "Adding…" : isInstalled ? "Added" : "Add to Browser")
            }
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Color.accentColor.opacity(isInstalled ? 0.12 : 0.9), in: Capsule())
            .foregroundStyle(isInstalled ? Color.accentColor : .white)
        }
        .buttonStyle(.plain)
        .disabled(isInstalled || isInstalling || !store.canInstall)
        .help(isInstalled ? "This extension is added. Manage it in Settings ▸ Extensions."
                          : "Add this extension to Browser")
    }
}
