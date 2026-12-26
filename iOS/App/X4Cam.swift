import SwiftUI
import AVFoundation
import UIKit

final class PreviewSurface: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
}
struct Monitor: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> PreviewSurface {
        let view = PreviewSurface()
        let layer = view.layer as! AVCaptureVideoPreviewLayer
        layer.session = session
        layer.videoGravity = .resizeAspect
        layer.connection?.videoOrientation = .landscapeRight
        return view
    }
    func updateUIView(_ view: PreviewSurface, context: Context) {
        (view.layer as? AVCaptureVideoPreviewLayer)?.connection?.videoOrientation = .landscapeRight
    }
}
private let ink = Color(red: 0.055, green: 0.055, blue: 0.078)
private let panel = Color(red: 0.108, green: 0.108, blue: 0.145)
private let iris = Color(red: 0.70, green: 0.625, blue: 1)
private let fog = Color(red: 0.68, green: 0.68, blue: 0.76)

private struct Dashboard: View {
    @ObservedObject var phone: Phone
    @State private var confirmForget = false

    var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "camera.aperture").foregroundStyle(iris).font(.title.bold())
            Text("X4Cam").font(.title2.bold())
            Spacer()
            HStack(spacing: 7) {
                Circle().fill(phone.live ? Color.mint : (phone.active ? iris : fog)).frame(width: 7, height: 7)
                Text(phone.live ? "Live" : (phone.active ? "Pairing" : "Standby")).font(.subheadline.weight(.medium))
            }.padding(.horizontal, 12).padding(.vertical, 7).background(panel, in: Capsule())
        }
    }

    var preview: some View {
        ZStack {
            if phone.live {
                Color.black
                Monitor(session: phone.capture)
            } else {
                RadialGradient(colors: [Color(red: 0.22, green: 0.18, blue: 0.37), panel],
                               center: .center, startRadius: 5, endRadius: 205)
                Image(systemName: phone.active ? "antenna.radiowaves.left.and.right" : "camera.viewfinder")
                    .font(.system(size: 50, weight: .light)).foregroundStyle(iris)
            }
        }.aspectRatio(16.0/9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.09)))
    }

    var pairing: some View {
        VStack(alignment: .leading, spacing: 14) {
            if phone.paired {
                Label("Paired with Studio", systemImage: "checkmark.shield.fill").foregroundStyle(.mint)
                Text("Open Studio on your paired PC. Auto prefers USB when connected.").font(.subheadline).foregroundStyle(fog)
            } else {
            Label("Pairing PIN", systemImage: "lock").font(.subheadline.weight(.medium)).foregroundStyle(fog)
            HStack(spacing: 5) {
                ForEach(0..<6, id: \.self) { n in
                    if n == 3 { Spacer().frame(width: 3) }
                    Text(String(phone.code.dropFirst(n).prefix(1)))
                        .font(.system(size: 26, weight: .semibold, design: .rounded)).monospacedDigit()
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(iris.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                }
            }.accessibilityElement(children: .ignore).accessibilityLabel(Text(phone.code.map { String($0) }.joined(separator: " ")))
            }
            Divider()
            HStack {
                Label("Wi-Fi", systemImage: "wifi").foregroundStyle(fog)
                Spacer()
                Text(phone.address).monospacedDigit().textSelection(.enabled).minimumScaleFactor(0.7)
            }.font(.subheadline.weight(.medium))
        }.padding(16).background(panel, in: RoundedRectangle(cornerRadius: 18))
    }

    var zoom: some View {
        VStack(spacing: 12) {
            HStack {
                Label("Digital zoom", systemImage: "plus.magnifyingglass")
                Spacer()
                Text(String(format: "%.1f×", phone.zoomLevel)).monospacedDigit().foregroundStyle(iris)
            }.font(.headline)
            Slider(value: Binding(get: { phone.zoomLevel }, set: { phone.zoom($0) }),
                   in: 1...5, step: 0.1).tint(iris).accessibilityLabel("Digital zoom")
            HStack {
                ForEach([1,2,3,5], id: \.self) { level in
                    Button { phone.zoom(Double(level)) } label: {
                        Text("\(level)×").font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 38)
                            .background(abs(phone.zoomLevel - Double(level)) < 0.05 ? iris.opacity(0.2) : Color.white.opacity(0.06), in: Capsule())
                    }.buttonStyle(.plain)
                }
            }
        }.padding(16).background(panel, in: RoundedRectangle(cornerRadius: 18))
    }

    func controls(wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: wide ? 12 : 18) {
            if phone.live {
                Text(phone.status).font(.subheadline.weight(.medium)).monospacedDigit().foregroundStyle(fog)
                zoom
                if !wide { Label("Mount horizontally with the charging port on the right.", systemImage: "iphone.landscape").font(.subheadline).foregroundStyle(fog) }
            } else if phone.active {
                Text(phone.status).font(.headline)
                pairing
                if !wide && !phone.paired { Text("Choose Auto in Studio and enter this PIN once. Only pair with your own PC.").font(.subheadline).foregroundStyle(fog) }
            } else {
                Text("Connect to Studio").font(.title2.bold())
                Label("Join the same Wi-Fi as your PC or connect with a USB cable.", systemImage: "cable.connector").foregroundStyle(fog)
                if phone.paired {
                    Label("Your PC will reconnect when you start sharing.", systemImage: "checkmark.shield").foregroundStyle(.mint)
                } else {
                    Label("Start sharing and enter the PIN once in X4Cam Studio.", systemImage: "lock").foregroundStyle(fog)
                }
                if phone.status != "Camera off" { Text(phone.status).font(.subheadline).foregroundStyle(.orange) }
            }
            Button {
                if phone.active { phone.stop() } else { phone.start() }
            } label: {
                Label(phone.active ? "Stop sharing" : "Start sharing", systemImage: phone.active ? "stop.fill" : "video.fill")
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 52)
                    .foregroundStyle(phone.active ? Color(red: 1, green: 0.56, blue: 0.57) : ink)
                    .background(phone.active ? Color.red.opacity(0.15) : iris, in: RoundedRectangle(cornerRadius: 15))
            }.buttonStyle(.plain)
            if phone.paired && !phone.active {
                Button("Forget paired PC") { confirmForget = true }
                    .foregroundStyle(iris)
                    .confirmationDialog("Require a new PIN next time?", isPresented: $confirmForget) {
                        Button("Forget PC", role: .destructive) { phone.forget() }
                        Button("Cancel", role: .cancel) {}
                    }
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            if geo.size.width > geo.size.height && geo.size.width > 530 {
                HStack(spacing: 18) {
                    VStack(spacing: 12) { header; preview }.frame(maxWidth: .infinity)
                    ScrollView { controls(wide: true) }.frame(width: min(310, geo.size.width * 0.45))
                }.padding(14)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        header
                        preview
                        controls(wide: false)
                    }.padding(20).frame(maxWidth: 560)
                }.frame(maxWidth: .infinity)
            }
        }.background(ink.ignoresSafeArea()).preferredColorScheme(.dark)
    }
}

@main struct X4Cam: App {
    @StateObject private var phone = Phone()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            Dashboard(phone: phone)
                .onChange(of: phase) { if $0 == .background { phone.stop() } }
        }
    }
}
