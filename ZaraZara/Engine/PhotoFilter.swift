import Foundation

/// Which of the opened photos to show. Every condition has to be met.
struct PhotoFilter: Equatable, Sendable {
  enum Status: String, CaseIterable, Identifiable, Sendable {
    case all
    case notDenoised
    case denoised

    var id: Self { self }
  }

  enum Format: String, CaseIterable, Identifiable, Sendable {
    case all
    case raw
    case other

    var id: Self { self }
  }

  /// The choices for ``minimumISO``, where noise starts to matter.
  static let isoSteps = [800, 1600, 3200, 6400, 12800]

  var status = Status.all
  var format = Format.all
  /// 0 also shows photos of an unknown ISO.
  var minimumISO = 0
  /// Empty for photos of any camera, known or not.
  var camera = ""

  var isActive: Bool { self != PhotoFilter() }

  func matches(isDenoised: Bool, isRAW: Bool, exif: PhotoExif?) -> Bool {
    switch status {
    case .all: break
    case .notDenoised: if isDenoised { return false }
    case .denoised: if !isDenoised { return false }
    }
    switch format {
    case .all: break
    case .raw: if !isRAW { return false }
    case .other: if isRAW { return false }
    }
    if minimumISO > 0, (exif?.iso ?? 0) < minimumISO { return false }
    return camera.isEmpty || exif?.camera == camera
  }
}

extension PhotoLibrary {
  func photos(matching filter: PhotoFilter) -> [LibraryPhoto] {
    guard filter.isActive else { return photos }
    return photos.filter {
      filter.matches(isDenoised: $0.isDenoised, isRAW: $0.isRAW, exif: $0.exif)
    }
  }

  /// The cameras the photos were taken with, by name.
  var cameras: [String] {
    Set(photos.compactMap { $0.exif?.camera }).sorted {
      $0.localizedStandardCompare($1) == .orderedAscending
    }
  }
}
