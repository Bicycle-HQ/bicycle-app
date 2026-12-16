import Foundation
import Synchronization
import Testing
import Base
import AssemblyCore

/// Runs on the Mac and, symlinked into PortableTests, under wasmtime.
struct CommandUtterancePlayerTests {
    @Test("many cut lines answered late leave a bounded memory; ids it never sent are dropped")
    func bounded() async {
        let sent = Mutex<[String]>([])
        let player = CommandUtterancePlayer(owner: "reply", emit: { command in
            if case let .speak(id, _, _, _, _) = command { sent.withLock { $0.append(id) } }
        })
        for _ in 0..<300 {
            let line = Task { await player.play(SpeechChunk(text: "Hi.", isMidSentence: false), onStart: {}) }
            while sent.withLock({ $0.isEmpty }) { await Task.yield() }
            await player.cancelCurrent()
            await line.value
            let id = sent.withLock { $0.removeLast() }
            // The host's late answers for the cut line.
            await player.started(id)
            await player.ended(id, heard: Heard(parts: []))
        }
        // Ids it never gave out: another player's, and ones past its last.
        for n in 0..<300 { await player.ended("reply-\(10_000 + n)", heard: nil) }
        await player.ended("walk-3", heard: nil)
        let remembered = await player.rememberedCount
        #expect(remembered <= 3 * 64, "\(remembered)")
    }
}
