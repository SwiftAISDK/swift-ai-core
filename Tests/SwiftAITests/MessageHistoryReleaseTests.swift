import Foundation
import SwiftAI
import Testing

// ai 7.1.5, messages/summary-message.test.ts, group-message-exchanges.test.ts,
// map-tool-results.test.ts, validate-model-messages.test.ts, token-usage.test.ts
// and compaction-integration.test.ts.
private func exchange(_ id: String, _ output: String, path: String? = nil) -> [AIMessage] {
    [
        .assistant(toolCalls: [.init(id: id, name: "readFile", arguments: "{\"path\":\"\(path ?? id + ".ts")\"}")]),
        .toolResult(.init(toolCallID: id, toolName: "readFile", result: ["type": "text", "value": .string(output)]))
    ]
}

private func storedCustom(_ id: String) -> AIMessage {
    AIMessage(role: .assistant, content: [.custom(["kind": "openai.compaction"], providerMetadata: ["openai": ["itemId": .string(id)]])])
}

@Test func messageHistoryMarksAndExtractsSummaries() throws {
    let original = AIMessage(role: .user, content: [.text("Summary so far")],
                             providerMetadata: ["anthropic": ["cacheControl": ["type": "ephemeral"]]], summary: false)
    let marked = markSummaryMessage(original)
    #expect(!isSummaryMessage(original))
    #expect(isSummaryMessage(marked))
    #expect(marked.content == original.content)
    #expect(marked.providerMetadata == original.providerMetadata)
    let summary = createSummaryMessage("Key facts from earlier turns.")
    #expect(summary.role == .user && summary.summary)
    #expect(summary.content == [.text("Key facts from earlier turns.")])
    #expect(summary.providerMetadata.isEmpty)
    let latest = createSummaryMessage([.text("Latest summary")])
    let messages = [summary, storedCustom("cmp_1"), marked, latest, .assistant("Acknowledged")]
    #expect(pruneMessages(messages) == messages)
    let extracted = extractSummary(messages)
    #expect(extracted.summary == latest)
    #expect(extracted.summaryIndex == 3)
    #expect(extracted.messages == [messages[1], messages[4]])
    let without = extractSummary(extracted.messages)
    #expect(without.summary == nil && without.summaryIndex == -1)
    #expect(without.messages == extracted.messages)
}

@Test func messageHistoryGroupsAndSplitsAtomicExchanges() {
    let messages: [AIMessage] = [
        .system("Be helpful."), storedCustom("cmp_1"), .user("Inspect a.ts")
    ] + exchange("call-1", "file contents") + [.assistant("Looks good.")]
    let groups = groupMessageExchanges(messages)
    #expect(groups.map(\.kind) == [.system, .custom, .user, .toolExchange, .assistant])
    #expect(groups.map(\.startIndex) == [0, 1, 2, 3, 5])
    #expect(groups.map(\.endIndex) == [1, 2, 3, 5, 6])
    #expect(groups.flatMap(\.messages) == messages)
    let system = AIMessage.system("Sys")
    let custom = storedCustom("cmp_1")
    let turn1 = [AIMessage.user("Turn 1")] + exchange("call-1", "res-1") + [.assistant("Done 1")]
    let turn2 = [AIMessage.user("Turn 2")] + exchange("call-2", "res-2")
    let split = splitMessages([system, custom] + turn1 + turn2, keepRecentExchanges: 1)
    #expect(split.system == [system])
    #expect(split.custom == [custom])
    #expect(split.older == turn1)
    #expect(split.recent == turn2)
    let big = [AIMessage.user("Big task")] + exchange("call-1", "step 1") + exchange("call-2", "step 2")
    let partial = splitMessages(big, keepRecentExchanges: 1, keepCurrentTurn: false)
    #expect(partial.older == Array(big.prefix(3)))
    #expect(partial.recent == Array(big.suffix(2)))
    let summary = createSummaryMessage("Prior summary")
    let summarySplit = splitMessages([summary, .assistant("Acknowledged")], keepRecentExchanges: 1)
    #expect(summarySplit.older == [summary])
    #expect(summarySplit.recent == [.assistant("Acknowledged")])
    let current = [AIMessage.user("Turn 3"), .assistant("Answer 3")]
    let previous = [AIMessage.user("Turn 1"), .assistant("Answer 1"), .user("Turn 2")]
        + exchange("call-2", String(repeating: "x", count: 200))
    let budget = splitMessages(previous + current, maxRecentTokens: 100, keepCurrentTurn: false) { slice in
        slice.reduce(0) { total, message in
            total + message.combinedText.count + message.content.reduce(0) { sum, part in
                if case .toolResult(let result) = part { return sum + (result.result["value"]?.stringValue?.count ?? 0) }
                return sum
            }
        }
    }
    #expect(budget.older == previous)
    #expect(budget.recent == current)
}

