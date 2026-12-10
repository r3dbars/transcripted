import Foundation

/// Promise: a user-set titles endpoint can only be on this Mac, so transcript
/// text is never sent off device.
func testMeetingTitlesLocalEndpoint() async {
    runSuite("Addresses off this Mac are rejected") {
        let rejected = [
            "http://192.168.1.20:11434/v1",
            "http://10.0.0.5:1234",
            "https://api.example.com/v1",
            "http://localhost.example.com:11434/v1",
            "http://127.0.0.2:11434/v1",
            "http://0.0.0.0:11434/v1",
            "http://[fe80::1]:8080/v1",
        ]
        for address in rejected {
            assertEqual(
                MeetingTitlesLocalEndpoint.validate(urlString: address, model: "llama3"),
                .failure(.notLoopback),
                address
            )
        }
        assertEqual(
            MeetingTitlesLocalEndpoint.validate(urlString: "http://user:secret@127.0.0.1:11434/v1", model: "llama3"),
            .failure(.credentialsInURL)
        )
        assertEqual(MeetingTitlesLocalEndpoint.validate(urlString: "ftp://127.0.0.1/v1", model: "llama3"), .failure(.unsupportedScheme))
        assertEqual(MeetingTitlesLocalEndpoint.validate(urlString: "  ", model: "llama3"), .failure(.empty))
        assertEqual(MeetingTitlesLocalEndpoint.validate(urlString: "http://127.0.0.1:11434/v1", model: " "), .failure(.missingModel))
        assertTrue(MeetingTitlesLocalEndpoint.ValidationError.notLoopback.message.contains("127.0.0.1"))
    }

    runSuite("Loopback addresses are accepted and point at chat completions") {
        func url(_ address: String) -> String? {
            try? MeetingTitlesLocalEndpoint.validate(urlString: address, model: "m").get().chatCompletionsURL.absoluteString
        }
        assertEqual(url("http://127.0.0.1:11434/v1"), "http://127.0.0.1:11434/v1/chat/completions")
        assertEqual(url("http://127.0.0.1:1234"), "http://127.0.0.1:1234/v1/chat/completions")
        assertEqual(url("http://[::1]:8080/v1/chat/completions"), "http://[::1]:8080/v1/chat/completions")
        // localhost is pinned to 127.0.0.1, so a hosts-file entry can't move it.
        assertEqual(url("http://LocalHost:11434/v1/"), "http://127.0.0.1:11434/v1/chat/completions")
    }
}
