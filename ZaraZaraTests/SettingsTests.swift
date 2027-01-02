import SwiftUI
import XCTest

@testable import ZaraZara

final class SettingsTests: XCTestCase {
  func testDefaultsMatchCLI() {
    let tuning = Tuning()
    XCTAssertEqual(tuning.algorithm, .bilateral)
    XCTAssertEqual(tuning.luminanceStrength, 0.8)
    XCTAssertEqual(tuning.chromaStrength, 0.9)
    XCTAssertEqual(tuning.detailPreservation, 0.7)
    XCTAssertNil(tuning.manualNoiseSigma)
    // Only the app sharpens.
    XCTAssertEqual(tuning.sharpness, 0.5)
    XCTAssertTrue(tuning.protectsEdges)
  }

  func testSettingsOfEarlierBuildsHaveNoEdgeSettings() throws {
    let saved = Tuning(algorithm: .yond, manualNoiseSigma: 0.2, sharpness: 0.8)
    let data = try JSONEncoder().encode(saved)
    XCTAssertEqual(try JSONDecoder().decode(Tuning.self, from: data), saved)

    var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    fields["sharpness"] = nil
    fields["protectsEdges"] = nil
    let earlier = try JSONDecoder().decode(
      Tuning.self, from: JSONSerialization.data(withJSONObject: fields))
    XCTAssertEqual(
      earlier,
      Tuning(algorithm: .yond, manualNoiseSigma: 0.2, sharpness: 0, protectsEdges: false))
  }

