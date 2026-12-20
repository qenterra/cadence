import QenTerraMediaComponents
import SwiftUI

struct AudioDetailsPopover: View {
    let presentation: AudioQualityPresentation
    let analysis: AudioFeatureAnalysis?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AudioDetailsView(
                title: "Audio Details",
                subtitle: "Current playback path",
                details: CadencePlayerAdapters.audioDetails(presentation.details)
            )
            if let analysis, !analysis.waveform.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Waveform")
                    waveform(analysis.waveform)
                    HStack {
                        if let loudness = analysis.loudnessLufs {
                            Text("\(formatted(loudness)) LUFS")
                        }
                        Spacer()
                        if let peak = analysis.truePeak, peak > 0 {
                            Text("\(formatted(20 * log10(peak))) dBTP")
                        }
                    }
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
                .font(.caption)
                .padding([.horizontal, .bottom], 18)
            }
        }
    }

    private func waveform(_ values: [Float]) -> some View {
        Canvas { context, size in
            let count = min(max(Int(size.width / 2), 1), values.count)
            let step = size.width / Double(count)
            var path = Path()
            for index in 0 ..< count {
                let start = index * values.count / count
                let end = (index + 1) * values.count / count
                let sample = values[start ..< end].max() ?? 0
                let height = CGFloat(sample.squareRoot()) * size.height * 0.5
                let positionX = (Double(index) + 0.5) * step
                path.move(to: CGPoint(x: positionX, y: size.height * 0.5 - height))
                path.addLine(to: CGPoint(x: positionX, y: size.height * 0.5 + height))
            }
            context.stroke(path, with: .foreground, lineWidth: 1)
        }
        .frame(height: 32)
        .accessibilityHidden(true)
    }

    private func formatted(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)))
    }
}
