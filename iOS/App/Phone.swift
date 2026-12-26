import Foundation
import AVFoundation
import Network
import UIKit

final class Phone: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var status = "Camera off"
    @Published var active = false
    @Published var live = false
    @Published var code = ""
    @Published var address = ""
    let capture = AVCaptureSession()
    private let queue = DispatchQueue(label: "cam.x4.pipeline", qos: .userInitiated)
    private var listener: NWListener?
    private var peer: NWConnection?
    private var cipher: UnsafeMutableRawPointer?
    private var encoder: Encoder?
    private var token = ""
    private var requested = false
    private var device: AVCaptureDevice?

    private func update(_ message: String, live: Bool = false, active: Bool = true) {
        DispatchQueue.main.async {
            self.status = message
            self.active = active
            self.live = live
            UIApplication.shared.isIdleTimerDisabled = active
        }
    }

    func start() {
        queue.async {
            self.requested = true
            AVCaptureDevice.requestAccess(for: .video) { allowed in
                self.queue.async {
                    guard self.requested, self.listener == nil else { return }
                    guard allowed else { self.update("Allow camera access in Settings", active: false); return }
                    self.listen()
                }
            }
        }
    }
    func stop() {
        queue.async {
            self.requested = false
            self.listener?.cancel()
            self.listener = nil
            self.clear()
            self.update("Camera off", active: false)
        }
    }
    private func clear() {
        peer?.cancel()
        peer = nil
        if capture.isRunning { capture.stopRunning() }
        capture.inputs.forEach { capture.removeInput($0) }
        capture.outputs.forEach { capture.removeOutput($0) }
        encoder = nil
        device = nil
        if let cipher = cipher { x4_free(cipher); self.cipher = nil }
    }
    private func listen() {
        do {
            let p = NWParameters.tcp
            p.allowLocalEndpointReuse = true
            let server = try NWListener(using: p, on: 49174)
            listener = server
            token = (0..<10).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            let pin = token
            DispatchQueue.main.async { self.code = pin; self.address = Self.wifi() }
            server.stateUpdateHandler = { [weak self, weak server] state in
                guard let self = self, let server = server, self.listener === server else { return }
                switch state {
                case .ready: self.update("Waiting for desktop")
                case .failed(let error):
                    self.clear()
                    self.listener = nil
                    self.update(error.localizedDescription, active: false)
                default: break
                }
            }
            server.newConnectionHandler = { [weak self, weak server] c in
                guard let self = self, let server = server, self.listener === server, self.peer == nil else { c.cancel(); return }
                self.peer = c
                c.stateUpdateHandler = { [weak self, weak c] state in
                    guard let self = self, let c = c, self.peer === c else { return }
                    switch state {
                    case .ready: self.handshake(c)
                    case .failed, .cancelled: self.clear(); self.update("Disconnected. Ready to pair.")
                    default: break
                    }
                }
                c.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 6) {
                    if self.peer === c && self.cipher == nil { self.clear(); self.update("Pairing timed out") }
                }
            }
            server.start(queue: queue)
        } catch { update(error.localizedDescription, active: false) }
    }
    private func handshake(_ c: NWConnection) {
        let challenge = (0..<16).map { _ in UInt8.random(in: 0...255) }
        c.send(content: Data(challenge), completion: .idempotent)
        c.receive(minimumIncompleteLength: 36, maximumLength: 36) { [weak self] data, _, _, _ in
            guard let self = self, self.peer === c else { return }
            guard let data = data, data.count == 36 else { self.clear(); self.update("Incomplete pairing"); return }
            var cfg = [UInt8](repeating: 0, count: 4)
            self.cipher = x4_start(Array(self.token.utf8), challenge + Array(data.prefix(16)), Array(data.suffix(20)), &cfg)
            guard self.cipher != nil else { self.clear(); self.update("Pairing code incorrect"); return }
            c.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _,_,_,_ in
                guard let self = self, self.peer === c else { return }
                self.clear()
                self.update("Waiting for desktop")
            }
            do { try self.configure(cfg, c) }
            catch { self.reject(error.localizedDescription, c) }
        }
    }
    private func reject(_ message: String, _ c: NWConnection) {
        guard peer === c else { return }
        update(message)
        send(Data(("ERR " + message).utf8), c) { [weak self] in
            if self?.peer === c { self?.clear() }
        }
    }
    private func send(_ data: Data, _ c: NWConnection, done: @escaping () -> Void) {
        guard peer === c, let cipher = cipher else { done(); return }
        var out = Data(count: data.count + 20)
        out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                x4_frame(cipher, src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                         dst.bindMemory(to: UInt8.self).baseAddress!)
            }
        }
        c.send(content: out, completion: .contentProcessed { [weak self] err in
            done()
            if err != nil, let self = self, self.peer === c { self.clear(); self.update("Connection lost") }
        })
    }

    private func configure(_ cfg: [UInt8], _ c: NWConnection) throws {
        let sizes: [(Int32,Int32)] = [(1280,720),(1920,1080),(3840,2160)]
        guard cfg[0] < 3, [30,60].contains(cfg[1]), cfg[2] <= 1, (3...80).contains(cfg[3]) else { throw Problem("Invalid format") }
        let (w,h) = sizes[Int(cfg[0])]
        let fps = Int(cfg[1])
        let position: AVCaptureDevice.Position = cfg[2] == 1 ? .front : .back
        guard let cam = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else { throw Problem("Camera unavailable") }
        guard let fmt = cam.formats.first(where: { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return d.width == w && d.height == h && f.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps)
            }
        }) else { throw Problem("This camera does not support \(h)p at \(fps) fps. Choose a lower setting.") }
        let input = try AVCaptureDeviceInput(device: cam)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.setSampleBufferDelegate(self, queue: queue)
        capture.beginConfiguration()
        do {
            defer { capture.commitConfiguration() }
            guard capture.canAddInput(input) else { throw Problem("Camera input unavailable") }
            capture.addInput(input)
            if capture.canSetSessionPreset(.inputPriority) { capture.sessionPreset = .inputPriority }
            guard capture.canAddOutput(output) else { throw Problem("Video output unavailable") }
            capture.addOutput(output)
            try cam.lockForConfiguration()
            defer { cam.unlockForConfiguration() }
            cam.activeFormat = fmt
            cam.activeVideoMinFrameDuration = CMTime(value: 1, timescale: Int32(fps))
            cam.activeVideoMaxFrameDuration = cam.activeVideoMinFrameDuration
            if let con = output.connection(with: .video) {
                if con.isVideoOrientationSupported { con.videoOrientation = .landscapeRight }
                if con.isVideoMirroringSupported { con.automaticallyAdjustsVideoMirroring = false; con.isVideoMirrored = false }
            }
        }
        device = cam
        let enc = try Encoder(width: w, height: h, fps: fps, rate: Int(cfg[3]))
        enc.deliver = { [weak self] bytes, done in
            guard let self = self else { done(); return }
            self.queue.async { self.send(bytes, c, done: done) }
        }
        enc.fail = { [weak self] message in
            self?.queue.async { [weak self] in self?.reject(message, c) }
        }
        encoder = enc
        capture.startRunning()
        guard capture.isRunning else { throw Problem("Camera did not start") }
        update("\(w) × \(h)   /   \(fps) fps   /   \(cfg[3]) Mbps", live: true)
    }
    func zoom(_ factor: Double) {
        queue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            d.videoZoomFactor = min(CGFloat(factor), d.maxAvailableVideoZoomFactor)
            d.unlockForConfiguration()
        }
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        encoder?.submit(sampleBuffer)
    }
    static func wifi() -> String {
        var start: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&start) == 0, let first = start else { return "USB only" }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = cursor {
            let item = ptr.pointee
            cursor = item.ifa_next
            guard String(cString: item.ifa_name) == "en0", let addr = item.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return "USB only"
    }
}
