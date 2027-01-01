import Foundation

func testTinyASROutput() {
    runSuite("TinyASR — partials replace tentative words and preserve commits") {
        var output = TinyASROutput()
        let first = #"[{"type":"partial","open":[{"text":"Hi","start":0,"end":0.2}],"tail":[]}]"#
        let second = #"[{"type":"commit","words":[{"text":"Hello.","start":0,"end":0.4}]},{"type":"partial","open":[],"tail":[{"text":"Next","start":1,"end":1.4}]}]"#
        let final = #"[{"type":"commit","words":[{"text":"Next!","start":1,"end":1.4}]}]"#
        assertEqual(try? output.update(Data(first.utf8)), "Hi")
        assertEqual(try? output.update(Data(second.utf8)), "Hello. Next")
        assertEqual(try? output.update(Data(final.utf8)), "Hello. Next!")
        assertEqual(try? output.update(Data("[]".utf8)), nil)
    }

    runSuite("TinyASR — punctuation stays attached and word starts reach the segment splitter") {
        let words = [
            TinyASROutput.Word(text: "Yes", start: 0.3, end: 0.6, join: nil),
            TinyASROutput.Word(text: "!", start: 0.6, end: 0.6, join: true),
            TinyASROutput.Word(text: "Thanks.", start: 1.5, end: 2, join: nil),
        ]
        assertEqual(TinyASROutput.text(words), "Yes! Thanks.")
        assertEqual(words.map(\.token.text), [" Yes", "!", " Thanks."])
        assertEqual(words.map(\.token.startSeconds), [0.3, 0.6, 1.5])
    }
}
