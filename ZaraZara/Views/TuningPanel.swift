import SwiftUI

/// Sliders for the denoising parameters, mirroring the CLI flags.
struct TuningPanel: View {
  @Environment(PhotoLibrary.self) private var library
  @Environment(PhotoProcessor.self) private var processor
  @Environment(TuningModel.self) private var tuningModel
  @Environment(ProStore.self) private var pro

  var body: some View {
    @Bindable var tuning = tuningModel
    Form {
      Section {
        Picker("Algorithm", selection: $tuning.value.algorithm) {
          ForEach(algorithms) { algorithm in
            if isLocked(algorithm) {
              Label(algorithm.title, systemImage: "lock").tag(algorithm)
            } else {
              Text(algorithm.title).tag(algorithm)
            }
          }
        }
      } footer: {
        VStack(alignment: .leading, spacing: 4) {
          Text(tuningModel.value.algorithm.detail)
          if isLocked(tuningModel.value.algorithm) {
            Button("Requires ZaraZara Pro") { pro.isPaywallShown = true }
              .font(.footnote)
              .buttonStyle(.borderless)
          }
        }
      }
      Section {
        strengthSlider(
          "Luminance", value: $tuning.value.luminanceStrength
        )
        strengthSlider(
          "Chroma", value: $tuning.value.chromaStrength
        )
      } header: {
        Text("Strength")
      } footer: {
        Text("How much of the denoised result is mixed into the photo.")
      }
      if let detailEffect = tuningModel.value.algorithm.detailEffect {
        Section {
          strengthSlider(
            "Detail preservation", value: $tuning.value.detailPreservation
          )
        } footer: {
          Text(detailEffect)
        }
      }
      if tuningModel.value.algorithm.usesNoiseSigma {
        noiseSection
      }
    }
    .formStyle(.grouped)
    // Covers the end of the form instead of taking space from the photo.
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if hasUnappliedChanges { changeNotice }
    }
  }

  /// Leaves out what the photo cannot use, except for the current choice.
  private var algorithms: [DenoiseAlgorithm] {
    DenoiseAlgorithm.allCases.filter {
      !$0.needsRAW || processor.source?.isRAW != false || $0 == tuningModel.value.algorithm
    }
  }

  private func isLocked(_ algorithm: DenoiseAlgorithm) -> Bool {
    algorithm.isPro && !pro.isPro
  }

  private var hasUnappliedChanges: Bool {
    guard let used = processor.resultTuning else { return false }
    return used.effective != tuningModel.value.effective
  }

  private var changeNotice: some View {
    HStack {
      Text("Settings changed. Denoise again to apply them.")
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Spacer()
      Button("Denoise") {
        guard pro.unlock(tuningModel.value.algorithm) else { return }
        processor.process(with: tuningModel.value)
      }
      .buttonStyle(.borderedProminent)
      .fixedSize()
      .disabled(!library.canProcess)
    }
    .padding(.horizontal)
    .padding(.vertical, 10)
    .background(.bar)
  }

  private var noiseSection: some View {
    Section {
      Toggle("Set noise level manually", isOn: manualBinding)
      if let sigma = tuningModel.value.manualNoiseSigma {
        LabeledContent("Noise sigma") {
          Slider(
            value: sigmaBinding,
            in: 0...1,
            step: 0.01
          ) {
            Text("Noise sigma")
          } minimumValueLabel: {
            Text(sigma, format: .number.precision(.fractionLength(2)))
          } maximumValueLabel: {
            Text("1")
          }
          .labelsHidden()
        }
      }
    } header: {
      Text("Noise")
    } footer: {
      Text("Leave off to estimate the noise level from the photo.")
    }
  }

  private func strengthSlider(
    _ title: LocalizedStringResource, value: Binding<Double>
  ) -> some View {
    LabeledContent(title) {
      Slider(
        value: value,
        in: 0...1,
        step: 0.05
      ) {
        Text(title)
      } minimumValueLabel: {
        Text(value.wrappedValue, format: .number.precision(.fractionLength(2)))
      } maximumValueLabel: {
        Text("1")
      }
      .labelsHidden()
    }
  }

  private var manualBinding: Binding<Bool> {
    Binding(
      get: { tuningModel.value.manualNoiseSigma != nil },
      set: { enabled in
        tuningModel.value.manualNoiseSigma = enabled ? 0.1 : nil
      }
    )
  }

  private var sigmaBinding: Binding<Double> {
    Binding(
      get: { tuningModel.value.manualNoiseSigma ?? 0.1 },
      set: { tuningModel.value.manualNoiseSigma = $0 }
    )
  }
}
