import Foundation

/// A spoken phrase sent in test calls, stored as 8 kHz µ-law (see
/// scripts/make-voice.swift, which writes VoicePrompts.swift).
struct VoicePrompt: Sendable {
    /// Linear samples, 8 kHz.
    let samples: [Int16]

    init(uLawBase64 parts: [String]) {
        let data = Data(base64Encoded: parts.joined()) ?? Data()
        samples = data.map { G711.linear(uLaw: $0) }
    }

    var duration: TimeInterval { Double(samples.count) / 8000 }
}
