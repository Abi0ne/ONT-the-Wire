import Foundation
import os
import Testing
@testable import ONTTheWireCore

struct RTPSignalTests {
    private func tone(_ frequency: Double, amplitude: Double = 8000, offset: Int = 0) -> [Int16] {
        (0..<160).map { Int16(amplitude * sin(2 * .pi * frequency * Double($0 + offset) / 8000)) }
    }

    @Test func recognisesEachMarkerTone() {
        for frequency in [RTPStream.callerTone, RTPStream.calleeTone] {
            let frame = tone(frequency, offset: 37)
            #expect(RTPStream.toneRatio(frequency, in: frame) > 0.9)
            for other in [RTPStream.callerTone, RTPStream.calleeTone] where other != frequency {
                #expect(RTPStream.toneRatio(other, in: frame) < 0.05)
            }
        }
    }

    @Test func toneSurvivesG711() {
        for codec in [RTPCodec.pcma, .pcmu] {
            let frame = tone(RTPStream.calleeTone).map { G711.decode(G711.encode($0, codec), codec) }
            #expect(RTPStream.toneRatio(RTPStream.calleeTone, in: frame) > 0.9)
        }
    }

    @Test func voiceIsNotATone() {
        for prompt in [VoicePrompt.transmitOK, VoicePrompt.receiveOK] {
            #expect(prompt.duration > 1.5 && prompt.duration < 6)
            let frames = stride(from: 0, to: prompt.samples.count - 160, by: 160).map { Array(prompt.samples[$0..<$0 + 160]) }
            let loud = frames.filter { RTPStream.rms($0) > 200 }
            #expect(loud.count > 20)
            for frequency in [RTPStream.callerTone, RTPStream.calleeTone] {
                // Never three tone-like frames in a row: no false confirmation.
                var run = 0, longest = 0
                for frame in frames {
                    run = RTPStream.toneRatio(frequency, in: frame) > 0.5 && RTPStream.rms(frame) > 200 ? run + 1 : 0
                    longest = max(longest, run)
                }
                #expect(longest < 3)
            }
        }
    }
}

/// The two legs of the acceptance test talking directly over loopback.
struct RTPSelfTestTests {
    @Test func legsConfirmEachOther() async throws {
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let stamps = OSAllocatedUnfairLock(initialState: [String: TimeInterval]())
        let record: @Sendable (String) -> Void = { name in
            events.withLock { $0.append(name) }
            stamps.withLock { $0[name] = Date().timeIntervalSinceReferenceDate }
        }
        let caller = try RTPStream(interface: nil, program: .selfTestCaller) { record("caller.\($0)") }
        let callee = try RTPStream(interface: nil, program: .selfTestCallee(.receiveOK)) { record("callee.\($0)") }
        let heard = OSAllocatedUnfairLock(initialState: 0)
        caller.setMonitor { _ in heard.withLock { $0 += 1 } }
        caller.start(remote: UDPEndpoint(address: "127.0.0.1", port: Int(callee.localPort))!, codec: .pcma)
        callee.start(remote: UDPEndpoint(address: "127.0.0.1", port: Int(caller.localPort))!, codec: .pcma)

        let deadline = Date().addingTimeInterval(15)
        while !events.withLock({ $0.contains("callee.finishedSpeaking") }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(300))
        caller.stop()
        callee.stop()

        let seen = events.withLock { $0 }
        #expect(seen == ["callee.heardCaller", "caller.heardCallee", "callee.finishedSpeaking"])
        // The phrase follows the tone entirely: finished at least its length later.
        let times = stamps.withLock { $0 }
        if let heard = times["caller.heardCallee"], let done = times["callee.finishedSpeaking"] {
            #expect(done - heard >= VoicePrompt.receiveOK.duration - 0.2)
        }
        #expect(heard.withLock { $0 } > 50) // the monitor got the callee's audio
    }
}

/// Manual test calls: the phrase the other side hears first.
struct RTPEchoPromptTests {
    @Test(arguments: [false, true]) func sendsThePhraseFirst(incoming: Bool) async throws {
        let prompt = incoming ? VoicePrompt.receiveOK : VoicePrompt.transmitOK
        let received = OSAllocatedUnfairLock(initialState: [Int16]())
        let listener = try UDPSocket(interface: nil, preferredPorts: [], queue: DispatchQueue(label: "test.listener")) { data, _ in
            guard let (_, payload) = RTPStream.parse(data) else { return }
            received.withLock { $0 += payload.map { G711.decode($0, .pcma) } }
        }
        let stream = try RTPStream(interface: nil, program: .echo(prompt, announceSpeech: !incoming))
        stream.start(remote: UDPEndpoint(address: "127.0.0.1", port: Int(listener.localPort))!, codec: .pcma)
        let needed = Int(8000 * (0.3 + prompt.duration))
        let deadline = Date().addingTimeInterval(8)
        while received.withLock({ $0.count }) < needed, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        stream.stop()
        listener.close()
        let audio = received.withLock { $0 }
        #expect(audio.count >= needed)
        // After the 0.3 s pause comes exactly this phrase, through G.711.
        let start = 2400
        let expected = prompt.samples.prefix(4000).map { G711.decode(G711.encode($0, .pcma), .pcma) }
        let got = Array(audio[start..<min(audio.count, start + expected.count)])
        #expect(got == Array(expected))
    }
}
