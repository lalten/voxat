import AppKit
import SwiftUI

/// The + popover: search every installed effect, ↑/↓ to move, Return to add, Esc to close.
struct EffectPicker: View {
    @EnvironmentObject var model: AppModel
    let profileID: UUID
    let position: Int
    /// When set, the chosen effect replaces this one instead of being inserted.
    var replacing: UUID? = nil
    let dismiss: () -> Void
    @StateObject private var search = PickerState()

    private var results: [EffectInfo] {
        let q = search.query.trimmingCharacters(in: .whitespaces).lowercased()
        let all = model.availableEffects   // already sorted: Voxat first, Apple last
        guard !q.isEmpty else { return all }
        let words = q.split(separator: " ")
        return all.filter { e in
            let hay = "\(e.name) \(e.manufacturer)".lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
    }

    var body: some View {
        let items = results
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                SearchField(text: $search.query, placeholder: "Search effects",
                            onMove: { search.move($0, count: items.count) },
                            onSubmit: { add(items) },
                            onCancel: dismiss)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "waveform.slash").font(.title2).foregroundStyle(.tertiary)
                    Text("No effects match “\(search.query)”").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { i, e in
                                if i == 0 || items[i - 1].manufacturer != e.manufacturer {
                                    Text(e.manufacturer).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                        .padding(.horizontal, 10).padding(.top, i == 0 ? 4 : 10).padding(.bottom, 2)
                                }
                                row(e, selected: i == search.selected)
                                    .id(i)
                                    .onTapGesture { pick(e) }
                                    .onHover { if $0 { search.selected = i } }
                            }
                        }
                        .padding(6)
                    }
                    .onChange(of: search.scrollTarget) { _, i in if let i { proxy.scrollTo(i) } }   // keyboard only
                }
            }
        }
        .frame(width: 320, height: 380)
        .onChange(of: search.query) { _, _ in search.selected = 0 }
    }

    private func add(_ items: [EffectInfo]) {
        guard items.indices.contains(search.selected) else { return }
        pick(items[search.selected])
    }

    private func pick(_ e: EffectInfo) {
        if let replacing { model.replaceEffect(replacing, in: profileID, with: e) } else { model.addEffect(e, to: profileID, at: position) }
        dismiss()
    }

    private func row(_ e: EffectInfo, selected: Bool) -> some View {
        let builtIn = e.manufacturer == NoiseRemoval.maker
        return HStack(spacing: 10) {
            SettingsIcon(symbol: BuiltIn.symbol(name: e.name, maker: e.manufacturer),
                         color: builtIn ? mint : .teal, size: 12)
            Text(e.name).lineLimit(1)
            Spacer(minLength: 4)
            if builtIn {
                Text("Built in").font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(mint.opacity(0.2)))
                    .foregroundStyle(selected ? .white : mint)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .foregroundStyle(selected ? Color.white : Color.primary)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(selected ? Color.accentColor : .clear))
        .contentShape(Rectangle())
    }
}

final class PickerState: ObservableObject {
    @Published var query = ""
    @Published var selected = 0
    @Published var scrollTarget: Int?

    func move(_ delta: Int, count: Int) {
        guard count > 0 else { return }
        selected = max(0, min(count - 1, selected + delta))
        scrollTarget = selected
    }
}

/// NSTextField that takes focus when shown and forwards ↑/↓/Return/Esc.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let onMove: (Int) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let f = NSTextField()
        f.placeholderString = placeholder
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.font = .systemFont(ofSize: NSFont.systemFontSize + 1)
        f.delegate = context.coordinator
        DispatchQueue.main.async { f.window?.makeFirstResponder(f) }
        return f
    }

    func updateNSView(_ f: NSTextField, context: Context) {
        context.coordinator.parent = self
        if f.stringValue != text { f.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchField
        init(_ parent: SearchField) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            if let f = note.object as? NSTextField { parent.text = f.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
            switch sel {
            case #selector(NSResponder.moveUp(_:)): parent.onMove(-1); return true
            case #selector(NSResponder.moveDown(_:)): parent.onMove(1); return true
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit(); return true
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel(); return true
            default: return false
            }
        }
    }
}
