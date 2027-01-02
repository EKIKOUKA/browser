import AppKit
import SwiftUI

struct TabFrameKey: PreferenceKey {
    static let defaultValue: [UUID: Anchor<CGRect>] = [:]

    static func reduce(value: inout [UUID: Anchor<CGRect>], nextValue: () -> [UUID: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

struct TabStrip: View {
    let browser: BrowserModel
    let layout: TabLayout
    let isFullScreen: Bool
    @Binding var hoverCardTabID: UUID?
    var compactAddressBar: AnyView? = nil
    var addressSuggestion: AddressSuggestion? = nil
    @AppStorage(TabLayout.storageKey) private var tabLayout = TabLayout.compact

    @State private var hoveredTabID: UUID?
    @State private var suppressedHoverCardTabID: UUID?
    @State private var draggedTabID: UUID?

    private var isEditingAddress: Bool { compactAddressBar != nil }

    private var spacing: CGFloat { layout == .compact ? 1 : 4 }
    private let maxTabWidth: CGFloat = 220
    private let minTabWidth: CGFloat = 56
    private let newTabButtonSize: CGFloat = 28
    private let pinnedTabWidth: CGFloat = 40
    /// Always leave some empty strip to drag the window by.
    private let minDragAreaWidth: CGFloat = 40

    var body: some View {
        Group {
            switch layout {
                case .horizontal: horizontalStrip
                case .compact:
                    CompactTabStrip(browser: browser, hoveredTabID: $hoveredTabID,
                                    addressBar: compactAddressBar, fullScreen: isFullScreen,
                                    makeMenu: { id in
                        guard let index = browser.tabs.firstIndex(where: { $0.id == id }) else { return nil }
                        hoverCardTabID = nil
                        suppressedHoverCardTabID = id
                        return NSHostingMenu(rootView: tabMenu(for: browser.tabs[index], at: index))
                    }, row: { tab, index, width, clip, isDragging in
                        tabItem(for: tab, at: index, width: width, clip: clip, isDragging: isDragging)
                    }, onDragStart: { id in
                        hoverCardTabID = nil
                        suppressedHoverCardTabID = id
                    })
                case .vertical: sidebar
            }
        }
        .onChange(of: hoveredTabID) { _, id in
            if id != suppressedHoverCardTabID { suppressedHoverCardTabID = nil }
        }
        .task(id: isEditingAddress ? nil : hoveredTabID) { await updateHoverCard() }
        .task(id: draggedTabID) { await forgetDraggedTabWhenDropped() }
    }

    /// The tabs with their places in the window, pinned ones first.
    private var pinnedTabs: [(offset: Int, element: BrowserTab)] {
        Array(browser.tabs.enumerated().prefix { $0.element.isPinned })
    }

    private var unpinnedTabs: [(offset: Int, element: BrowserTab)] {
        Array(browser.tabs.enumerated().dropFirst(browser.pinnedCount))
    }

    /// Without pinned tabs there's no pinned area to drag a tab into, so one appears while a tab is dragged.
    private var showsPinDropZone: Bool {
        browser.pinnedCount == 0 && browser.tab(withID: draggedTabID) != nil
    }

    /// SwiftUI doesn't say when a drag ends without a drop, so the dragged tab is forgotten once the mouse is up.
    private func forgetDraggedTabWhenDropped() async {
        guard draggedTabID != nil else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            
            if NSEvent.pressedMouseButtons & 1 == 0 {
                draggedTabID = nil
                return
            }
        }
    }

    private func pinDropZone(width: CGFloat?, height: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Label(width == nil ? "Drop Here to Pin" : "Pin", systemImage: "pin")
            .labelStyle(PinDropLabelStyle(showsTitle: width == nil))
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.2), style: StrokeStyle(lineWidth: 1, dash: [3, 3])) }
            .contentShape(shape)
            .onDrop(of: [.text], delegate: PinDropDelegate(browser: browser, draggedTabID: $draggedTabID))
            .transition(.opacity)
    }

    private var horizontalStrip: some View {
        GeometryReader { geometry in
            let rowHeight = BrowserChrome.tabRowHeight
            let leading = isFullScreen ? BrowserChrome.edgeInset
                : BrowserChrome.windowButtonsTrailing(titlebarHeight: rowHeight) + 12
            let trailing = BrowserChrome.edgeInset
            let pinned = pinnedTabs
            let scrolling = unpinnedTabs
            let stripWidth = max(0, geometry.size.width - leading - trailing - newTabButtonSize
                                 - spacing - minDragAreaWidth)
            let pinnedWidth = CGFloat(pinned.count) * (pinnedTabWidth + spacing)
                + (showsPinDropZone ? pinnedTabWidth + spacing : 0)
            let availableWidth = max(minTabWidth, stripWidth - pinnedWidth)
            let gaps = CGFloat(max(0, scrolling.count - 1)) * spacing
            let fittedWidth = ((stripWidth - pinnedWidth - gaps) / CGFloat(max(1, scrolling.count))).rounded(.down)
            let width = min(maxTabWidth, max(minTabWidth, fittedWidth))
            let contentWidth = CGFloat(scrolling.count) * width + gaps

            HStack(spacing: spacing) {
                ForEach(pinned, id: \.element.id) { index, tab in
                    tabItem(for: tab, at: index, width: pinnedTabWidth)
                }
                
                if showsPinDropZone {
                    pinDropZone(width: pinnedTabWidth, height: BrowserChrome.tabHeight)
                }
                
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: spacing) {
                            ForEach(scrolling, id: \.element.id) { index, tab in
                                tabItem(for: tab, at: index, width: width)
                                    .id(tab.id)
                            }
                        }
                        .frame(height: rowHeight)
                    }
                    .scrollIndicators(.never)
                    .scrollDisabled(contentWidth <= availableWidth)
                    .onChange(of: browser.activeTabID) { _, id in
                        guard let id, browser.tab(withID: id)?.isPinned == false else { return }
                        
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(id)
                        }
                    }
                }
                .frame(width: min(contentWidth, availableWidth))
                .clipped()

                Button {
                    browser.addTab()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(ChromeIconButtonStyle(size: newTabButtonSize))
                .help("New Tab (⌘T)")
                .accessibilityLabel("New Tab")
                
                BrowserWindowDragArea()
                    .contextMenu {
                        stripMenu
                    }
            }
            .padding(.leading, leading)
            .padding(.trailing, trailing)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .animation(.snappy(duration: 0.22), value: browser.tabs.map(\.id))
            .animation(.snappy(duration: 0.22), value: width)
            .animation(.easeOut(duration: 0.15), value: showsPinDropZone)
        }
        .frame(height: BrowserChrome.tabRowHeight)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                BrowserWindowDragArea()
                    .contextMenu {
                        stripMenu
                    }
                
                Button {
                    tabLayout = .horizontal
                } label: {
                    Image(systemName: "rectangle.topthird.inset.filled")
                }
                .buttonStyle(ChromeIconButtonStyle(size: 28))
                .help("Use Horizontal Tabs")
                .accessibilityLabel("Use Horizontal Tabs")
                
                Button {
                    browser.addTab()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(ChromeIconButtonStyle(size: 28))
                .help("New Tab (⌘T)")
                .accessibilityLabel("New Tab")
            }
            .padding(.leading, isFullScreen ? BrowserChrome.edgeInset
                     : BrowserChrome.windowButtonsTrailing(titlebarHeight: BrowserChrome.navigationBarHeight) + 8)
            .padding(.trailing, BrowserChrome.edgeInset)
            .frame(height: BrowserChrome.navigationBarHeight)

            let pinned = pinnedTabs
            if !pinned.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 6)], spacing: 6) {
                    ForEach(pinned, id: \.element.id) { index, tab in
                        tabItem(for: tab, at: index, width: nil)
                    }
                }
                .padding(.horizontal, BrowserChrome.edgeInset)
                .padding(.vertical, 4)
                Divider()
                    .padding(.horizontal, BrowserChrome.edgeInset + 4)
                    .padding(.vertical, 4)
            } else if showsPinDropZone {
                pinDropZone(width: nil, height: BrowserChrome.sidebarTabHeight + 2)
                    .padding(.horizontal, BrowserChrome.edgeInset)
                    .padding(.vertical, 4)
            }

            ScrollViewReader { scrollProxy in
                ScrollView(.vertical) {
                    VStack(spacing: 2) {
                        ForEach(unpinnedTabs, id: \.element.id) { index, tab in
                            tabItem(for: tab, at: index, width: nil)
                                .id(tab.id)
                        }
                    }
                    .padding(.horizontal, BrowserChrome.edgeInset)
                    .padding(.top, 2)
                    .padding(.bottom, BrowserChrome.edgeInset)
                }
                .scrollIndicators(.never)
                .onChange(of: browser.activeTabID) { _, activeTabID in
                    guard let activeTabID, browser.tab(withID: activeTabID)?.isPinned == false else { return }
                    
                    withAnimation(.easeOut(duration: 0.2)) {
                        scrollProxy.scrollTo(activeTabID)
                    }
                }
            }
            .contextMenu { stripMenu }
        }
        .animation(.snappy(duration: 0.22), value: browser.tabs.map(\.id))
        .animation(.snappy(duration: 0.22), value: browser.pinnedCount)
        .animation(.easeOut(duration: 0.15), value: showsPinDropZone)
    }

    private func tabItem(for tab: BrowserTab, at index: Int, width: CGFloat?,
                         clip: TabClip = TabClip(), isDragging: Bool = false) -> some View {
        let isActive = browser.activeTabID == tab.id
        let isHovered = hoveredTabID == tab.id
        let showsAddress = layout == .compact && isActive && isEditingAddress
        let nextTab = browser.tabs.indices.contains(index + 1) ? browser.tabs[index + 1] : nil
        let showsSeparator = !isDragging && layout != .vertical && nextTab.map { next in
            !isActive && !isHovered && browser.activeTabID != next.id && hoveredTabID != next.id
        } ?? false

        return TabItem(tab: tab,
                       isActive: isActive,
                       isHovered: isHovered,
                       usesCompactLayout: layout == .compact,
                       showsAddress: showsAddress,
                       addressSuggestion: showsAddress ? addressSuggestion : nil,
                       width: width,
                       height: layout == .vertical ? (tab.isPinned ? 34 : BrowserChrome.sidebarTabHeight)
                                                   : layout == .compact ? BrowserChrome.compactTabHeight : BrowserChrome.tabHeight,
                       select: {
                           suppressedHoverCardTabID = tab.id
                           hoverCardTabID = nil
                           if layout == .compact && isActive {
                               browser.requestAddressFocus()
                           } else {
                               browser.activeTabID = tab.id
                           }
                       },
                       close: {
                           hoverCardTabID = nil
                           browser.closeTab(tab.id)
                       },
                       clip: clip)
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: 1, height: 14)
                    .offset(x: (spacing + 1) / 2)
                    .opacity(showsSeparator && clip.trailing == 0 && clip.leading < (width ?? .infinity) ? 1 : 0)
            }
            .anchorPreference(key: TabFrameKey.self, value: .bounds) { [tab.id: $0] }
            .onHover { isHovering in
                guard layout != .compact else { return }
                if isHovering {
                    hoveredTabID = tab.id
                } else if hoveredTabID == tab.id {
                    hoveredTabID = nil
                }
            }
            .modifier(LegacyTabDrag(enabled: layout != .compact, tabID: tab.id, browser: browser,
                                    draggedTabID: $draggedTabID) {
                hoverCardTabID = nil
                suppressedHoverCardTabID = tab.id
            })
            .contextMenu {
                tabMenu(for: tab, at: index)
            }
    }

    /// Shows the card after a short delay, then follows the pointer between tabs without waiting again.
    private func updateHoverCard() async {
        if isEditingAddress {
            hoverCardTabID = nil
            return
        }
        guard let hoveredTabID else {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            hoverCardTabID = nil
            suppressedHoverCardTabID = nil
            return
        }
        guard hoveredTabID != suppressedHoverCardTabID else { return }
        if hoverCardTabID != nil {
            hoverCardTabID = hoveredTabID
            return
        }
        try? await Task.sleep(for: .milliseconds(550))
        guard !Task.isCancelled else { return }
        hoverCardTabID = hoveredTabID
    }

    @ViewBuilder
    private func tabMenu(for tab: BrowserTab, at index: Int) -> some View {
        Button("New Tab") {
            browser.addTab(after: tab.id)
        }
        Divider()
        
        Button("Reload") {
            browser.reloadTab(tab.id)
        }
        .disabled(tab.isNewTab)
        
        Button("Duplicate") {
            browser.duplicateTab(tab.id)
        }
        
        Button(tab.isPinned ? "Unpin Tab" : "Pin Tab") {
            browser.setPinned(!tab.isPinned, for: tab.id)
        }
        
        Button("Copy Link") {
            guard let url = tab.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        }
        .disabled(tab.url == nil)
        
        Divider()
        Button("Close Tab") {
            browser.closeTab(tab.id)
        }
        
        Button("Close Other Tabs") {
            browser.closeOtherTabs(than: tab.id)
        }
        .disabled(!browser.canCloseOtherTabs(than: tab.id))
        
        Button("Close Tabs to the Right") {
            browser.closeTabs(after: tab.id)
        }
        .disabled(!browser.tabs.dropFirst(index + 1).contains { !$0.isPinned })
    }

    @ViewBuilder
    private var stripMenu: some View {
        Button("New Tab") {
            browser.addTab()
        }
    }
}

