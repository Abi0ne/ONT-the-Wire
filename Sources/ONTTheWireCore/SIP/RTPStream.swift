import Foundation
import os

/// What a test call sends and listens for.
enum RTPProgram: Sendable {
    /// Manual test calls: `prompt`, then an echo of what the other side
    /// says; with `announceSpeech`, "test ricezione OK" the first time they
    /// speak (outgoing calls: the trunk hears them).
    case echo(VoicePrompt, announceSpeech: Bool)
    /// Automatic acceptance test, the leg that placed the call: sends marker
    /// beeps until the other leg answers with its tone, then stays silent.
    case selfTestCaller
    /// Automatic acceptance test, the leg that received the call: waits for
    /// the caller's beeps, then answers with a tone and `prompt`.
    case selfTestCallee(VoicePrompt)
}

/// Milestones of the acceptance test.
enum RTPEvent: Sendable {
    /// Callee: the caller's beeps arrived (caller → callee audio works).
    case heardCaller
    /// Caller: the callee's tone arrived (callee → caller audio works).
    case heardCallee
    /// Callee: its phrase has been sent entirely.
    case finishedSpeaking
}

/// Audio of a test call (RFC 3550), one packet every 20 ms; the remote
/// address follows the first packet received (symmetric RTP, needed behind
/// NAT). The acceptance test recognises the other leg by tones at distinct
/// frequencies, which survive transcoding (G.711, G.729) far better than a
/// spoken phrase; the callee's phrase follows its tone for whoever listens.
final class RTPStream: @unchecked Sendable {
    struct Stats: Equatable, Sendable {
        var sent = 0
        var received = 0
        /// Highest received level, dBFS.
        var peakLevel: Double?
        var source: String?
    }

    static let frameSamples = 160
    private static let maxEchoBacklog = 25
    /// Marker tones (Hz): exact Goertzel bins for 160-sample frames.
    static let callerTone = 1000.0
    static let calleeTone = 1500.0
    /// Consecutive 20 ms frames a tone must last to count.
    private static let toneFrames = 3
    /// Speech that triggers "test ricezione OK" in the echo test: 200 ms
    /// above about -40 dBFS.
    private static let speechFrames = 10
    private static let speechRMS = 330.0

    let localPort: UInt16
    let program: RTPProgram

    private let queue = DispatchQueue(label: "it.ontthewire.sip.rtp")
    private var socket: UDPSocket!
    private var timer: DispatchSourceTimer?
    private let statsLock = OSAllocatedUnfairLock(initialState: Stats())
    private let monitorLock = OSAllocatedUnfairLock<(@Sendable ([Int16]) -> Void)?>(initialState: nil)
    private let onEvent: @Sendable (RTPEvent) -> Void

    // Confined to `queue`.
    private var remote: UDPEndpoint?
    private var latched = false
    private var codec: RTPCodec = .pcma
    private var sequence = UInt16.random(in: 0...UInt16.max)
    private var timestamp = UInt32.random(in: 0...UInt32.max)
    private let ssrc = UInt32.random(in: 0...UInt32.max)
    private var firstPacket = true
    private var phase = 0.0
    /// Samples queued for sending (phrases, tones, pauses).
    private var outgoing: [Int16] = []
    private var echo: [[Int16]] = []
    private var toneRun = 0
    private var speechRun = 0
    private var heardCaller = false
    private var heardCallee = false
    private var receiveAnnounced = false
    private var finishedSpeaking = false

    init(interface: String?, program: RTPProgram = .echo(.transmitOK, announceSpeech: true), onEvent: @escaping @Sendable (RTPEvent) -> Void = { _ in }) throws {
        self.program = program
        self.onEvent = onEvent
        // Even ports in the usual RTP range.
        let ports = (0..<8).map { _ in UInt16(2 * Int.random(in: 20_000...29_999)) }
        var receive: ((Data, UDPEndpoint) -> Void)?
        socket = try UDPSocket(interface: interface, preferredPorts: ports, queue: queue) { data, from in
            receive?(data, from)
        }
        localPort = socket.localPort
        receive = { [weak self] data, from in self?.receive(data, from: from) }
    }

