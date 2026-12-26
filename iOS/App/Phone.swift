import Foundation
import AVFoundation
import Network
import UIKit
import Vision
import Security

private enum PairingStore {
    static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.x4cam.studio.v3",
         kSecAttrAccount as String: "desktop"]
    }
    static func read() -> Data? {
        var query = item
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data, data.count == 48 else { return nil }
        return data
    }
    static func remember(_ data: Data) -> Bool {
        var entry = item
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        entry[kSecValueData as String] = data
        return SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
    }
    static func remove() -> Bool {
        let result = SecItemDelete(item as CFDictionary)
        return result == errSecSuccess || result == errSecItemNotFound
    }
}


final class Phone: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var status = "Camera off"
    @Published var active = false
    @Published var live = false
    @Published var paired = false
    private var remembered: Data?
    private var identity = Data()
    override init() {
        super.init()
        queue.async {
            let found = PairingStore.read() != nil
            DispatchQueue.main.async { self.paired = found }
        }
    }
    func forget() {
        queue.async {
            guard self.listener == nil else { return }
            guard PairingStore.remove() else {
                self.update("Unable to remove pairing", active: false)
                return
            }
            self.remembered = nil
            DispatchQueue.main.async { self.paired = false; self.status = "Camera off" }
        }
    }
    @Published var code = ""
    @Published var address = ""
    let capture = AVCaptureSession()
    private let queue = DispatchQueue(label: "cam.x4.pipeline", qos: .userInitiated)
    private var listener: NWListener?
    private var peer: NWConnection?
    private var cipher: UnsafeMutableRawPointer?
    private var encoder: Encoder?
    private var pending: UnsafeMutableRawPointer?
    private var failed = 0
    private var fps = 30
    private var previous = [Int]()
    private var handEnabled = false
    private var lastSample = 0.0
    private var lastReport = 0.0
    private var candidate = 0
    private var hits = 0
    private var latched = false
    private let vision = DispatchQueue(label: "cam.x4.hands", qos: .utility)
    private let visionSlot = DispatchSemaphore(value: 1)
    @Published var zoomLevel = 1.0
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
        if let p = pending { x4_cancel(p); pending = nil }
        previous = []
        handEnabled = false
        latched = false
        hits = 0
        encoder = nil
        device = nil
        if let cipher = cipher { x4_free(cipher); self.cipher = nil }
    }
    private func listen() {
        do {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let p = NWParameters(tls: nil, tcp: tcp)
            p.allowLocalEndpointReuse = true
            let server = try NWListener(using: p, on: 49174)
            remembered = PairingStore.read()
            identity = remembered.map { Data($0.prefix(16)) } ?? Data(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16).utf8)
            let name = "X4Cam-" + String(decoding: identity, as: UTF8.self)
            server.service = NWListener.Service(name: name, type: "_x4cam._tcp")
            listener = server
            failed = 0
            token = String(format: "%06d", Int.random(in: 0...999999))
            let trusted = remembered != nil
            let pin = trusted ? "" : token
            DispatchQueue.main.async { self.paired = trusted; self.code = pin; self.address = Self.wifi() }
            server.stateUpdateHandler = { [weak self, weak server] state in
                guard let self = self, let server = server, self.listener === server else { return }
                switch state {
                case .ready: self.update(trusted ? "Waiting for paired PC" : "Ready to pair")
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
        var hello = [UInt8](repeating: 0, count: 33)
        if let record = remembered {
            pending = x4_resume(Array(record.suffix(32)), &hello)
        } else {
            pending = x4_begin(Array(token.utf8), &hello)
        }
        var greeting = Data("X4C3".utf8)
        greeting.append(identity)
        greeting.append(remembered == nil ? 0 : 1)
        greeting.append(contentsOf: hello)
        c.send(content: greeting, completion: .idempotent)
        c.receive(minimumIncompleteLength: 53, maximumLength: 53) { [weak self] data, _, _, _ in
            guard let self = self, self.peer === c, let p = self.pending else { return }
            guard let data = data, data.count == 53 else { self.clear(); self.update(self.remembered == nil ? "Ready to pair" : "Waiting for paired PC"); return }
            var cfg = [UInt8](repeating: 0, count: 4)
            self.pending = nil
            self.cipher = x4_start(p, Array(data), &cfg)
            guard self.cipher != nil else {
                self.clear()
                self.failed += 1
                if self.failed >= 5 {
                    self.listener?.cancel()
                    self.listener = nil
                    self.update("Too many attempts. Start sharing for a new PIN.", active: false)
                } else { self.update(self.remembered == nil ? "Incorrect PIN" : "Pairing changed. Forget this PC and pair again.") }
                return
            }
            self.failed = 0
            if self.remembered != nil {
                self.send(Data("BACK".utf8), c) {}
                self.stream(cfg, c)
                return
            }
            // The short PIN is only used for this initial authenticated exchange.
            var secret = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, secret.count, &secret) == errSecSuccess else {
                self.reject("Could not generate pairing credentials", c)
                return
            }
            let record = self.identity + Data(secret)
            self.send(Data("PAIR".utf8) + record, c) {}
            c.receive(minimumIncompleteLength: 32, maximumLength: 32) { [weak self] reply, _, _, _ in
                guard let self = self, self.peer === c, let cipher = self.cipher else { return }
                var ack = [UInt8](repeating: 0, count: 16)
                guard let reply = reply, reply.count == 32, x4_control(cipher, Array(reply), &ack) == 1,
                      ack == Array("X4CAM-TRUSTED-V3".utf8) else {
                    self.clear()
                    self.update("Ready to pair")
                    return
                }
                guard PairingStore.remember(record) else {
                    self.reject("Could not save pairing in iPhone Keychain", c)
                    return
                }
                self.remembered = record
                DispatchQueue.main.async { self.paired = true; self.code = "" }
                self.send(Data("SAVED".utf8), c) {}
                self.stream(cfg, c)
            }
            self.queue.asyncAfter(deadline: .now() + 6) {
                if self.peer === c && self.remembered == nil { self.clear(); self.update("Ready to pair") }
            }
        }
    }
    private func stream(_ cfg: [UInt8], _ c: NWConnection) {
        readControls(c)
        do { try configure(cfg, c) }
        catch { reject(error.localizedDescription, c) }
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
        guard cfg[0] < 3, [30,60].contains(cfg[1]), cfg[2] <= 2, (3...80).contains(cfg[3]) else { throw Problem("Invalid format") }
        let (w,h) = sizes[Int(cfg[0])]
        let fps = Int(cfg[1])
        let position: AVCaptureDevice.Position = cfg[2] == 1 ? .front : .back
        self.fps = fps
        let type: AVCaptureDevice.DeviceType = cfg[2] == 2 ? .builtInUltraWideCamera : .builtInWideAngleCamera
        guard let cam = AVCaptureDevice.default(type, for: .video, position: position) else { throw Problem("Camera unavailable") }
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
            if cam.isFocusModeSupported(.continuousAutoFocus) { cam.focusMode = .continuousAutoFocus }
            if cam.isExposureModeSupported(.continuousAutoExposure) { cam.exposureMode = .continuousAutoExposure }
            if cam.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { cam.whiteBalanceMode = .continuousAutoWhiteBalance }
            cam.videoZoomFactor = 1
            cam.activeVideoMinFrameDuration = CMTime(value: 1, timescale: Int32(fps))
            cam.activeVideoMaxFrameDuration = cam.activeVideoMinFrameDuration
            if let con = output.connection(with: .video) {
                if con.isVideoOrientationSupported { con.videoOrientation = .landscapeRight }
                if con.isVideoMirroringSupported { con.automaticallyAdjustsVideoMirroring = false; con.isVideoMirrored = false }
            }
        }
        device = cam
        DispatchQueue.main.async { self.zoomLevel = 1 }
        lastReport = 0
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
        queue.async { self.setZoom(factor) }
    }
    private func setZoom(_ factor: Double) {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        let value = min(max(CGFloat(factor), d.minAvailableVideoZoomFactor), d.maxAvailableVideoZoomFactor)
        d.videoZoomFactor = value
        d.unlockForConfiguration()
        DispatchQueue.main.async { self.zoomLevel = Double(value) }
    }

    private func readControls(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 32, maximumLength: 32) { [weak self] data, _, _, _ in
            guard let self = self, self.peer === c, let cipher = self.cipher else { return }
            var out = [UInt8](repeating: 0, count: 16)
            guard let data = data, data.count == 32, x4_control(cipher, Array(data), &out) == 1 else {
                self.clear()
                self.update("Waiting for desktop")
                return
            }
            let values = (0..<8).map { Int(out[2*$0]) * 256 + Int(out[2*$0+1]) }
            self.apply(values)
            self.readControls(c)
        }
    }
    private func apply(_ v: [Int]) {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        let old = previous
        previous = v
        func changed(_ mask: Int, _ range: ClosedRange<Int>) -> Bool {
            old.isEmpty || (old[0] ^ v[0]) & mask != 0 || old[range] != v[range]
        }
        handEnabled = v[0] & 8 != 0
        if !handEnabled { hits = 0; latched = false }
        if changed(1, 1...1) {
            if v[0] & 1 != 0, d.isLockingFocusWithCustomLensPositionSupported {
                d.setFocusModeLocked(lensPosition: min(1, Float(v[1])/1000), completionHandler: nil)
            } else if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
        }
        if changed(2, 2...3) {
            if v[0] & 2 != 0, d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                let color = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(max(3000,min(v[2],8000))), tint: Float(max(-100,min(100,v[3]-100))))
                var g = d.deviceWhiteBalanceGains(for: color)
                func clamp(_ x: Float) -> Float { x.isFinite ? min(d.maxWhiteBalanceGain, max(1,x)) : 1 }
                g.redGain = clamp(g.redGain)
                g.blueGain = clamp(g.blueGain)
                g.greenGain = clamp(g.greenGain)
                d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
            } else if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
        }
        if changed(4, 4...6) {
            if v[0] & 4 != 0, d.isExposureModeSupported(.custom) {
                let f = d.activeFormat
                let iso = min(f.maxISO,max(f.minISO,Float(v[5])))
                let seconds = min(f.maxExposureDuration.seconds, max(f.minExposureDuration.seconds, 1.0 / Double(max(fps, v[6]))))
                d.setExposureModeCustom(duration: CMTime(seconds: seconds, preferredTimescale: 1_000_000_000), iso: iso, completionHandler: nil)
            } else if d.isExposureModeSupported(.continuousAutoExposure) {
                d.exposureMode = .continuousAutoExposure
                let ev = min(d.maxExposureTargetBias,max(d.minExposureTargetBias,Float(v[4]-30)/10))
                d.setExposureTargetBias(ev, completionHandler: nil)
            }
        }
    }
    // Four small metadata updates per second at most, encrypted in the same stream.
    private func report(_ d: AVCaptureDevice, _ c: NWConnection) {
        var caps = 0
        if d.isLockingFocusWithCustomLensPositionSupported { caps |= 1 }
        if d.isLockingWhiteBalanceWithCustomDeviceGainsSupported { caps |= 2 }
        if d.isExposureModeSupported(.custom) { caps |= 4 }
        if d.isFocusModeSupported(.continuousAutoFocus) { caps |= 8 }
        let fmt = d.activeFormat
        let shutter = 1.0 / max(0.000001, d.exposureDuration.seconds)
        let fastest = 1.0 / max(0.000001, fmt.minExposureDuration.seconds)
        let info: [Double] = [Double(caps), Double(fmt.minISO), Double(fmt.maxISO), fastest, Double(d.iso), shutter, Double(d.lensPosition)*1000, Double(d.videoZoomFactor)*100]
        let line = info.map { String(Int($0.isFinite ? $0.rounded() : 0)) }.joined(separator: " ")
        send(Data(("STAT " + line).utf8), c) {}
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        encoder?.submit(sampleBuffer)
        let now = ProcessInfo.processInfo.systemUptime
        guard let c = peer, let d = device else { return }
        if now - lastReport >= 0.5 { lastReport = now; report(d,c) }
        guard handEnabled, now - lastSample >= 0.25, let image = CMSampleBufferGetImageBuffer(sampleBuffer),
              visionSlot.wait(timeout: .now()) == .success else { return }
        lastSample = now
        vision.async { [weak self] in
            guard let self = self else { return }
            defer { self.visionSlot.signal() }
            let gesture = Self.hand(image)
            self.queue.async {
                guard self.peer === c, self.handEnabled else { return }
                if self.candidate != gesture { self.candidate = gesture; self.hits = 0 }
                self.hits += 1
                if gesture == 0 { if self.hits >= 2 { self.latched = false }; return }
                guard !self.latched, self.hits >= 3, let camera = self.device else { return }
                self.latched = true
                self.setZoom(gesture == 2 || camera.videoZoomFactor > 1.05 ? 1 : 2)
            }
        }
    }
    private static func hand(_ image: CVPixelBuffer) -> Int {
        let req = VNDetectHumanHandPoseRequest()
        req.maximumHandCount = 1
        do {
            try VNImageRequestHandler(cvPixelBuffer: image, orientation: .up, options: [:]).perform([req])
            guard let obs = req.results?.first else { return 0 }
            let joints = try obs.recognizedPoints(.all)
            typealias J = VNHumanHandPoseObservation.JointName
            func point(_ key: J) -> CGPoint? {
                guard let p = joints[key], p.confidence > 0.45 else { return nil }
                return CGPoint(x:p.location.x * 16/9, y:p.location.y)
            }
            guard let wrist = point(.wrist) else { return 0 }
            func distance(_ a: CGPoint,_ b: CGPoint) -> CGFloat { hypot(a.x-b.x,a.y-b.y) }
            func raised(_ tip: J,_ joint: J) -> Bool? {
                guard let t = point(tip), let j = point(joint) else { return nil }
                return distance(t,wrist) > 1.18 * distance(j,wrist)
            }
            guard raised(.indexTip,.indexPIP) == true, raised(.middleTip,.middlePIP) == true,
                  let ring = raised(.ringTip,.ringPIP), let little = raised(.littleTip,.littlePIP) else { return 0 }
            if ring && little { return 1 }
            if !ring && !little, let a = point(.indexTip), let b = point(.middleTip),
               distance(a,b) > 0.18 * distance(b,wrist) { return 2 }
        } catch { return 0 }
        return 0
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
