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
    @AppStorage(TabLayout.storageKey) private var tabLayout = TabLayout.compact

    @State private var hoveredTabID: UUID?
    @State private var suppressedHoverCardTabID: UUID?
    @State private var draggedTabID: UUID?

    @State private var compactScrollOffset: CGFloat = 0
    @State private var compactFrames: [UUID: CGRect] = [:]
    @GestureState private var compactDrag: CompactDrag?

    private struct CompactDrag {
        let id: UUID
        let displacement: CGFloat
        let destination: Int
    }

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
                case .horizontal, .compact: horizontalStrip
                case .vertical: sidebar
            }
        }
        .task(id: hoveredTabID) { await updateHoverCard() }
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
            let compact = layout == .compact
            let rowHeight = compact ? BrowserChrome.navigationBarHeight : BrowserChrome.tabRowHeight
            let leading = compact ? BrowserChrome.compactTabInset : isFullScreen ? BrowserChrome.edgeInset
                : BrowserChrome.windowButtonsTrailing(titlebarHeight: rowHeight) + 12
            let trailing = compact ? BrowserChrome.compactTabInset : BrowserChrome.edgeInset
            let dragWidth = compact ? 0 : minDragAreaWidth
            let minimum = compact ? 92.0 : minTabWidth
            let stripWidth = max(0, geometry.size.width - leading - trailing - (compact ? 0 : newTabButtonSize + spacing) - dragWidth)
            let pinZoneWidth = showsPinDropZone ? pinnedTabWidth + spacing : 0
            let allPinned = pinnedTabs
            let pinnedActive = allPinned.contains { $0.element.id == browser.activeTabID }
            let preferredActiveMinimum: CGFloat = 300
            // Pinned tabs stay visible when the window can also fit an editable address and a scroll viewport.
            let pinsFit = CGFloat(allPinned.count) * (pinnedTabWidth + spacing) + pinZoneWidth
                + preferredActiveMinimum + minimum <= stripWidth
            let pinned = compact && !pinsFit ? [] : allPinned
            let scrolling = compact && !pinsFit ? Array(browser.tabs.enumerated()) : unpinnedTabs
            let pinnedAreaWidth = CGFloat(pinned.count) * (pinnedTabWidth + spacing) + pinZoneWidth
            let activeInPins = compact && pinsFit && pinnedActive
            let activeInScroll = compact && scrolling.contains { $0.element.id == browser.activeTabID }
            let activeScrollAnchor: UnitPoint = scrolling.first?.element.id == browser.activeTabID ? .leading
                : scrolling.last?.element.id == browser.activeTabID ? .trailing : .center
            let inactiveCount = max(scrolling.count - (activeInScroll ? 1 : 0), 0)
            let scrollSpacing = spacing * CGFloat(max(scrolling.count - 1, 0))
            let scrollingPins = scrolling.filter {
                $0.element.isPinned && !(activeInScroll && $0.element.id == browser.activeTabID)
            }.count
            let regularCount = compact ? inactiveCount - scrollingPins : inactiveCount
            let activeBudget = max(0, stripWidth - pinnedAreaWidth - (activeInPins ? minimum : 0))
            let weightedWidth = activeBudget * 2.05 / (CGFloat(regularCount) + 2.05)
            let activeWidth = min(360, max(min(preferredActiveMinimum, activeBudget), weightedWidth))
            let activeInPinsExtra = activeInPins ? activeWidth - pinnedTabWidth : 0
            let availableWidth = max(compact ? 0 : minimum, stripWidth - pinnedAreaWidth - activeInPinsExtra)
            let scrollActiveWidth = activeInScroll ? min(activeWidth, availableWidth) : 0
            let unpinnedCount = scrolling.count { !$0.element.isPinned }
            let referenceWidth = stripWidth - pinnedAreaWidth - scrollSpacing
                - CGFloat(scrolling.count - unpinnedCount) * pinnedTabWidth
            let fittedWidth = (referenceWidth / CGFloat(max(unpinnedCount, 1))).rounded(.down)
            // Keep the selected pill the same width in title and address modes.
            // Wider inactive tabs use the existing horizontal overflow when they no longer fit.
            let tabWidth = compact ? min(140, max(120, fittedWidth)) * 1.4
                                   : min(maxTabWidth, max(minTabWidth, fittedWidth))
            let tabsWidth = CGFloat(regularCount) * tabWidth + CGFloat(scrollingPins) * pinnedTabWidth
                + scrollActiveWidth + scrollSpacing
            let viewportWidth = min(tabsWidth, availableWidth)
            let edgeExtension: CGFloat = compact ? 2 : 0
            let tabOrigins = compactTabOrigins(scrolling, activeWidth: scrollActiveWidth, tabWidth: tabWidth)
            let activePosition = (browser.activeTabID.flatMap { tabOrigins[$0] } ?? 0) - compactScrollOffset
            let stickyPosition = activeInScroll && tabsWidth > viewportWidth
                ? dockedTabPosition(activePosition, travel: viewportWidth - scrollActiveWidth, extension: edgeExtension)
                : activePosition
            let stickyOffset = stickyPosition - activePosition

            HStack(spacing: spacing) {
                // Pinned tabs stay in view while the others scroll.
                ForEach(pinned, id: \.element.id) { index, tab in
                    tabItem(for: tab, at: index, width: activeInPins && tab.id == browser.activeTabID
                            ? activeWidth : pinnedTabWidth)
                }
                if showsPinDropZone {
                    pinDropZone(width: pinnedTabWidth, height: BrowserChrome.tabHeight)
                }

                ScrollViewReader { scrollProxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: spacing) {
                            ForEach(scrolling, id: \.element.id) { index, tab in
                                let width = activeInScroll && tab.id == browser.activeTabID ? scrollActiveWidth
                                    : compact && tab.isPinned ? pinnedTabWidth : tabWidth
                                let isActive = activeInScroll && tab.id == browser.activeTabID
                                let sticky = isActive && stickyOffset != 0
                                let tabPosition = (tabOrigins[tab.id] ?? 0) - compactScrollOffset
                                let overlapsStickyTab = stickyOffset != 0 && !isActive && compactDrag == nil
                                    && tabPosition < stickyPosition + scrollActiveWidth
                                    && tabPosition + width + spacing > stickyPosition
                                tabItem(for: tab, at: index, width: width)
                                    .background {
                                        if sticky {
                                            Capsule().fill(Color(nsColor: .windowBackgroundColor))
                                        }
                                    }
                                    .modifier(TabOverlapClipping(
                                        overlaps: overlapsStickyTab,
                                        start: stickyPosition - tabPosition,
                                        width: scrollActiveWidth
                                    ))
                                    .offset(x: sticky ? stickyOffset : 0)
                                    .id(tab.id)
                                    .zIndex(compactDrag?.id == tab.id ? 2 : isActive ? 1 : 0)
                            }
                        }
                        .frame(width: compact ? tabsWidth : nil, height: rowHeight, alignment: .leading)
                    }
                    .scrollIndicators(.never)
                    .scrollClipDisabled(compact)
                    .onScrollGeometryChange(for: CGFloat.self) { geometry in
                        guard compact else { return 0 }
                        return geometry.contentOffset.x + geometry.contentInsets.leading
                    } action: { _, offset in
                        compactScrollOffset = offset
                    }
                    .scrollDisabled(tabsWidth <= availableWidth)
                    .task(id: compact ? browser.activeTabID : nil) {
                        guard activeInScroll, let id = browser.activeTabID else { return }
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        scrollProxy.scrollTo(id, anchor: activeScrollAnchor)
                    }
                    .onChange(of: browser.activeTabID) { _, activeTabID in
                        guard !compact, let activeTabID, browser.tab(withID: activeTabID)?.isPinned == false else { return }
                        withAnimation(.easeOut(duration: 0.2)) {
                            scrollProxy.scrollTo(activeTabID)
                        }
                    }
                    .onChange(of: isEditingAddress) { _, editing in
                        guard editing, activeInScroll, let id = browser.activeTabID else { return }
                        scrollProxy.scrollTo(id, anchor: activeScrollAnchor)
                    }
                    .onChange(of: tabsWidth) { _, _ in
                        guard activeInScroll, tabsWidth > availableWidth, let id = browser.activeTabID else { return }
                        scrollProxy.scrollTo(id, anchor: activeScrollAnchor)
                    }
                    .onChange(of: availableWidth) { _, _ in
                        guard activeInScroll, let id = browser.activeTabID else { return }
                        scrollProxy.scrollTo(id, anchor: activeScrollAnchor)
                    }
                }
                .frame(width: viewportWidth)
                .padding(.horizontal, edgeExtension)
                .clipped()
                .padding(.horizontal, -edgeExtension)

                if !compact {
                    Button { browser.addTab() } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(ChromeIconButtonStyle(size: newTabButtonSize))
                    .help("New Tab (⌘T)")
                    .accessibilityLabel("New Tab")
                }

                if !compact {
                    BrowserWindowDragArea()
                        .contextMenu { stripMenu }
                }
            }
            .coordinateSpace(name: "CompactTabRow")
            .padding(.leading, leading)
            .padding(.trailing, trailing)
            .frame(height: compact ? BrowserChrome.compactBandHeight : rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(CompactBandStyle(isCompact: compact))
            .frame(maxHeight: .infinity)
            .animation(.snappy(duration: 0.22), value: browser.tabs.map(\.id))
            .animation(.snappy(duration: 0.22), value: browser.pinnedCount)
            .animation(.snappy(duration: 0.22), value: tabWidth)
            .animation(.snappy(duration: 0.22), value: isEditingAddress)
            .animation(.easeOut(duration: 0.15), value: showsPinDropZone)
        }
        .frame(height: layout == .compact ? BrowserChrome.navigationBarHeight : BrowserChrome.tabRowHeight)
    }

    private func dockedTabPosition(_ position: CGFloat, travel: CGFloat, extension edgeExtension: CGFloat) -> CGFloat {
        guard travel > 0, edgeExtension > 0 else { return 0 }
        let positionInViewport = min(travel, max(0, position))
        let transitionWidth = min(edgeExtension, travel / 2)
        let leadingProgress = max(0, 1 - positionInViewport / transitionWidth)
        let trailingProgress = max(0, 1 - (travel - positionInViewport) / transitionWidth)
        // Reach the same docked position during overscroll and after the scroll view settles.
        return positionInViewport + edgeExtension * (trailingProgress - leadingProgress)
    }

    private func compactTabOrigins(
        _ tabs: [(offset: Int, element: BrowserTab)], activeWidth: CGFloat, tabWidth: CGFloat
    ) -> [UUID: CGFloat] {
        guard layout == .compact else { return [:] }
        var origin: CGFloat = 0
        var origins: [UUID: CGFloat] = [:]
        for (_, tab) in tabs {
            origins[tab.id] = origin
            let width = tab.id == browser.activeTabID ? activeWidth : tab.isPinned ? pinnedTabWidth : tabWidth
            origin += width + spacing
        }
        return origins
    }

    private struct TabOverlapClipping: ViewModifier {
        let overlaps: Bool
        let start: CGFloat
        let width: CGFloat

        func body(content: Content) -> some View {
            if overlaps {
                content.mask {
                    TabOverlapMask(start: start, width: width).fill(style: FillStyle(eoFill: true))
                }
            } else {
                content
            }
        }
    }

    private struct TabOverlapMask: Shape {
        let start: CGFloat
        let width: CGFloat

        func path(in rect: CGRect) -> Path {
            var path = Path(rect)
            let overlap = rect.intersection(CGRect(x: start, y: 0, width: width, height: rect.height))
            if !overlap.isNull {
                path.addRect(overlap)
            }
            return path
        }
    }

    private struct CompactBandStyle: ViewModifier {
        let isCompact: Bool

        func body(content: Content) -> some View {
            if isCompact {
                content
                    .clipShape(Capsule())
                    .background(Color.primary.opacity(0.095), in: Capsule())
            } else {
                content
            }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                BrowserWindowDragArea()
                    .contextMenu { stripMenu }
                Button { tabLayout = .horizontal } label: {
                    Image(systemName: "rectangle.topthird.inset.filled")
                }
                .buttonStyle(ChromeIconButtonStyle(size: 28))
                .help("Use Horizontal Tabs (⇧⌘S)")
                .accessibilityLabel("Use Horizontal Tabs")
                Button { browser.addTab() } label: {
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

    private func tabItem(for tab: BrowserTab, at index: Int, width: CGFloat?) -> some View {
        let isActive = browser.activeTabID == tab.id
        let isHovered = hoveredTabID == tab.id
        let showsAddress = layout == .compact && isActive && isEditingAddress
        let nextTab = browser.tabs.indices.contains(index + 1) ? browser.tabs[index + 1] : nil
        let showsSeparator = layout != .vertical && nextTab.map { next in
            !isActive && !isHovered && browser.activeTabID != next.id && hoveredTabID != next.id
        } ?? false

        return TabItem(tab: tab,
                       isActive: isActive,
                       isHovered: isHovered,
                       usesCompactLayout: layout == .compact,
                       showsAddress: showsAddress,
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
                       })
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: 1, height: 14)
                    .offset(x: (spacing + 1) / 2)
                    .opacity(showsSeparator ? 1 : 0)
            }
            .anchorPreference(key: TabFrameKey.self, value: .bounds) { [tab.id: $0] }
            .overlay(alignment: .leading) {
                if showsAddress {
                    // Keep the editor in the moving tab, with draggable space around the text field.
                    compactAddressBar
                        .frame(maxWidth: .infinity)
                        .frame(height: BrowserChrome.compactTabHeight - 8)
                        .padding(.leading, BrowserChrome.compactTabInset + BrowserChrome.compactIconSlot + 5)
                        .padding(.trailing, 6)
                }
            }
            .onHover { isHovering in
                if isHovering {
                    hoveredTabID = tab.id
                } else if hoveredTabID == tab.id {
                    hoveredTabID = nil
                }
            }
            .modifier(compactReordering(for: tab, at: index))
            .contextMenu {
                tabMenu(for: tab, at: index)
            }
    }

    private func compactReordering(for tab: BrowserTab, at index: Int) -> some ViewModifier {
        TabReorderingModifier(compact: layout == .compact, tabID: tab.id, index: index, browser: browser,
                              frames: $compactFrames, drag: _compactDrag,
                              legacyDragID: $draggedTabID) {
            hoverCardTabID = nil
            suppressedHoverCardTabID = tab.id
        }
    }

    private struct TabReorderingModifier: ViewModifier {
        let compact: Bool
        let tabID: UUID
        let index: Int
        let browser: BrowserModel
        @Binding var frames: [UUID: CGRect]
        let drag: GestureState<CompactDrag?>
        @Binding var legacyDragID: UUID?
        let hideHoverCard: () -> Void

        func body(content: Content) -> some View {
            if compact {
                content
                    .offset(x: offset)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("CompactTabRow")) } action: {
                        frames[tabID] = $0
                    }
                    .zIndex(drag.wrappedValue?.id == tabID ? 1 : 0)
                    .animation(drag.wrappedValue?.id == tabID ? nil : .snappy(duration: 0.18), value: offset)
                    .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .named("CompactTabRow"))
                        .updating(drag) { value, state, _ in
                            if state == nil { hideHoverCard() }
                            state = position(for: value.translation.width)
                        }
                        .onEnded { value in
                            guard let position = position(for: value.translation.width) else { return }
                            withAnimation(.snappy(duration: 0.18)) {
                                browser.moveTab(tabID, to: position.destination)
                            }
                        })
            } else {
                content
                    .onDrag {
                        legacyDragID = tabID
                        hideHoverCard()
                        return NSItemProvider(object: tabID.uuidString as NSString)
                    }
                    .onDrop(of: [.text], delegate: TabDropDelegate(targetTabID: tabID, browser: browser,
                                                                   draggedTabID: $legacyDragID))
            }
        }

        private var offset: CGFloat {
            guard let drag = drag.wrappedValue, let source = browser.tabs.firstIndex(where: { $0.id == drag.id }),
                  let frame = frames[drag.id] else { return 0 }
            if tabID == drag.id { return drag.displacement }
            if index > source && index <= drag.destination { return -(frame.width + 1) }
            if index < source && index >= drag.destination { return frame.width + 1 }
            return 0
        }

        private func position(for translation: CGFloat) -> CompactDrag? {
            guard browser.tabs.indices.contains(index), let frame = frames[tabID] else { return nil }
            let peers = browser.tabs.enumerated().compactMap { index, tab -> (Int, CGRect)? in
                guard tab.isPinned == browser.tabs[self.index].isPinned, let rect = frames[tab.id] else { return nil }
                return (index, rect)
            }
            guard let first = peers.first, let last = peers.last else { return nil }
            let displacement = min(last.1.maxX - frame.maxX, max(first.1.minX - frame.minX, translation))
            let leadingEdge = frame.minX + displacement
            let trailingEdge = frame.maxX + displacement
            let edgeTolerance: CGFloat = 5
            let destination = peers.reduce(index) { target, peer in
                let rightEdgeThreshold = peer.1.maxX - edgeTolerance
                if displacement > 0, peer.0 > index, trailingEdge >= rightEdgeThreshold {
                    return peer.0
                }
                let leftEdgeThreshold = peer.1.minX + edgeTolerance
                if displacement < 0, peer.0 < index, leadingEdge <= leftEdgeThreshold {
                    return min(target, peer.0)
                }
                return target
            }
            return CompactDrag(id: tabID, displacement: displacement, destination: destination)
        }
    }

    /// Shows the card after a short delay, then follows the pointer between tabs without waiting again.
    private func updateHoverCard() async {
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
        Button("New Tab") { browser.addTab(after: tab.id) }
        Divider()
        Button("Reload") { browser.reloadTab(tab.id) }
            .disabled(tab.isNewTab)
        Button("Duplicate") { browser.duplicateTab(tab.id) }
        Button(tab.isPinned ? "Unpin Tab" : "Pin Tab") { browser.setPinned(!tab.isPinned, for: tab.id) }
        Button("Copy Link") {
            guard let url = tab.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        }
        .disabled(tab.url == nil)
        Divider()
        Button("Close Tab") { browser.closeTab(tab.id) }
        Button("Close Other Tabs") { browser.closeOtherTabs(than: tab.id) }
            .disabled(!browser.canCloseOtherTabs(than: tab.id))
        Button("Close Tabs to the Right") { browser.closeTabs(after: tab.id) }
            .disabled(!browser.tabs.dropFirst(index + 1).contains { !$0.isPinned })
        Divider()
        Button("Reopen Closed Tab") { browser.reopenClosedTab() }
            .disabled(!browser.canReopenClosedTab)
    }

    @ViewBuilder
    private var stripMenu: some View {
        Button("New Tab") { browser.addTab() }
        Button("Reopen Closed Tab") { browser.reopenClosedTab() }
            .disabled(!browser.canReopenClosedTab)
    }
}