    var stats: Stats { statsLock.withLock { $0 } }

    /// Receives the decoded audio from the other side (20 ms at a time, on
    /// the RTP queue), for listening on the Mac; nil stops it.
    func setMonitor(_ monitor: (@Sendable ([Int16]) -> Void)?) {
        monitorLock.withLock { $0 = monitor }
    }

    func start(remote: UDPEndpoint, codec: RTPCodec) {
        queue.async { [weak self] in
            guard let self else { return }
            self.remote = remote
            self.codec = codec
            guard self.timer == nil else { return }
            switch self.program {
            case .echo(let prompt, _):
                // A short pause, so the first syllable is not lost while the
                // other side's audio path opens.
                self.outgoing = Self.silence(0.3) + prompt.samples
            case .selfTestCaller, .selfTestCallee:
                self.outgoing = Self.silence(0.2)
            }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    /// Updates the remote media after a re-INVITE or a late answer.
    func update(remote: UDPEndpoint, codec: RTPCodec) {
        queue.async {
            if !self.latched { self.remote = remote }
            self.codec = codec
        }
    }

    func stop() {
        setMonitor(nil)
        queue.sync {
            timer?.cancel()
            timer = nil
            socket.close()
        }
    }

    // MARK: Sending

    private func tick() {
        guard let remote else { return }
        if outgoing.isEmpty { refill() }
        let frame: [Int16]
        if outgoing.isEmpty {
            frame = !echo.isEmpty && isEcho ? echo.removeFirst() : Self.silence(0.02)
        } else {
            let count = min(Self.frameSamples, outgoing.count)
            frame = Array(outgoing[0..<count]) + Array(repeating: 0, count: Self.frameSamples - count)
            outgoing.removeFirst(count)
            echo.removeAll() // never echo over a phrase
        }
        if outgoing.isEmpty, case .selfTestCallee = program, heardCaller, !finishedSpeaking {
            finishedSpeaking = true
            onEvent(.finishedSpeaking)
        }

        var packet = Data(capacity: 12 + frame.count)
        packet.append(0x80)
        packet.append(UInt8(codec.payloadType) | (firstPacket ? 0x80 : 0))  // marker on the first packet
        firstPacket = false
        packet.append(contentsOf: withUnsafeBytes(of: sequence.bigEndian, Array.init))
        packet.append(contentsOf: withUnsafeBytes(of: timestamp.bigEndian, Array.init))
        packet.append(contentsOf: withUnsafeBytes(of: ssrc.bigEndian, Array.init))
        packet.append(contentsOf: frame.map { G711.encode($0, codec) })
        socket.send(packet, to: remote)
        sequence &+= 1
        timestamp &+= UInt32(frame.count)
        statsLock.withLock { $0.sent += 1 }
    }

    private var isEcho: Bool { if case .echo = program { return true }; return false }

    /// What to send when the queue runs dry.
    private func refill() {
        if case .selfTestCaller = program, !heardCallee {
            // Beeps until the callee answers: 200 ms on, 100 ms off.
            outgoing = tone(Self.callerTone, seconds: 0.2) + Self.silence(0.1)
        }
    }

    // MARK: Receiving

    private func receive(_ data: Data, from source: UDPEndpoint) {
        guard let (payloadType, payload) = Self.parse(data) else { return }
        // Symmetric RTP: answer where the audio comes from.
        if !latched {
            latched = true
            remote = source
        }
        guard payloadType == codec.payloadType, !payload.isEmpty else { return }
        let samples = payload.map { G711.decode($0, codec) }
        monitorLock.withLock { $0 }?(samples)

        let peak = samples.reduce(0) { max($0, abs(Int($1))) }
        let level = peak > 0 ? 20 * log10(Double(peak) / 32768) : -96
        statsLock.withLock { stats in
            stats.received += 1
            stats.peakLevel = max(stats.peakLevel ?? -96, level)
            stats.source = source.description
        }

        switch program {
        case .echo(_, let announceSpeech):
            if outgoing.isEmpty {
                echo.append(samples)
                if echo.count > Self.maxEchoBacklog { echo.removeFirst(echo.count - Self.maxEchoBacklog) }
            }
            speechRun = Self.rms(samples) > Self.speechRMS ? speechRun + 1 : 0
            if announceSpeech, speechRun >= Self.speechFrames, !receiveAnnounced {
                receiveAnnounced = true
                outgoing += Self.silence(0.2) + VoicePrompt.receiveOK.samples
            }
        case .selfTestCallee(let prompt):
            if !heardCaller, detect(Self.callerTone, in: samples) {
                heardCaller = true
                toneRun = 0
                outgoing = tone(Self.calleeTone, seconds: 0.4) + Self.silence(0.15) + prompt.samples
                onEvent(.heardCaller)
            }
        case .selfTestCaller:
            if !heardCallee, detect(Self.calleeTone, in: samples) {
                heardCallee = true
                toneRun = 0
                outgoing = [] // stop beeping: the callee speaks now
                onEvent(.heardCallee)
            }
        }
    }

    /// Whether `frequency` dominates this frame and the ones before it.
    private func detect(_ frequency: Double, in samples: [Int16]) -> Bool {
        toneRun = Self.toneRatio(frequency, in: samples) > 0.5 && Self.rms(samples) > 200 ? toneRun + 1 : 0
        return toneRun >= Self.toneFrames
    }

    // MARK: Signal helpers

    /// Share of the frame's energy at `frequency` (Goertzel): about 1 for a
    /// pure tone, near 0 for speech, noise or another tone.
    static func toneRatio(_ frequency: Double, in samples: [Int16]) -> Double {
        let n = Double(samples.count)
        guard n > 0 else { return 0 }
        let coefficient = 2 * cos(2 * .pi * frequency / 8000)
        var s1 = 0.0, s2 = 0.0, energy = 0.0
        for sample in samples {
            let x = Double(sample)
            let s0 = x + coefficient * s1 - s2
            s2 = s1
            s1 = s0
            energy += x * x
        }
        guard energy > 0 else { return 0 }
        let power = s1 * s1 + s2 * s2 - coefficient * s1 * s2
        return power / (energy * n / 2)
    }

    static func rms(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        return (samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)).squareRoot()
    }

    static func silence(_ seconds: Double) -> [Int16] {
        Array(repeating: 0, count: Int(seconds * 8000))
    }

    /// A tone at about -12 dBFS, continuous in phase across calls.
    private func tone(_ frequency: Double, seconds: Double) -> [Int16] {
        (0..<Int(seconds * 8000)).map { _ in
            defer { phase = (phase + 2 * .pi * frequency / 8000).truncatingRemainder(dividingBy: 2 * .pi) }
            return Int16(8000 * sin(phase))
        }
    }

    /// Payload type and payload of an RTP packet, skipping CSRCs, header
    /// extension and padding.
    static func parse(_ data: Data) -> (Int, Data)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, bytes[0] >> 6 == 2 else { return nil }
        var offset = 12 + Int(bytes[0] & 0x0F) * 4
        if bytes[0] & 0x10 != 0 {
            guard bytes.count >= offset + 4 else { return nil }
            offset += 4 + (Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])) * 4
        }
        var end = bytes.count
        if bytes[0] & 0x20 != 0, let padding = bytes.last { end -= Int(padding) }
        guard offset <= end else { return nil }
        return (Int(bytes[1] & 0x7F), Data(bytes[offset..<end]))
    }
}