@Test func messageHistoryPreservesApprovalAndDeferredProviderResult() {
    let call = AIToolCall(id: "call-deploy", name: "deploy", arguments: #"{"env":"prod"}"#)
    let request = AIToolApprovalRequest(id: "appr-1", toolName: "deploy", arguments: call.arguments, toolCallID: call.id)
    let approval = [
        AIMessage.user("Deploy now"),
        .assistant(toolCalls: [call], toolApprovalRequests: [request]),
        .toolResponses(approvalResponses: [.init(id: "appr-1", approved: true)]),
        .toolResult(.init(toolCallID: call.id, toolName: "deploy", result: ["type": "text", "value": "deployed"]))
    ]
    let first = groupMessageExchanges(approval)
    #expect(first.count == 2)
    #expect(first.last?.kind == .toolExchange)
    #expect(first.last?.messages == Array(approval.suffix(3)))
    let deferred: [AIMessage] = [
        .user("Run programmatic analysis"),
        .assistant(toolCalls: [
            .init(id: "ce-1", name: "code_execution", arguments: #"{"code":"queryDb()"}"#, providerExecuted: true),
            .init(id: "client-1", name: "queryDb", arguments: #"{"sql":"SELECT 1"}"#)
        ]),
        .toolResult(.init(toolCallID: "client-1", toolName: "queryDb", result: ["type": "text", "value": "1"])),
        AIMessage(role: .assistant, content: [
            .toolResult(.init(toolCallID: "ce-1", toolName: "code_execution", result: ["type": "text", "value": "stdout: 1"], providerExecuted: true)),
            .text("Done.")
        ])
    ]
    let second = groupMessageExchanges(deferred)
    #expect(second.count == 2)
    #expect(second.last?.kind == .toolExchange)
    #expect(second.last?.messages == Array(deferred.suffix(3)))
    let split = splitMessages(deferred, keepRecentExchanges: 1, keepCurrentTurn: false)
    #expect(split.older == [deferred[0]])
    #expect(split.recent == Array(deferred.suffix(3)))
}

@Test func messageHistoryTransformsOnlySelectedOutputInOrder() {
    let a = String(repeating: "A", count: 100)
    let messages = [AIMessage.user("Read three files")] + exchange("call-1", a, path: "a.ts")
        + exchange("call-2", String(repeating: "B", count: 100), path: "b.ts")
    var seen: [AIMapToolResultContext] = []
    let mapped = mapToolResults(messages) { context in
        seen.append(context)
        if context.exchangesFromEnd > 0, let text = context.output["value"]?.stringValue, context.output["type"] == "text" {
            return ["type": "text", "value": .string(String(text.prefix(10)) + "...")]
        }
        return nil
    }
    #expect(seen.map(\.toolCallID) == ["call-1", "call-2"])
    #expect(seen.map(\.exchangesFromEnd) == [1, 0])
    #expect(seen.map(\.role) == [.tool, .tool])
    #expect(seen.map(\.messageIndex) == [2, 4])
    #expect(seen.map(\.partIndex) == [0, 0])
    #expect(mapped[0] == messages[0] && mapped[4] == messages[4])
    guard case .toolResult(let result) = mapped[2].content.first else { Issue.record("Missing mapped result"); return }
    #expect(result.modelOutput == ["type": "text", "value": "AAAAAAAAAA..."])
    #expect(result.result == ["type": "text", "value": .string(a)])
    #expect(mapped[2] != messages[2])
    let providerMessages: [AIMessage] = [.user("Search the web"), AIMessage(role: .assistant, content: [
        .toolCall(.init(id: "srv-1", name: "web_search", arguments: #"{"query":"ai sdk"}"#, providerExecuted: true)),
        .toolResult(.init(toolCallID: "srv-1", toolName: "web_search",
                          result: ["type": "json", "value": ["results": ["big payload"]]], providerExecuted: true))
    ])]
    let transformed = mapToolResults(providerMessages) { ctx in
        ctx.role == .assistant && ctx.toolName == "web_search" ? ["type": "text", "value": "[offloaded search results]"] : nil
    }
    #expect(transformed[1].role == .assistant)
    guard case .toolResult(let providerResult) = transformed[1].content[1] else { Issue.record("Missing provider result"); return }
    #expect(providerResult.modelOutput == ["type": "text", "value": "[offloaded search results]"])
}

@Test func messageHistoryValidatesToolFlowAndInvalidParts() {
    let weather = AIToolCall(id: "call-1", name: "weather", arguments: #"{"city":"NYC"}"#)
    let request = AIToolApprovalRequest(id: "appr-1", toolName: weather.name, arguments: weather.arguments, toolCallID: weather.id)
    let messages = [
        AIMessage.system("You are helpful."), .user("Check weather"),
        .assistant(toolCalls: [weather], toolApprovalRequests: [request]),
        .toolResponses(approvalResponses: [.init(id: "appr-1", approved: true)], toolResults: [
            .init(toolCallID: weather.id, toolName: weather.name, result: ["type": "text", "value": "72F"])
        ]),
        .assistant("It is 72F in NYC.")
    ]
    let valid = validateModelMessages(messages)
    #expect(valid.valid && valid.messages == messages && valid.issues.isEmpty)
    let read = AIToolCall(id: "call-1", name: "readFile", arguments: "{}")
    let broken: [AIMessage] = [
        .user("Run tools"), .assistant(toolCalls: [read]),
        .toolResult(.init(toolCallID: "call-unknown", toolName: "readFile", result: ["type": "text", "value": "orphan"])),
        .user("Continue without resolving call-1")
    ]
    #expect(validateModelMessages(broken).issues.map(\.code) == [.orphanedToolResult, .missingToolResult])
    #expect(validateModelMessages(broken).issues.map(\.toolCallID) == ["call-unknown", "call-1"])
    let name = validateModelMessages([.assistant(toolCalls: [read]), .toolResult(.init(toolCallID: "call-1", toolName: "writeFile", result: .null))])
    #expect(name.issues.map(\.code) == [.toolNameMismatch])
    let empty = validateModelMessages([.system("Sys"), .init(role: .assistant, content: [])], allowSystemMessages: false)
    #expect(empty.issues.map(\.code) == [.systemMessageDisallowed, .emptyMessage])
    let invalidAssistant = AIMessage(role: .assistant, content: [.custom(.null)])
    let invalidTool = AIMessage(role: .tool, content: [.text("not a tool result")])
    #expect(validateModelMessages([invalidAssistant]).issues.map(\.code) == [.invalidSchema])
    #expect(validateModelMessages([.user("Run tool"), .assistant(toolCalls: [read]), invalidTool]).issues.map(\.code) == [.invalidSchema])
    let providerResult = AIContentPart.toolResult(.init(
        toolCallID: "srv-1", toolName: "web_search", result: ["type": "text", "value": "results"], providerExecuted: true
    ))
    let orphan = validateModelMessages([.user("Search the web"), .init(role: .assistant, content: [providerResult])])
    #expect(orphan.issues.count == 1)
    #expect(orphan.issues.first?.code == .orphanedToolResult)
    #expect(orphan.issues.first?.toolCallID == "srv-1")
    #expect(orphan.issues.first?.messageIndex == 1 && orphan.issues.first?.partIndex == 0)
    let providerCall = AIContentPart.toolCall(.init(id: "srv-1", name: "web_search", arguments: #"{"query":"ai sdk"}"#, providerExecuted: true))
    #expect(validateModelMessages([.user("Search the web"), .init(role: .assistant, content: [providerCall, providerResult])]).valid)
}

@Test func messageHistoryRetainsUnchangedPendingInput() {
    func call(_ input: String) -> AIMessage {
        .assistant(toolCalls: [.init(id: "call-pending", name: "deploy", arguments: input)])
    }
    let previous = [AIMessage.user("Deploy"), call(#"{"env":"staging","flags":{"dryRun":true,"retries":2}}"#)]
    #expect(validateModelMessages(previous).valid)
    #expect(validateModelMessages(previous, allowTrailingPendingToolCalls: false).issues.map(\.code) == [.missingToolResult])
    let dropped = validateModelMessages([.user("Summary")], previousMessages: previous)
    #expect(dropped.issues.map(\.code) == [.pendingToolCallChanged])
    #expect(dropped.issues.first?.toolCallID == "call-pending")
    #expect(validateModelMessages([], previousMessages: previous).issues.map(\.code).contains(.emptyHistory))
    let unchanged = [AIMessage.user("Summary"), call(#"{"flags":{"retries":2,"dryRun":true},"env":"staging"}"#)]
    #expect(validateModelMessages(unchanged, previousMessages: previous).valid)
    let changed = [AIMessage.user("Summary"), call(#"{"env":"production","flags":{"dryRun":false,"retries":2}}"#)]
    let issue = validateModelMessages(changed, previousMessages: previous).issues
    #expect(issue.count == 1 && issue.first?.code == .pendingToolCallChanged)
    #expect(issue.first?.toolCallID == "call-pending" && issue.first?.messageIndex == 1)
}

@Test func messageHistoryAggregatesAndRestoresReportedUsage() throws {
    let usage = tokenUsage()
    #expect(usage.last == nil && usage.records.isEmpty)
    let first = usage.record(.init(inputTokens: 1200, outputTokens: 80, totalTokens: 1280,
                                   inputTokensNoCache: 1000, inputTokensCacheRead: 0, inputTokensCacheWrite: 200,
                                   outputTextTokens: 60, outputReasoningTokens: 20), stepNumber: 0)
    let second = usage.record(.init(inputTokens: 1500, outputTokens: 200, totalTokens: 1700,
                                    inputTokensNoCache: 300, inputTokensCacheRead: 1200, inputTokensCacheWrite: 0,
                                    outputTextTokens: 150, outputReasoningTokens: 50), stepNumber: 1, label: "compaction")
    #expect(first.inputTokens == 1200 && first.outputTokens == 80 && first.totalTokens == 1280)
    #expect(first.cachedInputTokens == 0 && first.cacheWriteTokens == 200 && first.reasoningTokens == 20)
    #expect(first.stepNumber == 0 && first.label == nil)
    #expect(second.inputTokens == 1500 && second.outputTokens == 200 && second.totalTokens == 1700)
    #expect(second.cachedInputTokens == 1200 && second.cacheWriteTokens == 0 && second.reasoningTokens == 50)
    #expect(second.stepNumber == 1 && second.label == "compaction")
    #expect(usage.records == [first, second] && usage.last == second)
    #expect(usage.totals.inputTokens == 2700 && usage.totals.outputTokens == 280 && usage.totals.totalTokens == 2980)
    #expect(usage.totals.cachedInputTokens == 1200 && usage.totals.cacheWriteTokens == 200 && usage.totals.reasoningTokens == 70)

    let steps = tokenUsage()
    steps.onStepEnd(AIToolStep(index: 0, text: "", usage: .init(
        inputTokens: 500, outputTokens: 25, totalTokens: 525, inputTokensNoCache: 500,
        inputTokensCacheRead: 0, inputTokensCacheWrite: 0, outputTextTokens: 25, outputReasoningTokens: 0
    )))
    let snapshot = try JSONDecoder().decode(AITokenUsageSnapshot.self, from: JSONEncoder().encode(steps.snapshot()))
    let restored = tokenUsage(snapshot: snapshot)
    #expect(restored.records == steps.records && restored.totals == steps.totals && restored.last == steps.last)
    steps.reset()
    #expect(steps.records.isEmpty && steps.last == nil)
    #expect(restored.records.count == 1)
}

private actor HistoryCompactionModel: LanguageModel {
    let providerID = "anthropic.messages"
    let modelID = "test"
    private(set) var prompts: [[AIMessage]] = []

    func generate(_ request: LanguageModelRequest) async throws -> TextGenerationResult {
        prompts.append(request.messages)
        let index = prompts.count
        let input = index == 1 ? 1_000 : index == 2 ? 120_000 : 4_000
        let output = index < 3 ? 50 : 20
        let usage = TokenUsage(inputTokens: input, outputTokens: output, inputTokensNoCache: input,
                               inputTokensCacheRead: 0, inputTokensCacheWrite: 0, outputTextTokens: output, outputReasoningTokens: 0)
        if index < 3 {
            let path = index == 1 ? "a.ts" : "b.ts"
            return TextGenerationResult(text: "", finishReason: "tool-calls", usage: usage,
                                        toolCalls: [.init(id: "call-\(index)", name: "readFile", arguments: "{\"path\":\"\(path)\"}")], rawValue: .null)
        }
        return TextGenerationResult(text: "Audit complete.", finishReason: "stop", usage: usage, rawValue: .null)
    }
}

@Test func messageHistoryCompactsBetweenActualToolLoopSteps() async throws {
    let model = HistoryCompactionModel()
    let usage = tokenUsage()
    let read = AITool(
        name: "readFile", parameters: ["type": "object", "properties": ["path": ["type": "string"]], "required": ["path"]],
        toModelOutput: { ["type": "text", "value": $0.output] }
    ) { value in
        .string((value["path"]?.stringValue ?? "") + ":" + String(repeating: "x", count: 200))
    }
    let result = try await AI.generateText(
        model: model, request: .init(messages: [.user("Audit a.ts and b.ts")]), executableTools: [read], maxSteps: 3,
        prepareStep: { step in
            if let finished = step.steps.last { usage.onStepEnd(finished) }
            let trimmed = mapToolResults(step.request.messages) { item in
                if item.exchangesFromEnd > 0, item.output["type"] == "text",
                   let text = item.output["value"]?.stringValue, text.count > 40 {
                    return ["type": "text", "value": .string(String(text.prefix(20)) + "...[truncated]")]
                }
                return nil
            }
            var request = step.request
            request.messages = trimmed
            if let latest = usage.last, latest.inputTokens >= 100_000 {
                let split = splitMessages(trimmed, keepRecentExchanges: 1, keepCurrentTurn: false)
                let old = extractSummary(split.older)
                let summary = createSummaryMessage("Summary of \(old.messages.count) messages\(old.summary == nil ? "" : " (updated)")")
                let checked = validateModelMessages(split.system + split.custom + [summary] + split.recent, previousMessages: step.request.messages)
                #expect(checked.valid)
                request.messages = try #require(checked.messages)
            }
            return AIPrepareStepResult(request: request)
        },
        retryPolicy: .none
    )
    if let finished = result.steps.last { usage.onStepEnd(finished) }
    #expect(result.text == "Audit complete.")
    let prompts = await model.prompts
    #expect(prompts.count == 3)
    #expect(usage.records.count == 3)
    #expect(usage.totals.inputTokens == 125_000 && usage.totals.outputTokens == 120 && usage.totals.totalTokens == 125_120)
    #expect(usage.totals.cachedInputTokens == 0 && usage.totals.cacheWriteTokens == 0 && usage.totals.reasoningTokens == 0)
    let prompt = try #require(prompts.last)
    #expect(prompt.map(\.role) == [.user, .assistant, .tool])
    #expect(prompt.first?.content == [.text("Summary of 3 messages")])
    #expect(prompt.allSatisfy { !$0.summary })
}
