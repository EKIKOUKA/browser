import AppKit
import SwiftUI

/// Every page visited, grouped by day, shown from History ▸ Show All History.
struct HistoryView: View {
    let history: HistoryStore
    let open: (URL, _ inNewTab: Bool) -> Void
    @State private var query = ""
    @State private var clearRange: HistoryClearRange?
    @State private var days: [HistoryDay] = []

    @State private var toggledDays = Set<Date>()
    @State private var loaded = false
    @State private var selection = Set<HistoryEntry.ID>()
    private struct Filter: Equatable {
        let revision: Int
        let query: String
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if history.storageError {
                Text("History storage is unavailable. Some visits may be missing.")
            }
            if !loaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if days.isEmpty {
                ContentUnavailableView(query.isEmpty ? "No History" : "No Results",
                                       systemImage: "clock")
            } else {
                GeometryReader { geometry in
                    let width = max(0, geometry.size.width / 2 - 20)
                    VStack(spacing: 0) {
                        HStack(spacing: 10) {
                            Text("Website").frame(width: width, alignment: .leading)
                            Text("Address")
                            Spacer()
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        Divider()
                        List(selection: $selection) {
                            ForEach(days) { day in
                                let expanded = (day.date == days.first?.date || !query.isEmpty) != toggledDays.contains(day.date)
                                Button {
                                    if expanded { selection.subtract(day.entries.map(\.id)) }
                                    toggledDays.formSymmetricDifference([day.date])
                                } label: {
                                    HStack(spacing: 10) {
                                        HStack {
                                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                                .frame(width: 12)
                                            Label(Self.title(for: day.date), systemImage: "clock")
                                        }
                                        .frame(width: width, alignment: .leading)
                                        Text("\(day.entries.count) items")
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                if expanded {
                                    ForEach(day.entries) { entry in
                                        HistoryRow(entry: entry, titleWidth: width)
                                            .tag(entry.id)
                                    }
                                }
                            }
                        }
                        .listStyle(.inset)
                        .onDeleteCommand { delete(selection) }
                        .contextMenu(forSelectionType: HistoryEntry.ID.self) { ids in
                            if !ids.isEmpty {
                                Button("Open") { openEntries(ids, inNewTab: false) }
                                    .disabled(ids.count != 1)
                                Button(ids.count == 1 ? "Open in New Tab" : "Open in New Tabs") {
                                    openEntries(ids, inNewTab: true)
                                }
                                Divider()
                                Button(ids.count == 1 ? "Copy Address" : "Copy Addresses") {
                                    let addresses = entries(for: ids).map(\.url.absoluteString)
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(addresses.joined(separator: "\n"), forType: .string)
                                }
                                Divider()
                                Button("Delete", role: .destructive) { delete(ids) }
                            }
                        } primaryAction: { ids in
                            if ids.count == 1 { openEntries(ids, inNewTab: false) }
                        }
                    }
                }
            }
        }
        .onChange(of: query) {
            selection.removeAll()
            toggledDays.removeAll()
        }
        .task(id: Filter(revision: history.revision, query: query)) {
            await history.waitUntilLoaded()
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            let result = await Self.group(history.visits, matching: query)
            guard !Task.isCancelled else { return }
            if !selection.isEmpty {
                let visibleIDs = result.lazy.filter {
                    ($0.date == result.first?.date || !query.isEmpty) != toggledDays.contains($0.date)
                }.flatMap { $0.entries }.map(\.id)
                selection.formIntersection(visibleIDs)
            }
            days = result
            loaded = true
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .confirmationDialog(clearRange.map(Self.clearTitle) ?? "", isPresented: Binding(
            get: { clearRange != nil },
            set: { if !$0 { clearRange = nil } }
        ), presenting: clearRange) { range in
            Button("Clear History", role: .destructive) { history.clear(range) }
        } message: { _ in
            Text("This can’t be undone.")
        }
    }

    private func entries(for ids: Set<HistoryEntry.ID>) -> [HistoryEntry] {
        days.lazy.flatMap { $0.entries }.filter { ids.contains($0.id) }
    }

    private func delete(_ ids: Set<HistoryEntry.ID>) {
        guard !ids.isEmpty else { return }
        history.removeEntries(entries(for: ids))
        selection.subtract(ids)
    }

    private func openEntries(_ ids: Set<HistoryEntry.ID>, inNewTab: Bool) {
        for entry in entries(for: ids) { open(entry.url, inNewTab) }
    }

    @concurrent
    nonisolated private static func group(_ visits: [HistoryVisit], matching query: String) async -> [HistoryDay] {
        HistoryStore.group(visits, matching: query, calendar: .current)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("History")
                .font(.system(size: 15, weight: .semibold))

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Search History", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Menu("Clear History") {
                ForEach(HistoryClearRange.allCases) { range in
                    Button(range.title) { clearRange = range }
                }
            }
            .fixedSize()
            .disabled(history.visits.isEmpty)

        }
        .padding(12)
    }

    private static func title(for day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return String(localized: "Today") }
        if calendar.isDateInYesterday(day) { return String(localized: "Yesterday") }
        return day.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
    }

    private static func clearTitle(_ range: HistoryClearRange) -> String {
        switch range {
        case .lastHour: String(localized: "Clear history from the last hour?")
        case .today: String(localized: "Clear today’s history?")
        case .todayAndYesterday: String(localized: "Clear history from today and yesterday?")
        case .all: String(localized: "Clear all history?")
        }
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry
    let titleWidth: CGFloat

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                SiteIcon(url: entry.url, size: 16)
                Text(entry.displayTitle).lineLimit(1)
            }
            .padding(.leading, 20)
            .frame(width: titleWidth, alignment: .leading)
            Text(entry.url.absoluteString)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(entry.url.absoluteString)
            Text(entry.date, format: .dateTime.hour().minute())
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: true, vertical: false)
        }
        .font(.system(size: 13))
        .frame(height: 24)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
