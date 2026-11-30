import AppKit
import SwiftData
import SwiftUI

/// Name, colour and symbol of a project. Colour and symbol apply as soon as they are clicked,
/// so the sidebar row behind the popover previews them. The name applies on Return or when
/// the popover closes.
struct ProjectEditPopover: View {
    let project: Project

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var name: String

    init(project: Project) {
        self.project = project
        _name = State(initialValue: project.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    commitName()
                    dismiss()
                }
                .onExitCommand { dismiss() }
                .accessibilityLabel("Project name")

            ProjectColorPicker(selection: Binding(
                get: { project.color },
                set: { model.updateProject(project, color: $0) }
            ))

            Divider()

            SymbolPicker(
                selection: Binding(get: { project.symbol }, set: { model.updateProject(project, symbol: $0) }),
                suggestions: ProjectSymbols.suggested,
                color: project.color
            )
        }
        // Exactly the row of swatches, so the name field and the symbol grid line up with it.
        .frame(width: ProjectColorPicker.width)
        .padding(14)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: project.colorRaw)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: project.symbol)
        .onDisappear(perform: commitName)
    }

    private func commitName() {
        if name != project.name {
            model.updateProject(project, name: name)
        }
        // An empty name is ignored by the model, so show what the project is still called.
        name = project.name
    }
}

/// The preset swatches, then one that picks any colour with the system colour panel.
private struct ProjectColorPicker: View {
    @Binding var selection: ProjectColor

    @State private var colorPanel = ColorPanelLink()
    /// Lets the custom swatch keep its colour while the user tries out a preset.
    @State private var lastCustom: ProjectColor?

    static let width = CGFloat(ProjectColor.presets.count + 1) * 28 - 6

    var body: some View {
        HStack(spacing: 6) {
            ForEach(ProjectColor.presets, id: \.self) { color in
                ColorSwatch(fill: color.color, ring: color.color, label: Text(color.name), isSelected: selection == color) {
                    selection = color
                }
            }
            customSwatch
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Color")
        .onAppear { lastCustom = selection.isCustom ? selection : nil }
        .onChange(of: selection) { _, new in
            if new.isCustom { lastCustom = new } else { colorPanel.detach() }
        }
        .onDisappear { colorPanel.detach() }
    }

    private var customSwatch: some View {
        let custom = selection.isCustom ? selection : lastCustom
        return ColorSwatch(
            fill: custom.map { AnyShapeStyle($0.color) }
                ?? AnyShapeStyle(AngularGradient(colors: [.red, .yellow, .green, .teal, .blue, .purple, .pink, .red], center: .center)),
            ring: custom?.color ?? .secondary,
            label: Text("Custom Color…"),
            isSelected: selection.isCustom
        ) {
            // Starting from the current preset makes the panel a way to fine-tune it.
            let start = lastCustom ?? ProjectColor(NSColor(selection.color)) ?? selection
            selection = start
            colorPanel.show(start.color) { selection = $0 }
        }
    }
}

private struct ColorSwatch: View {
    let fill: AnyShapeStyle
    let ring: Color
    let label: Text
    let isSelected: Bool
    let action: () -> Void

    init(fill: some ShapeStyle, ring: Color, label: Text, isSelected: Bool, action: @escaping () -> Void) {
        self.fill = AnyShapeStyle(fill)
        self.ring = ring
        self.label = label
        self.isSelected = isSelected
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(fill)
                .frame(width: 16, height: 16)
                .padding(3)
                .overlay {
                    if isSelected {
                        Circle().strokeBorder(ring, lineWidth: 2)
                    }
                }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Hooks the shared colour panel up to one picker. The panel outlives the popover, so the picker
/// has to unhook it when it closes or a preset is chosen. Otherwise a later drag in the panel
/// would still recolour the project.
private final class ColorPanelLink: NSObject {
    /// NSColorPanel has no getter for its target.
    private static weak var owner: ColorPanelLink?
    private var onChange: ((ProjectColor) -> Void)?

    func show(_ color: Color, onChange: @escaping (ProjectColor) -> Void) {
        let panel = NSColorPanel.shared
        // Drop the old target first, or setting the colour below would send it to the previous picker.
        panel.setTarget(nil)
        panel.setAction(nil)
        panel.showsAlpha = false
        panel.isContinuous = true
        panel.color = NSColor(color)
        self.onChange = onChange
        Self.owner = self
        panel.setTarget(self)
        panel.setAction(#selector(colorChanged(_:)))
        panel.orderFront(nil)
    }

    func detach() {
        guard onChange != nil else { return }
        onChange = nil
        let panel = NSColorPanel.shared
        if Self.owner === self {
            Self.owner = nil
            panel.setTarget(nil)
            panel.setAction(nil)
            panel.orderOut(nil)
        }
    }

    @objc private func colorChanged(_ sender: NSColorPanel) {
        if let color = ProjectColor(sender.color) { onChange?(color) }
    }
}

#if DEBUG
#Preview("Edit project") {
    @Previewable @State var model = AppModel.preview(samples: true)
    QueriedProjects { projects in
        if let project = projects.first {
            ProjectEditPopover(project: project)
        }
    }
    .environment(model)
    .modelContainer(model.container)
}

#Preview("Edit project, custom color") {
    @Previewable @State var model = AppModel.preview(samples: true) { model in
        model.createProject(name: "Garden", color: .custom(red: 46, green: 139, blue: 87), symbol: "tortoise")
    }
    QueriedProjects { projects in
        if let project = projects.first(where: { $0.name == "Garden" }) {
            ProjectEditPopover(project: project)
        }
    }
    .environment(model)
    .modelContainer(model.container)
}
#endif
