// SPDX-License-Identifier: MIT

@_spi(AgentRuntime) import AgentContracts
@_spi(AgentRuntime) @testable import AgentRuntime
import Foundation
import LLMCore
import XCTest

final class BuiltinPureToolTests: XCTestCase {
    func testOnlyCalculatorAndDateTimeMaySkipTheBoundary() throws {
        XCTAssertEqual(BuiltinPureTool.Operation.allCases.map(\.rawValue), ["calculator", "current_datetime"])
        for operation in BuiltinPureTool.Operation.allCases {
            let descriptor = try BuiltinPureTool(operation).descriptor
            XCTAssertEqual(descriptor.id.logicalID, try AgentToolLogicalID(providerID: "builtin", name: operation.rawValue))
            XCTAssertEqual(descriptor.effects, [.localPure])
            XCTAssertEqual(descriptor.requiredCapabilities, AgentCapabilitySet([]))
            XCTAssertEqual(descriptor.timeoutPolicy.maximumMilliseconds, 5_000)
            XCTAssertEqual(descriptor.id.trustRevision, "builtin.v1")
            XCTAssertEqual(descriptor.id.version, SemanticVersion("1.0.0"))
            XCTAssertEqual(descriptor.idempotency, .pureRead)
            XCTAssertEqual(descriptor.retryPolicy, .never)
        }
        XCTAssertThrowsError(try BuiltinPureTool(.calculator, maximumResponseBytes: 0)) { error in
            XCTAssertEqual(error as? BuiltinPureToolError, .invalidResponseLimit)
        }
    }

    func testDescriptorConvertsParametersWithoutWideningSchema() throws {
        let input = try BuiltinToolSchema.inputSchema(for: ToolSchema(name: "fixture", description: "Example",
            parameters: [
                ToolParam(name: "text", kind: .string, description: "Text"),
                ToolParam(name: "count", kind: .number, description: "Count", required: false),
                ToolParam(name: "flag", kind: .boolean, description: "Flag")
            ]))
        var fields: [String: JSONValue] = ["text": .string("example"), "flag": .bool(true)]
        XCTAssertTrue(try input.validates(instance: .object(fields)))
        fields["count"] = .number(2.5)
        XCTAssertTrue(try input.validates(instance: .object(fields)))
        fields["other"] = .integer(1)
        XCTAssertFalse(try input.validates(instance: .object(fields)))
        fields["other"] = nil
        fields["flag"] = nil
        XCTAssertFalse(try input.validates(instance: .object(fields)))
    }

    func testRejectedDescriptorCannotPrepareOrExecute() async throws {
        let calculator = try PureToolFixture()
        let clock = try PureToolFixture(operation: .currentDateTime)
        do {
            _ = try await calculator.adapter.prepare(request: clock.request, context: clock.preparationContext)
            XCTFail("Preparing a different operation should fail")
        } catch ToolV2ContractError.descriptorMismatch {}
        let execution = try await clock.execution()
        do {
            for try await _ in calculator.adapter.execute(prepared: execution.authorized, context: execution.context) {}
            XCTFail("Execution must stay bound to the authorized descriptor")
        } catch ToolV2ContractError.executingWrongDescriptor {}
    }

    func testPureOperationsUseCanonicalArgumentsWithNoExternalClaim() async throws {
        for operation in BuiltinPureTool.Operation.allCases {
            let fixture = try PureToolFixture(operation: operation)
            let execution = try await fixture.execution()
            let plan = execution.authorized.prepared.externalOperation.plan
            XCTAssertEqual(plan.kind, .localPure)
            XCTAssertEqual(plan.canonicalArguments, fixture.sanitized)
            XCTAssertEqual(plan.payloadDigest, fixture.sanitized.fingerprint)
            XCTAssertEqual(plan.maximumResponseBytes, 64 * 1_024)
            for _ in 0..<2 {
                let outcome = try await ToolExecutor().execute(tool: fixture.adapter, authorized: execution.authorized,
                                                               context: execution.context)
                guard case .completed(let results) = outcome, case .text(let text) = results.first else {
                    return XCTFail("Expected local result")
                }
                if operation == .calculator { XCTAssertEqual(text.value, "42") }
                else { XCTAssertFalse(text.value.isEmpty) }
            }
        }
    }

    func testCancellationIsTyped() async throws {
        let fixture = try PureToolFixture()
        let execution = try await fixture.execution(cancellation: AlwaysCancelledPureTool())
        let outcome = try await ToolExecutor().execute(tool: fixture.adapter, authorized: execution.authorized,
                                                       context: execution.context)
        guard case .failed(let failure) = outcome else { return XCTFail("Expected cancellation") }
        XCTAssertEqual(failure.code, "tool.cancelled")
        XCTAssertEqual(failure.classification, .cancelled)
        XCTAssertEqual(failure.externalEffect, .confirmedNone)
    }