private struct LegacyTabDrag: ViewModifier {
    let enabled: Bool
    let tabID: UUID
    let browser: BrowserModel
    @Binding var draggedTabID: UUID?
    let onDragStart: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.onDrag {
                draggedTabID = tabID
                onDragStart()
                return NSItemProvider(object: tabID.uuidString as NSString)
            }
            .onDrop(of: [.text], delegate: TabDropDelegate(targetTabID: tabID, browser: browser,
                                                           draggedTabID: $draggedTabID))
        } else {
            content
        }
    }
}

/// Where the compact strip's tabs go. Pure geometry: the view draws and hit-tests from the same numbers.
struct CompactTabLayout: Equatable {
    static let spacing: CGFloat = 1
    static let inset: CGFloat = 3

    struct Slot: Equatable, Identifiable {
        let id: UUID
        let index: Int
        let pinned: Bool
        /// A pinned tab that stays put while the others scroll.
        let fixed: Bool
        /// The leading edge within the fixed area, or within the scrolling content.
        let x: CGFloat
        let width: CGFloat

        var end: CGFloat { x + width }
    }

    let activeID: UUID?
    let activeMoveRevision: Int
    let slots: [Slot]
    let fixedWidth: CGFloat
    let contentWidth: CGFloat
    let viewport: CGFloat

