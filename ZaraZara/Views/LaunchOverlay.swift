import SwiftUI

/// Whether the launch animation is over. Shared by all windows, so that it
/// plays once per launch.
@MainActor
@Observable
final class LaunchState {
  fileprivate(set) var isFinished = false
  /// Where the title of the first screen is, in global coordinates.
  fileprivate var titleFrame: CGRect?
}

/// Covers the first screen with the launch animation.
struct LaunchOverlay: View {
  @Environment(LaunchState.self) private var launch
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reducesMotion
  @Environment(\.scenePhase) private var scenePhase
  @State private var start: Date?

  var body: some View {
    ZStack {
      if !launch.isFinished {
        TimelineView(.animation(paused: start == nil || reducesMotion)) { timeline in
          animation(at: timeline.date)
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture { finish() }
        .accessibilityHidden(true)
        .transition(.opacity)
      }
    }
    // Until then, the system still zooms in from the icon.
    .onChange(of: scenePhase, initial: true) { _, phase in
      if phase == .active, start == nil { start = .now }
    }
    .task(id: start) {
      guard start != nil else { return }
      try? await Task.sleep(for: .seconds(reducesMotion ? 1 : LaunchAnimation.duration))
      guard !Task.isCancelled, !launch.isFinished else { return }
      if reducesMotion { finish() } else { launch.isFinished = true }
    }
  }

  private func animation(at date: Date) -> some View {
    let seconds = start.map(date.timeIntervalSince) ?? 0
    let time =
      reducesMotion ? LaunchAnimation.restTime : LaunchAnimation.time(afterSeconds: seconds)
    return GeometryReader { proxy in
      let origin = proxy.frame(in: .global).origin
      let titleFrame = launch.titleFrame?.offsetBy(dx: -origin.x, dy: -origin.y)
      Canvas { context, size in
        LaunchAnimation(size: size, isDark: colorScheme == .dark, titleFrame: titleFrame)
          .draw(in: &context, at: time)
      }
    }
  }

  /// Ends the animation early.
  private func finish() {
    withAnimation(.easeOut(duration: 0.2)) { launch.isFinished = true }
  }
}

#if os(iOS)
  /// The title of the first screen, which the launch animation puts in place.
  struct LaunchTitle: View {
    @Environment(LaunchState.self) private var launch

    var body: some View {
      LaunchName()
        .aspectRatio(LaunchName.size, contentMode: .fit)
        // As high as the capitals of a system title.
        .frame(height: 14)
        .opacity(launch.isFinished ? 1 : 0)
        .onGeometryChange(for: CGRect.self) { proxy in
          proxy.frame(in: .global)
        } action: {
          launch.titleFrame = $0
        }
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: "ZaraZara"))
        .accessibilityAddTraits(.isHeader)
    }
  }
#endif
