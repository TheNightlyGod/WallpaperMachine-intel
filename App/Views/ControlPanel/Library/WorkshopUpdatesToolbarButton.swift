import SwiftUI

struct WorkshopUpdatesToolbarButton: View {
  static func isActive(in controller: PanelController) -> Bool {
    controller.shell.selection == .wallpaper
      && (controller.shell.activePopover == .workshopUpdates || !controller.installedWorkshopUpdates.isEmpty)
  }

  @Environment(PanelController.self) private var controller

  var body: some View {
    let presented = controller.shell.popover(.workshopUpdates)
    let count = controller.installedWorkshopUpdates.count
    let title = L("Workshop updates")
    let summary = WorkshopUpdatesState.countDescription(count)
    Button {
      presented.wrappedValue.toggle()
    } label: {
      HStack(spacing: 5) {
        Image(systemName: "arrow.triangle.2.circlepath")
        if count > 0 {
          CountBadge(count: count, style: .attention)
        }
      }
    }
    .help(L("\(title): \(summary)"))
    .accessibilityLabel(Text(verbatim: title))
    .accessibilityValue(Text(verbatim: summary))
    .accessibilityIdentifier("workshop-updates-button")
    .popover(isPresented: presented, arrowEdge: .bottom) {
      WorkshopUpdatesPopover().panelPresentationLocale()
    }
  }
}
