import RDInput
import SwiftUI

/// Debug sheet that edits `TrackpadConfiguration` live, for tuning the feel on a device (M2-DESIGN §6).
struct TrackpadTuningView: View {
    @Binding var configuration: TrackpadConfiguration

    var body: some View {
        NavigationStack {
            Form {
                Section("Scrolling") {
                    Toggle("Natural Scrolling", isOn: $configuration.naturalScrolling)
                    Toggle("Momentum", isOn: $configuration.momentumEnabled)
                    slider("Speed", value: $configuration.scrollScale, in: 0.25...3, format: "%.2f×")
                }
                Section("Pointer") {
                    slider("Sensitivity", value: $configuration.acceleration.sensitivity, in: 0.25...3, format: "%.2f×")
                    slider("Slop", value: $configuration.moveSlop, in: 0...12, format: "%.1f pt")
                }
                Section("Timing") {
                    slider("Tap", value: $configuration.tapMaxDuration, in: 0.1...0.5, format: "%.3f s")
                    slider("Hold to Drag", value: $configuration.holdToDragDelay, in: 0.2...1.0, format: "%.3f s")
                    Toggle("Tap-and-a-Half Drag", isOn: $configuration.tapAndAHalfEnabled)
                    Toggle("Hold to Drag", isOn: $configuration.holdToDragEnabled)
                    slider("Drag Lift Grace", value: $configuration.dragLiftGrace, in: 0...0.8, format: "%.3f s")
                }
                Section("Gestures") {
                    Toggle("Three-Finger Swipes", isOn: Binding(
                        get: { configuration.threeFingerSwipes != .off },
                        set: { configuration.threeFingerSwipes = $0 ? ThreeFingerSwipes() : .off }))
                    slider("Swipe Distance", value: $configuration.swipeDistance, in: 20...120, format: "%.0f pt")
                }
                Section {
                    Button("Reset to Defaults", role: .destructive) { configuration = TrackpadConfiguration() }
                }
            }
            .navigationTitle("Trackpad Tuning")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func slider<V: BinaryFloatingPoint>(_ title: String, value: Binding<V>, in range: ClosedRange<V>,
                                                format: String) -> some View where V.Stride: BinaryFloatingPoint {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, Double(value.wrappedValue)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
    }
}
