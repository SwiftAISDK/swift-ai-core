// ai 7.1.5, summary-message.test.ts and provider-utils 5.0.92 model-message fields.
@testable import SwiftAIProviderUtilities
import SwiftAIProvider
import Testing

@Test func messageHistoryDoesNotSendSummaryMarkerToProviders() throws {
    let messages: [AIMessage] = [
        .init(role: .user, content: [.text("Earlier summary")], summary: true),
        .init(role: .assistant, content: [.text("Assistant summary")], summary: true)
    ]
    let instructions = [AIMessage(role: .system, content: [.text("System summary")], summary: true)]
    let prompt = try convertToLanguageModelPrompt(.init(instructions: instructions, messages: messages))
    #expect(prompt == [.system("System summary"), .user("Earlier summary"), .assistant("Assistant summary")])
    #expect(messages.allSatisfy(\.summary) && instructions.allSatisfy(\.summary))
}
