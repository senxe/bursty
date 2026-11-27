import AVFoundation
import DoseCameraCore
import SwiftUI

// MARK: - Look

/// Senxe brand colours (assets/brand in senxe-site): bone on black, volt as the one accent.
/// Red only for faults.
private enum Theme {
    static let background = Color.black
    static let accent = Color(red: 201 / 255, green: 250 / 255, blue: 9 / 255)
    static let fault = Color(red: 1.00, green: 0.36, blue: 0.33)
    static let primary = Color(red: 241 / 255, green: 243 / 255, blue: 238 / 255)
    static let secondary = primary.opacity(0.55)
    static let tertiary = primary.opacity(0.30)
    static let hairline = primary.opacity(0.08)
    /// The one margin used everywhere, so edges line up across the picture and the panel.
    static let margin: CGFloat = 16
    /// Height of the top row on both sides.
    static let headerHeight: CGFloat = 28

    /// Fraunces, the serif of senxe.co, at the optical size that matches `size` (as the site's
    /// `font-optical-sizing: auto` does). Characters it lacks, such as Chinese, fall back to the system.
    static func display(_ size: CGFloat) -> Font {
        let opticalSize = "opsz".utf8.reduce(0) { $0 << 8 | UInt32($1) }
        let descriptor = UIFontDescriptor(fontAttributes: [
            .name: "Fraunces-Regular",
            UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String):
                [NSNumber(value: opticalSize): NSNumber(value: Double(min(max(size, 9), 144)))],
        ])
        return Font(UIFont(descriptor: descriptor, size: size))
    }

    /// IBM Plex Mono, the site's small type.
    static func mono(_ size: CGFloat) -> Font {
        .custom("IBMPlexMono-Regular", size: size)
    }
}

/// The Senxe "S", from senxe-symbol-small.svg (706 x 516 design units).
private struct SenxeMark: Shape {
    func path(in rect: CGRect) -> Path {
        let points: [(CGFloat, CGFloat)] = [
            (20, 440), (282, 440), (378, 16), (686, 16), (686, 76), (424, 76), (328, 500), (20, 500),
        ]
        let scale = min(rect.width / 706, rect.height / 516)
        let dx = rect.minX + (rect.width - 706 * scale) / 2
        let dy = rect.minY + (rect.height - 516 * scale) / 2
        var path = Path()
        path.addLines(points.map { CGPoint(x: dx + $0.0 * scale, y: dy + $0.1 * scale) })
        path.closeSubpath()
        return path
    }
}

/// The company's S next to the app's icon.
private struct Marks: View {
    var height: CGFloat

    var body: some View {
        HStack(spacing: height * 0.5) {
            SenxeMark().fill(Theme.primary).frame(width: height * 1.37, height: height)
            Image("AppLogo")
                .resizable()
                .frame(width: height * 1.25, height: height * 1.25)
                .clipShape(RoundedRectangle(cornerRadius: height * 0.29, style: .continuous))
        }
    }
}

/// Which preset is being named.
private struct PresetNaming: Identifiable {
    let id = UUID()
    /// nil while saving a new one.
    let preset: CameraPreset?
}

/// Asks for a preset's name. Before iOS 16 an alert cannot hold a text field:
/// a new preset is then saved under the next "Preset N", and renaming is not offered.
private struct NamePrompt: ViewModifier {
    @Binding var naming: PresetNaming?
    @Binding var text: String
    let done: (PresetNaming, String) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.alert(
                naming?.preset == nil ? L("存为预设", "Save preset") : L("重命名", "Rename"),
                isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }),
                presenting: naming
            ) { target in
                TextField(L("名字，比如 荧光素 96 孔板", "Name, e.g. Fluorescein plate"), text: $text)
                Button(L("取消", "Cancel"), role: .cancel) {}
                Button(L("好", "OK")) { done(target, text) }
            } message: { target in
                Text(target.preset == nil
                    ? L("不填就叫“预设 N”。预设只适合这台手机。", "Leave empty for “Preset N”. A preset suits this phone only.")
                    : L("新的名字", "New name"))
            }
        } else {
            content.onChange(of: naming?.id) { _ in
                if let target = naming, target.preset == nil { done(target, "") }
                naming = nil
            }
        }
    }
}

