// SPDX-License-Identifier: MIT

@_spi(AgentRuntime) import AgentContracts
import Foundation

// All projections of one model request share numbering. Nothing here is retained by a provider.
struct ModelPrivacyPolicy {
    private var masker: PrivacyMasker
    private var counts: [String: PrivacyMaskingSummary] = [:]

    init(destination: PrivacyDestination) {
        masker = PrivacyMasker(destination: destination)
    }

    func receipt(for compiled: CompiledContext, candidates: [ContextCandidate]) -> PrivacyMaskingSummary {
        var removed = 0, replaced = 0
        for (candidate, record) in zip(candidates, compiled.manifest.sourceRecords) where record.disposition != .omitted {
            guard let count = counts[candidate.key] else { continue }
            var droppedHigh = 0, droppedOrdinary = 0
            if record.disposition == .truncated, let length = record.selectedUTF8Range?.length {
                let tail = String(decoding: candidate.frozen.content.utf8.dropFirst(Int(length)), as: UTF8.self)
                let utf16 = tail as NSString
                for range in PrivacyMasker.markerRanges(tail) {
                    if utf16.substring(with: range).hasSuffix("已移除]") { droppedHigh += 1 }
                    else { droppedOrdinary += 1 }
                }
            }
            removed += max(0, count.removed - droppedHigh)
            replaced += max(0, count.replaced - droppedOrdinary)
        }
        return PrivacyMaskingSummary(destination: masker.destination, removed: removed, replaced: replaced)
    }

    mutating func project(_ candidate: ContextCandidate) throws -> ContextCandidate {
        let source = candidate.kind.privacySource
        let before = masker.receipt
        let input = candidate.frozen
        let content = try payload(input.content, source: source)
        let native = try candidate.nativeToolCall.map { call in
            try validateIdentity(call.callID)
            try validateIdentity(call.name)
            return try NativeToolCallContext(
                selectionDigest: call.selectionDigest, callID: call.callID, name: call.name,
                arguments: CanonicalJSON(fields(decode(call.arguments.data), source: .toolArguments)),
                reasoningItems: call.reasoningItems.map { try fields($0, source: .model) },
                reasoningText: call.reasoningText.map { masker.mask($0, source: .model) }
            )
        }
        let after = masker.receipt
        counts[candidate.key] = PrivacyMaskingSummary(destination: after.destination,
            removed: after.removed - before.removed, replaced: after.replaced - before.replaced)
        let frozen = try FrozenContextText(sourceID: input.sourceID, revision: input.revision, content: content)
        // Metadata in an untrusted envelope is sent verbatim. Do not send private custom identifiers.
        if candidate.isUntrustedData {
            try validateIdentity(input.sourceID)
            try validateIdentity(input.revision)
        }
        if masker.destination == .cloud && candidate.artifact == nil && !candidate.artifacts.isEmpty {
            throw AgentContractError.authorizationDenied
        }
        return ContextCandidate(key: candidate.key, kind: candidate.kind, frozen: frozen, role: candidate.role,
            isUntrustedData: candidate.isUntrustedData, artifacts: masker.destination == .cloud ? [] : candidate.artifacts,
            artifact: candidate.artifact, toolInvocationID: candidate.toolInvocationID,
            toolDescriptorID: candidate.toolDescriptorID,
            toolResultDigest: candidate.toolResultDigest == nil ? nil : frozen.contentDigest, nativeToolCall: native)
    }

    private func validateIdentity(_ value: String) throws {
        var check = PrivacyMasker(destination: masker.destination)
        guard check.mask(value, source: .system) == value else { throw AgentContractError.authorizationDenied }
    }

    // Schema and descriptor identities must stay exact. A private schema cannot be silently rewritten.
    mutating func validateSchema(_ schema: JSONSchemaDocument) throws {
        guard try fields(schema.root, source: .system, semanticKeys: false) == schema.root
        else { throw AgentContractError.authorizationDenied }
    }

    mutating func validateTool(_ tool: AgentToolDescriptor) throws {
        try validateIdentity(tool.summary)
        try validateIdentity(tool.title)
        try validateSchema(tool.inputSchema)
        if let output = tool.outputSchema { try validateSchema(output) }
    }

    private func decode(_ data: Data) throws -> JSONValue {
        try AgentWireDecoder.decode(JSONValue.self, from: data, limits: .inlineValue)
    }

