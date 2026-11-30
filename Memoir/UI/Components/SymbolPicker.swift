import SwiftUI

/// Picks any SF Symbol: a short list of suggestions up front, and every symbol on the system behind
/// a search field and the SF Symbols app's categories.
struct SymbolPicker: View {
    @Binding var selection: String
    let suggestions: [String]
    let color: ProjectColor

    @State private var query = ""
    @State private var category = SymbolPicker.suggested.id

    private static let suggested = SymbolCatalog.Category(id: "suggested", title: "Suggested", icon: "star")
    private static let columnCount = 8
    private static let cellSize: CGFloat = 28
    private static let spacing: CGFloat = 6

    private let catalog = SymbolCatalog.shared
    private let columns = Array(repeating: GridItem(.flexible(), spacing: SymbolPicker.spacing), count: SymbolPicker.columnCount)

    var body: some View {
        let results = self.results
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                searchField
                if !catalog.symbols.isEmpty {
                    categoryMenu
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: columns, spacing: Self.spacing) {
                        ForEach(results, id: \.self) { candidate in
                            SymbolCell(symbol: candidate, color: color, isSelected: candidate == selection) {
                                selection = candidate
                            }
                        }
                    }
                }
                .frame(height: gridHeight(for: results.count))
                .overlay {
                    if results.isEmpty { ContentUnavailableView.search(text: query) }
                }
                .onAppear {
                    // A project whose symbol was found by searching opens on All, so the
                    // grid shows the symbol it has rather than suggestions without it.
                    if !suggestions.contains(selection), catalog.symbols.contains(selection) {
                        category = SymbolCatalog.all.id
                    }
                    // A frame later, once the grid knows which category it shows.
                    DispatchQueue.main.async { proxy.scrollTo(selection, anchor: .center) }
                }
                .onChange(of: category) { scrollToTop(proxy) }
                .onChange(of: query) { scrollToTop(proxy) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Symbol")
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search Symbols", text: $query)
                .textFieldStyle(.plain)
                .lineLimit(1)
                // Return after typing a search means "this one", as in the project picker.
                .onSubmit {
                    if !query.isEmpty, let first = results.first { selection = first }
                }
            if !query.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 6, style: .continuous))
        // Without the system list there is nothing beyond the suggestions to search.
        .disabled(catalog.symbols.isEmpty)
    }

    private var categories: [SymbolCatalog.Category] {
        [Self.suggested, SymbolCatalog.all] + catalog.categories
    }

    private var results: [String] {
        if category == Self.suggested.id {
            // Searching only the suggestions would find next to nothing, so a query looks everywhere.
            return query.isEmpty ? suggestions : catalog.search(query, in: SymbolCatalog.all.id, includingFills: true)
        }
        return catalog.search(query, in: category, includingFills: true)
    }

    private var categoryMenu: some View {
        let current = categories.first { $0.id == category } ?? Self.suggested
        return Menu {
            Picker("Category", selection: $category) {
                ForEach(categories) { category in
                    Label(category.title, systemImage: category.icon).tag(category.id)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label(current.title, systemImage: current.icon)
                .labelStyle(.iconOnly)
        }
        .menuStyle(.button)
        .fixedSize()
        .help("Symbol Category: \(current.title)")
        .accessibilityLabel("Symbol Category")
        .accessibilityValue(current.title)
    }

    /// Fits the rows there are, up to a little over five, so the suggestions leave no empty
    /// space and a long list shows that it scrolls. An empty result keeps room for its message.
    private func gridHeight(for count: Int) -> CGFloat {
        let rows = (count + Self.columnCount - 1) / Self.columnCount
        let content = CGFloat(rows) * Self.cellSize + CGFloat(max(rows - 1, 0)) * Self.spacing
        return min(max(content, 100), 190)
    }

    private func scrollToTop(_ proxy: ScrollViewProxy) {
        if let first = results.first { proxy.scrollTo(first, anchor: .top) }
    }
}

private struct SymbolCell: View {
    let symbol: String
    let color: ProjectColor
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .frame(width: 28, height: 28)
                .foregroundStyle(isSelected ? AnyShapeStyle(color.isPale ? .black : .white) : AnyShapeStyle(.secondary))
                .background {
                    if isSelected {
                        Circle().fill(color.color)
                    } else if isHovered {
                        Circle().fill(.quaternary)
                    }
                }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(symbol)
        // The symbol names are close enough to plain English for VoiceOver.
        .accessibilityLabel(symbol.replacingOccurrences(of: ".", with: " "))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

#if DEBUG
#Preview("Suggestions") {
    @Previewable @State var selection = "folder"
    SymbolPicker(selection: $selection, suggestions: ProjectSymbols.suggested, color: .teal)
        .frame(width: 330)
        .padding()
}

#Preview("Beyond the suggestions") {
    @Previewable @State var selection = "tortoise"
    SymbolPicker(selection: $selection, suggestions: ProjectSymbols.suggested, color: .custom(red: 200, green: 90, blue: 40))
        .frame(width: 330)
        .padding()
}
#endif