/// Opened from the marks at the bottom of the settings.
private struct AboutPage: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 22) {
                Marks(height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("A next-gen startup")
                        .foregroundColor(Theme.primary)
                    Text("Staffed by neurons")
                        .foregroundColor(Theme.accent)
                }
                .font(Theme.display(34))
                VStack(alignment: .leading, spacing: 6) {
                    Link("senxe.co", destination: URL(string: "https://senxe.co")!)
                        .font(Theme.mono(13))
                        .foregroundColor(Theme.primary)
                    Text("Bursty \(AppModel.appVersion) · © 2026 Senxe")
                        .font(Theme.mono(11))
                        .foregroundColor(Theme.tertiary)
                }
            }
            .padding(40)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .onTapGesture { dismiss() }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.secondary)
                    .frame(width: 36, height: 36)
                    .background(Theme.primary.opacity(0.10), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(20)
        }
    }
}

/// The outline of the burst on the app icon.
private struct BurstMark: Shape {
    static let size = CGSize(width: 756.6, height: 845.1)

    func path(in rect: CGRect) -> Path {
        let points: [(CGFloat, CGFloat)] = [
            (320.0, 0.0), (420.4, 225.4), (604.1, 110.4), (493.6, 297.0), (756.6, 405.1), (496.7, 433.2), (670.4, 651.5), (377.9, 538.5), (254.7, 845.1), (241.6, 565.4), (147.7, 609.4), (176.5, 447.5), (0.0, 419.6), (144.1, 342.3), (8.6, 81.8), (251.0, 203.2),
        ]
        let scale = min(rect.width / BurstMark.size.width, rect.height / BurstMark.size.height)
        let dx = rect.minX + (rect.width - BurstMark.size.width * scale) / 2
        let dy = rect.minY + (rect.height - BurstMark.size.height * scale) / 2
        var path = Path()
        path.addLines(points.map { CGPoint(x: dx + $0.0 * scale, y: dy + $0.1 * scale) })
        path.closeSubpath()
        return path
    }
}

// MARK: - Screen

/// The picture, one number and the lock. Everything that adjusts the camera is in the settings sheet.
struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var adjusting = false

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                PreviewPane()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Rectangle().fill(Theme.hairline).frame(width: 1)
                // One width for both modes, so nothing jumps when you tap Adjust.
                SidePanel(adjusting: $adjusting)
                    .frame(width: min(290, max(236, geometry.size.width * 0.36)))
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .onAppear { model.start() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { model.becameActive() }
        }
    }
}

// MARK: - Picture

/// The camera frame with the region's square. Tap to move the region.
private struct PreviewPane: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                Color.black
                if let limits = model.limits, model.problem == nil {
                    CameraPreview(session: model.captureSession)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                    let box = PreviewGeometry.viewRect(
                        for: model.settings.crop, frameWidth: limits.frameWidth, frameHeight: limits.frameHeight,
                        in: geometry.size
                    )
                    // The region sent to the computer: a thin, quiet white square,
                    // red when any pixel in it is saturated.
                    Rectangle()
                        .stroke(model.saturated ? Theme.fault : Theme.primary.opacity(0.7), lineWidth: 1)
                        .frame(width: box.width, height: box.height)
                        .offset(x: box.minX, y: box.minY)
                } else {
                    Text(model.problem ?? L("正在打开相机…", "Opening camera…"))
                        .font(.system(size: 13))
                        .foregroundColor(Theme.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(24)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
                PictureOverlay()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onEnded { value in
                    guard !model.controlsLocked, let limits = model.limits,
                        let pixel = PreviewGeometry.framePixel(
                            at: value.location, frameWidth: limits.frameWidth, frameHeight: limits.frameHeight,
                            in: geometry.size
                        )
                    else { return }
                    let width = limits.frameWidth
                    let height = limits.frameHeight
                    model.change { settings in
                        settings.crop = settings.crop.recentered(
                            atX: pixel.x, y: pixel.y, frameWidth: width, frameHeight: height
                        )
                    }
                }
            )
        }
    }
}

/// The live camera picture, drawn by the GPU at the camera's full frame rate.
/// It shows the sensor the way the old copied preview did: landscape, home button on the right.
private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewLayerView {
        let view = PreviewLayerView()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspect
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ view: PreviewLayerView, context: Context) {
        view.keepLandscape()
    }
}

