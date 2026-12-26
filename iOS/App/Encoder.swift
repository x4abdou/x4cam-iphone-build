import Foundation
import AVFoundation
import VideoToolbox

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

final class Encoder {
    private var session: VTCompressionSession?
    private let duration: CMTime
    private let slots = DispatchSemaphore(value: 4)
    var deliver: ((Data, @escaping () -> Void) -> Void)?
    var fail: ((String) -> Void)?

    init(width: Int32, height: Int32, fps: Int, rate: Int) throws {
        duration = CMTime(value: 1, timescale: Int32(fps))
        var output: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: width, height: height,
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &output)
        guard status == noErr, let enc = output else { throw Problem("H.264 encoder unavailable (\(status))") }
        session = enc
        let settings: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: rate * 1_000_000,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps,
            kVTCompressionPropertyKey_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        ]
        guard VTSessionSetProperties(enc, propertyDictionary: settings as CFDictionary) == noErr,
              VTCompressionSessionPrepareToEncodeFrames(enc) == noErr else {
            VTCompressionSessionInvalidate(enc)
            throw Problem("Unsupported encoder configuration. Try 1080p at 30 fps.")
        }
    }
    deinit { if let enc = session { VTCompressionSessionInvalidate(enc) } }

    func submit(_ frame: CMSampleBuffer) {
        // Backpressure drops unencoded frames only. Never discard a dependent H.264 packet.
        guard let enc = session, let image = CMSampleBufferGetImageBuffer(frame),
              slots.wait(timeout: .now()) == .success else { return }
        let gate = slots
        let status = VTCompressionSessionEncodeFrame(enc, imageBuffer: image,
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(frame),
            duration: duration, frameProperties: nil, infoFlagsOut: nil) { [weak self] code, flags, sample in
            guard let self = self else { gate.signal(); return }
            if flags.contains(.frameDropped) { gate.signal(); return }
            guard code == noErr, let sample = sample, let data = Self.annexB(sample),
                  let deliver = self.deliver else {
                gate.signal()
                self.fail?("Video encoding failed (\(code))")
                return
            }
            deliver(data) { gate.signal() }
        }
        if status != noErr { gate.signal(); fail?("Cannot encode this format (\(status))") }
    }

    private static func annexB(_ sample: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sample),
              let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(capacity: length + 128)
        let prefix: [UInt8] = [0,0,0,1]
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let sync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        var header: Int32 = 0
        var count = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
            parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: &header) == noErr, (1...4).contains(header) else { return nil }
        if sync {
            for i in 0..<count {
                var p: UnsafePointer<UInt8>?
                var n = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i,
                    parameterSetPointerOut: &p, parameterSetSizeOut: &n,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                    let p = p else { return nil }
                data.append(contentsOf: prefix)
                data.append(p, count: n)
            }
        }
        var packet = [UInt8](repeating: 0, count: length)
        let result = packet.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard result == noErr else { return nil }
        var offset = 0
        while offset < length {
            guard offset + Int(header) <= length else { return nil }
            var n = 0
            for _ in 0..<Int(header) { n = (n << 8) | Int(packet[offset]); offset += 1 }
            guard n > 0, n <= length - offset else { return nil }
            data.append(contentsOf: prefix)
            data.append(contentsOf: packet[offset..<(offset+n)])
            offset += n
        }
        return data.isEmpty ? nil : data
    }
}
