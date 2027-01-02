import CoreGraphics
import Foundation
import Observation

/// One opened photo and its denoising state.
@MainActor
@Observable
final class LibraryPhoto: Identifiable {
  nonisolated let id: String
  fileprivate(set) var stored: StoredPhoto
  let processor = PhotoProcessor()
  let isRAW: Bool
  fileprivate(set) var thumbnail: CGImage?
  fileprivate(set) var exif: PhotoExif?
  fileprivate var hasSavedResult = false
  fileprivate var saving: Task<Void, Never>?
  /// The result that ``saving`` writes.
  fileprivate var savingID: UUID?

  var name: String { stored.url.lastPathComponent }
  var isDenoised: Bool { processor.result != nil || hasSavedResult }

  init(stored: StoredPhoto, thumbnail: CGImage? = nil, exif: PhotoExif? = nil) {
    id = stored.id
    self.stored = stored
    isRAW = PhotoLoader.isRaw(filenameExtension: stored.url.pathExtension)
    self.thumbnail = thumbnail
    self.exif = exif
  }
}

/// The opened photos, one of which may be on screen.
///
/// A decoded RAW takes about a gigabyte, so only the selected photo and one
/// that is being denoised stay in memory. Results of the others are on disk.
@MainActor
@Observable
final class PhotoLibrary {
  /// The progress of denoising all photos.
  struct Batch: Equatable {
    var finished = 0
    let total: Int
    var isStopping = false
  }

  private(set) var photos: [LibraryPhoto] = []
  private(set) var selectedID: LibraryPhoto.ID?
  /// Names of files that could not be added, until the user has seen them.
  var rejectedNames: [String] = []
  private(set) var batch: Batch?
  /// Names of photos the last batch could not denoise, until the user has
  /// seen them.
  var failedNames: [String] = []

  private let store: PhotoStore
  private let emptyProcessor = PhotoProcessor()
  private var hasReopened = false
  private var hasRestored = false

  init(store: PhotoStore) {
    self.store = store
  }

  /// The processor of the selected photo.
  var processor: PhotoProcessor { selected?.processor ?? emptyProcessor }

  /// One photo is denoised at a time to bound memory use.
  var canProcess: Bool {
    processor.canProcess && batch == nil && !isProcessing
  }

  private var isProcessing: Bool { photos.contains { $0.processor.isProcessing } }

  /// The photos a batch would denoise. Those with a result keep it.
  var pendingPhotos: [LibraryPhoto] { pending(in: nil) }

  var canProcessBatch: Bool { canDenoise(in: nil) }

  /// Whether a batch of the photos in `ids` (all of them for `nil`) would
  /// denoise anything.
  func canDenoise(in ids: Set<LibraryPhoto.ID>?, redoing: Bool = false) -> Bool {
    batch == nil && !isProcessing && !pending(in: ids, redoing: redoing).isEmpty
  }

  private func pending(in ids: Set<LibraryPhoto.ID>?, redoing: Bool = false) -> [LibraryPhoto] {
    photos.filter { (redoing || !$0.isDenoised) && (ids?.contains($0.id) ?? true) }
  }

  var selected: LibraryPhoto? { photo(selectedID) }

  /// Reopens the photos from the last launch.
  func restore() async {
    guard !hasRestored else { return }
    hasRestored = true
    reopen()
    let restored = photos.filter { $0.thumbnail == nil }
    // Much faster than the thumbnails, and the filter needs all of them.
    for photo in restored {
      photo.exif = await store.exif(of: photo.stored)
    }
    for photo in restored {
      photo.thumbnail = await store.thumbnail(of: photo.stored)
    }
  }

  /// Lists the photos from the last launch, without their thumbnails.
  private func reopen() {
    guard !hasReopened else { return }
    hasReopened = true
    let restored = store.load().map { LibraryPhoto(stored: $0) }
    let denoisedIDs = store.restoreResults()
    for photo in restored { photo.hasSavedResult = denoisedIDs.contains(photo.id) }
    photos = restored + photos
    restored.forEach(observeFinish)
  }

  /// Opens a file that another app handed over for editing, and shows it. A
  /// file that is already here and has not changed is not added again.
  func open(_ url: URL) async {
    // This can be what launches the app. Adding a photo writes the list, so
    // the earlier photos have to be in it.
    reopen()
    for photo in photos where photo.stored.origin == url {
      if await store.isOriginUnchanged(photo.stored), self.photo(photo.id) != nil {
        select(photo.id)
        return
      }
    }
    // Lightroom uses the same path each time. Results of the earlier files
    // must not overwrite the new one.
    for photo in photos where photo.stored.origin == url { photo.stored.origin = nil }
    let origin = PhotoOverwriter.canOverwrite(url) ? url : nil
    if let photo = await add(fileAt: url, origin: origin) { select(photo.id) }
  }

  /// Adds photos in order. Unreadable files are reported by name.
  func add(filesAt urls: [URL]) async {
    for url in urls { _ = await add(fileAt: url) }
  }

  private func add(fileAt url: URL, origin: URL? = nil) async -> LibraryPhoto? {
    let isScoped = url.startAccessingSecurityScopedResource()
    defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
    guard let (stored, thumbnail) = try? await store.add(fileAt: url, origin: origin) else {
      rejectedNames.append(url.lastPathComponent)
      return nil
    }
    let photo = await LibraryPhoto(
      stored: stored, thumbnail: thumbnail, exif: store.exif(of: stored))
    observeFinish(photo)
    photos.append(photo)
    saveOrder()
    return photo
  }

