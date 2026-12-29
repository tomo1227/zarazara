import SwiftUI

/// How the shown results were made, and facts about the photo.
struct InfoPanel: View {
  @Environment(PhotoProcessor.self) private var processor
  @Binding var baseline: ComparisonState.Baseline

  var body: some View {
    Form {
      if processor.result != nil, processor.previousImage != nil {
        Section("Compare with") {
          Picker("Compare with", selection: $baseline) {
            Text("Original").tag(ComparisonState.Baseline.original)
            Text("Previous result").tag(ComparisonState.Baseline.previousResult)
          }
          .pickerStyle(.segmented)
          .labelsHidden()
        }
      }
      Section("Result") {
        if let shown = processor.shownResult {
          TuningRows(tuning: shown.tuning)
          if let seconds = processor.elapsedSeconds {
            LabeledContent("Processing time") {
              Text("\(seconds, specifier: "%.1f") s")
            }
          }
        } else {
          Text("Not denoised yet.")
            .foregroundStyle(.secondary)
        }
      }
      if processor.result != nil, let tuning = processor.previousTuning {
        Section("Previous result") {
          TuningRows(tuning: tuning)
        }
      }
      if let source = processor.source {
        Section("Photo") {
          PhotoRows(source: source)
        }
      }
    }
    .formStyle(.grouped)
    .monospacedDigit()
  }
}

/// The settings that had an effect on a result.
private struct TuningRows: View {
  let tuning: Tuning

  var body: some View {
    LabeledContent("Algorithm", value: tuning.algorithm.title)
    value("Luminance", tuning.luminanceStrength)
    value("Chroma", tuning.chromaStrength)
    if tuning.algorithm.usesDetailPreservation {
      value("Detail preservation", tuning.detailPreservation)
    }
    if tuning.algorithm.usesNoiseSigma, let sigma = tuning.manualNoiseSigma {
      value("Noise sigma", sigma)
    }
  }

  private func value(_ title: LocalizedStringKey, _ value: Double) -> some View {
    LabeledContent(title, value: value, format: .number.precision(.fractionLength(2)))
  }
}

private struct PhotoRows: View {
  let source: PhotoSource

  var body: some View {
    LabeledContent("Dimensions") {
      Text(verbatim: "\(source.buffer.width) × \(source.buffer.height)")
    }
    if let iso = source.exif?.iso {
      LabeledContent("ISO") { Text(verbatim: "\(iso)") }
    }
    if let time = source.exif?.exposureTime, time > 0 {
      LabeledContent("Shutter speed") {
        Text("\(Self.shutterSpeed(time)) s")
      }
    }
    if let fNumber = source.exif?.fNumber {
      LabeledContent("Aperture") {
        Text(verbatim: "f/\(fNumber.formatted(.number.precision(.fractionLength(0...1))))")
      }
    }
    if let focalLength = source.exif?.focalLength {
      LabeledContent("Focal length") {
        Text(verbatim: "\(focalLength.formatted(.number.precision(.fractionLength(0...1)))) mm")
      }
    }
  }

  /// Short exposures as the fraction cameras show, such as 1/250.
  private static func shutterSpeed(_ time: Double) -> String {
    time < 0.3
      ? "1/\(Int((1 / time).rounded()))"
      : time.formatted(.number.precision(.fractionLength(0...1)))
  }
}
