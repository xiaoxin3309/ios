import AVFoundation
import CoreFoundation
import CoreMedia
import UIKit
import VideoToolbox

/// Hosts an `AVSampleBufferDisplayLayer` and accepts H.264/HEVC access units in
/// Annex-B form straight from the QDSK stream.
///
/// Replaces the decode-and-copy path (`VTDecompressionSessionDecodeFrame` →
/// wait → `VTCreateCGImageFromCVPixelBuffer` → main queue → `CALayer.contents`)
/// for the remote picture: the old path copied every pixel buffer twice and
/// tied delivery to the main run loop. Here the layer is fed a `CMSampleBuffer`
/// and does hardware decode + compositing on its own queues; the main thread
/// only lays the view out. Parameter sets travel in-band with each keyframe, so
/// the format description is (re)built there, exactly like `QDSKVideoDecoder`.
final class QDSKVideoLayerView: UIView {

    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    private var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    /// Guards the display layer and the format state: `enqueue` runs on the
    /// connection's decode queue, `reset` on the main thread.
    private let lock = NSLock()
    private var formatDescription: CMVideoFormatDescription?
    private var formatCodec: UInt16 = 0xFFFF
    private var waitingForKeyframe = true
    private var enqueuedCount = 0
    private var droppedCount = 0
    private var failureCount = 0
    private var enqueueNanos: UInt64 = 0

    var onLog: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        isOpaque = true
        backgroundColor = .black
        isUserInteractionEnabled = false
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.isHidden = true
    }

    /// Feeds one access unit. Safe to call from any thread.
    func enqueue(annexB: Data, isKeyframe: Bool, codec: UInt16) {
        lock.lock()
        defer { lock.unlock() }

        let start = DispatchTime.now().uptimeNanoseconds
        if displayLayer.status == .failed {
            displayLayer.flush()
            formatDescription = nil
            waitingForKeyframe = true
            failureCount += 1
            if failureCount <= 3 || failureCount % 50 == 0 {
                report("display layer failed (total=\(failureCount)); flushed, waiting for keyframe")
            }
        }
        if waitingForKeyframe && !isKeyframe {
            droppedCount += 1
            return
        }
        if isKeyframe {
            // Every keyframe carries its parameter sets; rebuilding here also
            // covers a mid-stream resolution/codec change without a reconnect.
            if let description = QDSKVideoDecoder.makeFormatDescription(from: annexB, codec: codec) {
                if formatDescription == nil || formatCodec != codec || !CFEqual(formatDescription!, description) {
                    formatDescription = description
                    formatCodec = codec
                    if enqueuedCount == 0 {
                        report("format ready codec=\(codec == QDSKHelloInfo.codecHEVC ? "hevc" : "h264")")
                    }
                }
            }
        }
        guard let description = formatDescription else { return }
        guard let sample = Self.makeSampleBuffer(annexB: annexB, formatDescription: description) else { return }

        // Show the frame as soon as it is decoded instead of chasing a wall
        // clock: the stream's timestamps are not presentation times we control.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        displayLayer.enqueue(sample)
        waitingForKeyframe = false
        enqueuedCount += 1
        enqueueNanos += DispatchTime.now().uptimeNanoseconds - start
        if enqueuedCount == 1 || enqueuedCount % 300 == 0 {
            let avgMs = Double(enqueueNanos) / Double(enqueuedCount) / 1_000_000.0
            report("enqueued=\(enqueuedCount) dropped=\(droppedCount) failures=\(failureCount) avgEnqueueMs=\(String(format: "%.2f", avgMs))")
        }
    }

    /// Clears the picture and format state (disconnect, viewport change).
    /// Safe to call from any thread.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        displayLayer.flushAndRemoveImage()
        formatDescription = nil
        formatCodec = 0xFFFF
        waitingForKeyframe = true
        enqueuedCount = 0
        droppedCount = 0
    }

    private func report(_ message: String) {
        let log = onLog
        DispatchQueue.main.async {
            log?("[VideoLayer] \(message)")
        }
    }

    private static func makeSampleBuffer(annexB: Data,
                                         formatDescription: CMVideoFormatDescription) -> CMSampleBuffer? {
        // The format description declares 4-byte AVCC lengths; the wire is
        // Annex-B, so convert exactly as `QDSKVideoDecoder.decode` does.
        guard let avcc = QDSKVideoDecoder.annexBToAVCC(annexB) else { return nil }

        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer)
        guard status == kCMBlockBufferNoErr, let block = blockBuffer else { return nil }

        status = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base,
                                                 blockBuffer: block,
                                                 offsetIntoDestination: 0,
                                                 dataLength: avcc.count)
        }
        guard status == kCMBlockBufferNoErr else { return nil }

        var sampleSize = avcc.count
        var sampleBuffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer)
        guard status == kCMBlockBufferNoErr else { return nil }
        return sampleBuffer
    }
}
