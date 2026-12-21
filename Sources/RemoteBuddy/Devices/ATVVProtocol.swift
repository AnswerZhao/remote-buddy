import Foundation

enum ATVVFrameFormat: String, Equatable, Sendable {
    case rawADPCM = "raw_adpcm"
    case inBandSixByteHeader = "in_band_6b"
}

enum ATVVProtocol {
    static let serviceUUID = "AB5E0001-5A21-4F05-BC7D-AF01F617B664"
    static let transmitUUID = "AB5E0002-5A21-4F05-BC7D-AF01F617B664"
    static let audioUUID = "AB5E0003-5A21-4F05-BC7D-AF01F617B664"
    static let controlUUID = "AB5E0004-5A21-4F05-BC7D-AF01F617B664"

    static let getCapabilitiesV10 = Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x03])
    static let inBandHeaderFrameSize = 134
    static let inBandHeaderLength = 6
    /// G9N9N `A3 / 26.5` ignores Playback-mode `0C 00` but answers Capture-mode `0C 01`
    /// within ~70 ms (#370). `0x0110 / 26.2` answers `0C 00` in ~26 ms; the long delay keeps
    /// a slow link from receiving a second `MIC_OPEN`, which restarts an opening stream.
    static let captureModeOpenFallbackDelay: TimeInterval = 1.0
    /// A reason-`0x03` `AUDIO_START` this soon after the `0C 01` fallback answers it rather
    /// than reporting a physical press. Early `A3 / 26.5` samples answered in 40–70 ms, but
    /// community logs (windows#122) show delays up to ~1.5 s; a window that is too short makes
    /// the host abandon the stream while the remote enters hands-free (stuck white light).
    /// 1.5 s still sits well below the reopen and session timeouts. Physical stop is reported
    /// as `0x00` / `0x08` and the request timestamp is cleared on answer, so this does not
    /// turn a real second press into an answer.
    static let hostOpenAnswerWindow: TimeInterval = 1.5
    /// v1.0 stream id for streams opened by `MIC_OPEN` (spec 4.4, `MIC_CLOSE` / `MIC_EXTEND`).
    static let hostOpenedStreamID: UInt8 = 0x00

    enum MicrophoneMode: UInt8 {
        case playback = 0x00
        case capture = 0x01
    }

    static func inboundControlDiagnostic(_ bytes: [UInt8]) -> String? {
        guard let opcode = bytes.first, opcode != 0x0A else { return nil }
        let header = "opcode=\(String(format: "0x%02X", opcode)) bytes=\(bytes.count)"
        let knownLayout = switch opcode {
        case 0x00, 0x04, 0x0C: (1...4).contains(bytes.count)
        case 0x08: bytes.count == 1
        case 0x0B: (7...10).contains(bytes.count)
        default: false
        }
        guard knownLayout else { return "\(header) payload=unclassified" }
        let payload = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        return "\(header) payload=\(payload)"
    }

    static func supportsAudio(sampleRate: Double) -> Bool {
        sampleRate == 16_000 || sampleRate == 8_000
    }

    static func supportsFrameSize(_ size: Int) -> Bool { (1...512).contains(size) }

    static func microphoneOpen(version: UInt16, codec: UInt8, mode: MicrophoneMode = .playback) -> Data {
        if version >= 0x0100 {
            return Data([0x0C, mode.rawValue])
        }
        return Data([0x0C, 0x00, codec])
    }

    static func microphoneClose(version: UInt16, sessionID: UInt8) -> Data {
        if version >= 0x0100 {
            return Data([0x0D, sessionID])
        }
        return Data([0x0D])
    }

    static func microphoneExtend(version: UInt16, sessionID: UInt8) -> Data? {
        guard version >= 0x0100 else { return nil }
        return Data([0x0E, sessionID])
    }
}

struct ATVVCapabilities: Equatable {
    let version: UInt16
    let codecs: UInt8
    let interaction: UInt8
    let frameSize: Int
    let selectedCodec: UInt8
    let sampleRate: Double

    var frameFormat: ATVVFrameFormat {
        frameSize == ATVVProtocol.inBandHeaderFrameSize ? .inBandSixByteHeader : .rawADPCM
    }

