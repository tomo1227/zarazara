import Observation

/// Observable holder for the tuning values so views can edit them through the environment.
@Observable
@MainActor
final class TuningModel {
  var value = Tuning()
}
