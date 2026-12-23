import AVFoundation
import CoreAudio
import Darwin
import Foundation

/// A separate, mixer-free graph. Only lossless stereo streams of known precision
/// are eligible. These checks cannot observe processing inside a USB device.
final class DirectPCM {
    typealias Failure = ExclusiveDevice.Failure
    let graph = AVAudioEngine()
    let source = AVAudioPlayerNode()
    let device: AudioDeviceID
    let rate: Double
    // Keep the player timeline in source frames. Only the output node may convert.
    private(set) var outputRate: Double = 0
    var resampled: Bool { rate != outputRate }
    private static func khz(_ hz: Double) -> String {
        let value = hz / 1000
        return value == value.rounded() ? String(Int(value)) : String(value)
    }
    var routeLabel: String {
        if resampled { return "Resampled · \(Self.khz(rate)) → \(Self.khz(outputRate)) kHz" }
        return "Direct PCM · \(Self.khz(rate)) kHz"
    }
    let bits: Int
    let file: AVAudioFile
    private var stream = AudioStreamID(0)

    static func precision(_ f: AVAudioFile) throws -> Int {
        let s = f.fileFormat.streamDescription.pointee
        switch s.mFormatID {
        case kAudioFormatLinearPCM:
            guard s.mFormatFlags & kAudioFormatFlagIsFloat == 0 else {
                throw Failure("Choose a stereo integer PCM, ALAC or FLAC file.")
            }
            return Int(s.mBitsPerChannel)
        case kAudioFormatAppleLossless:
            switch s.mFormatFlags {
            case 1: return 16
            case 2: return 20
            case 3: return 24
            case 4: return 32
            default: return Int(s.mBitsPerChannel)
            }
        case kAudioFormatFLAC:
            // Native FLAC STREAMINFO, bits 27..23 of the packed rate/channels/depth/sample-count field.
            let h = try FileHandle(forReadingFrom: f.url)
            defer { try? h.close() }
            if let bytes = try h.read(upToCount: 42), bytes.count == 42,
               bytes.prefix(4) == Data("fLaC".utf8), bytes[4] & 127 == 0,
               bytes[5] == 0, bytes[6] == 0, bytes[7] == 34 {
                return (Int(bytes[20] & 1) << 4) + Int(bytes[21] >> 4) + 1
            }
            return Int(s.mBitsPerChannel)
        default:
            throw Failure("Choose lossless PCM, FLAC or ALAC. MP3 and AAC require normal mode.")
        }
    }

    static func outputStream(_ id: AudioDeviceID) throws -> AudioStreamID {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        var value: AudioStreamID = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr,
              size == UInt32(MemoryLayout<AudioStreamID>.size),
              AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr,
              value != 0 else { throw Failure("Select a DAC with one stereo output stream.") }
        return value
    }

    static func format(_ stream: AudioStreamID, _ key: AudioObjectPropertySelector) throws -> AudioStreamBasicDescription {
        var a = AudioObjectPropertyAddress(mSelector: key, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var s = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(stream, &a, 0, nil, &size, &s) == noErr,
              size == UInt32(MemoryLayout<AudioStreamBasicDescription>.size) else {
            throw Failure("Cannot read the DAC stream format.")
        }
        return s
    }

    func verify() throws {
        guard graph.outputNode.auAudioUnit.deviceID == device,
              try ExclusiveDevice.owner(device) == getpid(),
              try Self.outputStream(device) == stream else { throw Failure("Exclusive USB route changed.") }
        for key in [kAudioStreamPropertyPhysicalFormat, kAudioStreamPropertyVirtualFormat] {
            let s = try Self.format(stream, key)
            guard s.mFormatID == kAudioFormatLinearPCM, s.mChannelsPerFrame == 2 else {
                throw Failure("The DAC must expose stereo PCM.")
            }
            guard s.mSampleRate == outputRate else {
                throw Failure("DAC stream rates disagree or changed. Check the output and press Play again.")
            }
            let floating = (s.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            guard (floating ? s.mBitsPerChannel >= 32 : Int(s.mBitsPerChannel) >= bits) else {
                throw Failure("The output has insufficient precision for this \(bits)-bit track.")
            }
        }
        let hw = graph.outputNode.outputFormat(forBus: 0)
        guard hw.channelCount == 2, hw.sampleRate == outputRate else {
            throw Failure("The engine and DAC formats disagree.")
        }
    }

    init(file f: AVAudioFile, device id: AudioDeviceID, allowConversion: Bool = false) throws {
        self.file = f
        self.device = id
        rate = f.processingFormat.sampleRate
        bits = try Self.precision(f)
        guard [16,20,24].contains(bits), f.processingFormat.commonFormat == .pcmFormatFloat32,
              f.processingFormat.channelCount == 2, f.fileFormat.channelCount == 2,
              rate.isFinite, rate > 0, rate <= 1_000_000, rate == f.fileFormat.sampleRate else {
            throw Failure("Requires verified 16, 20 or 24-bit stereo lossless audio.")
        }
        guard ExclusiveDevice.transport(id) == "USB", try ExclusiveDevice.owner(id) == getpid() else {
            throw Failure("Exclusive USB access is required.")
        }
        stream = try Self.outputStream(id)
        try graph.outputNode.auAudioUnit.setDeviceID(id)
        outputRate = try Self.format(stream, kAudioStreamPropertyPhysicalFormat).mSampleRate
        guard outputRate.isFinite, outputRate > 0, outputRate <= 1_000_000 else {
            throw Failure("Cannot determine the DAC sample rate.")
        }
        guard !resampled || allowConversion else {
            throw Failure("Track \(Self.khz(rate)) kHz • DAC \(Self.khz(outputRate)) kHz. Enable sample-rate conversion in Options → Sound or choose a matching track.")
        }
        try verify()
        if resampled {
            // Request the highest render quality. The underlying unit controls support.
            graph.outputNode.auAudioUnit.renderQuality = 127
        }
        graph.attach(source)
        // AVAudioOutputNode converts only when its input and hardware rates differ.
        graph.connect(source, to: graph.outputNode, format: f.processingFormat)
        graph.prepare()
        try graph.start()
        do {
            try verify()
            let input = graph.outputNode.inputFormat(forBus: 0)
            let output = source.outputFormat(forBus: 0)
            guard input.channelCount == 2, input.sampleRate == rate,
                  output.channelCount == 2, output.sampleRate == rate else {
                throw Failure("Direct graph format mismatch.")
            }
        } catch { graph.stop(); throw error }
    }

    func stop() {
        source.stop()
        graph.stop()
    }
}
