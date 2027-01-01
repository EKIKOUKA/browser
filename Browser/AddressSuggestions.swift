import Foundation
import SwiftUI

struct AddressSuggestion: Identifiable, Hashable {
    let url: URL
    let title: String
    let isBookmarked: Bool

    enum Kind: Hashable {
        case best, tab(UUID), search(SearchEngine), page
    }

    var kind: Kind = .page
    var id: Self { self }

    var preview: String {
        if case .search = kind { return title }
        let address = url.absoluteString
        if address.hasPrefix("https://") {
            return String(address.dropFirst(8))
        }
        return address
    }

    @ViewBuilder
    @MainActor
    var addressIcon: some View {
        if case .search = kind {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
        } else {
            SiteIcon(url: url, size: 14)
                .id(url)
        }
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        return url.host().map(Bookmark.trimmedHost) ?? url.absoluteString
    }
}

/// Pages from history and bookmarks that match what's typed in the address bar.
enum AddressSuggestions {
    static let limit = 6

    /// How well a page matches, best first: its address starts with the text, a word in its title does,
    /// or the address or title contains every word typed.
    private enum Match: Int, Comparable {
        case contains = 1
        case titleWord
        case addressPrefix

        static func < (lhs: Match, rhs: Match) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private struct Candidate {
        let url: URL
        var title: String
        var visitCount = 0
        var lastVisit = Date.distantPast
        var isBookmarked = false
    }

    /// Ranks matching pages by how well they match, then by how often and how recently they were visited.
    /// A bookmark counts like a few visits.
    static func rank(_ query: String, pages: [HistoryPage], bookmarks: [Bookmark], now: Date = .now,
                     limit: Int = limit) -> [AddressSuggestion] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }

        var candidates: [URL: Candidate] = [:]
        for page in pages where ["http", "https"].contains(page.url.scheme?.lowercased() ?? "") {
            candidates[page.url] = Candidate(url: page.url, title: page.title, visitCount: page.visitCount,
                                             lastVisit: page.lastVisit)
        }
        for bookmark in bookmarks {
            var candidate = candidates[bookmark.url] ?? Candidate(url: bookmark.url, title: bookmark.title)
            candidate.isBookmarked = true
            if !bookmark.title.isEmpty { candidate.title = bookmark.title }
            candidates[bookmark.url] = candidate
        }

        let ranked = candidates.values.compactMap { candidate -> (Candidate, Match, Double, Int)? in
            let address = strippedAddress(candidate.url)
            guard let match = match(query, address: address, url: candidate.url, title: candidate.title)
            else { return nil }
            let weight = frecency(visitCount: candidate.visitCount, lastVisit: candidate.lastVisit, now: now)
                + (candidate.isBookmarked ? 2 : 0)
            return (candidate, match, weight, address.count)
        }
        .sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.2 != b.2 { return a.2 > b.2 }
            if a.3 != b.3 { return a.3 < b.3 }
            return a.0.url.absoluteString < b.0.url.absoluteString
        }

        return ranked.prefix(limit).map {
            AddressSuggestion(url: $0.0.url, title: $0.0.title, isBookmarked: $0.0.isBookmarked)
        }
    }

    private static func match(_ query: String, address: String, url: URL, title: String) -> Match? {
        let title = title.lowercased()
        if address.hasPrefix(query) || url.absoluteString.lowercased().hasPrefix(query) { return .addressPrefix }
        if title.hasPrefix(query)
            || title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(query) }) {
            return .titleWord
        }
        let text = "\(address) \(title)"
        let words = query.split(whereSeparator: \.isWhitespace)
        return words.allSatisfy { text.contains($0) } ? .contains : nil
    }

    @MainActor
    static func results(_ text: String, pages: [HistoryPage], bookmarks: [Bookmark],
                        browser: BrowserModel, engine: SearchEngine) -> [AddressSuggestion] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        var results: [AddressSuggestion] = []
        var local = rank(text, pages: pages, bookmarks: bookmarks, limit: 8)
        for tab in browser.tabs where tab.id != browser.activeTabID {
            guard let url = tab.url, ["https", "http"].contains(url.scheme),
                  match(query, address: strippedAddress(url), url: url, title: tab.title) != nil else { continue }
            results.append(AddressSuggestion(url: url, title: tab.title, isBookmarked: false, kind: .tab(tab.id)))
            local.removeAll { $0.url == url }
            if results.count == 4 { break }
        }
        if !local.isEmpty {
            var best = local.removeFirst()
            best.kind = .best
            results.insert(best, at: 0)
        }
        if let search = engine.searchURL(for: text) {
            results.append(AddressSuggestion(url: search, title: text, isBookmarked: false, kind: .search(engine)))
        }
        return results + local
    }

    /// Visits count for less as they age.
    static func frecency(visitCount: Int, lastVisit: Date, now: Date) -> Double {
        let days = now.timeIntervalSince(lastVisit) / (24 * 60 * 60)
        let recency = switch days {
        case ..<1: 1.0
        case ..<7: 0.7
        case ..<30: 0.4
        case ..<90: 0.2
        default: 0.1
        }
        return Double(visitCount) * recency
    }

    /// The address without its scheme, `www.`, or a trailing slash, as it's typed: "github.com/athasdev".
    static func strippedAddress(_ url: URL) -> String {
        var address = url.absoluteString.lowercased()
        for prefix in ["https://", "http://"] where address.hasPrefix(prefix) {
            address.removeFirst(prefix.count)
        }
        if address.hasPrefix("www.") { address.removeFirst(4) }
        if address.hasSuffix("/") { address.removeLast() }
        return address
    }

    /// The text to complete the address bar to, keeping what was typed: the top suggestion's site while the text
    /// has no path, otherwise its full address. `nil` when the suggestion doesn't start with the text.
    static func inlineCompletion(of text: String, with suggestion: AddressSuggestion?) -> String? {
        guard let suggestion, !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        let address = strippedAddress(suggestion.url)
        let site = String(address.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
        let typed = text.lowercased()
        let target = typed.contains("/") ? address : site
        let candidates = typed.hasPrefix("www.") ? ["www." + target] : [target]
        guard let completion = candidates.first(where: { $0.hasPrefix(typed) }),
              completion.count > text.count else { return nil }
        return text + completion.dropFirst(text.count)
    }
}

