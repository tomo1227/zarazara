import SwiftUI

/// The filter of the grid, kept across launches.
struct StoredPhotoFilter: DynamicProperty {
  @AppStorage("gridFilterStatus") private var status = PhotoFilter.Status.all
  @AppStorage("gridFilterFormat") private var format = PhotoFilter.Format.all
  @AppStorage("gridFilterMinimumISO") private var minimumISO = 0
  @AppStorage("gridFilterCamera") private var camera = ""

  var value: PhotoFilter {
    get {
      PhotoFilter(status: status, format: format, minimumISO: minimumISO, camera: camera)
    }
    nonmutating set {
      status = newValue.status
      format = newValue.format
      minimumISO = newValue.minimumISO
      camera = newValue.camera
    }
  }

  var binding: Binding<PhotoFilter> {
    Binding(get: { value }, set: { value = $0 })
  }
}

/// Chooses which photos the grid shows.
struct FilterMenu: View {
  @Environment(PhotoLibrary.self) private var library
  private let filter = StoredPhotoFilter()

  var body: some View {
    let isActive = filter.value.isActive
    Menu {
      Picker("Status", selection: filter.binding.status) {
        ForEach(PhotoFilter.Status.allCases) { Text($0.title).tag($0) }
      }
      Picker("Format", selection: filter.binding.format) {
        ForEach(PhotoFilter.Format.allCases) { Text($0.title).tag($0) }
      }
      Picker("ISO", selection: filter.binding.minimumISO) {
        Text("All").tag(0)
        ForEach(PhotoFilter.isoSteps, id: \.self) { iso in
          Text("ISO \(String(iso)) or higher").tag(iso)
        }
      }
      if !cameras.isEmpty {
        Picker("Camera", selection: filter.binding.camera) {
          Text("All").tag("")
          ForEach(cameras, id: \.self) { Text(verbatim: $0).tag($0) }
        }
      }
      Divider()
      Button("Clear filter", systemImage: "xmark") { filter.value = PhotoFilter() }
        .disabled(!isActive)
    } label: {
      Label(
        "Filter",
        systemImage: isActive
          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
    }
    // The submenus show what is chosen.
    .pickerStyle(.menu)
    .accessibilityValue(isActive ? Text("On") : Text("Off"))
  }

  /// Keeps the chosen camera after its last photo was removed.
  private var cameras: [String] {
    let camera = filter.value.camera
    let cameras = library.cameras
    return camera.isEmpty || cameras.contains(camera) ? cameras : cameras + [camera]
  }
}

extension PhotoFilter.Status {
  fileprivate var title: LocalizedStringKey {
    switch self {
    case .all: "All"
    case .notDenoised: "Not denoised"
    case .denoised: "Denoised"
    }
  }
}

extension PhotoFilter.Format {
  fileprivate var title: LocalizedStringKey {
    switch self {
    case .all: "All"
    case .raw: "RAW"
    case .other: "Other than RAW"
    }
  }
}
