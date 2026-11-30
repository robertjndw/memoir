import SwiftData
import SwiftUI

/// Which instructions a sheet edits.
enum SummaryInstructionsTarget: Hashable, Identifiable {
    case general
    case project(UUID)

    var id: Self { self }
}

/// The editor bound to the general instructions or to one project's own.
struct SummaryInstructionsSheet: View {
    let target: SummaryInstructionsTarget

    @Environment(AppModel.self) private var model

    var body: some View {
        switch target {
        case .general:
            SummaryInstructionsEditor(scope: .allMeetings, current: model.settings.summaryInstructions) { instructions in
                model.settings.summaryInstructions = instructions ?? SummaryInstructions()
            }
        case .project(let id):
            // The library closes the sheet when the project is deleted, so this is only ever
            // empty for the moment that takes.
            if let project = model.project(with: id) {
                SummaryInstructionsEditor(
                    scope: .project(name: project.name, symbol: project.symbol, color: project.color),
                    current: project.summaryInstructions,
                    general: model.settings.summaryInstructions
                ) { instructions in
                    model.setSummaryInstructions(instructions, for: project)
                }
            }
        }
    }
}

#if DEBUG
#Preview("General, live model") {
    @Previewable @State var model = AppModel.preview {
        $0.settings.summaryInstructions = SummaryInstructions(guidance: "Write in British English.")
    }
    SummaryInstructionsSheet(target: .general)
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Project, live model") {
    @Previewable @State var model = AppModel.preview(samples: true)
    QueriedProjects { projects in
        if let project = projects.first {
            SummaryInstructionsSheet(target: .project(project.id))
        }
    }
    .environment(model)
    .modelContainer(model.container)
}
#endif
