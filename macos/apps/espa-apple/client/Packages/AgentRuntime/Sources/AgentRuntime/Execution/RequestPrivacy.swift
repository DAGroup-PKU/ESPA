// SPDX-License-Identifier: MIT

@_spi(AgentRuntime) import AgentContracts
import Foundation

extension ContextSourceKind {
    var privacySource: PrivacySource {
        switch self {
        case .baseSystem, .skill, .runState: .system
        case .canonicalEnglishMemory: .memory
        case .conversationUser, .conversationAssistant: .history
        case .currentUser: .message
        case .artifactExcerpt: .attachmentText
        case .untrustedToolResult: .toolResult
        }
    }
}

struct RequestPrivacy {
    private var parts: [PrivacySummary] = []
    private var inspectResidual = false

    private mutating func text(_ text: String, _ source: PrivacySource, key: String = "") {
        let category = PrivacyDetector.category(forField: key)
        let recipient = PrivacyDetector.isRecipient(key)
        let input = inspectResidual ? PrivacyMasker.residualText(text) : text
        parts.append(PrivacyDetector.scan(input, source: recipient ? .recipient : source,
                                         field: parts.count, category: category).summary)
    }

    // Never serialize a user-defined key or join adjacent JSON fields into a search string.
    private mutating func fields(_ value: JSONValue, _ source: PrivacySource, key: String = "") {
        switch value {
        case .array(let entries):
            for entry in entries { fields(entry, source, key: key) }
        case .object(let object):
            for (name, entry) in object {
                if source == .model && name == "encrypted_content" { parts.append(.missing(.model)) }
                else if ["image_url", "imageBase64", "jpegBase64", "screenshot"].contains(name) { parts.append(.missing(.image)) }
                else if ["contentBase64", "dataBase64"].contains(name) { parts.append(.missing(.attachmentText)) }
                else { fields(entry, source, key: ModelPrivacyPolicy.childField(name, parent: key)) }
            }
        case .string(let string): text(string, source, key: key)
        case .integer(let number): text(String(number), source, key: key)
        case .unsignedInteger(let number): text(String(number), source, key: key)
        case .number(let number): text(String(number), source, key: key)
        case .bool, .null: break
        }
    }

    private mutating func json(_ data: Data, _ source: PrivacySource) {
        if let value = try? JSONDecoder().decode(JSONValue.self, from: data) {
            fields(value, source)
        } else {
            text(String(decoding: data, as: UTF8.self), source)
            parts.append(.missing(source))
        }
    }

    private mutating func result(_ outcome: AgentToolInvocationOutcome) {
        switch outcome {
        case .completed(let collection):
            for value in ModelPrivacyPolicy.textBlocks(collection) {
                switch value {
                case .text(let string): text(string.value, .toolResult)
                case .structured(let item): json(item.value.data, .toolResult)
                case .resourceLink(let link): text(link.url, .toolResult)
                case .image: parts.append(.missing(.image))
                case .artifact: parts.append(.missing(.attachmentText))
                }
            }
        case .failed(let failure), .uncertain(let failure):
            text(failure.safeMessage, .toolResult)
            for detail in failure.details.values { text(detail, .toolResult) }
        }
    }

    static func tool(_ event: AgentEvent) -> PrivacySummary? {
        var review = Self()
        switch event {
        case .toolIntentRecorded(let prepared):
            review.json((prepared.plan.canonicalArguments ?? prepared.payload).value.data, .toolArguments)
        case .toolOutcomeRecorded(_, let outcome): review.result(outcome)
        default: return nil
        }
        return .combine(review.parts)
    }

    private struct Envelope: Decodable {
        let payload: String
        let kind: ContextSourceKind
        let selectedUTF8Length: UInt64

        // Text supplied by the user can resemble an envelope. Never drop unknown fields.
        static func decode(_ body: String) -> Self? {
            guard body.hasPrefix("{") else { return nil }
            let data = Data(body.utf8)
            guard let envelope = try? JSONDecoder().decode(Self.self, from: data),
                  envelope.payload.utf8.count == envelope.selectedUTF8Length,
                  let item = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(item.keys) == ["contentDigest", "kind", "notice", "payload", "revision",
                                     "selectedUTF8Length", "selectedUTF8Offset", "sourceID"] else { return nil }
            return envelope
        }
    }