  /// The panel hides parameters that have no effect, so its rules must agree
  /// with what the engine really does.
  func testParametersAffectExactlyTheAlgorithmsThatShowThem() throws {
    var state: UInt64 = 7
    var pixels = [UInt16]()
    for _ in 0..<(48 * 48) {
      for _ in 0..<3 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        pixels.append(UInt16(30_000 + (state >> 33) % 6_000))
      }
      pixels.append(.max)
    }
    let photo = PhotoBuffer(width: 48, height: 48, pixels: pixels)
    for algorithm in DenoiseAlgorithm.allCases
    where !algorithm.needsRAW && (!algorithm.isNetwork || DenoisingNetwork.isSupported) {
      let base = Tuning(algorithm: algorithm, manualNoiseSigma: 0.03)
      let reference = try Engine.denoise(photo, settings: base).pixels
      func changes(_ edit: (inout Tuning) -> Void) throws -> Bool {
        var tuning = base
        edit(&tuning)
        return try Engine.denoise(photo, settings: tuning).pixels != reference
      }
      let name = algorithm.rawValue
      XCTAssertTrue(try changes { $0.luminanceStrength = 1 }, name)
      XCTAssertTrue(try changes { $0.chromaStrength = 1 }, name)
      XCTAssertEqual(
        try changes { $0.detailPreservation = 0 }, algorithm.usesDetailPreservation, name)
      XCTAssertEqual(
        try changes { $0.manualNoiseSigma = 0.01 }, algorithm.usesNoiseSigma, name)
    }
  }

  @MainActor
  func testDenoisingAgainReplacesTheResultAndKeepsThePreviousOne() async throws {
    var pixels = [UInt16](repeating: .max, count: 64 * 64 * 4)
    for index in pixels.indices where index % 4 != 3 {
      pixels[index] = UInt16(20_000 + index * 7_919 % 9_000)
    }
    let photo = try PhotoCodec.encodePNG(PhotoBuffer(width: 64, height: 64, pixels: pixels))
    let url = try temporaryDirectory().appending(component: "photo.png")
    try photo.write(to: url)
    let processor = PhotoProcessor()
    func settle() async throws {
      for _ in 0..<500 where processor.isBusy { try await Task.sleep(for: .milliseconds(10)) }
    }
    processor.load(fileAt: url)
    try await settle()

    let weak = Tuning(luminanceStrength: 0.2)
    processor.process(with: weak)
    try await settle()
    let first = try XCTUnwrap(processor.result)
    XCTAssertEqual(processor.resultTuning, weak)
    XCTAssertNil(processor.previousImage)

    let strong = Tuning(luminanceStrength: 1)
    processor.process(with: strong)
    try await settle()
    XCTAssertNotEqual(try XCTUnwrap(processor.result).pixels, first.pixels)
    XCTAssertEqual(processor.resultTuning, strong)
    XCTAssertEqual(processor.previousTuning, weak)
    XCTAssertNotNil(processor.previousImage)

    processor.load(fileAt: url)
    XCTAssertNil(processor.previousImage)
  }

  /// A library with a 16×16, a 24×24 and a 32×32 photo, and a broken file.
  @MainActor
  private func makeLibrary() async throws -> (library: PhotoLibrary, store: PhotoStore) {
    let folder = try temporaryDirectory()
    var urls = [URL]()
    for size in [16, 24, 32] {
      let pixels = (0..<size * size * 4).map { index in
        index % 4 == 3 ? UInt16.max : UInt16(20_000 + index * 7_919 % 9_000)
      }
      let url = folder.appending(component: "\(size).png")
      try PhotoCodec.encodePNG(PhotoBuffer(width: size, height: size, pixels: pixels))
        .write(to: url)
      urls.append(url)
    }
    let broken = folder.appending(component: "broken.png")
    try Data([1, 2, 3]).write(to: broken)
    urls.insert(broken, at: 1)
    let store = PhotoStore(
      directory: folder.appending(component: "store"),
      results: folder.appending(component: "results"))
    let library = PhotoLibrary(store: store)
    await library.add(filesAt: urls)
    return (library, store)
  }

  private func temporaryDirectory() throws -> URL {
    let url = URL.temporaryDirectory.appending(component: "ZaraZaraTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  @MainActor
  private func wait(
    _ message: String, until condition: () -> Bool, line: UInt = #line
  ) async throws {
    for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition(), message, line: line)
  }

  @MainActor
  func testPhotosAreRestoredAndRemoved() async throws {
    let (library, store) = try await makeLibrary()
    XCTAssertEqual(library.photos.map(\.name), ["16.png", "24.png", "32.png"])
    XCTAssertEqual(library.rejectedNames, ["broken.png"])
    XCTAssertNil(library.selectedID)

    let relaunched = PhotoLibrary(store: store)
    await relaunched.restore()
    XCTAssertNil(relaunched.selectedID)
    XCTAssertEqual(relaunched.photos.map(\.name), ["16.png", "24.png", "32.png"])
    XCTAssertTrue(relaunched.photos.allSatisfy { $0.thumbnail != nil })

    relaunched.select(relaunched.photos[1].id)
    try await wait("loaded") { relaunched.processor.original?.width == 24 }
    relaunched.remove(relaunched.photos[1].id)
    try await wait("next photo") { relaunched.processor.original?.width == 32 }
    relaunched.remove(relaunched.photos[1].id)
    relaunched.remove(relaunched.photos[0].id)
    XCTAssertNil(relaunched.selectedID)
    XCTAssertTrue(store.load().isEmpty)
    let left = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
    XCTAssertEqual(left, ["photos.json"])
  }

  func testDraggingChoosesTheRangeOfPhotos() {
    // Five photos in rows of three, 100 points wide with gaps of 2.
    func index(_ x: CGFloat, _ y: CGFloat) -> Int {
      DragSelection.index(at: CGPoint(x: x, y: y), width: 304, columns: 3, spacing: 2, count: 5)
    }
    XCTAssertEqual(index(50, 50), 0)
    XCTAssertEqual(index(303, 50), 2)
    XCTAssertEqual(index(110, 110), 4)
    XCTAssertEqual(index(-20, -20), 0)
    XCTAssertEqual(index(400, 900), 4)

    let ids = ["a", "b", "c", "d", "e"]
    let adding = DragSelection(from: 1, in: ids, selection: ["e"])
    XCTAssertEqual(adding.selection(to: 3, in: ids), ["b", "c", "d", "e"])
    XCTAssertEqual(adding.selection(to: 0, in: ids), ["a", "b", "e"])
    XCTAssertEqual(adding.selection(to: 3, in: ["a", "b"]), ["b", "e"])
    let removing = DragSelection(from: 2, in: ids, selection: ["a", "b", "c"])
    XCTAssertEqual(removing.selection(to: 1, in: ids), ["a"])
    XCTAssertEqual(removing.selection(to: 2, in: ids), ["a", "b"])
  }

  #if os(macOS)
    /// Sends real mouse events: the photos are buttons and take them too.
    @MainActor
    func testDraggingTheMouseChoosesPhotos() async throws {
      let (library, _) = try await makeLibrary()
      let model = SelectionModel()
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(
        rootView: SelectionRoot(model: model).environment(library))
      window.makeKeyAndOrderFront(nil)
      defer { window.close() }
      try await Task.sleep(for: .milliseconds(500))
      func send(_ type: NSEvent.EventType, x: CGFloat) async throws {
        let event = try XCTUnwrap(
          NSEvent.mouseEvent(
            with: type, location: CGPoint(x: x, y: 650), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        NSApp.postEvent(event, atStart: false)
        try await Task.sleep(for: .milliseconds(100))
      }
      let ids = library.photos.map(\.id)

      try await send(.leftMouseDown, x: 40)
      for x in stride(from: 60, through: 260, by: 50) {
        try await send(.leftMouseDragged, x: CGFloat(x))
      }
      XCTAssertEqual(model.selection, Set(ids.prefix(2)), "before the button is released")
      try await send(.leftMouseUp, x: 260)
      XCTAssertEqual(model.selection, Set(ids.prefix(2)))
      // A click still toggles one photo.
      try await send(.leftMouseDown, x: 40)
      try await send(.leftMouseUp, x: 40)
      XCTAssertEqual(model.selection, [ids[1]])
    }

    @MainActor @Observable
    final class SelectionModel {
      var selection = Set<LibraryPhoto.ID>()
    }

    private struct SelectionRoot: View {
      @Bindable var model: SelectionModel
      var body: some View {
        PhotoGrid(selection: $model.selection, isSelecting: true)
          // The window would shrink to the grid, which has no width of its own.
          .frame(width: 1000, height: 700)
          // The photo size that was chosen in the app must not matter.
          .defaultAppStorage(UserDefaults(suiteName: "SelectionRoot")!)
      }
    }

    func testSmallerPhotosMakeMoreColumns() {
      // 4 × 180 and 3 gaps of 2 fit exactly.
      XCTAssertEqual(GridTileSize.medium.columnCount(width: 726, spacing: 2), 4)
      XCTAssertEqual(GridTileSize.medium.columnCount(width: 725, spacing: 2), 3)
      XCTAssertEqual(GridTileSize.small.columnCount(width: 726, spacing: 2), 7)
      XCTAssertEqual(GridTileSize.large.columnCount(width: 100, spacing: 2), 1)
    }

    func testMovingInTheGrid() {
      // Five photos in rows of three.
      func move(_ index: Int?, _ offset: Int) -> Int {
        PhotoGrid.index(movingFrom: index, by: offset, count: 5, columns: 3)
      }
      XCTAssertEqual(move(nil, 3), 0)
      XCTAssertEqual(move(0, -1), 0)
      XCTAssertEqual(move(2, 1), 3)
      XCTAssertEqual(move(2, 3), 4)
      XCTAssertEqual(move(4, 1), 4)
      XCTAssertEqual(move(3, 3), 3)
      XCTAssertEqual(move(1, -3), 1)
      XCTAssertEqual(move(4, -3), 1)
    }

    /// Sends real mouse events: the slider tracks the mouse itself.
    @MainActor
    func testDoubleClickingTheThumbResetsTheSlider() async throws {
      let model = TuningModel()
      let width: CGFloat = 400
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: width, height: 60),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(rootView: SliderRoot(model: model))
      window.makeKeyAndOrderFront(nil)
      defer { window.close() }
      try await Task.sleep(for: .milliseconds(500))
      let reader = try XCTUnwrap(
        window.contentView.flatMap { Self.descendant(of: $0, as: DoubleClickReaderView.self) })
      func click(at value: Double, count: Int) async throws {
        let x = SliderThumb.center(value: value, width: reader.bounds.width)
        let point = reader.convert(CGPoint(x: x, y: reader.bounds.midY), to: nil)
        for number in 1...count {
          for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(
              NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                clickCount: number, pressure: 1))
            NSApp.postEvent(event, atStart: false)
          }
          try await Task.sleep(for: .milliseconds(150))
        }
        try await Task.sleep(for: .milliseconds(200))
      }

      model.value.luminanceStrength = 0.3
      try await Task.sleep(for: .milliseconds(200))
      try await click(at: 0.3, count: 1)
      XCTAssertEqual(model.value.luminanceStrength, 0.3, accuracy: 0.051)
      try await click(at: model.value.luminanceStrength, count: 2)
      XCTAssertEqual(model.value.luminanceStrength, 0.8)
      // Beside the thumb, the clicks move it as before.
      try await click(at: 0.5, count: 2)
      XCTAssertEqual(model.value.luminanceStrength, 0.5, accuracy: 0.051)
    }

    @MainActor
    private static func descendant<T: NSView>(of view: NSView, as type: T.Type) -> T? {
      if let view = view as? T { return view }
      return view.subviews.lazy.compactMap { descendant(of: $0, as: type) }.first
    }

    private struct SliderRoot: View {
      @Bindable var model: TuningModel
      var body: some View {
        ResettableSlider(
          title: "Luminance", value: $model.value.luminanceStrength, defaultValue: 0.8, step: 0.05
        )
        .padding()
      }
    }

    /// Sends real key events to the window of the app's views.
    @MainActor
    func testArrowKeysMoveBetweenPhotos() async throws {
      let (library, _) = try await makeLibrary()
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(
        rootView: AppRoot(library: library).environment(TuningModel()))
      window.makeKeyAndOrderFront(nil)
      defer { window.close() }
      func press(_ key: Int, _ code: UInt16) async throws {
        let characters = String(UnicodeScalar(key)!)
        let event = try XCTUnwrap(
          NSEvent.keyEvent(
            with: .keyDown, location: .zero,
            modifierFlags: key > 127 ? [.function, .numericPad] : [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code))
        // NSApp drops key events while the test host is in the background.
        XCTAssertTrue(window.performKeyEquivalent(with: event))
        try await Task.sleep(for: .milliseconds(300))
      }
      let left = { try await press(NSLeftArrowFunctionKey, 123) }
      let right = { try await press(NSRightArrowFunctionKey, 124) }
      try await Task.sleep(for: .milliseconds(500))

      try await right()
      XCTAssertNil(library.selectedID)
      try await right()
      try await press(13, 36)
      XCTAssertEqual(library.selected?.name, "24.png")
      try await Task.sleep(for: .seconds(1))
      try await right()
      XCTAssertEqual(library.selected?.name, "32.png")
      try await right()
      XCTAssertEqual(library.selected?.name, "32.png")
      try await left()
      XCTAssertEqual(library.selected?.name, "24.png")
    }

    private struct AppRoot: View {
      let library: PhotoLibrary
      var body: some View {
        ContentView().environment(library).environment(library.processor)
          .environment(ProStore())
      }
    }
  #endif

  /// Switching away, even while denoising, must not lose the result.
  @MainActor
  func testResultsSurviveSwitchingPhotos() async throws {
    let (library, _) = try await makeLibrary()
    let first = library.photos[0]
    let second = library.photos[1]
    library.select(first.id)
    try await wait("loaded") { library.canProcess }
    let expected = try Engine.denoise(
      try XCTUnwrap(first.processor.original), settings: Tuning())
    let tuning = Tuning()
    first.processor.process(with: tuning)
    library.select(second.id)
    XCTAssertFalse(library.canProcess)
    try await wait("unloaded") { first.processor.original == nil && first.isDenoised }
    try await wait("second loaded") { library.canProcess }
    XCTAssertNil(second.processor.result)

    library.select(first.id)
    try await wait("restored") { first.processor.phase == .done }
    XCTAssertEqual(first.processor.result?.pixels, expected.pixels)
    XCTAssertEqual(first.processor.resultTuning, tuning)
    XCTAssertNil(second.processor.original)

    library.deselect()
    XCTAssertNil(first.processor.original)
    XCTAssertTrue(first.isDenoised)
  }

  /// The photo stays open, as when the app quits without going back.
  @MainActor
  func testTheLastResultSurvivesARelaunch() async throws {
    let (library, store) = try await makeLibrary()
    let photo = library.photos[1]
    library.select(photo.id)
    try await wait("loaded") { library.canProcess }
    for algorithm in [DenoiseAlgorithm.bilateral, .median] {
      photo.processor.process(with: Tuning(algorithm: algorithm))
      await photo.processor.waitUntilSettled()
    }
    try await wait("saved") { photo.processor.unsavedResultID == nil }
    let expected = try XCTUnwrap(photo.processor.result)
    let files = { try FileManager.default.contentsOfDirectory(atPath: store.results.path) }
    XCTAssertEqual(try files(), ["\(photo.id).result"])

    // Left behind by a crash, by a removed photo and by a full disk.
    for name in ["x.unfinished", "gone.result", "\(library.photos[0].id).result"] {
      try Data([9, 0, 0, 0, 1]).write(to: store.results.appending(component: name))
    }
    let relaunched = PhotoLibrary(store: store)
    await relaunched.restore()
    XCTAssertEqual(relaunched.photos.map(\.isDenoised), [false, true, false])
    XCTAssertEqual(try files().count, 2)
    relaunched.select(photo.id)
    try await wait("restored") { relaunched.processor.phase == .done }
    XCTAssertEqual(relaunched.processor.result?.pixels, expected.pixels)
    XCTAssertEqual(relaunched.processor.resultTuning?.algorithm, .median)

    relaunched.removePhotos(Set(relaunched.photos.map(\.id)))
    XCTAssertEqual(try files(), [])
  }

  func testPinchingChangesTheSizeInTheGrid() {
    XCTAssertEqual(GridTileSize.medium.magnified(by: 1.1), .medium)
    XCTAssertEqual(GridTileSize.medium.magnified(by: 1.5), .large)
    XCTAssertEqual(GridTileSize.medium.magnified(by: 0.6), .small)
    XCTAssertEqual(GridTileSize.small.magnified(by: 10), .large)
    XCTAssertEqual(GridTileSize.large.magnified(by: 0), .small)
  }

  func testFilterCombinesItsConditions() {
    let exif = PhotoExif(iso: 3200, camera: "A")
    func matches(_ filter: PhotoFilter, exif: PhotoExif?) -> Bool {
      filter.matches(isDenoised: true, isRAW: true, exif: exif)
    }
    XCTAssertTrue(matches(PhotoFilter(), exif: nil))
    XCTAssertTrue(
      matches(
        PhotoFilter(status: .denoised, format: .raw, minimumISO: 3200, camera: "A"), exif: exif))
    XCTAssertFalse(matches(PhotoFilter(status: .notDenoised, camera: "A"), exif: exif))
    XCTAssertFalse(matches(PhotoFilter(format: .other), exif: exif))
    XCTAssertFalse(matches(PhotoFilter(minimumISO: 6400), exif: exif))
    XCTAssertFalse(matches(PhotoFilter(minimumISO: 800), exif: nil))
    XCTAssertFalse(matches(PhotoFilter(camera: "B"), exif: exif))
  }

  /// The values are there for new photos and after a relaunch.
  @MainActor
  func testPhotosAreFilteredByTheirExif() async throws {
    let (library, store) = try await makeLibrary()
    let url = try temporaryDirectory().appending(component: "exif.jpg")
    let properties: [CFString: Any] = [
      kCGImagePropertyExifDictionary: [
        kCGImagePropertyExifISOSpeedRatings: [3200], kCGImagePropertyExifExposureTime: 0.004,
        kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifFocalLength: 35,
      ],
      kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Test Camera"],
    ]
    try PhotoCodec.encodeJPEG(
      PhotoBuffer(width: 8, height: 8, pixels: [UInt16](repeating: .max, count: 256)),
      propertiesPlist: PropertyListSerialization.data(
        fromPropertyList: properties, format: .binary, options: 0)
    ).write(to: url)
    await library.add(filesAt: [url])
    let relaunched = PhotoLibrary(store: store)
    await relaunched.restore()

    for library in [library, relaunched] {
      XCTAssertEqual(library.photos.count, 4)
      XCTAssertEqual(library.cameras, ["Test Camera"])
      let found = library.photos(matching: PhotoFilter(minimumISO: 1600))
      XCTAssertEqual(found.map(\.name), ["exif.jpg"])
      XCTAssertEqual(found.first?.exif?.texts, ["ISO 3200", "1/250 s", "f/2.8", "35 mm"])
      XCTAssertEqual(library.photos(matching: PhotoFilter(format: .other)).count, 4)
    }
  }

  @MainActor
  func testBatchDenoisesThePhotosWithoutAResult() async throws {
    let (library, _) = try await makeLibrary()
    let first = library.photos[0]
    library.select(first.id)
    try await wait("loaded") { library.canProcess }
    let own = Tuning(algorithm: .median)
    first.processor.process(with: own)
    try await wait("denoised") { first.isDenoised }
    library.deselect()
    try await wait("saved") { first.processor.original == nil }
    XCTAssertEqual(library.pendingPhotos.count, 2)

    await library.processBatch(with: Tuning())
    XCTAssertNil(library.batch)
    XCTAssertTrue(library.failedNames.isEmpty)
    XCTAssertTrue(library.photos.allSatisfy(\.isDenoised))
    XCTAssertTrue(library.photos.allSatisfy { $0.processor.original == nil })
    library.select(first.id)
    try await wait("restored") { first.processor.phase == .done }
    XCTAssertEqual(first.processor.resultTuning, own)
  }

  @MainActor
  func testBatchReportsFailuresAndStops() async throws {
    let (library, _) = try await makeLibrary()
    // The photos are not RAW files.
    await library.processBatch(with: Tuning(algorithm: .yond))
    XCTAssertEqual(library.failedNames, ["16.png", "24.png", "32.png"])
    XCTAssertTrue(library.photos.allSatisfy { $0.processor.original == nil })

    let run = Task { await library.processBatch(with: Tuning()) }
    // Polling with a delay would miss a run on such small photos.
    while library.batch == nil { await Task.yield() }
    XCTAssertFalse(library.canProcessBatch)
    library.stopBatch()
    await run.value
    XCTAssertEqual(library.pendingPhotos.count, 2)
  }

  @MainActor
  func testChosenPhotosAreTheOnlyOnesDenoisedOrRemoved() async throws {
    let (library, store) = try await makeLibrary()
    let chosen: Set = [library.photos[0].id, library.photos[2].id]
    XCTAssertTrue(library.canDenoise(in: chosen))
    XCTAssertFalse(library.canDenoise(in: []))

    // The photos are not RAW files, so the run fails on each chosen one only.
    await library.processBatch(with: Tuning(algorithm: .yond), in: chosen)
    XCTAssertEqual(library.failedNames, ["16.png", "32.png"])

    library.removePhotos(chosen)
    XCTAssertEqual(library.photos.map(\.name), ["24.png"])
    XCTAssertEqual(store.load().map(\.id), [library.photos[0].id])
    library.removePhotos([])
    XCTAssertEqual(library.photos.count, 1)
  }

  @MainActor
  func testBatchCanReplaceResults() async throws {
    let (library, _) = try await makeLibrary()
    await library.processBatch(with: Tuning())
    let chosen: Set = [library.photos[1].id]
    XCTAssertFalse(library.canDenoise(in: chosen))
    XCTAssertTrue(library.canDenoise(in: chosen, redoing: true))

    await library.processBatch(with: Tuning(algorithm: .median), in: chosen, redoing: true)
    XCTAssertTrue(library.failedNames.isEmpty)
    let expected: [DenoiseAlgorithm] = [.bilateral, .median, .bilateral]
    for (photo, algorithm) in zip(library.photos, expected) {
      library.select(photo.id)
      try await wait("restored") { photo.processor.phase == .done }
      XCTAssertEqual(photo.processor.resultTuning?.algorithm, algorithm)
    }
    library.deselect()

    // The photos are not RAW files. The earlier result must not hide that.
    await library.processBatch(with: Tuning(algorithm: .yond), in: chosen, redoing: true)
    XCTAssertEqual(library.failedNames, ["24.png"])
    XCTAssertTrue(library.photos[1].isDenoised)
  }

  func testEffectiveSettingsIgnoreHiddenParameters() {
    let changed = { (algorithm: DenoiseAlgorithm) in
      Tuning(algorithm: algorithm, detailPreservation: 0.1, manualNoiseSigma: 0.2).effective
    }
    XCTAssertEqual(changed(.median), Tuning(algorithm: .median))
    XCTAssertNotEqual(changed(.ffdnet), Tuning(algorithm: .ffdnet))
  }

  func testCodecRoundTrip() throws {
    let buffer = PhotoBuffer(
      width: 3, height: 2,
      pixels: [
        0, 0, 0, UInt16.max,
        32768, 0, 0, UInt16.max,
        65535, 0, 0, UInt16.max,
        0, 32768, 0, UInt16.max,
        0, 0, 32768, UInt16.max,
        65535, 65535, 65535, UInt16.max,
      ])
    let data = try PhotoCodec.encodePNG(buffer)
    let decoded = try PhotoCodec.decode(data: data)
    XCTAssertEqual(decoded.width, 3)
    XCTAssertEqual(decoded.height, 2)
    XCTAssertEqual(decoded.pixels.count, buffer.pixels.count)
    for (index, sample) in decoded.pixels.enumerated() {
      XCTAssertEqual(Int(sample), Int(buffer.pixels[index]), accuracy: 257, "sample \(index)")
    }
  }

  func testDisplayImageRenders() throws {
    let buffer = PhotoBuffer(width: 2, height: 2, pixels: [UInt16](repeating: 30000, count: 16))
    let image = try XCTUnwrap(buffer.displayImage)
    XCTAssertEqual(image.width, 2)
    XCTAssertEqual(image.height, 2)
    XCTAssertEqual(image.bitsPerComponent, 16)
  }
}
