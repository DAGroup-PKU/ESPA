// SPDX-License-Identifier: MIT

@_spi(AgentRuntime) import AgentContracts
import Foundation
import LLMCore

public enum BuiltinToolSchema {
    public static func inputSchema(for schema: LLMCore.ToolSchema) throws -> JSONSchemaDocument {
        var properties: [String: JSONValue] = [:]
        var required: [JSONValue] = []
        for parameter in schema.parameters {
            let type: String = switch parameter.kind {
            case .string: "string"
            case .number: "number"
            case .boolean: "boolean"
            }
            properties[parameter.name] = .object([
                "type": .string(type),
                "description": .string(parameter.description),
            ])
            if parameter.required { required.append(.string(parameter.name)) }
        }
        return try JSONSchemaDocument(
            root: .object([
                "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
                "type": .string("object"),
                "properties": .object(properties),
                "required": .array(required),
                "additionalProperties": .bool(false),
            ])
        )
    }

    public static func descriptor(
        for schema: LLMCore.ToolSchema,
        effect: AgentEffect,
        trustRevision: String,
        timeoutMilliseconds: UInt64
    ) throws -> AgentToolDescriptor {
        let input = try inputSchema(for: schema)
        return try AgentToolDescriptor(
            id: AgentToolDescriptorID(
                logicalID: AgentToolLogicalID(providerID: "builtin", name: schema.name),
                version: SemanticVersion("1.0.0")!,
                schemaDigest: input.digest,
                trustRevision: trustRevision
            ),
            title: schema.name,
            summary: schema.description,
            inputSchema: input,
            outputSchema: nil,
            effects: [effect],
            requiredCapabilities: AgentCapabilitySet([effect].compactMap(\.minimumCapability)),
            timeoutPolicy: ToolTimeoutPolicy(maximumMilliseconds: timeoutMilliseconds),
            retryPolicy: .never,
            idempotency: effect == .localWrite ? .nonIdempotent : .pureRead,
            supportsProgress: false,
            supportsCancellation: true
        )
    }
}

/// Only these operations may execute without a network or private-data boundary.
public struct BuiltinPureTool: ToolV2 {
    public enum Operation: String, CaseIterable, Sendable {
        case calculator
        case currentDateTime = "current_datetime"

        fileprivate var implementation: any LLMCore.Tool {
            switch self {
            case .calculator: CalculatorTool()
            case .currentDateTime: DateTimeTool()
            }
        }
    }

    public let descriptor: AgentToolDescriptor
    private let operation: Operation
    private let maximumResponseBytes: UInt64

    public init(
        _ operation: Operation,
        trustRevision: String = "builtin.v1",
        maximumResponseBytes: UInt64 = 64 * 1_024
    ) throws {
        guard maximumResponseBytes > 0 else { throw BuiltinPureToolError.invalidResponseLimit }
        self.operation = operation
        self.maximumResponseBytes = maximumResponseBytes
        descriptor = try BuiltinToolSchema.descriptor(
            for: operation.implementation.schema, effect: .localPure,
            trustRevision: trustRevision, timeoutMilliseconds: 5_000
        )
    }

    public func prepare(
        request: ToolExecutionRequest,
        context: ToolPreparationContext
    ) async throws -> PreparedToolInvocation {
        guard request.descriptor == descriptor,
              request.proposedCall.toolID == descriptor.id.logicalID
        else { throw ToolV2ContractError.descriptorMismatch }
        let plan = try ExternalOperationPlan(
            kind: .localPure,
            subjectID: descriptor.id.logicalID.description,
            canonicalArguments: request.sanitizedArguments,
            payloadDigest: request.sanitizedArguments.fingerprint,
            effects: descriptor.effects,
            requiredCapabilities: descriptor.requiredCapabilities,
            maximumRequestBytes: request.maximumArgumentBytes,
            maximumResponseBytes: maximumResponseBytes,
            timeoutMilliseconds: descriptor.timeoutPolicy.maximumMilliseconds,
            retryPolicy: descriptor.retryPolicy,
            idempotency: descriptor.idempotency,
            userPreview: "",
            descriptorID: descriptor.id.description,
            schemaDigest: descriptor.id.schemaDigest,
            trustRevision: descriptor.id.trustRevision
        )
        return try PreparedToolInvocation(request: request, context: context, plan: plan)
    }

    public func execute(
        prepared: AuthorizedToolInvocation,
        context: ToolExecutionContext
    ) -> AsyncThrowingStream<ToolExecutionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard prepared.prepared.request.descriptor == descriptor,
                          prepared.prepared.request.proposedCall.toolID == descriptor.id.logicalID
                    else { throw ToolV2ContractError.executingWrongDescriptor }
                    if await context.cancellation.isCancelled() { throw CancellationError() }

                    try Task.checkCancellation()
                    let text = await operation.implementation.execute(
                        argumentsJSON: prepared.prepared.request.sanitizedArguments.string
                    )
                    try Task.checkCancellation()
                    if await context.cancellation.isCancelled() { throw CancellationError() }
                    guard UInt64(text.utf8.count) <= maximumResponseBytes else {
                        throw BuiltinPureToolError.invalidBoundaryResult
                    }
                    let results = try ToolResultCollection([
                        .text(try ToolTextResult(text)),
                    ])
                    continuation.yield(.completed(results))
                    continuation.finish()
                } catch is CancellationError {
                    do {
                        continuation.yield(.failed(try Self.cancelledFailure()))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func cancelledFailure() throws -> AgentFailure {
        try AgentFailure(
            code: "tool.cancelled",
            classification: .cancelled,
            safeMessage: "The local tool stopped before producing a result.",
            retryAdvice: .never,
            externalEffect: .confirmedNone,
            requiredUserAction: .none,
            redaction: RedactionMetadata(
                classification: .internalMetadata,
                policyVersion: 1
            )
        )
    }
}

public enum BuiltinPureToolError: Error, Hashable, Sendable {
    case invalidResponseLimit
    case invalidBoundaryResult
}