  func select(_ id: LibraryPhoto.ID) {
    guard id != selectedID, let photo = photo(id) else { return }
    let last = selected
    selectedID = id
    if let last { unload(last) }
    show(photo)
  }

  /// Shows the photo `offset` places after the selected one, if there is one.
  func selectNeighbor(_ offset: Int) {
    guard let index = photos.firstIndex(where: { $0.id == selectedID }),
      photos.indices.contains(index + offset)
    else { return }
    select(photos[index + offset].id)
  }

  /// Leaves the photo and frees its memory.
  func deselect() {
    let last = selected
    selectedID = nil
    if let last { unload(last) }
  }

  /// Removes the app's copy; the original file is not touched.
  func remove(_ id: LibraryPhoto.ID) {
    guard let index = photos.firstIndex(where: { $0.id == id }) else { return }
    let photo = photos.remove(at: index)
    photo.processor.reset()
    store.remove(photo.stored)
    if selectedID == id {
      selectedID = photos.isEmpty ? nil : photos[min(index, photos.count - 1)].id
      if let selected { show(selected) }
    }
    saveOrder()
  }

  /// Removes the app's copies of the photos in `ids`; the originals stay.
  func removePhotos(_ ids: Set<LibraryPhoto.ID>) {
    for id in photos.map(\.id) where ids.contains(id) {
      remove(id)
    }
  }

  /// Denoises the photos without a result, one after another. With `ids`,
  /// only those photos are considered. `redoing` replaces existing results.
  func processBatch(
    with tuning: Tuning, in ids: Set<LibraryPhoto.ID>? = nil, redoing: Bool = false
  ) async {
    guard canDenoise(in: ids, redoing: redoing) else { return }
    let targets = pending(in: ids, redoing: redoing)
    batch = Batch(total: targets.count)
    for photo in targets where batch?.isStopping == false {
      // It may have been removed while the others were denoised.
      if self.photo(photo.id) != nil, await !process(photo, with: tuning) {
        failedNames.append(photo.name)
      }
      batch?.finished += 1
    }
    batch = nil
  }

  /// Ends the batch after the current photo: the engine cannot be interrupted.
  func stopBatch() {
    batch?.isStopping = true
  }

  /// Returns `false` if the photo has no result afterwards, unless it was
  /// removed.
  private func process(_ photo: LibraryPhoto, with tuning: Tuning) async -> Bool {
    let processor = photo.processor
    // Leaving the photo on screen unloads it, even while it is needed here.
    while processor.original == nil, self.photo(photo.id) != nil {
      show(photo)
      await processor.waitUntilSettled()
      if case .failed = processor.phase { break }
    }
    if processor.canProcess {
      processor.process(with: tuning)
      await processor.waitUntilSettled()
      await photo.saving?.value
    }
    let isRemoved = self.photo(photo.id) == nil
    // An earlier result stays saved when denoising again fails.
    var hasFailed = false
    if case .failed = processor.phase { hasFailed = true }
    let isSaved =
      photo.id == selectedID
      ? processor.result != nil : photo.hasSavedResult && processor.unsavedResultID == nil
    // Kept photos would add up to more memory than there is.
    if photo.id != selectedID { processor.reset() }
    return isRemoved || (isSaved && !hasFailed)
  }

  private func photo(_ id: LibraryPhoto.ID?) -> LibraryPhoto? {
    photos.first { $0.id == id }
  }

  private func show(_ photo: LibraryPhoto) {
    // Still in memory while it is denoised or its result is being saved.
    guard photo.processor.original == nil, !photo.processor.isBusy else { return }
    let store = store
    let id = photo.id
    photo.processor.load(fileAt: photo.stored.url) { store.loadResult(for: id) }
  }

  /// Frees a photo that left the screen, once its result is saved.
  private func unload(_ photo: LibraryPhoto) {
    guard !photo.processor.isProcessing else { return }
    if photo.processor.unsavedResultID == nil {
      photo.processor.reset()
    } else {
      save(photo)
    }
  }

  /// Writes a new result to disk, and frees the photo if it is not on screen.
  private func save(_ photo: LibraryPhoto) {
    let processor = photo.processor
    guard let resultID = processor.unsavedResultID, resultID != photo.savingID,
      let result = processor.denoised
    else { return }
    let last = photo.saving
    photo.savingID = resultID
    photo.saving = Task {
      // The newest result has to be written last.
      await last?.value
      let isSaved = (try? await store.saveResult(result, for: photo.id)) != nil
      if photo.savingID == resultID { photo.savingID = nil }
      guard self.photo(photo.id) != nil else {
        store.remove(photo.stored)
        return
      }
      // If saving fails, the result stays in memory instead of being lost.
      guard isSaved else { return }
      photo.hasSavedResult = true
      processor.markSaved(resultID)
      if photo.id != selectedID, !processor.isBusy, processor.unsavedResultID == nil {
        processor.reset()
      }
    }
  }

  /// Saves each result at once, as the app may quit at any time. A photo that
  /// failed is kept so that its error is shown when it is selected.
  private func observeFinish(_ photo: LibraryPhoto) {
    photo.processor.onFinish = { [weak self, weak photo] in
      guard let self, let photo else { return }
      save(photo)
    }
  }

  private func saveOrder() {
    store.saveOrder(photos.map(\.stored))
  }
}