    var count: Int { slots.count }
    var maxOffset: CGFloat { max(0, contentWidth - viewport) }
    var active: Slot? { slots.first { $0.id == activeID } }

    @MainActor
    static func make(for browser: BrowserModel, width: CGFloat) -> CompactTabLayout {
        let tabs = browser.tabs
        let activeID = browser.activeTabID
        let gap = spacing
        let pinnedWidth: CGFloat = 40
        let minimumTabWidth: CGFloat = 160
        let maximumTabWidth: CGFloat = 450
        let pinCount = browser.pinnedCount
        let activeIsPinned = tabs.prefix(pinCount).contains { $0.id == activeID }
        let iconOnlyCount = pinCount - (activeIsPinned ? 1 : 0)
        let fullWidthCount = tabs.count - iconOnlyCount
        let separatePins = CGFloat(pinCount) * (pinnedWidth + gap) + minimumTabWidth + 92 <= width
        let fixedCount = separatePins ? pinCount : 0
        let gapCount = fixedCount + max(0, tabs.count - fixedCount - 1)
        let availableWidth = width - CGFloat(iconOnlyCount) * pinnedWidth - CGFloat(gapCount) * gap
        let activeWidthBonus: CGFloat = activeID != nil && fullWidthCount > 1 ? 120 : 0
        let tabWidth = min(maximumTabWidth - activeWidthBonus,
                           max(minimumTabWidth,
                               (availableWidth - activeWidthBonus) / CGFloat(max(1, fullWidthCount))))

        var fixedX: CGFloat = 0
        var scrollingX: CGFloat = 0
        var slots: [Slot] = []
        for (index, tab) in tabs.enumerated() {
            let slotWidth = if tab.id == activeID {
                tabWidth + activeWidthBonus
            } else if tab.isPinned {
                pinnedWidth
            } else {
                tabWidth
            }
            let fixed = index < fixedCount
            slots.append(Slot(id: tab.id, index: index, pinned: tab.isPinned, fixed: fixed,
                              x: fixed ? fixedX : scrollingX, width: slotWidth))
            if fixed {
                fixedX += slotWidth + gap
            } else {
                scrollingX += slotWidth + gap
            }
        }
        let contentWidth = max(0, scrollingX - gap)
        return CompactTabLayout(activeID: activeID, activeMoveRevision: browser.activeTabMoveRevision,
                                slots: slots, fixedWidth: fixedX, contentWidth: contentWidth,
                                viewport: min(contentWidth, max(0, width - fixedX)))
    }