    static func parse(_ data: Data, allowingLegacyLayout: Bool = true) -> ATVVCapabilities? {
        let bytes = Array(data)
        guard bytes.count >= 7, bytes[0] == 0x0B else { return nil }

        let version = UInt16(bytes[1]) << 8 | UInt16(bytes[2])
        var codecs: UInt8
        var interaction: UInt8

        if version >= 0x0100 {
            codecs = bytes[3]
            interaction = bytes[4]
            if allowingLegacyLayout, codecs == 0, bytes.count >= 9, bytes[4] & 0x03 != 0 {
                codecs = bytes[4]
                interaction = 0x03
            }
        } else {
            guard bytes.count >= 9 else { return nil }
            codecs = bytes[4]
            interaction = 0
        }

        let frameSize = Int(bytes[5]) << 8 | Int(bytes[6])
        let selectedCodec: UInt8 = codecs & 0x02 != 0 ? 0x02 : (codecs & 0x01 != 0 ? 0x01 : 0x00)
        let sampleRate: Double = selectedCodec == 0x02 ? 16_000 : (selectedCodec == 0x01 ? 8_000 : 0)
        return ATVVCapabilities(
            version: version,
            codecs: codecs,
            interaction: interaction,
            frameSize: frameSize == 0 ? 120 : frameSize,
            selectedCodec: selectedCodec,
            sampleRate: sampleRate
        )
    }
}

final class IMAADPCMDecoder {
    private static let stepTable = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
        34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130,
        143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449,
        494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411,
        1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026,
        4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442,
        11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623,
        27086, 29794, 32767,
    ]
    private static let indexTable = [-1, -1, -1, -1, 2, 4, 6, 8]

    private(set) var predictor = 0
    private(set) var stepIndex = 0

    // Supported remotes (RC001/RC003/G9N9N/T1-Remote) encode high-nibble-first ADPCM.

    func reset(predictor: Int = 0, stepIndex: Int = 0) {
        self.predictor = min(32_767, max(-32_768, predictor))
        self.stepIndex = min(88, max(0, stepIndex))
    }

    func decode(_ data: Data) -> [Int16] {
        var samples: [Int16] = []
        samples.reserveCapacity(data.count * 2)
        for byte in data {
            samples.append(decodeNibble(Int(byte >> 4)))
            samples.append(decodeNibble(Int(byte & 0x0F)))
        }
        return samples
    }

    private func decodeNibble(_ nibble: Int) -> Int16 {
        let step = Self.stepTable[stepIndex]
        var difference = step >> 3
        if nibble & 1 != 0 { difference += step >> 2 }
        if nibble & 2 != 0 { difference += step >> 1 }
        if nibble & 4 != 0 { difference += step }

        predictor += nibble & 8 != 0 ? -difference : difference
        predictor = min(32_767, max(-32_768, predictor))
        stepIndex += Self.indexTable[nibble & 7]
        stepIndex = min(88, max(0, stepIndex))
        return Int16(predictor)
    }
}

final class PCMPostprocessor {
    private var previous: Int?
    private var preceding: Int?
    private var cachedGainDB: Double?
    private var cachedLinearGain: Double = 1.0

    func reset() {
        previous = nil
        preceding = nil
    }

    private func linearGain(for gainDB: Double) -> Double {
        let finiteGainDB = gainDB.isFinite ? gainDB : 0
        if cachedGainDB == finiteGainDB {
            return cachedLinearGain
        }
        let gain = pow(10.0, min(24.0, max(-24.0, finiteGainDB)) / 20.0)
        cachedGainDB = finiteGainDB
        cachedLinearGain = gain
        return gain
    }

    // Causal binomial FIR, with one-sample delay. History crosses BLE frame boundaries.
    func process(_ input: [Int16], gainDB: Double) -> [Int16] {
        guard !input.isEmpty else { return [] }
        let gain = linearGain(for: gainDB)
        var output: [Int16] = []
        output.reserveCapacity(input.count)
        for sample in input {
            let value = Int(sample)
            let last = previous ?? value
            let beforeLast = preceding ?? last
            let filtered = (beforeLast + 2 * last + value) >> 2
            preceding = last
            previous = value
            let scaled = Int((Double(filtered) * gain).rounded())
            output.append(Int16(min(32_767, max(-32_768, scaled))))
        }
        return output
    }
}

/// A control sync arriving during a partial frame takes effect at the next boundary.
final class ATVVAudioDecoder {
    func resetPeripheral() {
        reset()
    }

    private(set) var isStreaming = false

    @discardableResult
    func beginStream() -> Bool {
        guard !isStreaming else { return false }
        reset()
        isStreaming = true
        return true
    }

    let decoder = IMAADPCMDecoder()
    private var accumulator = FrameAccumulator()
    private let postprocessor = PCMPostprocessor()
    private var pendingSync: (predictor: Int, stepIndex: Int)?
    private var framesBeforeSync = 0
    private var lastUpsampleInput: Int?
    var pendingByteCount: Int { accumulator.pending.count }