final class PreviewLayerView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    override func layoutSubviews() {
        super.layoutSubviews()
        keepLandscape()
    }

    func keepLandscape() {
        guard let connection = previewLayer.connection else { return }
        if #available(iOS 17.0, *) {
            if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
        } else if connection.isVideoOrientationSupported {
            connection.videoOrientation = .landscapeRight
        }
    }
}

/// One quiet line of status on top; the rest of the picture is left clear.
/// Overexposure is shown by the region's square and the big number turning red.
private struct PictureOverlay: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                LiveMark()
                Spacer()
            }
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .foregroundColor(Theme.secondary)
            .shadow(color: .black.opacity(0.6), radius: 3)
            .frame(height: Theme.headerHeight)
            .padding(.horizontal, Theme.margin)
            .padding(.top, Theme.margin)
            Spacer()
        }
    }
}

/// "● LIVE" while a computer is reading frames, so you know not to touch the phone.
/// Nothing at all otherwise.
private struct LiveMark: View {
    @EnvironmentObject private var model: AppModel
    @State private var dim = false

    var body: some View {
        if model.computerReading {
            HStack(spacing: 6) {
                Circle()
                    .fill(Theme.fault)
                    .frame(width: 6, height: 6)
                    .opacity(dim ? 0.3 : 1)
                    .animation(.easeInOut(duration: 0.9).repeatForever(), value: dim)
                    .onAppear { dim = true }
                    .onDisappear { dim = false }
                Text("LIVE")
                    .kerning(1.2)
                    .foregroundColor(Theme.primary)
            }
            .transition(.opacity)
        }
    }
}

/// The region's mean brightness over the last ten seconds, as a thin line. A puff is a spike.
/// The region's mean brightness for each of the last ten seconds, as solid bars on a
/// fixed scale from zero, the way Apple Health draws a week. A puff is a taller bar.
private struct SecondBars: View {
    @EnvironmentObject private var model: AppModel
    private static let count = AppModel.barSeconds
    private static let labelWidth: CGFloat = 28

    var body: some View {
        // Only finished seconds are drawn, so a bar never changes once it has grown in.
        let bars = model.finishedSeconds
        let scale = model.barScale ?? (bottom: 0, top: 0.1)
        let range = max(scale.top - scale.bottom, 0.01)
        GeometryReader { geometry in
            let plotWidth = geometry.size.width - Self.labelWidth
            let plotHeight = geometry.size.height
            let slot = plotWidth / CGFloat(Self.count)
            ZStack(alignment: .topLeading) {
                ForEach(0..<3) { line in
                    Rectangle().fill(Theme.primary.opacity(line == 0 ? 0.22 : 0.09))
                        .frame(width: plotWidth, height: 0.5)
                        .offset(y: plotHeight * (1 - CGFloat(line) / 2))
                }
                axisLabel(scale.top).offset(x: plotWidth + 5, y: -5)
                axisLabel(scale.bottom).offset(x: plotWidth + 5, y: plotHeight - 6)
                // Bars sit in a row anchored to the right. When a second ends the row slides
                // one place left, the oldest fades out, then the new bar grows into the empty slot.
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(Array(bars.enumerated()), id: \.element.id) { position, bar in
                        let height = max(1.5, plotHeight * CGFloat(min(max(0, bar.mean - scale.bottom) / range, 1)))
                        UnevenRoundedTop(radius: 2)
                            .fill(position == bars.count - 1 ? Theme.accent : Theme.accent.opacity(0.75))
                            .frame(width: slot * 0.64, height: height)
                            .frame(width: slot, height: plotHeight, alignment: .bottom)
                            .transition(Self.barTransition)
                    }
                }
                .frame(width: plotWidth, height: plotHeight, alignment: .bottomTrailing)
                .clipped()
                // Step 1: the row slides one place left (and the old newest bar dims).
                .animation(Self.slide, value: bars.last?.id)
            }
        }
    }

    /// The row's slide: even in and out, no bounce.
    private static let slide = Animation.timingCurve(0.45, 0, 0.25, 1, duration: 0.36)

    /// Step 2: the new bar grows only once the slot is clear, decelerating to a stop.
    /// The oldest bar fades and shrinks away while the row slides.
    private static let barTransition = AnyTransition.asymmetric(
        insertion: .modifier(active: GrowFromBaseline(amount: 0), identity: GrowFromBaseline(amount: 1))
            .animation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.5).delay(0.3)),
        removal: .modifier(active: FadeAway(amount: 0), identity: FadeAway(amount: 1))
            .animation(.easeOut(duration: 0.28))
    )

    private func axisLabel(_ value: Double) -> some View {
        Text(String(format: "%.0f%%", value * 100))
            .font(.system(size: 9, weight: .medium).monospacedDigit())
            .foregroundColor(Theme.tertiary)
            .fixedSize()
    }
}