    func clamped(_ offset: CGFloat) -> CGFloat {
        min(maxOffset, max(0, offset))
    }

    /// A tab's leading edge in the strip. The active tab docks to an edge instead of scrolling away.
    func position(of slot: Slot, offset: CGFloat) -> CGFloat {
        if slot.fixed { return slot.x }
        let x = slot.x - offset
        guard slot.id == activeID else { return fixedWidth + x }
        return fixedWidth + min(max(0, viewport - slot.width), max(0, x))
    }

    /// How much of each end of a tab at `x` is out of sight: under the pinned tabs, past the trailing edge,
    /// or under the docked active tab.
    func hidden(in slot: Slot, at x: CGFloat, offset: CGFloat,
                underDocked: Bool) -> (leading: CGFloat, trailing: CGFloat) {
        guard !slot.fixed, slot.id != activeID else { return (0, 0) }
        var start = fixedWidth
        var end = fixedWidth + viewport
        if underDocked, let active, !active.fixed {
            let unscrolled = active.x - offset
            if unscrolled < -0.5 {
                start = position(of: active, offset: offset) + active.width + Self.spacing
            } else if unscrolled > viewport - active.width + 0.5 {
                end = position(of: active, offset: offset) - Self.spacing
            }
        }
        let leading = min(slot.width, max(0, start - x))
        let trailing = min(slot.width - leading, max(0, x + slot.width - end))
        return (leading, trailing)
    }
}

/// Trims the ends of a tab that are out of sight in the compact strip, and animates along with the tab.
private struct TabClip: Shape {
    var leading: CGFloat = 0
    var trailing: CGFloat = 0

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(leading, trailing) }
        set {
            leading = newValue.first
            trailing = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX + leading, y: rect.minY,
                    width: max(0, rect.width - leading - trailing), height: rect.height))
    }
}

// AppKit can route contextual clicks to the toolbar or its scroll view.
// Resolve the tab in the strip's own coordinates before either handles the click.
private struct TabMenuAnchor: NSViewRepresentable {
    let menuAt: (CGPoint) -> NSMenu?

    func makeNSView(context: Context) -> TabMenuView { TabMenuView() }
    func updateNSView(_ view: TabMenuView, context: Context) { view.menuAt = menuAt }
}

final class TabMenuView: NSView {
    var menuAt: ((CGPoint) -> NSMenu?)?
    private var monitor: Any?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.presentMenu(for: event) == true }
            return handled ? nil : event
        }
    }

    private func presentMenu(for event: NSEvent) -> Bool {
        guard event.type == .rightMouseDown || event.modifierFlags.contains(.control),
              let window, event.window === window, !isHiddenOrHasHiddenAncestor else { return false }
        let point = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(point), let menu = menuAt?(point) else { return false }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        return true
    }
}

/// The compact layout supplies tab placement while the scroll view handles scrolling and edge bounce.
private struct CompactTabStrip<Row: View>: View {
    let browser: BrowserModel
    @Binding var hoveredTabID: UUID?
    let addressBar: AnyView?
    let fullScreen: Bool
    let makeMenu: (UUID) -> NSMenu?
    @ViewBuilder var row: (BrowserTab, Int, CGFloat, TabClip, Bool) -> Row
    let onDragStart: (UUID) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPoint: CGPoint?
    @State private var scrollOffset: CGFloat = 0
    @State private var scrollPosition = ScrollPosition()
    @State private var scrollPhase: ScrollPhase = .idle
    @GestureState private var drag: Drag?