    func testResponseCeilingFailsClosedWithoutPublishingTerminalSuccess() async throws {
        let fixture = try PureToolFixture(maximumResponseBytes: 1)
        let execution = try await fixture.execution()
        let sink = PureToolEventSink()
        do {
            _ = try await ToolExecutor().execute(tool: fixture.adapter, authorized: execution.authorized,
                                                 context: execution.context, eventSink: sink)
            XCTFail("A result larger than its approved ceiling must fail")
        } catch ToolV2ContractError.providerThrewBeforeTerminal {}
        let events = await sink.events()
        XCTAssertTrue(events.isEmpty)
    }
}

private struct PureToolFixture {
    let adapter: BuiltinPureTool
    let runID: AgentRunID
    let arguments: CanonicalJSON
    let sanitized: SanitizedCanonicalJSON
    let request: ToolExecutionRequest
    let preparationContext: ToolPreparationContext
    let authority: TrustedRunAuthority
    let attestor: LocalSanitizationAttestor

    init(
        operation: BuiltinPureTool.Operation = .calculator,
        maximumResponseBytes: UInt64 = 64 * 1_024,
        offset: Int = 0
    ) throws {
        func uuid(_ value: Int) -> UUID {
            UUID(uuidString: String(format: "10000000-0000-0000-0000-%012x", value + offset))!
        }
        adapter = try BuiltinPureTool(
            operation,
            trustRevision: "built-in-1",
            maximumResponseBytes: maximumResponseBytes
        )
        runID = AgentRunID(rawValue: uuid(1))
        arguments = try CanonicalJSON(.object(operation == .calculator ? ["expression": .string("6 × 7")] : [:]))
        attestor = try LocalSanitizationAttestor(
            key: Data(repeating: UInt8(0x60 + offset), count: 32),
            policyRevision: 1
        )
        sanitized = try attestor.attest(
            value: arguments,
            redaction: RedactionMetadata(classification: .sensitive, policyVersion: 1)
        )
        let call = ProposedToolCall(
            invocationID: ToolInvocationID(rawValue: uuid(2)),
            toolID: adapter.descriptor.id.logicalID,
            arguments: arguments
        )
        request = try ToolExecutionRequest(
            proposedCall: call,
            descriptor: adapter.descriptor,
            sanitizedArguments: sanitized
        )
        let ceiling = RunCapabilityCeiling(authority: .empty)
        let grant = try StepCapabilityGrant(runCeiling: ceiling, authority: .empty)
        preparationContext = ToolPreparationContext(
            requestID: AgentRequestID(rawValue: uuid(3)),
            runID: runID,
            conversationID: ConversationID(rawValue: uuid(4)),
            stepID: AgentStepID(rawValue: uuid(5)),
            capabilityGrant: grant
        )
        authority = try TrustedRunAuthority(
            runID: runID,
            ceiling: ceiling,
            policyRevision: 1
        )
    }

    func execution(
        cancellation: any ToolCancellationChecking = NeverCancelledPureTool()
    ) async throws -> (authorized: AuthorizedToolInvocation, context: ToolExecutionContext) {
        let prepared = try await adapter.prepare(
            request: request,
            context: preparationContext
        )
        let engine = try DefaultApprovalPolicyEngine(
            policyVersion: 1,
            sanitizationValidator: attestor
        )
        let authorization = try await engine.bindLocalPolicy(
            prepared: prepared.externalOperation,
            approvalID: ApprovalID(),
            trustedRunAuthority: authority,
            at: AgentTimestamp(rawValue: 1_000)
        )
        let authorized = try AuthorizedToolInvocation(
            prepared: prepared,
            authorization: authorization
        )
        let context = try ToolExecutionContext(
            authorized: authorized,
            deadline: AgentTimestamp(rawValue: 9_000),
            attemptNumber: 1,
            budgetReservationID: BudgetReservationID(),
            cancellation: cancellation,
            artifactWriter: RejectingPureToolArtifactWriter(),
            logger: PureToolLogger(),
            authorizationClock: FixedAuthorizationClock(),
            authorizationPolicyValidator: engine,
            attemptLedger: TestAttemptLedger()
        )
        return (authorized, context)
    }
}

private struct NeverCancelledPureTool: ToolCancellationChecking {
    func isCancelled() async -> Bool { false }
}

private struct AlwaysCancelledPureTool: ToolCancellationChecking {
    func isCancelled() async -> Bool { true }
}

private struct RejectingPureToolArtifactWriter: ToolArtifactWriting {
    func commit(
        data: Data,
        mimeType: String,
        semanticType: String?,
        retention: ArtifactRetentionPolicy,
        sensitivity: RedactionClassification
    ) async throws -> ArtifactReference {
        throw PureToolTestError.unexpectedArtifact
    }
}

private actor PureToolLogger: ToolRedactedLogging {
    func record(code: String, metadata: [String: String]) {}
}

private actor PureToolEventSink: ToolExecutionEventSink {
    private var recorded: [ToolExecutionEvent] = []

    func receive(_ event: ToolExecutionEvent) { recorded.append(event) }
    func events() -> [ToolExecutionEvent] { recorded }
}

private enum PureToolTestError: Error {
    case unexpectedArtifact
}
