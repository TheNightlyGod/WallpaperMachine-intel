import SwiftUI

struct WallpaperCarouselBrowseMenus: View {
  @Environment(WallpaperCarouselController.self) private var controller
  @Environment(\.panelTheme) private var theme

  var body: some View {
    HStack(spacing: 2) {
      Menu {
        Picker("Sort wallpapers", selection: Binding(get: { controller.browsing.sort }, set: { sort in
          update {
            $0.sort = sort
            $0.descending = sort?.startsDescending ?? false
          }
        })) {
          Text("Default").tag(nil as LibrarySort?)
          ForEach(LibrarySort.allCases) { sort in
            Text(verbatim: sort.name).tag(Optional(sort))
          }
        }
        .pickerStyle(.inline)
        if controller.browsing.sort != nil {
          Divider()
          Picker("Sort wallpapers", selection: Binding(get: { controller.browsing.descending }, set: { value in
            update { $0.descending = value }
          })) {
            Text("Ascending").tag(false)
            Text("Descending").tag(true)
          }
          .labelsHidden()
          .pickerStyle(.inline)
        }
      } label: {
        Label {
          Text(verbatim: controller.browsing.sort?.name ?? L("Sort wallpapers"))
        } icon: {
          Image(systemName: controller.browsing.sort == nil ? "arrow.up.arrow.down"
            : controller.browsing.descending ? "arrow.down" : "arrow.up")
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 26)
        .contentShape(Capsule())
      }
      .accessibilityLabel(Text("Sort wallpapers"))
      .accessibilityIdentifier("wallpaper-carousel-sort")

      Menu {
        Menu("Show only") {
          ForEach(LibraryFilterCatalog.showOnly) { entry in
            Toggle(isOn: tag(entry.tag, .required)) { entry.label }
          }
        }
        ForEach(LibraryFilterCatalog.installedGroups) { group in
          Menu(group.title) {
            ForEach(group.sections) { section in
              if section.isChips {
                Menu("Show only") { toggles(section, .required) }
                Menu("Exclude tags") { toggles(section, .excluded) }
              } else {
                toggles(section, .excluded, inverted: true)
              }
            }
          }
        }
        Divider()
        Button("Clear filters") { update { $0.filter = LibraryFilter() } }
          .disabled(!controller.browsing.filter.hasFilters)
      } label: {
        HStack(spacing: 5) {
          Label("Filter", systemImage: "line.3.horizontal.decrease")
          if controller.browsing.filter.hasFilters {
            Text(verbatim: "\(controller.browsing.filter.activeCount)").monospacedDigit()
          }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 26)
        .contentShape(Capsule())
      }
      .accessibilityIdentifier("wallpaper-carousel-filter")
    }
    .labelStyle(.titleAndIcon)
    .font(.panel(.label))
    .foregroundStyle(theme.surface.markGlyph.color)
    .menuStyle(.button)
    .menuIndicator(.hidden)
    .buttonStyle(.plain)
    .padding(4)
    .background(theme.surface.markFill.color, in: Capsule())
  }

  private func toggles(_ section: LibraryFilterCatalog.Section, _ selection: TagChip.Selection, inverted: Bool = false) -> some View {
    ForEach(section.entries) { entry in
      Toggle(isOn: tag(entry.tag, selection, inverted: inverted)) { entry.label }
    }
  }

  private func tag(_ name: String, _ selection: TagChip.Selection, inverted: Bool = false) -> Binding<Bool> {
    Binding(get: { (controller.browsing.filter.chipSelection(name) == selection) != inverted }, set: { checked in
      update { $0.filter.setChip(name, checked != inverted ? selection : .plain) }
    })
  }

  private func update(_ change: (inout WallpaperCarouselModel.Browsing) -> Void) {
    var next = controller.browsing
    change(&next)
    controller.setBrowsing(next)
  }
}
