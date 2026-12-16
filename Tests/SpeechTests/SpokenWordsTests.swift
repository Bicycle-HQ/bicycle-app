import Testing
@testable import Base

@Suite("SpokenWords")
struct SpokenWordsTests {

    @Test("contractions are written in full")
    func plainWords() {
        #expect(SpokenWords.words("I'll check it\u{2019}s done, ok?") == ["i", "will", "check", "it", "is", "done", "ok"])
        #expect(SpokenWords.words("I'm sure we don't, can't") == ["i", "am", "sure", "we", "do", "not", "can", "not"])
    }

    @Test("numbers are written as spoken")
    func numbers() {
        #expect(SpokenWords.words("21") == ["twenty", "one"])
        #expect(SpokenWords.words("PR 13154") == ["pr", "one", "three", "one", "five", "four"])
        #expect(SpokenWords.words("v2") == ["v", "two"])
        #expect(SpokenWords.words("0") == ["zero"])
        #expect(SpokenWords.words("007") == ["zero", "zero", "seven"])
    }

    @Test("misheard but alike")
    func alikePairs() {
        for (heard, spoken) in [("records", "record"), ("record", "records"), ("decides", "decide"),
                                ("chasm", "kasm"), ("put", "putting"), ("phone", "fone"), ("hi", "i")] {
            #expect(SpokenWords.alike(heard, spoken), "\(heard) / \(spoken)")
        }
    }

    @Test("different words stay different")
    func unlikePairs() {
        for (heard, spoken) in [("stop", "start"), ("yes", "no"), ("wait", "what"), ("the", "a")] {
            #expect(!SpokenWords.alike(heard, spoken), "\(heard) / \(spoken)")
        }
    }
}