    private var tabAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.2)
    }

    private typealias Slot = CompactTabLayout.Slot

    private struct Drag {
        let source: Slot
        let displacement: CGFloat
        let destination: Int
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = CompactTabLayout.make(for: browser, width: max(0, geometry.size.width - 2 * CompactTabLayout.inset))
            // A content shrink can leave the native offset briefly beyond the new right edge.
            // Use the final viewport for placement, while still drawing live gesture overscroll.
            let offset = scrollPhase == .idle ? layout.clamped(scrollOffset) : scrollOffset

            HStack(spacing: 0) {
                if layout.fixedWidth > 0 {
                    ZStack(alignment: .leading) {
                        ForEach(layout.slots.filter(\.fixed)) { slot in
                            tab(slot, in: layout, offset: offset)
                        }
                    }
                    .frame(width: layout.fixedWidth, height: BrowserChrome.compactBandHeight, alignment: .leading)
                }
                ScrollView(.horizontal) {
                    ZStack(alignment: .leading) {
                        ForEach(layout.slots.filter { !$0.fixed }) { slot in
                            tab(slot, in: layout, offset: offset)
                        }
                    }
                    .frame(width: layout.contentWidth, height: BrowserChrome.compactBandHeight, alignment: .leading)
                }
                .scrollIndicators(.never)
                .scrollBounceBehavior(.always, axes: .horizontal)
                .scrollPosition($scrollPosition)
                .onScrollPhaseChange { _, phase in scrollPhase = phase }
                .onScrollGeometryChange(for: CGFloat.self) {
                    $0.contentOffset.x + $0.contentInsets.leading
                } action: { _, x in
                    scrollOffset = x
                }
                .frame(width: layout.viewport, height: BrowserChrome.compactBandHeight)
                .clipped()
            }
            .coordinateSpace(name: "CompactTabRow")
            .padding(.horizontal, CompactTabLayout.inset)
            .background {
                if fullScreen {
                    TabMenuAnchor { point in
                        guard let id = tabID(at: point, in: layout, offset: offset),
                              addressBar == nil || id != layout.activeID else { return nil }
                        return makeMenu(id)
                    }
                }
            }
            .overlay(alignment: .leading) { addressEditor(in: layout, offset: offset) }
            .contentShape(Capsule())
            .onContinuousHover { phase in
                switch phase {
                    case .active(let point):
                        hoverPoint = point
                        updateHover(at: point, in: layout, offset: offset)
                    case .ended:
                        hoverPoint = nil
                        hoveredTabID = nil
                }
            }
            .onChange(of: layout) { old, new in
                layoutDidChange(from: old, to: new)
            }
            .onChange(of: offset) { _, new in
                updateHover(at: hoverPoint, in: layout, offset: new)
            }
            .onChange(of: drag != nil) { _, _ in
                updateHover(at: hoverPoint, in: layout, offset: offset)
            }
            .clipShape(Capsule())
            .background(Color.primary.opacity(0.095), in: Capsule())
            .anchorPreference(key: CompactNavigationFrames.self, value: .bounds) { [.tabs: $0] }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: BrowserChrome.navigationBarHeight)
    }

    private func tab(_ slot: Slot, in layout: CompactTabLayout, offset: CGFloat) -> some View {
        let selected = slot.id == layout.activeID
        let x = layout.position(of: slot, offset: offset)
        let docked = selected && !slot.fixed && abs(x - (layout.fixedWidth + slot.x - offset)) > 0.5
        let shift = dragOffset(for: slot)
        let hidden = layout.hidden(in: slot, at: x + shift, offset: offset, underDocked: drag == nil)
        let peers = layout.slots.filter { $0.fixed == slot.fixed }
        let clip = TabClip(leading: hidden.leading, trailing: hidden.trailing)

        let isDragging = drag?.source.id == slot.id

        return row(browser.tabs[slot.index], slot.index, slot.width, clip, isDragging)
            .background {
                if !selected, isDragging {
                    Capsule()
                        .fill(Color(white: colorScheme == .dark ? 0.24 : 0.88).opacity(0.9))
                        .mask { clip.fill(.black) }
                } else if docked {
                    Capsule().fill(Color(nsColor: .windowBackgroundColor))
                }
            }
            // Move the tab as one piece, including the views that appear while it's moving.
            .geometryGroup()
            .offset(x: shift)
            .animation(drag?.source.id == slot.id ? nil : .snappy(duration: 0.18), value: shift)
            .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .named("CompactTabRow"))
                .updating($drag) { value, state, _ in
                    if state == nil { onDragStart(slot.id) }
                    state = dragPosition(for: slot, among: peers, translation: value.translation.width)
                }
                .onEnded { value in
                    let result = dragPosition(for: slot, among: peers, translation: value.translation.width)
                    withAnimation(.snappy(duration: 0.18)) {
                        browser.moveTab(slot.id, to: result.destination)
                    }
                })
            .offset(x: slot.fixed ? x : x - layout.fixedWidth)
            .animation(selected && addressBar != nil ? nil : tabAnimation, value: layout.count)
            // Convert the animated viewport position back into scroll-content coordinates.
            // The native offset correction then cannot pull a tab past its final position.
            .offset(x: slot.fixed ? 0 : scrollOffset)
            .zIndex(drag?.source.id == slot.id ? 2 : selected ? 1 : 0)
            .transition(.identity)
    }

    @ViewBuilder
    private func addressEditor(in layout: CompactTabLayout, offset: CGFloat) -> some View {
        if let addressBar, let slot = layout.active {
            let x = layout.position(of: slot, offset: offset)
            let leading = BrowserChrome.compactTabInset + BrowserChrome.compactIconSlot + BrowserChrome.compactIconSpacing
            // Laid over the active tab rather than inside it, so it stays put while the tab redraws.
            addressBar
                .frame(width: max(0, slot.width - leading - 6), height: BrowserChrome.compactTabHeight - 8)
                .clipped()
                .offset(x: CompactTabLayout.inset + x + leading + dragOffset(for: slot))
                .transition(.identity)
                .transaction {
                    // Keep the editor and its caret aligned with the active tab.
                    $0.animation = nil
                    $0.disablesAnimations = true
                }
        }
    }

    private func updateHover(at point: CGPoint?, in layout: CompactTabLayout, offset: CGFloat) {
        hoveredTabID = point.flatMap { tabID(at: $0, in: layout, offset: offset) }
    }

    private func tabID(at point: CGPoint, in layout: CompactTabLayout, offset: CGFloat) -> UUID? {
        guard drag == nil,
              abs(point.y - BrowserChrome.compactBandHeight / 2) <= BrowserChrome.compactTabHeight / 2 else { return nil }
        let x = point.x - CompactTabLayout.inset
        // The visible parts of the tabs don't overlap, so at most one is under the pointer.
        return layout.slots.first { slot in
            let start = layout.position(of: slot, offset: offset)
            let hidden = layout.hidden(in: slot, at: start, offset: offset, underDocked: true)
            return x >= start + hidden.leading && x < start + slot.width - hidden.trailing
        }?.id
    }

    private func layoutDidChange(from old: CompactTabLayout, to new: CompactTabLayout) {
        // Closing tabs only changes the content width. The native view keeps the current viewport
        // and clamps it to the new trailing edge when necessary.
        guard new.count >= old.count, new.maxOffset > 0 else { return }
        let offset = old.clamped(scrollOffset)
        guard let target = scrollTarget(from: old, to: new, offset: offset) else { return }
        let x = new.clamped(target)
        guard abs(x - offset) > 0.5 else { return }
        if new.count > old.count {
            withAnimation(tabAnimation) { scrollPosition.scrollTo(x: x) }
        } else {
            scrollPosition.scrollTo(x: x)
        }
    }

    /// Only explicit selection, moving the selection, or opening a child can request a scroll.
    /// Clamping handles closures and resizing. Background reorders never move the viewport.
    private func scrollTarget(from old: CompactTabLayout, to new: CompactTabLayout, offset: CGFloat) -> CGFloat? {
        let selected = new.active.flatMap { $0.fixed ? nil : $0 }
        if new.activeID != old.activeID, let selected,
           let previous = old.slots.first(where: { $0.id == selected.id && !$0.fixed }) {
            // Keep a clicked tab at its old leading edge unless it was flush right.
            let x = previous.x - offset
            let anchor = x + previous.width >= old.viewport - 0.5 ? new.viewport - selected.width : x
            return selected.x - min(max(0, new.viewport - selected.width), max(0, anchor))
        }

        if new.activeID != old.activeID || new.activeMoveRevision != old.activeMoveRevision {
            guard let selected else { return nil }
            return min(selected.x, max(offset, selected.end - new.viewport))
        }

        guard new.count > old.count, let opener = new.activeID else { return nil }
        let existing = Set(old.slots.map(\.id))
        guard let child = new.slots.last(where: {
            !$0.fixed && !existing.contains($0.id) && browser.tabs[$0.index].openerID == opener
        }) else { return nil }
        return max(offset, child.end - new.viewport)
    }

    private func dragOffset(for slot: Slot) -> CGFloat {
        guard let drag else { return 0 }
        let source = drag.source
        let step = source.width + CompactTabLayout.spacing
        if slot.id == source.id { return drag.displacement }
        if slot.index > source.index && slot.index <= drag.destination { return -step }
        if slot.index < source.index && slot.index >= drag.destination { return step }
        return 0
    }

    private func dragPosition(for source: Slot, among slots: [Slot], translation: CGFloat) -> Drag {
        let peers = slots.filter { $0.pinned == source.pinned }
        let first = peers.first ?? source
        let last = peers.last ?? source
        let movement = min(last.end - source.end, max(first.x - source.x, translation))
        let tolerance: CGFloat = 5
        let destination: Int
        if movement > 0 {
            destination = peers.last { $0.index > source.index && source.end + movement >= $0.end - tolerance }?.index
                ?? source.index
        } else {
            destination = peers.first { $0.index < source.index && source.x + movement <= $0.x + tolerance }?.index
                ?? source.index
        }
        return Drag(source: source, displacement: movement, destination: destination)
    }
}