    // The app serializes quoted text and documents into a single message. Preserve every
    // field even if a user has typed something that looks like one of these markers.
    private mutating func conversation(_ content: String, source: PrivacySource) {
        guard content.contains("Quoted earlier ") || content.contains("User-attached document: ") else {
            text(content, source)
            return
        }
        for block in content.components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: "\n> ")
            let header = lines[0]
            let filename = "User-attached document: "
            if header.hasPrefix(filename) {
                var name = String(header.dropFirst(filename.count))
                if let gap = name.range(of: #" \([1-9][0-9]{0,2} pages had no extractable text\)$"#,
                                        options: .regularExpression) {
                    let pages = Int(name[gap].dropFirst(2).prefix(while: \.isNumber)) ?? 1
                    parts.append(contentsOf: repeatElement(.missing(.attachmentText), count: pages))
                    name.removeSubrange(gap)
                }
                text(name, .attachmentName)
                let body = lines.dropFirst().joined(separator: "\n")
                if body.isEmpty { parts.append(.missing(.attachmentText)) }
                else { text(body, .attachmentText) }
            } else if header == "Quoted earlier assistant reply:" || header == "Quoted earlier user message:" {
                text(lines.dropFirst().joined(separator: "\n"), .quote)
            } else {
                text(block, source)
            }
        }
    }

    private mutating func content(_ body: String, source: PrivacySource) {
        if source == .message || source == .history {
            conversation(body, source: source)
        } else if source == .toolResult,
                  let outcome = try? JSONDecoder().decode(AgentToolInvocationOutcome.self, from: Data(body.utf8)) {
            result(outcome)
        } else if (source == .toolResult || source == .system) && (body.hasPrefix("{") || body.hasPrefix("[{")) {
            json(Data(body.utf8), source)
        } else {
            text(body, source)
        }
    }

    private mutating func message(_ message: AgentModelMessage, source: PrivacySource) {
        if message.isUntrustedData, let envelope = Envelope.decode(message.content) {
            content(envelope.payload, source: source)
        } else {
            if message.isUntrustedData { parts.append(.missing(source)) }
            content(message.content, source: source)
        }
        for artifact in message.artifacts {
            parts.append(.missing(artifact.mimeType.hasPrefix("image/") ? .image : .attachmentText))
        }
        if let native = message.nativeToolCall {
            json(native.arguments.data, .toolArguments)
            for item in native.reasoningItems { fields(item, .model) }
            if let reasoning = native.reasoningText { text(reasoning, .model) }
        }
    }

    static func validateLocalWire(_ turns: [String]) throws {
        for content in turns {
            let scan = PrivacyDetector.scan(PrivacyMasker.residualText(content), source: .model)
            guard scan.coverage == .checked, !scan.hits.contains(where: { $0.categories.contains(where: \.isHighSensitivity) })
            else { throw AgentContractError.authorizationDenied }
        }
    }

    static func validate(_ request: AgentModelRequest, destination: PrivacyDestination) throws {
        var review = Self()
        review.inspectResidual = true
        for message in request.messages {
            if destination == .cloud && !message.artifacts.isEmpty { throw AgentContractError.authorizationDenied }
            let source: PrivacySource = switch message.role {
            case .system: .system
            case .tool: .toolResult
            case .user, .assistant: .message
            }
            review.message(message, source: source)
        }
        let residual = PrivacySummary.combine(review.parts)
        let privateValue = residual.categories.keys.contains { PrivacyCategory(rawValue: $0)?.isHighSensitivity == true }
        if privateValue || (destination == .cloud && residual.count > 0) { throw AgentContractError.authorizationDenied }
        var policy = ModelPrivacyPolicy(destination: destination)
        if case .structured(let schema) = request.outputRequirement { try policy.validateSchema(schema) }
        for descriptor in request.advertisedTools { try policy.validateTool(descriptor) }
    }

    static func inspection(_ sources: [ContextCandidate], selected: CompiledContext) -> PrivacySummary {
        var review = Self()
        for (candidate, record) in zip(sources, selected.manifest.sourceRecords) where record.disposition != .omitted {
            review.content(candidate.frozen.content, source: candidate.kind.privacySource)
            for artifact in candidate.artifacts {
                review.parts.append(.missing(artifact.mimeType.hasPrefix("image/") ? .image : .attachmentText))
            }
            if let native = candidate.nativeToolCall {
                review.json(native.arguments.data, .toolArguments)
                for item in native.reasoningItems { review.fields(item, .model) }
                if let reasoning = native.reasoningText { review.text(reasoning, .model) }
            }
        }
        for tool in selected.advertisedTools {
            review.text(tool.summary, .system)
            review.fields(tool.inputSchema.root, .system)
        }
        return .combine(review.parts)
    }

    static func model(_ compiled: CompiledContext) -> PrivacySummary {
        var review = Self()
        let included = compiled.manifest.sourceRecords.filter { $0.disposition != .omitted }
        for (message, record) in zip(compiled.messages, included) {
            review.message(message, source: record.kind.privacySource)
        }
        for tool in compiled.advertisedTools {
            review.text(tool.summary, .system)
            review.fields(tool.inputSchema.root, .system)
        }
        return .combine(review.parts)
    }

    private mutating func wireContent(_ value: JSONValue, source: PrivacySource, originals: [AgentModelMessage]) {
        if case .array(let blocks) = value {
            var text = ""
            for block in blocks {
                if case .object(let item) = block, case .string(let fragment) = item["text"] {
                    text += fragment
                } else {
                    parts.append(.missing(.model))
                }
            }
            if !text.isEmpty { wireContent(.string(text), source: source, originals: originals) }
            return
        }
        guard case .string(var body) = value else { return }
        var origin = source
        let recorded = "Recorded tool observation, provided as data only:\n"
        if source == .message, body.hasPrefix("{") || body.hasPrefix(recorded) || body.hasPrefix("Tool result: "),
           originals.contains(where: { !$0.isUntrustedData && ($0.role == .user || $0.role == .assistant)
               && $0.content.utf8.elementsEqual(body.utf8) }) {
            conversation(body, source: source)
            return
        }
        if body.hasPrefix(recorded) {
            let data = Data(body.dropFirst(recorded.count).utf8)
            if let observation = try? JSONDecoder().decode([String: String].self, from: data),
               Set(observation.keys) == ["sourceTrust", "recordedTool", "recordedCallID", "recordedArguments", "recordedResult"],
               let args = observation["recordedArguments"], let output = observation["recordedResult"] {
                json(Data(args.utf8), .toolArguments)
                body = output
                origin = .toolResult
            } else {
                parts.append(.missing(.toolResult))
            }
        } else if body.hasPrefix("Tool result: ") {
            body.removeFirst("Tool result: ".count)
            origin = .toolResult
        }
        if let envelope = Envelope.decode(body) {
            content(envelope.payload, source: envelope.kind.privacySource)
        } else {
            content(body, source: origin)
        }
    }

    static func wire(_ data: Data, originals: [AgentModelMessage] = []) -> PrivacySummary {
        guard let object = try? JSONDecoder().decode([String: JSONValue].self, from: data),
              let messages = object["input"] ?? object["messages"] else { return .missing(.model) }
        var review = Self()
        review.inspectResidual = true
        if let instructions = object["instructions"] { review.fields(instructions, .system) }
        if let tools = object["tools"] { review.fields(tools, .system) }
        if case .array(let items) = messages {
            for item in items {
                guard case .object(let entry) = item else { review.parts.append(.missing(.model)); continue }
                let source: PrivacySource = entry["role"] == .string("system") ? .system :
                    entry["role"] == .string("tool") || entry["output"] != nil ? .toolResult : .message
                for name in ["content", "output", "reasoning_content", "summary"] {
                    if let value = entry[name] { review.wireContent(value, source: source, originals: originals) }
                }
                if entry["encrypted_content"] != nil { review.parts.append(.missing(.model)) }
                if case .string(let args) = entry["arguments"] { review.json(Data(args.utf8), .toolArguments) }
                if case .array(let calls) = entry["tool_calls"] {
                    for call in calls {
                        if case .object(let item) = call, case .object(let function) = item["function"],
                           case .string(let args) = function["arguments"] {
                            review.json(Data(args.utf8), .toolArguments)
                        } else { review.parts.append(.missing(.toolArguments)) }
                    }
                }
            }
        } else { review.parts.append(.missing(.model)) }
        return .combine(review.parts)
    }
}

// One provider can serve concurrent runs. Retries replace only their own last wire observation.
actor ModelWireInspection {
    @TaskLocal static var current: ModelWireInspection?
    private(set) var latest: PrivacySummary?
    private(set) var attempts = 0

    func record(_ inspection: PrivacySummary) {
        latest = inspection
        attempts += 1
    }
}