/// Scales a bar from the baseline up; used as the entry animation of a new bar.
private struct GrowFromBaseline: ViewModifier {
    let amount: CGFloat
    func body(content: Content) -> some View {
        content.scaleEffect(x: 1, y: max(amount, 0.001), anchor: .bottom)
    }
}

/// Fades a bar out while shrinking it a little towards the baseline.
private struct FadeAway: ViewModifier {
    let amount: CGFloat
    func body(content: Content) -> some View {
        content
            .opacity(amount)
            .scaleEffect(x: 0.6 + 0.4 * amount, y: 0.6 + 0.4 * amount, anchor: .bottom)
    }
}

/// A rectangle with only its top corners rounded, like a Health bar.
private struct UnevenRoundedTop: Shape {
    let radius: CGFloat
    func path(in rect: CGRect) -> Path {
        let r = min(radius, rect.width / 2, rect.height)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Side panel

/// A percentage with one decimal whose changed digits roll into place, like the system's own
/// counters. Below 10 % a figure space (exactly one digit wide) holds the tens place, so the
/// reading is always the same width: the "%" never moves and the tens digit rolls in and out
/// like any other. Before iOS 17 it simply changes.
private struct RollingPercent: View {
    let value: Double
    let color: Color

    var body: some View {
        let tenths = max(0, Int((value * 10).rounded()))
        let shown = Double(tenths) / 10
        let number = (tenths < 100 ? "\u{2007}" : "") + String(format: "%.1f", shown)
        let text = Text(number)
            .font(.system(size: 38, weight: .semibold).monospacedDigit())
            .foregroundColor(color)
            + Text("\u{2009}%")
            .font(.system(size: 16, weight: .semibold))
            .foregroundColor(Theme.secondary)
        if #available(iOS 17.0, *) {
            text
                .contentTransition(.numericText(value: shown))
                .animation(.snappy(duration: 0.3), value: tenths)
        } else {
            text
        }
    }
}

private struct SidePanel: View {
    @EnvironmentObject private var model: AppModel
    @Binding var adjusting: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // While adjusting, the panel needs every line it can get.
            if !adjusting {
                HStack {
                    BurstMark()
                        .fill(Theme.primary)
                        .frame(width: 24, height: 26)
                    Spacer()
                }
                .frame(height: Theme.headerHeight)
            }

            if adjusting {
                AdjustPanel()
                    .padding(.top, 10)
                    // Gone almost at once, so the digits sliding into its place never cross it;
                    // a new tens digit fades in as the others make room.
                    .transition(.asymmetric(
                        insertion: .opacity.animation(.easeIn(duration: 0.2).delay(0.08)),
                        removal: .opacity.animation(.easeOut(duration: 0.07))
                    ))
            } else {
                Spacer(minLength: 12)
                readout
                Spacer(minLength: 12)
                statusLine(color: status.color, text: status.text)
                    // Gone almost at once, so the digits sliding into its place never cross it;
                    // a new tens digit fades in as the others make room.
                    .transition(.asymmetric(
                        insertion: .opacity.animation(.easeIn(duration: 0.2).delay(0.08)),
                        removal: .opacity.animation(.easeOut(duration: 0.07))
                    ))
            }