    mutating func payload(_ text: String, source: PrivacySource) throws -> String {
        // Tool structured results are canonical JSON embedded as strings in the outcome envelope.
        var normalized = text
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if source == .toolResult, trimmed.hasPrefix("{"),
           let outcome = try? JSONDecoder().decode(AgentToolInvocationOutcome.self, from: Data(trimmed.utf8)),
           case .completed(let collection) = outcome {
            let joined = Self.textBlocks(collection)
            if joined.count != collection.count {
                let updated = try AgentToolInvocationOutcome.completed(ToolResultCollection(joined))
                normalized = String(decoding: try ExecutionEncoding.encode(updated), as: UTF8.self)
                trimmed = normalized
            }
        }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if let object = try? decode(Data(trimmed.utf8)) {
                let projected = try fields(object, source: source)
                return projected == object ? normalized : try CanonicalJSON(projected).string
            } else if source == .toolResult && trimmed.hasPrefix("{\"") {
                throw AgentContractError.authorizationDenied
            }
        }
        return masker.mask(text, source: source)
    }

    static func childField(_ child: String, parent: String) -> String {
        let outer = PrivacyDetector.category(forField: parent)
        if outer?.isHighSensitivity == true { return parent }
        if PrivacyDetector.category(forField: child) != nil || PrivacyDetector.isRecipient(child) { return child }
        return outer != nil || PrivacyDetector.isRecipient(parent) ? parent : child
    }

    // Recurse only within the selected content fields. Protocol identifiers and headers stay outside.
    private mutating func fields(_ value: JSONValue, source: PrivacySource, key: String = "",
                                 semanticKeys: Bool = true, depth: Int = 0) throws -> JSONValue {
        guard depth < 64 else { throw AgentContractError.authorizationDenied }
        let category = semanticKeys ? PrivacyDetector.category(forField: key) : nil
        let field: PrivacySource = semanticKeys && PrivacyDetector.isRecipient(key) ? .recipient : source
        let text: String
        switch value {
        case .array(let entries):
            return .array(try entries.map { try fields($0, source: source, key: key,
                                                      semanticKeys: semanticKeys, depth: depth + 1) })
        case .object(let object):
            var result = [String: JSONValue]()
            for name in object.keys.sorted() {
                try validateIdentity(name)
                if ["image_url", "imageBase64", "jpegBase64", "screenshot", "contentBase64", "dataBase64"].contains(name),
                   semanticKeys {
                    result[name] = .string("[未检查]")
                } else if source == .model && category == nil && ["id", "type", "encrypted_content"].contains(name) {
                    guard case .string(let identity) = object[name] else { throw AgentContractError.authorizationDenied }
                    try validateIdentity(identity)
                    result[name] = .string(identity)
                } else if let child = object[name] {
                    result[name] = try fields(child, source: field, key: Self.childField(name, parent: key),
                                              semanticKeys: semanticKeys, depth: depth + 1)
                }
            }
            return .object(result)
        case .string(let string):
            text = string
            if category == nil, field != .recipient,
               string.hasPrefix("{") || string.hasPrefix("["), let embedded = try? decode(Data(string.utf8)) {
                let projected = try fields(embedded, source: source, depth: depth + 1)
                return projected == embedded ? value : .string(try CanonicalJSON(projected).string)
            }
        case .integer(let number): text = String(number)
        case .unsignedInteger(let number): text = String(number)
        case .number(let number): text = String(number)
        case .null, .bool: return value
        }
        let projected = masker.mask(text, source: field, category: category)
        return projected == text ? value : .string(projected)
    }
}

extension ModelPrivacyPolicy {
    // Generic Swift tools have no dedicated business-field card or restoration authority.
    static func permits(_ call: ProposedToolCall) -> Bool {
        var policy = Self(destination: .monitor)
        guard let args = try? policy.decode(call.arguments.data),
              (try? policy.fields(args, source: .toolArguments)) == args,
              PrivacyMasker.isPublicText(call.arguments.string) else { return false }
        if let native = call.nativeContext {
            guard native.arguments == call.arguments,
                  PrivacyMasker.isPublicText(native.callID), PrivacyMasker.isPublicText(native.name),
                  PrivacyMasker.isPublicText(native.reasoningText ?? ""),
                  let projected = try? policy.fields(.array(native.reasoningItems), source: .model),
                  projected == .array(native.reasoningItems) else { return false }
        }
        return true
    }

