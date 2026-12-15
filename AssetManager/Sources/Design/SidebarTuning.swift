import AppKit
import SwiftUI

/// Live-tunable sidebar text sizes and spacing (owner's tuning tool, v0.5.293).
/// Defaults are the shipped look. The owner drags sliders in the Tune Sidebar panel (View menu, ⌥⌘T),
/// then sends the copied values so they can be baked in as the new defaults.
@Observable
@MainActor
final class SidebarTuning {
    static let shared = SidebarTuning()

    struct Knob: Identifiable {
        let id: String
        let label: String
        let range: ClosedRange<Double>
        let step: Double
        let defaultValue: Double
    }

    static let knobs: [Knob] = [
        Knob(id: "textSize", label: "Item text size", range: 10...16, step: 0.5, defaultValue: 12.5),
        Knob(id: "iconSize", label: "Item icon size", range: 10...16, step: 0.5, defaultValue: 12.5),
        Knob(id: "countSize", label: "Count size", range: 8...14, step: 0.5, defaultValue: 10.5),
        Knob(id: "rowHeight", label: "Row height", range: 20...36, step: 1, defaultValue: 26),
        Knob(id: "rowGap", label: "Gap between rows", range: 0...8, step: 1, defaultValue: 1),
        Knob(id: "iconTextGap", label: "Icon to text gap", range: 2...14, step: 1, defaultValue: 7),
        // Measured v0.5.294: row icons sat 0.25–0.75pt below the text's middle and look lower still
        // (bottom-heavy shapes). Raising them 1pt puts them optically level; the owner fine-tunes here.
        Knob(id: "iconRaise", label: "Raise row icons", range: -2...3, step: 0.5, defaultValue: 1),
        Knob(id: "indentStep", label: "Indent per level", range: 6...24, step: 1, defaultValue: 12),
        Knob(id: "titleSize", label: "Section title size", range: 9...16, step: 0.5, defaultValue: 12.5),
        Knob(id: "titleIconRaise", label: "Raise section title icons", range: -2...3, step: 0.5, defaultValue: 0),
        Knob(id: "titleTracking", label: "Section title letter spacing", range: 0...2, step: 0.1, defaultValue: 0.9),
        Knob(id: "titleGap", label: "Title to first row", range: 0...16, step: 1, defaultValue: 6),
        Knob(id: "sectionGap", label: "Gap between sections", range: 8...40, step: 1, defaultValue: 18),
    ]

    private static let defaultsKey = "SidebarTuning.values"
    private(set) var values: [String: Double]

    private init() {
        let saved = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: Double] ?? [:]
        var v: [String: Double] = [:]
        for k in Self.knobs { v[k.id] = saved[k.id] ?? k.defaultValue }
        values = v
    }

    func value(_ id: String) -> Double {
        values[id] ?? Self.knobs.first { $0.id == id }?.defaultValue ?? 0
    }

    func set(_ id: String, _ newValue: Double) {
        values[id] = newValue
        UserDefaults.standard.set(values, forKey: Self.defaultsKey)
    }

    func reset() {
        for k in Self.knobs { values[k.id] = k.defaultValue }
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
    }

    var isCustomized: Bool {
        Self.knobs.contains { value($0.id) != $0.defaultValue }
    }

    /// Plain text the owner can paste back into chat.
    var summary: String {
        Self.knobs.map { k in
            let v = value(k.id)
            let mark = v == k.defaultValue ? "" : "  (was \(Self.format(k.defaultValue)))"
            return "\(k.label): \(Self.format(v))\(mark)"
        }.joined(separator: "\n")
    }

    static func format(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
    }

    // Typed accessors used by the sidebar.
    var textSize: CGFloat { value("textSize") }
    var iconSize: CGFloat { value("iconSize") }
    var countSize: CGFloat { value("countSize") }
    var rowHeight: CGFloat { value("rowHeight") }
    var rowGap: CGFloat { value("rowGap") }
    var iconTextGap: CGFloat { value("iconTextGap") }
    var iconRaise: CGFloat { value("iconRaise") }
    var titleIconRaise: CGFloat { value("titleIconRaise") }
    var indentStep: CGFloat { value("indentStep") }
    var titleSize: CGFloat { value("titleSize") }
    var titleTracking: CGFloat { value("titleTracking") }
    var titleGap: CGFloat { value("titleGap") }
    var sectionGap: CGFloat { value("sectionGap") }
}

/// The floating Tune Sidebar panel.
struct SidebarTuningPanel: View {
    let tuning = SidebarTuning.shared
    @ViewState private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(SidebarTuning.knobs) { knob in
                        let isChanged = tuning.value(knob.id) != knob.defaultValue
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(knob.label)
                                    .font(StudioTheme.ui(12))
                                    .foregroundStyle(isChanged ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                                Spacer()
                                Text(SidebarTuning.format(tuning.value(knob.id)))
                                    .font(StudioTheme.mono(11))
                                    .foregroundStyle(isChanged ? StudioTheme.textPrimary : StudioTheme.textMuted)
                            }
                            Slider(
                                value: Binding(
                                    get: { tuning.value(knob.id) },
                                    set: { tuning.set(knob.id, ($0 / knob.step).rounded() * knob.step) }
                                ),
                                in: knob.range
                            )
                            .controlSize(.small)
                            .tint(StudioTheme.textSecondary)
                        }
                    }
                }
                .padding(20)
            }

            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)

            HStack(spacing: 8) {
                Button("Reset") { tuning.reset() }
                    .disabled(!tuning.isCustomized)
                Spacer()
                Button(copied ? "Copied" : "Copy Values") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tuning.summary, forType: .string)
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 300, height: 560)
        .background(StudioTheme.bgSidebar)
        .preferredColorScheme(.dark)
    }
}

/// Opens (or brings forward) the single Tune Sidebar panel.
@MainActor
enum SidebarTuningWindow {
    private static var panel: NSPanel?

    static func show() {
        if let panel {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 560),
            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.title = "Tune Sidebar"
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentView = NSHostingView(rootView: SidebarTuningPanel())
        p.center()
        p.makeKeyAndOrderFront(nil)
        panel = p
    }
}