            Spacer().frame(height: 14)
            bottomRow
        }
        .padding(.leading, Theme.margin + 2)
        .padding(.trailing, Theme.margin - 4)
        .padding(.vertical, Theme.margin)
        .foregroundColor(Theme.primary)
        .animation(.easeInOut(duration: 0.22), value: adjusting)
        .onChange(of: model.controlsLocked) { locked in
            if locked { adjusting = false }
        }
    }

    /// Laid out like Apple Health: a small caps label, a bold number with its unit,
    /// one grey line under it, then the chart.
    /// The mean as shown: one decimal, in percent.
    private var shownMean: Double { (model.displayMean * 1000).rounded() / 10 }

    private var readout: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L("平均亮度", "MEAN"))
                .kerning(0.6)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.tertiary)
            RollingPercent(value: shownMean, color: model.saturated ? Theme.fault : Theme.primary)
            SecondBars()
                .frame(height: 84)
                .padding(.top, 14)
        }
    }

    /// The two things you touch most, side by side at the bottom: adjust, and lock.
    private var bottomRow: some View {
        HStack(spacing: 10) {
            if !model.controlsLocked {
                Button {
                    adjusting.toggle()
                } label: {
                    Text(adjusting ? L("完成", "Done") : L("调节", "Adjust"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(adjusting ? Color.black : Theme.primary)
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .background(
                            Capsule().fill(adjusting ? Theme.accent : Theme.primary.opacity(0.12))
                        )
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
            Spacer(minLength: 0)
            Toggle(isOn: $model.controlsLocked) {
                Image(systemName: model.controlsLocked ? "lock.fill" : "lock.open")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(model.controlsLocked ? Theme.accent : Theme.secondary)
            }
            .toggleStyle(CompactSwitch())
            .fixedSize()
            .accessibilityLabel(L("锁定调节", "Lock controls"))
        }
        .frame(height: Theme.headerHeight + 2)
        .animation(.easeInOut(duration: 0.2), value: model.controlsLocked)
    }

    private func statusLine(color: Color, text: String) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 11)).foregroundColor(Theme.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    /// One line: a camera fault first, then a run in progress, then ready.
    private var status: (color: Color, text: String) {
        switch model.lockState {
        case .unlocked(let parts):
            return (Theme.fault, L("未锁定：\(parts)", "Not locked: \(parts)"))
        case .settling:
            return (Theme.tertiary, L("正在稳定…", "Settling…"))
        case .locked:
            if model.computerReading {
                return (Theme.accent, L("电脑读取中", "Streaming to computer"))
            }
            return (Theme.accent, L("就绪", "Ready"))
        }
    }
}

/// A smaller switch than the system one, in the accent colour, to sit with 12-14 pt text.
private struct CompactSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack {
                configuration.label
                Spacer()
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(configuration.isOn ? Theme.accent : Theme.primary.opacity(0.16))
                        .frame(width: 38, height: 22)
                    Circle()
                        .fill(configuration.isOn ? Color.black : Theme.primary)
                        .frame(width: 18, height: 18)
                        .padding(2)
                }
                .animation(.spring(response: 0.25, dampingFraction: 0.85), value: configuration.isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(configuration.isOn ? L("开", "On") : L("关", "Off"))
    }
}

// MARK: - Adjust panel

/// Every adjustment, inside the side panel so the picture and the peak stay in view.
/// Exposure first: it is the one you change while watching the picture.
private struct AdjustPanel: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingAbout = false
    /// The preset being named: a new one (nil inside) or one to rename.
    @State private var naming: PresetNaming?
    @State private var nameText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("峰值", "Peak")).font(.system(size: 11)).foregroundColor(Theme.tertiary)
                Text(String(format: "%.1f%%", model.displayPeak * 100))
                    .font(.system(size: 20, weight: .light).monospacedDigit())
                    .foregroundColor(peakColor)
                Spacer()
                Text(L("目标 30–60%", "Target 30–60%")).font(.system(size: 11)).foregroundColor(Theme.tertiary)
            }
            .padding(.bottom, 16)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    presets
                    if let limits = model.limits {
                        exposure(limits)
                        focus
                        whiteBalance(limits)
                        region(limits)
                    }
                    connection
                    camera
                    app
                    about
                }
                .padding(.bottom, 8)
            }
        }
    }

    /// Volt inside the target band, white above it, red when saturated, grey when too dark.
    private var peakColor: Color {
        let peak = model.displayPeak
        if peak >= 0.95 { return Theme.fault }
        if peak > 0.60 { return Theme.primary }
        if peak >= 0.30 { return Theme.accent }
        return Theme.secondary
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .kerning(0.6)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.tertiary)
            content()
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundColor(Theme.secondary)
            Spacer()
            Text(value).foregroundColor(Theme.primary)
        }
        .font(.system(size: 12).monospacedDigit())
    }

    private func exposure(_ limits: DeviceLimits) -> some View {
        section(L("曝光", "EXPOSURE")) {
            row("ISO", String(format: "%.0f", model.status?.exposure.iso ?? model.settings.iso))
            if limits.maxISO > limits.minISO {
                LogSlider(value: model.settings.iso, range: limits.minISO...limits.maxISO) { iso in
                    model.change { $0.iso = iso }
                }
            }
            let duration = model.status?.exposure.durationS ?? model.settings.exposureDurationS
            row(L("快门", "Shutter"), String(format: "1/%.0f s", 1.0 / max(duration, 1e-9)))
            if limits.maxExposureDurationS > limits.minExposureDurationS {
                LogSlider(
                    value: model.settings.exposureDurationS,
                    range: limits.minExposureDurationS...limits.maxExposureDurationS
                ) { seconds in
                    model.change { $0.exposureDurationS = seconds }
                }
            }
        }
    }

    private var focus: some View {
        section(L("对焦", "FOCUS")) {
            row(L("镜头位置", "Lens position"), String(format: "%.3f", model.status?.focus.lensPosition ?? model.settings.lensPosition))
            Slider(
                value: Binding(
                    get: { model.settings.lensPosition },
                    set: { position in model.change { $0.lensPosition = position } }
                ),
                in: 0.0...1.0
            )
            textButton(L("自动对焦一次并锁定", "Autofocus once, then lock")) { model.autoFocusOnce() }
        }
    }

    private func whiteBalance(_ limits: DeviceLimits) -> some View {
        section(L("白平衡", "WHITE BALANCE")) {
            if limits.maxWhiteBalanceGain > 1.0 {
                gain("R", \.red, limits)
                gain("G", \.green, limits)
                gain("B", \.blue, limits)
            }
        }
    }

    private func gain(_ label: String, _ path: WritableKeyPath<WhiteBalanceGains, Double>, _ limits: DeviceLimits) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.tertiary).frame(width: 12)
            Slider(
                value: Binding(
                    get: { model.settings.whiteBalanceGains[keyPath: path] },
                    set: { value in model.change { $0.whiteBalanceGains[keyPath: path] = value } }
                ),
                in: 1.0...limits.maxWhiteBalanceGain
            )
            Text(String(format: "%.2f", model.settings.whiteBalanceGains[keyPath: path]))
                .font(.system(size: 11).monospacedDigit())
                .foregroundColor(Theme.secondary)
                .frame(width: 30, alignment: .trailing)
        }
    }

    private func region(_ limits: DeviceLimits) -> some View {
        section(L("区域 · 点画面也能移动", "REGION · TAP PICTURE TO MOVE")) {
            step("X", \.x)
            step("Y", \.y)
            step(L("宽", "W"), \.width)
            step(L("高", "H"), \.height)
            textButton(L("放到画面正中", "Center in frame")) {
                let limits = limits
                model.change { settings in
                    settings.crop = CropRect.centered(
                        width: settings.crop.width, height: settings.crop.height,
                        frameWidth: limits.frameWidth, frameHeight: limits.frameHeight
                    )
                }
            }
        }
    }

    /// Steps of 20 pixels.
    private func step(_ label: String, _ path: WritableKeyPath<CropRect, Int>) -> some View {
        HStack(spacing: 8) {
            Text(label).foregroundColor(Theme.secondary).frame(width: 18, alignment: .leading)
            Text("\(model.settings.crop[keyPath: path])").foregroundColor(Theme.primary)
            Spacer()
            stepButton("minus") { model.change { $0.crop[keyPath: path] -= 20 } }
            stepButton("plus") { model.change { $0.crop[keyPath: path] += 20 } }
        }
        .font(.system(size: 12).monospacedDigit())
    }

    private func stepButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.primary)
                .frame(width: 30, height: 24)
                .background(Theme.primary.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func textButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundColor(Theme.accent)
        }
        .buttonStyle(.plain)
    }

    private var connection: some View {
        section(L("连接", "CONNECTION")) {
            row(L("服务", "Server"), model.serverText)
            Text(model.cableAddress)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(Theme.secondary)
                .textSelection(.enabled)
            ForEach(model.addresses, id: \.self) { address in
                Text("Wi-Fi  " + address)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private var camera: some View {
        section(L("相机", "CAMERA")) {
            if let status = model.status {
                let problems = cameraProblems(status)
                if problems.isEmpty {
                    row(L("全部固定", "Everything locked"), String(format: "%.0f fps ✓", status.frameRateFps))
                } else {
                    ForEach(problems, id: \.self) { problem in
                        Text(problem).font(.system(size: 12)).foregroundColor(Theme.fault)
                    }
                }
            } else {
                Text(model.problem ?? L("相机还没准备好", "Camera not ready yet"))
                    .font(.system(size: 12))
                    .foregroundColor(Theme.fault)
            }
        }
    }

    private func cameraProblems(_ status: CameraStatus) -> [String] {
        var found: [String] = []
        if !status.frameRateFixed { found.append(L("帧率没有固定", "Frame rate not fixed")) }
        if status.videoHDR || status.autoVideoHDR { found.append(L("视频 HDR 开着", "Video HDR is on")) }
        if status.stabilization != "off" { found.append(L("防抖开着", "Stabilization is on")) }
        if status.torch { found.append(L("闪光灯亮着", "Torch is on")) }
        if !status.running { found.append(L("相机已停止", "Camera stopped")) }
        return found
    }

    private var app: some View {
        section(L("签名", "SIGNING")) {
            if let date = model.signingExpiry, let days = model.signingDaysLeft {
                row(format(date), L("剩 \(max(days, 0)) 天", "\(max(days, 0)) days left"))
                    .foregroundColor(days <= 1 ? Theme.fault : Theme.primary)
            } else {
                row(L("到期日", "Expiry"), L("读不到", "Unknown"))
            }
        }
    }

    // MARK: Presets

    private var presets: some View {
        section(L("预设", "PRESETS")) {
            presetRow(L("默认", "Default"), detail: summary(.initial), current: model.settings == .initial, actions: nil) {
                model.applyDefault()
            }
            ForEach(model.presets) { preset in
                presetRow(
                    preset.name,
                    detail: summary(preset.settings),
                    current: model.settings == preset.settings,
                    actions: model.controlsLocked ? nil : (
                        rename: { nameText = preset.name; naming = PresetNaming(preset: preset) },
                        delete: { model.deletePreset(preset) }
                    )
                ) {
                    model.applyPreset(preset)
                }
            }
            if !model.controlsLocked {
                textButton(L("＋ 把现在的设置存为预设", "＋ Save current settings")) {
                    nameText = ""
                    naming = PresetNaming(preset: nil)
                }
            }
        }
        .modifier(NamePrompt(naming: $naming, text: $nameText) { target, name in
            if let preset = target.preset {
                model.renamePreset(preset, to: name)
            } else {
                model.saveCurrentAsPreset(name: name)
            }
        })
    }

    /// ISO, shutter and region size: enough to tell presets apart at a glance.
    private func summary(_ settings: CameraSettings) -> String {
        String(
            format: "ISO %.0f · 1/%.0f s · %d×%d",
            settings.iso, 1.0 / max(settings.exposureDurationS, 1e-9), settings.crop.width, settings.crop.height
        )
    }

    private func presetRow(
        _ name: String,
        detail: String,
        current: Bool,
        actions: (rename: () -> Void, delete: () -> Void)?,
        onApply: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 4) {
            Button(action: onApply) {
                HStack(spacing: 8) {
                    Image(systemName: current ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 13))
                        .foregroundColor(current ? Theme.accent : Theme.tertiary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.system(size: 12, weight: .medium)).foregroundColor(Theme.primary).lineLimit(1)
                        Text(detail).font(.system(size: 10).monospacedDigit()).foregroundColor(Theme.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let actions {
                iconButton("pencil", action: actions.rename)
                iconButton("xmark", action: actions.delete)
            }
        }
    }

    private func iconButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.tertiary)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: About

    private var about: some View {
        Button { showingAbout = true } label: {
            Marks(height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 14)
        .sheet(isPresented: $showingAbout) { AboutPage() }
    }

    private func format(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = L("M月d日 HH:mm", "MMM d, HH:mm")
        return formatter.string(from: date)
    }
}

/// A slider that moves evenly through a range of ratios (each step multiplies the value).
private struct LogSlider: View {
    let value: Double
    let range: ClosedRange<Double>
    let onChange: (Double) -> Void

    var body: some View {
        Slider(
            value: Binding(
                get: { log(min(max(value, range.lowerBound), range.upperBound)) },
                set: { onChange(exp($0)) }
            ),
            in: log(range.lowerBound)...log(range.upperBound)
        )
    }
}