extension SearchEngine {
    func suggestionURL(for text: String) -> URL? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2, query.count <= 128,
              !query.contains(where: { "/:@?#\\".contains($0) }),
              BrowserAddress.url(for: query, searchEngine: self) == searchURL(for: query) else { return nil }

        let endpoint = switch self {
            case .google: "https://suggestqueries.google.com/complete/search?client=firefox"
            case .yahooJapan: "https://search.yahooapis.jp/AssistSearchService/V2/webassistSearch?output=fxjson&fr=crmas&appid=oQsoxcyxg66enp0TYoirkKoryq6rF8bK76mW0KYxZ0v0WPLtn.Lix6wy8F_LwGWHUII-"
            case .bing: "https://api.bing.com/qsonhs.aspx?type=cb"
            case .duckDuckGo: "https://ac.duckduckgo.com/ac/?type=list"
            case .ecosia: "https://ac.ecosia.org/autocomplete?type=list"
        }

        guard var parts = URLComponents(string: endpoint) else { return nil }
        parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: self == .yahooJapan ? "p" : "q", value: query)]
        let encoded = parts.percentEncodedQuery?.replacing("+", with: "%2B")
        parts.percentEncodedQuery = encoded
        return parts.url
    }

    private static let suggestionSession = URLSession(configuration: .ephemeral)

    func suggestions(from url: URL, excluding text: String) async throws -> [AddressSuggestion] {
        let (data, response) = try await Self.suggestionSession.data(for: URLRequest(url: url, timeoutInterval: 4))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        let json = try JSONSerialization.jsonObject(with: data)
        let terms: [String]
        if self == .bing {
            guard let root = json as? [String: Any], let box = root["AS"] as? [String: Any],
                  let groups = box["Results"] as? [[String: Any]] else { return [] }
            terms = groups.flatMap { group in
                let entries = group["Suggests"] as? [[String: Any]] ?? []
                return entries.compactMap { $0["Txt"] as? String }
            }
        } else {
            guard let items = json as? [Any], items.count > 1, let values = items[1] as? [String] else { return [] }
            terms = values
        }
        var seen = Set([text.lowercased()])
        var suggestions: [AddressSuggestion] = []
        for term in terms {
            guard !term.isEmpty, seen.insert(term.lowercased()).inserted,
                  let target = searchURL(for: term) else { continue }
            suggestions.append(AddressSuggestion(url: target, title: term, isBookmarked: false, kind: .search(self)))
            if suggestions.count == 5 { break }
        }
        return suggestions
    }
}

struct AddressSuggestionList: View {
    let suggestions: [AddressSuggestion]
    let selectedIndex: Int?
    let availableHeight: CGFloat
    let preview: (Int?) -> Void
    let choose: (AddressSuggestion) -> Void

    private func heading(at index: Int) -> String? {
        let previous = index > 0 ? suggestions[index - 1].kind : nil
        switch suggestions[index].kind {
        case .best: return nil
        case .tab:
            if case .tab = previous { return nil }
            return String(localized: "Switch to Tab")
        case .search(let engine):
            if case .search = previous { return nil }
            return String(localized: "\(engine.title) Suggestions")
        case .page:
            return previous == .page ? nil : String(localized: "Bookmarks and History")
        }
    }

    var body: some View {
        let height = suggestions.indices.reduce(CGFloat(16)) { total, index in
            total + 41 + (heading(at: index) == nil ? 0 : 28)
        }
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, suggestion in
                        if let heading = heading(at: index) {
                            Text(heading)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                        }
                        row(suggestion, selected: selectedIndex == index)
                            .id(suggestion.id)
                            .onContinuousHover { phase in
                                if case .active = phase, selectedIndex != index { preview(index) }
                            }
                    }
                }
                .padding(8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: selectedIndex) { _, index in
                if let index, suggestions.indices.contains(index) {
                    proxy.scrollTo(suggestions[index].id)
                }
            }
        }
        .frame(height: min(height, availableHeight))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 21))
        .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
        .onHover { if !$0 { preview(nil) } }
    }

    private func row(_ suggestion: AddressSuggestion, selected: Bool) -> some View {
        HStack(spacing: 10) {
            if case .search = suggestion.kind {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 28, height: 28)
                    .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                Text(suggestion.title)
            } else {
                SiteIcon(url: suggestion.url, size: 24)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(suggestion.displayTitle)
                    Text(suggestion.url.host().map(Bookmark.trimmedHost) ?? suggestion.preview)
                        .font(.caption)
                        .foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
                }
            }
            Spacer(minLength: 0)
            if suggestion.isBookmarked { Image(systemName: "star.fill").font(.caption) }
        }
        .lineLimit(1)
        .font(.system(size: 13))
        .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 8)
        .frame(height: 41)
        .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { _ in choose(suggestion) })
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { choose(suggestion) }
    }
}
