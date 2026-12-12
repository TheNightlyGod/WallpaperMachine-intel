import SwiftUI

struct WorkshopUpdatesPopover: View {
  @Environment(PanelController.self) private var controller
  @Environment(\.panelTheme) private var theme

  var body: some View {
    let rows = controller.workshopUpdateRows
    let updates = controller.workshopUpdates
    let summary = updates.isChecking ? L("Checking for Workshop updates…")
      : WorkshopUpdatesState.countDescription(rows.count)
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        VStack(alignment: .leading, spacing: 3) {
          Text("Workshop updates")
            .font(.panel(.sectionHeader))
            .accessibilityAddTraits(.isHeader)
          if updates.isChecking || !rows.isEmpty || updates.errorMessage == nil {
            HStack(spacing: 5) {
              if updates.isChecking {
                ProgressRing(value: nil).frame(width: 12, height: 12).accessibilityHidden(true)
              }
              Text(verbatim: summary)
            }
            .font(.panel(.footnote))
            .foregroundStyle(theme.surface.muted.color)
            .announcesChanges(of: summary)
          }
        }
        Spacer(minLength: 4)
        if !rows.isEmpty {
          Button("Update All") { controller.library.updateAll() }
            .buttonStyle(.panelPrimary(size: .small))
            .disabled(controller.workshopUpdatesToRequest.isEmpty || controller.isStoreBusy
              || controller.isBusy(PanelActionCoordinator.key("workshopUpdateAll")))
            .accessibilityIdentifier("workshop-updates-all")
        }
      }
      .padding(12)
      if let error = updates.errorMessage {
        Text(verbatim: error)
          .font(.panel(.footnote))
          .foregroundStyle(theme.surface.danger.color)
          .padding(.horizontal, 12)
          .padding(.bottom, 10)
      }
      if !rows.isEmpty {
        Divider()
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(rows) { row in
              WorkshopUpdatePopoverRow(row: row)
            }
          }
        }
        .frame(idealHeight: min(CGFloat(rows.count) * 64, 320), maxHeight: 320)
      }
    }
    .frame(width: 380, alignment: .leading)
    .foregroundStyle(theme.surface.text.color)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("workshop-updates-popover")
    .announcesChanges(of: updates.errorMessage)
  }
}

private struct WorkshopUpdatePopoverRow: View {
  let row: LibraryRow
  @Environment(PanelController.self) private var controller
  @Environment(\.panelTheme) private var theme
  @Environment(\.locale) private var locale

  var body: some View {
    if let notice = controller.workshopUpdateNotice(for: row.id) {
      let actionTitle = notice.action.title
      let requestsUpdate = notice.action == .update || notice.action == .resume
      let phase = notice.progress?.announcement ?? notice.setupStage?.hint
      HStack(spacing: 8) {
        Button {
          controller.navigation.revealWallpaper(row.id)
        } label: {
          HStack(spacing: 8) {
            PanelImage(source: row.previewFile == nil ? controller.workshopUpdate(for: row.id)?.thumbnail : row.still,
                       pointSize: 36)
              .frame(width: 36, height: 36)
              .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
              .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
              Text(verbatim: row.title)
                .font(.panel(.label))
                .foregroundStyle(theme.surface.text.color)
                .lineLimit(1)
              if let date = notice.updatedAt, date.timeIntervalSince1970 > 0 {
                let formatted = date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale))
                Text(verbatim: L("Updated \(formatted)"))
              }
              if notice.progress != nil {
                Text(verbatim: notice.message(locale: locale))
                  .accessibilityAddTraits(.updatesFrequently)
              } else if let stage = notice.setupStage {
                Text(verbatim: stage.hint)
              }
            }
            .font(.panel(.caption))
            .foregroundStyle(theme.surface.muted.color)
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L("Show \(row.title) in your library"))
        .accessibilityHint(Text("Show in library"))
        .accessibilityIdentifier("workshop-updates-details-\(row.id)")
        Button {
          controller.library.performWorkshopUpdateAction(for: row)
        } label: {
          Text(verbatim: actionTitle)
        }
        .buttonStyle(.panelSecondary(size: .small))
        .disabled(requestsUpdate && (controller.isBusy(PanelActionCoordinator.key("workshopUpdate", id: row.id))
          || controller.isBusy(PanelActionCoordinator.key("workshopUpdateAll"))))
        .accessibilityLabel(Text(verbatim: L("\(actionTitle): \(row.title)")))
        .accessibilityIdentifier("workshop-updates-action-\(row.id)")
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 7)
      .overlay(alignment: .bottom) { Divider() }
      .accessibilityElement(children: .contain)
      .announcesChanges(of: phase, saying: phase.map { L("\(row.title): \($0)") })
    }
  }
}
