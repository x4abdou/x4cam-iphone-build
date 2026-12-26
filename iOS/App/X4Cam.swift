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
@main struct X4Cam: App {
    @StateObject private var phone = Phone()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack {
                        Text("X4").foregroundColor(.mint) + Text(" CAM")
                        Spacer()
                        Image(systemName: phone.live ? "video.fill" : "video.slash")
                            .foregroundStyle(phone.live ? Color.mint : Color.secondary)
                    }.font(.title.bold())
                    ZStack {
                        RoundedRectangle(cornerRadius: 20).fill(.white.opacity(0.06))
                        if phone.live {
                            Monitor(session: phone.capture).clipShape(RoundedRectangle(cornerRadius: 20))
                        } else {
                            Image(systemName: "camera.aperture").font(.system(size: 56)).foregroundStyle(.mint)
                        }
                    }.aspectRatio(16/9, contentMode: .fit)
                    Text(phone.status).font(.headline).foregroundStyle(.mint)
                    if phone.live {
                        HStack {
                            Text("Zoom")
                            Slider(value: Binding(get: { phone.zoomLevel }, set: { phone.zoom($0) }), in: 1...5, step: 0.1).tint(.mint)
                                
                            Text(String(format: "%.1f×", phone.zoomLevel)).monospacedDigit()
                        }
                    } else if phone.active {
                        VStack(alignment: .leading, spacing: 9) {
                            Text("WI-FI ADDRESS").font(.caption.bold()).foregroundStyle(.secondary)
                            Text(phone.address).font(.title2.monospaced())
                            Divider()
                            Text("PAIRING PIN").font(.caption.bold()).foregroundStyle(.secondary)
                            Text(phone.code).font(.system(size: 36, weight: .bold, design: .monospaced))
                                .tracking(5).textSelection(.enabled)
                        }.padding(18).background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
                    }
                    Text(phone.live ? "Keep X4Cam open. Mount your phone horizontally with the charging port on the right." : "Choose Wi-Fi or USB in X4Cam Studio. Use the same network, or connect by cable and trust your PC. Only share the code with your own computer.")
                        .foregroundStyle(.secondary)
                    Button {
                        if phone.active { phone.stop() } else { phone.start() }
                    } label: {
                        Text(phone.active ? "Stop sharing" : "Start sharing").bold()
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                    }.buttonStyle(.borderedProminent).tint(phone.active ? Color.orange : Color.mint).foregroundStyle(.black)
                }.padding(24).frame(maxWidth: 620)
            }.frame(maxWidth: .infinity).background(Color(red: 0.05, green: 0.06, blue: 0.08))
                .preferredColorScheme(.dark)
                .onChange(of: phase) { if $0 == .background { phone.stop() } }
                
        }
    }
}
