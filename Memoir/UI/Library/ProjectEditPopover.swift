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

    private let symbolColumns = Array(repeating: GridItem(.fixed(28), spacing: 6), count: 8)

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

            HStack(spacing: 6) {
                ForEach(ProjectColor.allCases, id: \.self) { color in
                    ColorSwatch(color: color, isSelected: project.color == color) {
                        model.updateProject(project, color: color)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Color")

            Divider()

            LazyVGrid(columns: symbolColumns, alignment: .leading, spacing: 6) {
                ForEach(ProjectSymbols.all, id: \.self) { symbol in
                    SymbolButton(symbol: symbol, color: project.color, isSelected: project.symbol == symbol) {
                        model.updateProject(project, symbol: symbol)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Symbol")
        }
        // Exactly the row of swatches, so the name field lines up with it.
        .frame(width: CGFloat(ProjectColor.allCases.count) * 28 - 6)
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

private struct ColorSwatch: View {
    let color: ProjectColor
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(color.color)
                .frame(width: 16, height: 16)
                .padding(3)
                .overlay {
                    if isSelected {
                        Circle().strokeBorder(color.color, lineWidth: 2)
                    }
                }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .help(Text(color.name))
        .accessibilityLabel(Text(color.name))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SymbolButton: View {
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
        // The symbol names are close enough to plain English for VoiceOver.
        .accessibilityLabel(symbol.replacingOccurrences(of: ".", with: " "))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
#endif
