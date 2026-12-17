@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import QuartzCore

/// Builds CoreMedia objects from the link's preview stream. Pure functions, any thread.
enum VideoSampleBuilder {
    enum BuildError: Error, Equatable {
        case noParameterSets
        case formatDescription(OSStatus)
        case blockBuffer(OSStatus)
        case sampleBuffer(OSStatus)
    }

    /// H.264 (SPS, PPS) or HEVC (VPS, SPS, PPS) parameter sets, without start codes.
    static func formatDescription(for format: VideoFormat) throws -> CMVideoFormatDescription {
        let sets = format.parameterSets.filter { !$0.isEmpty }
        guard !sets.isEmpty else { throw BuildError.noParameterSets }
        // Keep every set in one contiguous buffer so the pointers stay valid for the call.
        var joined = Data()
        var offsets: [Int] = []
        for s in sets { offsets.append(joined.count); joined.append(s) }
        let sizes = sets.map(\.count)

        var out: CMFormatDescription?
        let status: OSStatus = joined.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            let pointers = offsets.map { UnsafePointer(base + $0) }
            switch format.codec {
            case .h264:
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &out)
            case .hevc:
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &out)
            }
        }
        guard status == noErr, let out else { throw BuildError.formatDescription(status) }
        return out
    }

    /// Wraps one AVCC access unit in a sample buffer flagged to display immediately.
    static func sampleBuffer(for frame: VideoFrame, format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        let length = frame.data.count
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == kCMBlockBufferNoErr, let block else { throw BuildError.blockBuffer(status) }
        status = frame.data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: length)
        }
        guard status == kCMBlockBufferNoErr else { throw BuildError.blockBuffer(status) }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(seconds: frame.presentationTime,
                                                                      preferredTimescale: 90_000),
                                        decodeTimeStamp: .invalid)
        var size = length
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                                           formatDescription: format, sampleCount: 1,
                                           sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                           sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                           sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw BuildError.sampleBuffer(status) }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !frame.isKeyframe {
                CFDictionarySetValue(dict,
                                     Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }
}

/// Feeds the companion's preview stream into an AVSampleBufferDisplayLayer. After a format
/// change, a flush or a decode error it drops frames until the next keyframe.
@MainActor
final class CompanionPreviewRenderer {
    let layer: AVSampleBufferDisplayLayer
    private(set) var format: VideoFormat?
    private var formatDescription: CMVideoFormatDescription?
    private var waitingForKeyframe = true
    private(set) var framesEnqueued = 0
    private(set) var framesDropped = 0
    private(set) var lastError: String?

    init() {
        layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    func setFormat(_ newFormat: VideoFormat) {
        guard newFormat != format else { return }
        format = newFormat
        layer.flush()
        waitingForKeyframe = true
        do {
            formatDescription = try VideoSampleBuilder.formatDescription(for: newFormat)
            lastError = nil
        } catch {
            formatDescription = nil
            lastError = "Bad preview format: \(error)"
        }
    }

    func enqueue(_ frame: VideoFrame) {
        guard let formatDescription else { framesDropped += 1; return }
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            lastError = layer.error?.localizedDescription ?? "Preview decoder needs a flush"
            layer.flush()
            waitingForKeyframe = true
        }
        if waitingForKeyframe {
            guard frame.isKeyframe else { framesDropped += 1; return }
            waitingForKeyframe = false
        }
        do {
            let sample = try VideoSampleBuilder.sampleBuffer(for: frame, format: formatDescription)
            layer.enqueue(sample)
            framesEnqueued += 1
        } catch {
            framesDropped += 1
            lastError = "Bad preview frame: \(error)"
            layer.flush()
            waitingForKeyframe = true
        }
    }

    /// Clears the picture (e.g. on disconnect) and forgets the format.
    func reset() {
        layer.flushAndRemoveImage()
        format = nil
        formatDescription = nil
        waitingForKeyframe = true
    }
}
