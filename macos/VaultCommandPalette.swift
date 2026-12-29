import SwiftUI

/// One searchable, non-sensitive action in `VaultCommandPaletteOverlay`.
public struct VaultPaletteItem: Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let category: String
    public let systemImage: String
    public let shortcut: String
    public let keywords: [String]
    public let action: @MainActor () -> Void

    public init(
        id: String,
        title: String,
        subtitle: String = "",
        category: String = "Actions",
        systemImage: String = "lock.shield",
        shortcut: String = "",
        keywords: [String] = [],
        action: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.category = category
        self.systemImage = systemImage
        self.shortcut = shortcut
        self.keywords = keywords
        self.action = action
    }

    public func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        let hay = ([title, subtitle, category, shortcut] + keywords).joined(separator: " ").lowercased()
        return q.split(separator: " ").allSatisfy { hay.contains($0) }
    }
}

/// Compact keycap badge shared across the palette and trigger button.
public struct VaultKeyHint: View {
    public let label: String
    public init(_ label: String) { self.label = label }

    public var body: some View {
        Text(label)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .tracking(0.4)
            .padding(.horizontal, 6)
            .frame(height: 19)
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(.primary.opacity(0.14), lineWidth: 0.75))
            .fixedSize()
    }
}

/// Subtle header trigger button for opening the floating `⌘K` command palette.
public struct VaultPaletteTriggerButton: View {
    public let accent: Color
    public let compact: Bool
    public let action: () -> Void
    @State private var hover = false

    public init(accent: Color = .accentColor, compact: Bool = false, action: @escaping () -> Void) {
        self.accent = accent
        self.compact = compact
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium))
                if !compact {
                    Text("Command").font(.system(size: 12, weight: .medium))
                }
                VaultKeyHint("⌘K")
            }
            .foregroundStyle(hover ? accent : .primary.opacity(0.86))
            .padding(.horizontal, compact ? 6 : 10)
            .frame(height: compact ? 24 : 28)
            .background(accent.opacity(hover ? 0.14 : 0.05), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(hover ? accent.opacity(0.44) : .primary.opacity(0.14), lineWidth: 0.75))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Open command palette  ⌘K")
        .accessibilityLabel("Open command palette")
    }
}

/// Floating material `⌘K` command palette over non-sensitive workspace actions.
public struct VaultCommandPaletteOverlay: View {
    @Binding public var isPresented: Bool
    public let items: [VaultPaletteItem]
    public var accent: Color
    public var placeholder: String

    @State private var query = ""
    @State private var cursorID: String?
    @FocusState private var fieldFocused: Bool

    public init(
        isPresented: Binding<Bool>,
        items: [VaultPaletteItem],
        accent: Color = .accentColor,
        placeholder: String = "Jump to action or shortcut…"
    ) {
        self._isPresented = isPresented
        self.items = items
        self.accent = accent
        self.placeholder = placeholder
    }

    private var filtered: [VaultPaletteItem] {
        items.filter { $0.matches(query) }
    }

    private func selectedIndex(in rows: [VaultPaletteItem]) -> Int {
        guard let cursorID, let idx = rows.firstIndex(where: { $0.id == cursorID }) else { return 0 }
        return idx
    }

    private func step(_ delta: Int) {
        let rows = filtered
        guard !rows.isEmpty else { return }
        let idx = (selectedIndex(in: rows) + delta + rows.count) % rows.count
        cursorID = rows[idx].id
    }

    private func runSelected() {
        let rows = filtered
        guard !rows.isEmpty else { return }
        let target = rows[selectedIndex(in: rows)]
        isPresented = false
        query = ""
        cursorID = nil
        target.action()
    }

    public var body: some View {
        let rows = filtered
        let selIdx = selectedIndex(in: rows)
        let selectedID = rows.isEmpty ? nil : rows[selIdx].id
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                Color.black.opacity(0.42)
                    .contentShape(Rectangle())
                    .onTapGesture { isPresented = false }
                    .accessibilityHidden(true)

                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(accent)
                        TextField(placeholder, text: $query)
                            .textFieldStyle(.plain)
                            .font(.system(size: 15))
                            .focused($fieldFocused)
                            .onSubmit { runSelected() }
                            .onKeyPress(.downArrow) { step(1); return .handled }
                            .onKeyPress(.upArrow) { step(-1); return .handled }
                            .onKeyPress(.escape) { isPresented = false; return .handled }
                        Button { isPresented = false } label: { VaultKeyHint("esc") }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Close command palette")
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 54)

                    Divider()

                    if rows.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "magnifyingglass").font(.title3).foregroundStyle(.secondary)
                            Text("No matching commands").font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 132)
                    } else {
                        ScrollViewReader { sr in
                            ScrollView {
                                LazyVStack(spacing: 2) {
                                    ForEach(rows) { item in
                                        let active = item.id == selectedID
                                        Button {
                                            isPresented = false
                                            query = ""
                                            cursorID = nil
                                            item.action()
                                        } label: {
                                            HStack(spacing: 10) {
                                                Image(systemName: item.systemImage)
                                                    .font(.system(size: 13, weight: .medium))
                                                    .foregroundStyle(active ? accent : .secondary)
                                                    .frame(width: 22)
                                                VStack(alignment: .leading, spacing: 1) {
                                                    Text(item.title).font(.system(size: 13, weight: .medium))
                                                    if !item.subtitle.isEmpty {
                                                        Text(item.subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                                                    }
                                                }
                                                Spacer()
                                                if !item.shortcut.isEmpty { VaultKeyHint(item.shortcut) }
                                            }
                                            .padding(.horizontal, 10)
                                            .frame(height: 44)
                                            .background(active ? accent.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .id(item.id)
                                        .onHover { inside in if inside { cursorID = item.id } }
                                    }
                                }
                                .padding(8)
                            }
                            .frame(maxHeight: min(360, max(140, proxy.size.height - 220)))
                            .onChange(of: selectedID) { _, id in if let id { sr.scrollTo(id) } }
                            .onChange(of: query) { _, _ in cursorID = rows.first?.id }
                        }
                    }

                    Divider()
                    HStack(spacing: 10) {
                        Text("↑↓ Navigate").fontWeight(.medium)
                        Text("↩ Run").fontWeight(.medium)
                        Spacer()
                        Text("\(rows.count) item\(rows.count == 1 ? "" : "s")").monospacedDigit()
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .frame(height: 34)
                }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(accent.opacity(0.32), lineWidth: 1))
                .shadow(color: .black.opacity(0.38), radius: 26, y: 14)
                .frame(width: min(560, max(300, proxy.size.width - 48)))
                .padding(.top, min(96, max(24, proxy.size.height * 0.14)))
            }
        }
        .onAppear { fieldFocused = true }
        .onExitCommand { isPresented = false }
    }
}