private struct TabItem: View {
    @Environment(\.colorScheme) private var colorScheme

    let tab: BrowserTab
    let isActive: Bool
    let isHovered: Bool
    let usesCompactLayout: Bool
    let showsAddress: Bool
    /// A fixed width in the tab strip, or `nil` to fill the sidebar.
    let width: CGFloat?
    let height: CGFloat
    let select: () -> Void
    let close: () -> Void

    private var isCompact: Bool { (width ?? .infinity) < 100 }
    /// Narrow tabs keep their icon visible and only swap in the close button while hovered.
    private var showsCloseButton: Bool { isHovered || (isActive && !isCompact) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: usesCompactLayout ? height / 2 : 10, style: .continuous)

        tabSurface(in: shape)
            .contentShape(usesCompactLayout ? AnyShape(Rectangle()) : AnyShape(shape))
            .onTapGesture(perform: select)
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func tabSurface(in shape: RoundedRectangle) -> some View {
        let label = content
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil)

        if usesCompactLayout && isActive {
            let rim = shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                .allowsHitTesting(false)
            let highlight = LinearGradient(
                colors: [.white.opacity(colorScheme == .dark ? 0.15 : 0.72),
                         .white.opacity(colorScheme == .dark ? 0.03 : 0.35)],
                startPoint: .top, endPoint: .bottom
            )
            label
                .background(highlight, in: shape)
                .glassEffect(.regular.tint(Color(nsColor: .controlBackgroundColor).opacity(0.45)),
                             in: shape)
                .overlay { rim }
        } else {
            label
                .background {
                    shape.fill(isActive ? Color.primary.opacity(0.11) :
                               isHovered ? Color.primary.opacity(0.055) : Color.clear)
                        .shadow(color: .black.opacity(isActive ? 0.08 : 0), radius: 1, y: 0.5)
                }
                .overlay {
                    shape.strokeBorder(Color.primary.opacity(isActive ? 0.07 : 0), lineWidth: 1)
                }
        }
    }

    /// A pinned tab shows only its icon, which it keeps while suspended, and closes with ⌘W.
    @ViewBuilder
    private var content: some View {
        if usesCompactLayout {
            HStack(spacing: BrowserChrome.compactIconSpacing) {
                Group {
                    if isHovered {
                        closeButton
                    } else {
                        TabIcon(tab: tab, isActive: isActive)
                            .opacity(tab.isSuspended ? 0.5 : 1)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: BrowserChrome.compactIconSlot, height: BrowserChrome.compactIconSlot)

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
                Image(systemName: "globe")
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

    static let width: CGFloat = 280

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            if !isActive, !tab.isNewTab, let thumbnail = tab.thumbnail {
                thumbnail
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: Self.width, height: 156, alignment: .top)
                    .clipped()
                Divider()
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(tab.title)
                    .font(.system(size: 13, weight: .semibold))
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
        .frame(width: Self.width, alignment: .leading)
        .background(.regularMaterial, in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 1) }
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
    }

    private var subtitle: String {
        if tab.isNewTab { return "Start page" }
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
            .background(isCircular ? Color.clear : configuration.isPressed ? Color.primary.opacity(0.14) :
                        isHovered ? Color.primary.opacity(0.09) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .onHover { isHovered = $0 }
    }
}
