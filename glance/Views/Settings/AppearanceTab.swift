import SwiftUI
import UniformTypeIdentifiers

struct AppearanceTab: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        Form {
            Section("Break Background") {
                Picker("Style", selection: Binding(
                    get: { settings.breakBackgroundStyle },
                    set: { settings.breakBackgroundStyle = $0 }
                )) {
                    ForEach(BreakBackgroundStyle.allCases, id: \.self) { style in
                        Text(style.displayName).tag(style)
                    }
                }

                switch settings.breakBackgroundStyle {
                case .gradient, .animatedGradient:
                    HStack(spacing: 16) {
                        VStack {
                            Text("Start Color")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ColorPicker("Start color", selection: Binding(
                                get: { Color(hex: settings.breakGradientStart) },
                                set: { settings.breakGradientStart = $0.hexString }
                            ))
                            .labelsHidden()
                        }

                        VStack {
                            Text("End Color")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ColorPicker("End color", selection: Binding(
                                get: { Color(hex: settings.breakGradientEnd) },
                                set: { settings.breakGradientEnd = $0.hexString }
                            ))
                            .labelsHidden()
                        }

                        Spacer()

                        // Preview
                        RoundedRectangle(cornerRadius: 8)
                            .fill(
                                LinearGradient(
                                    colors: [Color(hex: settings.breakGradientStart), Color(hex: settings.breakGradientEnd)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 120, height: 70)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(.white.opacity(0.1))
                            )
                    }

                    HStack(spacing: 8) {
                        Text("Presets:")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        presetButton(String(localized: "Night", comment: "Gradient preset name"), start: "#1a1a2e", end: "#16213e")
                        presetButton(String(localized: "Ocean", comment: "Gradient preset name"), start: "#0f3460", end: "#16213e")
                        presetButton(String(localized: "Forest", comment: "Gradient preset name"), start: "#1b4332", end: "#081c15")
                        presetButton(String(localized: "Sunset", comment: "Gradient preset name"), start: "#370617", end: "#03071e")
                        presetButton(String(localized: "Purple", comment: "Gradient preset name"), start: "#240046", end: "#10002b")
                    }

                    if settings.breakBackgroundStyle == .animatedGradient {
                        Text("These colors slowly drift during the break. Disabled automatically when Reduce Motion is on.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                case .solid:
                    HStack {
                        Text("Color")
                        ColorPicker("Color", selection: Binding(
                            get: { Color(hex: settings.breakSolidColor) },
                            set: { settings.breakSolidColor = $0.hexString }
                        ))
                        .labelsHidden()

                        Spacer()

                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(hex: settings.breakSolidColor))
                            .frame(width: 120, height: 70)
                    }

                case .image:
                    HStack {
                        Text(settings.breakImagePath.isEmpty ? String(localized: "No image selected") : URL(fileURLWithPath: settings.breakImagePath).lastPathComponent)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Spacer()

                        Button("Choose Image...") {
                            pickImage()
                        }
                    }

                    if !settings.breakImagePath.isEmpty {
                        Button("Remove Image") {
                            settings.breakImagePath = ""
                        }
                        .foregroundStyle(.red)
                    }

                case .blur:
                    Text("Your screen blurs behind the break message, like frosted glass.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func presetButton(_ name: String, start: String, end: String) -> some View {
        Button {
            settings.breakGradientStart = start
            settings.breakGradientEnd = end
        } label: {
            RoundedRectangle(cornerRadius: 4)
                .fill(
                    LinearGradient(colors: [Color(hex: start), Color(hex: end)], startPoint: .leading, endPoint: .trailing)
                )
                .frame(width: 40, height: 24)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(.white.opacity(0.2), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel("\(name) preset")
    }

    private func pickImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false

        if panel.runModal() == .OK, let url = panel.url {
            settings.breakImagePath = url.path
        }
    }
}

// MARK: - Color to Hex

extension Color {
    var hexString: String {
        let nsColor = NSColor(self).usingColorSpace(.sRGB) ?? NSColor.black
        let r = Int(nsColor.redComponent * 255)
        let g = Int(nsColor.greenComponent * 255)
        let b = Int(nsColor.blueComponent * 255)
        return String(format: "#%02x%02x%02x", r, g, b)
    }
}
