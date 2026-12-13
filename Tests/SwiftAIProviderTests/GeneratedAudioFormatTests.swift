import Foundation
import SwiftAIProvider
import Testing

// ai 7.1.5, generate-speech/generated-audio-file.test.ts. Swift exposes
// validation when a caller requests the format on an existing SpeechResult.
@Test(arguments: [
    ("audio/mpeg", "mp3"), ("audio/mp3", "mp3"), ("audio/wav", "wav"), ("audio/ogg", "ogg"),
    ("", "mp3"), ("audio", "mp3"), ("audio/mp3/extra", "mp3")
])
func generatedAudioDerivesFormatFromReleasedMediaType(_ mediaType: String, _ format: String) throws {
    let bytes = Data([0])
    let result = SpeechResult(audio: bytes, contentType: mediaType)
    #expect(try result.format == format)
    #expect(result.contentType == mediaType)
    #expect(result.audio == bytes)
}

@Test func generatedAudioRejectsEmptySubtype() {
    let result = SpeechResult(audio: Data([0]), contentType: "audio/")
    #expect(throws: AIError.invalidResponse(provider: "speech", message: "Could not determine audio format from media type: audio/")) {
        try result.format
    }
}