private struct TabItem: View {
    @Environment(\.colorScheme) private var colorScheme

    let tab: BrowserTab
    let isActive: Bool
    let isHovered: Bool
    let usesCompactLayout: Bool
    let showsAddress: Bool
    var addressSuggestion: AddressSuggestion? = nil
    /// A fixed width in the tab strip, or `nil` to fill the sidebar.
    let width: CGFloat?
    let height: CGFloat
    let select: () -> Void
    let close: () -> Void
    /// The ends of the tab that are out of sight in the compact strip.
    var clip = TabClip()

    private var isCompact: Bool { (width ?? .infinity) < 100 }
    /// Narrow tabs keep their icon visible and only swap in the close button while hovered.
    private var showsCloseButton: Bool { isHovered || (isActive && !isCompact) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: usesCompactLayout ? height / 2 : 10, style: .continuous)

        tabSurface(in: shape)
            .contentShape(usesCompactLayout ? AnyShape(clip) : AnyShape(shape))
            .onTapGesture(perform: select)
            .animation(usesCompactLayout ? nil : .easeOut(duration: 0.12), value: isHovered)
            .accessibilityElement(children: .contain)
    }

    /// The same view tree whether or not the tab is active. Switching between two trees would give the tab a new
    /// identity, and it would jump to its new place instead of sliding there.
    private func tabSurface(in shape: RoundedRectangle) -> some View {
        let showsGlass = usesCompactLayout && isActive

        return content
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .mask { clip.fill(.black) }
            .background {
                if showsGlass {
                    glassBackground(in: shape)
                } else {
                    shape.fill(isActive ? Color.primary.opacity(0.11) :
                               isHovered ? Color.primary.opacity(0.055) : Color.clear)
                        .mask { clip.fill(.black) }
                        .shadow(color: .black.opacity(isActive ? 0.08 : 0), radius: 1, y: 0.5)
                }
            }
            .overlay {
                if showsGlass {
                    shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                        .allowsHitTesting(false)
                } else {
                    shape.strokeBorder(Color.primary.opacity(isActive ? 0.07 : 0), lineWidth: 1)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if showsGlass {
                    PageLoadingProgress(tab: tab, color: .accentColor)
                        .padding(.bottom, 1)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .mask { shape }
                        .allowsHitTesting(false)
                }
            }
    }

    @ViewBuilder
    private func glassBackground(in shape: RoundedRectangle) -> some View {
        if tab.isNewTab {
            // The glass material can animate its entrance independently of the icon.
            // Use an opaque surface for the blank tab so the globe is sharp immediately.
            shape.fill(Color(nsColor: .controlBackgroundColor))
        } else {
            shape.fill(LinearGradient(
                colors: [.white.opacity(colorScheme == .dark ? 0.15 : 0.72),
                         .white.opacity(colorScheme == .dark ? 0.03 : 0.35)],
                startPoint: .top, endPoint: .bottom
            ))
            .glassEffect(.regular.tint(Color(nsColor: .controlBackgroundColor).opacity(0.45)), in: shape)
            .glassEffectTransition(.identity)
        }
    }

    /// A pinned tab shows only its icon, which it keeps while suspended, and closes with ⌘W.
    @ViewBuilder
    private var content: some View {
        if usesCompactLayout {
            HStack(spacing: BrowserChrome.compactIconSpacing) {
                Group {
                    if let addressSuggestion {
                        addressSuggestion.addressIcon
                            .accessibilityHidden(true)
                            .transition(.identity)
                    } else if isHovered {
                        closeButton
                    } else {
                        TabIcon(tab: tab, isActive: isActive)
                            .opacity(tab.isSuspended ? 0.5 : 1)
                            .accessibilityHidden(true)
                            .transition(.identity)
                    }
                }
                .frame(width: BrowserChrome.compactIconSlot, height: BrowserChrome.compactIconSlot)
                .contentTransition(.identity)
                .transition(.identity)
                .transaction {
                    $0.animation = nil
                    $0.disablesAnimations = true
                }

                if showsAddress {
                    Spacer(minLength: 0)
                        .accessibilityHidden(true)
                } else if !tab.isPinned {
                    GeometryReader { geometry in
                        Text(compactTitle(fitting: geometry.size.width))
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(maxHeight: .infinity)
                    }
                    .clipped()
                }
            }
            .padding(.leading, BrowserChrome.compactTabInset)
            .padding(.trailing, 5)
            .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
            .accessibilityLabel(tab.title)
            .accessibilityAction(.default, select)
        } else if tab.isPinned {
            TabIcon(tab: tab, isActive: isActive)
                .accessibilityElement()
                .accessibilityLabel("Pinned Tab: \(tab.title)")
                .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction(.default, select)
                .help(tab.title)
        } else {
            HStack(spacing: 7) {
                if !(isCompact && showsCloseButton) {
                    TabIcon(tab: tab, isActive: isActive)
                        .opacity(tab.isSuspended ? 0.5 : 1)
                }
                if !isCompact {
                    title
                }
                if showsCloseButton || !isCompact {
                    closeButton
                        .opacity(showsCloseButton ? 1 : 0)
                        .allowsHitTesting(showsCloseButton)
                }
            }
            .padding(.leading, isCompact ? 0 : 10)
            .padding(.trailing, isCompact ? 0 : 4)
        }
    }

    private var title: some View {
        // The title lives in an overlay so its natural width never widens the tab.
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .leading) {
                Text(tab.title)
                    .font(.system(size: 12.5, weight: isActive ? .medium : .regular))
                    .tracking(-0.1)
                    .foregroundStyle(isActive ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            // Fade long titles instead of truncating them with an ellipsis.
            .mask {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 16)
                }
            }
            .clipped()
            .accessibilityElement()
            .accessibilityLabel(tab.title)
            .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, select)
    }

    private func compactTitle(fitting width: CGFloat) -> String {
        let ellipsis = "…"
        let title = tab.title.hasSuffix("‥‥") ? String(tab.title.dropLast(2)) + ellipsis : tab.title
        let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        func fits(_ text: String) -> Bool {
            (text as NSString).size(withAttributes: attributes).width.rounded(.up) <= width
        }

        if fits(title) { return title }
        guard fits(ellipsis) else { return "" }

        let characters = Array(title)
        var lower = 0
        var upper = characters.count
        while lower < upper {
            let middle = lower + (upper - lower + 1) / 2
            if fits(String(characters.prefix(middle)) + ellipsis) {
                lower = middle
            } else {
                upper = middle - 1
            }
        }
        return String(characters.prefix(lower)) + ellipsis
    }

    private var closeButton: some View {
        Button(action: close) {
            Group {
                if usesCompactLayout {
                    Circle()
                        .fill(Color.primary.opacity(0.86))
                        .frame(width: 13, height: 13)
                        .overlay {
                            Image(systemName: "xmark")
                                .font(.system(size: 6.5, weight: .bold))
                                .foregroundStyle(Color(nsColor: .textBackgroundColor))
                        }
                } else {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                }
            }
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(ChromeCloseButtonStyle(isCircular: usesCompactLayout))
        .help("Close Tab (⌘W)")
        .accessibilityLabel("Close \(tab.title)")
    }
}