    func synchronize(predictor: Int, stepIndex: Int) {
        pendingSync = (predictor, stepIndex)
        framesBeforeSync = accumulator.pending.isEmpty ? 0 : 1
    }

    func reset() {
        isStreaming = false
        accumulator.reset()
        pendingSync = nil
        framesBeforeSync = 0
        lastUpsampleInput = nil
        decoder.reset()
        postprocessor.reset()
    }

    func append(
        _ data: Data,
        frameSize: Int,
        sampleRate: Double = 16_000,
        frameFormat: ATVVFrameFormat? = nil,
        gainDB: Double
    ) -> [[Int16]] {
        let resolvedFormat = frameFormat
            ?? (frameSize == ATVVProtocol.inBandHeaderFrameSize ? .inBandSixByteHeader : .rawADPCM)
        return accumulator.append(data, frameSize: frameSize).compactMap { frame in
            decodeFrame(frame, format: resolvedFormat, sampleRate: sampleRate, gainDB: gainDB)
        }
    }

    func flush(
        frameSize: Int,
        sampleRate: Double = 16_000,
        frameFormat: ATVVFrameFormat? = nil,
        gainDB: Double
    ) -> [Int16]? {
        guard let frame = accumulator.flush(frameSize: frameSize) else { return nil }
        let resolvedFormat = frameFormat
            ?? (frameSize == ATVVProtocol.inBandHeaderFrameSize ? .inBandSixByteHeader : .rawADPCM)
        return decodeFrame(frame, format: resolvedFormat, sampleRate: sampleRate, gainDB: gainDB)
    }

    private func decodeFrame(
        _ frame: Data,
        format: ATVVFrameFormat,
        sampleRate: Double,
        gainDB: Double
    ) -> [Int16]? {
        let rawPCM: [Int16]
        switch format {
        case .inBandSixByteHeader:
            guard frame.count > ATVVProtocol.inBandHeaderLength else { return nil }
            let start = frame.startIndex
            let predictorBits = UInt16(frame[start + 3]) << 8 | UInt16(frame[start + 4])
            let predictor = Int(Int16(bitPattern: predictorBits))
            let stepIndex = Int(frame[start + 5])
            decoder.reset(predictor: predictor, stepIndex: stepIndex)
            rawPCM = decoder.decode(frame.dropFirst(ATVVProtocol.inBandHeaderLength))
        case .rawADPCM:
            if let sync = pendingSync, framesBeforeSync == 0 {
                decoder.reset(predictor: sync.predictor, stepIndex: sync.stepIndex)
                pendingSync = nil
            }
            if framesBeforeSync > 0 { framesBeforeSync -= 1 }
            rawPCM = decoder.decode(frame)
        }
        let pcm = sampleRate == 8_000 ? upsample8kTo16k(rawPCM) : rawPCM
        return postprocessor.process(pcm, gainDB: gainDB)
    }

    private func upsample8kTo16k(_ samples: [Int16]) -> [Int16] {
        guard !samples.isEmpty else { return [] }
        var output: [Int16] = []
        output.reserveCapacity(samples.count * 2)
        for sample in samples {
            let current = Int(sample)
            let midpoint = lastUpsampleInput.map { ($0 + current) / 2 } ?? current
            output.append(Int16(midpoint))
            output.append(sample)
            lastUpsampleInput = current
        }
        return output
    }
}

struct FrameAccumulator {
    private(set) var pending = Data()

    mutating func append(_ data: Data, frameSize: Int) -> [Data] {
        guard ATVVProtocol.supportsFrameSize(frameSize) else { return [] }
        pending.append(data)
        guard pending.count >= frameSize else { return [] }
        let frameCount = pending.count / frameSize
        var frames: [Data] = []
        frames.reserveCapacity(frameCount)
        var offset = pending.startIndex
        for _ in 0..<frameCount {
            let end = offset + frameSize
            frames.append(pending.subdata(in: offset..<end))
            offset = end
        }
        // Copy only after consuming frames, rebasing the remainder without an
        // intermediate Array or retaining the consumed batch's storage.
        pending = offset == pending.endIndex ? Data() : pending.subdata(in: offset..<pending.endIndex)
        return frames
    }

    mutating func flush(frameSize: Int) -> Data? {
        guard !pending.isEmpty else { return nil }
        guard ATVVProtocol.supportsFrameSize(frameSize) else {
            pending = Data()
            return nil
        }
        let frame = pending
        pending = Data()
        return frame
    }

    mutating func reset() {
        pending = Data()
    }
}
