import Foundation

enum VoicePlaybackQueueCapacity {
    static let maximumSamples = 8_000
    static let maximumPreRollSamples = 80_000
    // Return playback capacity every 20 ms rather than waiting for a whole
    // half-second pre-roll block plus output/callback latency to finish.
    static let maximumChunkSamples = 320

    static func admits(pending: Int, incoming: Int, pendingPreRoll: Int = 0, isPreRoll: Bool = false,
        preRollBudget: Int = 0) -> Bool {
        guard pending >= 0, pendingPreRoll >= 0, pendingPreRoll <= pending,
              pendingPreRoll <= maximumPreRollSamples, incoming > 0 else { return false }
        guard (0...maximumPreRollSamples).contains(preRollBudget) else { return false }
        let budget = max(preRollBudget, pendingPreRoll)
        if isPreRoll {
            guard incoming <= maximumPreRollSamples - pendingPreRoll else { return false }
            return pending <= maximumSamples + max(budget, pendingPreRoll + incoming) - incoming
        }
        // A pre-roll backlog creates an equivalent live backlog while FIFO playback
        // consumes it. Keep that reservation until the entire queue drains.
        return pending <= maximumSamples + budget && incoming <= maximumSamples + budget - pending
    }

    static func chunks(_ samples: [Int16]) -> [[Int16]] {
        guard !samples.isEmpty else { return [] }
        if samples.count <= maximumChunkSamples {
            return [samples]
        }
        var result: [[Int16]] = []
        result.reserveCapacity((samples.count + maximumChunkSamples - 1) / maximumChunkSamples)
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + maximumChunkSamples)
            result.append(Array(samples[offset..<end]))
            offset = end
        }
        return result
    }
}

enum PCMNormalization {
    static func sample(_ value: Int16) -> Float {
        Float(value) / 32768.0
    }
}


/// Prime the running player once per utterance. Let two 20 ms Bluetooth
/// batches accumulate while it plays silence. Existing audio counts as lead.
struct VoicePlaybackStartup {
    private var delivery: Int?
    private var playback: UInt64?

    mutating func leadSamples(delivery: Int, playback: UInt64, pending: Int, incoming: Int) -> Int {
        guard self.delivery != delivery || self.playback != playback else { return 0 }
        self.delivery = delivery
        self.playback = playback
        let batch = VoicePlaybackQueueCapacity.maximumChunkSamples
        return max(0, 2 * batch - pending - max(0, incoming - batch))
    }
}