    static func safeFailure(_ failure: AgentFailure) throws -> AgentFailure {
        let safeDetails = failure.details.filter { key, value in
            PrivacyDetector.category(forField: key) == nil && !PrivacyDetector.isRecipient(key)
                && PrivacyMasker.isPublicText(key) && PrivacyMasker.isPublicText(value)
        }
        if PrivacyMasker.isPublicText(failure.safeMessage), safeDetails.count == failure.details.count { return failure }
        return try AgentFailure(code: failure.code, classification: failure.classification,
            safeMessage: "Private details of this operation were withheld.",
            retryAdvice: failure.retryAdvice, externalEffect: failure.externalEffect,
            requiredUserAction: failure.requiredUserAction, details: safeDetails, redaction: failure.redaction)
    }

    // A streaming tool may split a single textual result into several adjacent items. Never
    // concatenate across structured fields, resources or attachments.
    static func textBlocks(_ collection: ToolResultCollection) -> [ToolResultContent] {
        guard collection.count > 1 else { return collection.values }
        var result = [ToolResultContent]()
        var pending = [ToolTextResult]()
        func flush() {
            defer { pending.removeAll(keepingCapacity: true) }
            if pending.count > 1 {
                let joined = pending.map(\.value).joined()
                let hits = PrivacyDetector.scan(joined, source: .toolResult).hits
                if !hits.isEmpty {
                    var offset = 0, separateCount = 0, index = 0
                    var lost = false, extended = false
                    for item in pending {
                        let individual = PrivacyDetector.scan(item.value, source: .toolResult).hits
                        separateCount += individual.count
                        for hit in individual {
                            let lower = hit.start + offset, upper = hit.end + offset
                            while index < hits.count && hits[index].end <= lower { index += 1 }
                            guard index < hits.count, hits[index].start <= lower, upper <= hits[index].end,
                                  Set(hit.categories).isSubset(of: hits[index].categories) else {
                                lost = true
                                break
                            }
                            if hits[index].start < lower || upper < hits[index].end { extended = true }
                        }
                        offset += item.value.utf16.count
                    }
                    // An adjacent fragment can also invalidate an existing boundary. Withhold
                    // conflicting groups instead of choosing a less protective interpretation.
                    if lost || extended || separateCount != hits.count {
                        let safe = lost ? "[已隐藏]" : joined
                        if let merged = try? ToolTextResult(safe) { result.append(.text(merged)); return }
                    }
                }
            }
            result += pending.map(ToolResultContent.text)
        }
        for entry in collection {
            if case .text(let value) = entry { pending.append(value) }
            else { flush(); result.append(entry) }
        }
        flush()
        return result
    }

    static func journalOutcome(_ original: AgentToolInvocationOutcome) throws -> AgentToolInvocationOutcome {
        switch original {
        case .failed(let error): return .failed(try safeFailure(error))
        case .uncertain(let error): return .uncertain(try safeFailure(error))
        case .completed(let collection):
            var policy = Self(destination: .monitor)
            let hidden = ToolResultContent.text(try ToolTextResult("[已隐藏]"))
            let entries: [ToolResultContent] = try textBlocks(collection).map { entry in
                switch entry {
                case .text(let value):
                    guard let projected = try? policy.payload(value.value, source: .toolResult),
                          projected == value.value else { return hidden }
                case .structured(let value):
                    guard let decoded = try? policy.decode(value.value.data),
                          let projected = try? policy.fields(decoded, source: .toolResult) else { return hidden }
                    if projected != decoded {
                        return .structured(try ToolStructuredResult(CanonicalJSON(projected)))
                    }
                case .resourceLink(let link):
                    if !PrivacyMasker.isPublicText(link.url) { return hidden }
                case .artifact, .image: break
                }
                return entry
            }
            return try .completed(ToolResultCollection(entries))
        }
    }

    static func preview(_ text: String, limit: Int) -> String {
        var policy = PrivacyMasker(destination: .monitor)
        return String(policy.mask(text, source: .history).prefix(limit))
    }

    static func localSource(_ text: String) -> String {
        var policy = PrivacyMasker(destination: .local)
        return policy.mask(text, source: .message)
    }

    static func validateDestinations(_ destinations: [ExternalDestination]) throws {
        for destination in destinations where destination.kind == .networkEndpoint {
            guard PrivacyMasker.isPublicText(destination.normalizedIdentity) else { throw AgentContractError.authorizationDenied }
        }
    }
}
