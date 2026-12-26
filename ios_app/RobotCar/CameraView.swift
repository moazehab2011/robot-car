import SwiftUI

/// The live camera picture, as a card on the Drive tab. Tap it to go full screen.
struct CameraPreview: View {
    @Environment(CameraLink.self) private var camera
    var height: CGFloat = 220
    @State private var fullScreen = false

    var body: some View {
        CameraPicture(contentMode: .fill)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.hairline) }
            .overlay(alignment: .topLeading) { CameraBadge().padding(10) }
            .overlay(alignment: .bottomTrailing) { DetectButton().padding(10) }
            .overlay(alignment: .topTrailing) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(.black.opacity(0.45), in: Circle())
                    .padding(10)
                    .opacity(camera.frame == nil ? 0 : 1)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .onTapGesture { if camera.frame != nil { fullScreen = true } }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Car camera")
            .accessibilityHint(camera.frame == nil ? "" : "Opens the camera full screen")
            .onAppear { camera.addViewer() }
            .onDisappear { camera.removeViewer() }
            .fullScreenCover(isPresented: $fullScreen) { CameraFullScreen() }
    }
}

/// The picture itself, or what's happening while there isn't one yet.
private struct CameraPicture: View {
    @Environment(CameraLink.self) private var camera
    let contentMode: ContentMode
    var background: Color = Theme.card

    var body: some View {
        ZStack {
            background
            if let frame = camera.frame {
                Image(uiImage: frame)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    // Same frame as the picture, so boxes line up even when it's cropped.
                    .overlay { DetectionBoxes(detections: camera.detections) }
                    // Dim a frozen picture, so an old frame is never mistaken for live.
                    .opacity(camera.isLive ? 1 : 0.4)
            }
            if !camera.isLive {
                VStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text(camera.frame == nil ? "Looking for the camera…" : "Reconnecting…")
                        .font(.system(.footnote, design: .rounded, weight: .medium))
                        .foregroundStyle(Theme.secondary)
                }
            }
        }
    }
}

private struct CameraBadge: View {
    @Environment(CameraLink.self) private var camera

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(camera.isLive ? Theme.danger : Theme.secondary)
                .frame(width: 7, height: 7)
            Text(camera.isLive ? "LIVE" : "CAMERA")
                .font(.system(.caption2, design: .rounded, weight: .heavy))
                .tracking(0.8)
            if camera.isLive, camera.framesPerSecond > 0 {
                Text("\(camera.framesPerSecond) fps")
                    .font(.system(.caption2, design: .rounded, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Theme.secondary)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(.black.opacity(0.5), in: Capsule())
    }
}

/// Full-screen camera with the drive controls on top, for driving by the picture alone.
private struct CameraFullScreen: View {
    @Environment(CameraLink.self) private var camera
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPicture(contentMode: .fit, background: .black)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    CameraBadge()
                    DetectButton()
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                    .accessibilityLabel("Close camera")
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                Spacer()

                DriveDial(size: 216, buttonSize: 64)
                    .opacity(0.92)
                StopButton()
                    .padding(.bottom, 8)
            }
        }
        .onAppear { camera.addViewer() }
        .onDisappear { camera.removeViewer() }
        .preferredColorScheme(.dark)
    }
}

/// Turns object detection on and off, and says how many things it sees.
private struct DetectButton: View {
    @Environment(CameraLink.self) private var camera

    var body: some View {
        @Bindable var camera = camera
        Button { camera.detectObjects.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: camera.detectObjects ? "viewfinder" : "viewfinder.slash")
                    .font(.system(size: 12, weight: .bold))
                Text(label)
                    .font(.system(.caption2, design: .rounded, weight: .heavy))
                    .monospacedDigit()
            }
            .foregroundStyle(camera.detectObjects ? Color.black : .white)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                camera.detectObjects ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Color.black.opacity(0.5)),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(PressableStyle())
        .opacity(camera.frame == nil ? 0 : 1)
        .accessibilityLabel(camera.detectObjects ? "Object detection on" : "Object detection off")
        .accessibilityValue(camera.detectObjects ? "\(camera.detections.count) objects" : "")
    }

    private var label: String {
        guard camera.detectObjects else { return "AI" }
        let count = camera.detections.count
        return count == 0 ? "AI" : "AI · \(count)"
    }
}

/// Labelled boxes around everything the model found, drawn over the picture.
private struct DetectionBoxes: View {
    let detections: [Detection]

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ForEach(detections) { detection in
                let rect = CGRect(
                    x: detection.box.minX * size.width,
                    y: detection.box.minY * size.height,
                    width: detection.box.width * size.width,
                    height: detection.box.height * size.height
                )
                let color = Self.color(for: detection.label)
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(color, lineWidth: 2.5)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                    Text("\(detection.label) \(Int(detection.confidence * 100))%")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.black)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(color, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .offset(x: -1, y: rect.minY > 18 ? -18 : 2)
                }
                .frame(width: rect.width, height: rect.height, alignment: .topLeading)
                .position(x: rect.midX, y: rect.midY)
            }
        }
        .animation(.easeOut(duration: 0.12), value: detections)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Each kind of object keeps its own colour, so a person is always the same colour.
    private static let palette: [Color] = [Theme.accentBright, Theme.good, Theme.info, Theme.caution,
                                           Color(red: 0.93, green: 0.45, blue: 0.85), Color(red: 0.35, green: 0.9, blue: 0.9)]
    private static func color(for label: String) -> Color {
        let sum = label.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return palette[sum % palette.count]
    }
}