private struct TabIcon: View {
    let tab: BrowserTab
    let isActive: Bool

    var body: some View {
        Group {
            if tab.isLoading && !tab.isNewTab {
                ProgressView()
                    .controlSize(.mini)
            } else if let favicon = tab.favicon {
                favicon
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            } else {
                Image(systemName: "magnifyingglass")
                    .resizable()
                    .scaledToFit()
                    .fontWeight(.light)
                    .foregroundStyle(isActive ? Color.primary : Color.secondary)
            }
        }
        .frame(width: 14, height: 14)
    }
}

struct TabHoverCard: View {
    let tab: BrowserTab
    let isActive: Bool
    let compact: Bool

    let width: CGFloat

    static let defaultWidth: CGFloat = 280

    static func shape(compact: Bool) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: compact ? 20 : 12, style: .continuous)
    }

    var body: some View {
        let shape = Self.shape(compact: compact)

        let content = VStack(alignment: .leading, spacing: 0) {
            if (compact || !isActive), !tab.isNewTab, let thumbnail = tab.thumbnail {
                thumbnail
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: width)
                Divider()
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(tab.title)
                    .font(.system(size: 13, weight: compact ? .medium : .semibold))
                    .tracking(-0.1)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    if tab.isSecure {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    Text(subtitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(width: width, alignment: .leading)
        if compact {
            content
                .clipShape(shape)
                .glassEffect(.regular, in: shape)
                .task(id: tab.url) {
                    // Inactive tabs reuse the snapshot taken when leaving them.
                    if isActive { tab.captureThumbnail() }
                }
        } else {
            content
                .background(.regularMaterial, in: shape)
                .clipShape(shape)
                .overlay { shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 1) }
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        }
    }

    private var subtitle: String {
        if tab.isNewTab { return String(localized: "Start page") }
        let host = tab.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
            ?? tab.url?.absoluteString ?? ""
        return tab.isLoading ? "\(host) · Loading…" : host
    }
}

private struct TabDropDelegate: DropDelegate {
    let targetTabID: UUID
    let browser: BrowserModel
    @Binding var draggedTabID: UUID?

    func dropEntered(info: DropInfo) {
        guard let draggedTabID, draggedTabID != targetTabID,
              let destinationIndex = browser.tabs.firstIndex(where: { $0.id == targetTabID }) else { return }
        withAnimation(.snappy(duration: 0.2)) {
            browser.moveTab(draggedTabID, to: destinationIndex)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggedTabID = nil
        return true
    }

    func validateDrop(info: DropInfo) -> Bool {
        draggedTabID != nil
    }
}

/// Pins the dragged tab when it's dropped where the pinned tabs go.
private struct PinDropDelegate: DropDelegate {
    let browser: BrowserModel
    @Binding var draggedTabID: UUID?

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let draggedTabID else { return false }
        withAnimation(.snappy(duration: 0.2)) {
            browser.setPinned(true, for: draggedTabID)
        }
        self.draggedTabID = nil
        return true
    }

    func validateDrop(info: DropInfo) -> Bool {
        draggedTabID != nil
    }
}

private struct PinDropLabelStyle: LabelStyle {
    let showsTitle: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
            if showsTitle { configuration.title }
        }
    }
}

struct ChromeIconButtonStyle: ButtonStyle {
    var size: CGFloat = 32
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary.opacity(0.5))
            .frame(width: size, height: size)
            .background(!isEnabled ? Color.clear :
                        configuration.isPressed ? Color.primary.opacity(0.12) :
                        isHovered ? Color.primary.opacity(0.07) : Color.clear,
                        in: RoundedRectangle(cornerRadius: size <= 28 ? 8 : 10, style: .continuous))
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

struct ChromeCloseButtonStyle: ButtonStyle {
    var isCircular = false
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isHovered ? Color.primary : Color.secondary)
            .opacity(isCircular && configuration.isPressed ? 0.7 : 1)
            .background(configuration.isPressed ? Color.primary.opacity(0.14) :
                        isHovered ? Color.primary.opacity(0.09) : Color.clear,
                        in: isCircular ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 6, style: .continuous)))
            .onHover { isHovered = $0 }
    }
}
