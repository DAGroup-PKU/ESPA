// SPDX-License-Identifier: MIT

import Foundation
import AgentContracts
import AgentRuntime
import AppRuntime
import LLMCore
import MobileLLMUI

// MARK: - Shared schema / failure helpers

enum AppToolV2Support {
    enum ToolAdapterError: Error {
        case invalidBoundaryResult
    }

    /// A tool result that is a failure or denial, not a successful payload. Tool V2 adapters turn
    /// these into `.failed` outcomes so a run that recovered from them can never look like a clean
    /// "Completed".
    static func isFailureText(_ text: String) -> Bool {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.hasPrefix("error:")
            || normalized.hasPrefix("couldn't")
            || normalized.hasPrefix("search failed")
            || normalized.hasPrefix("web search failed")
            || normalized.hasPrefix("no web results")
            || normalized.hasPrefix("no wikipedia article")
            || normalized.hasPrefix("calendar access is off")
            || normalized.hasPrefix("reminders access is off")
            || normalized.hasPrefix("location access is off")
            || normalized.hasPrefix("location is unavailable")
            || normalized.hasPrefix("that url isn't a readable web page")
            || normalized.hasPrefix("the page loaded but had no readable text")
    }

    /// Host-only normalization of an engine or document URL so a plan names the bounded endpoint, not
    /// the query-specific path.
    static func hostOnlyDestination(_ url: URL) throws -> ExternalDestination {
        var components = URLComponents()
        components.scheme = url.scheme ?? "https"
        components.host = url.host
        if let port = url.port { components.port = port }
        guard let normalized = components.string else {
            throw AgentContractError.invalidExternalOperationPlan("invalid network destination")
        }
        return try ExternalDestination(kind: .networkEndpoint, normalizedIdentity: normalized)
    }

    static func cancelledFailure() throws -> AgentFailure {
        try AgentFailure(
            code: "tool.cancelled",
            classification: .cancelled,
            safeMessage: "The tool stopped before producing a result.",
            retryAdvice: .never,
            externalEffect: .confirmedNone,
            requiredUserAction: .none,
            redaction: RedactionMetadata(classification: .internalMetadata, policyVersion: 1)
        )
    }

    static func toolFailure(code: String, message: String) throws -> AgentFailure {
        try AgentFailure(
            code: code,
            classification: .permanent,
            safeMessage: message,
            retryAdvice: .never,
            externalEffect: .confirmedNone,
            requiredUserAction: .none,
            redaction: RedactionMetadata(classification: .internalMetadata, policyVersion: 1)
        )
    }

    /// Extracts a bounded text payload carried out of a boundary as canonical JSON.
    static func textValue(_ value: ExternalOperationBoundaryValue) throws -> String? {
        guard case .canonicalJSON(let json) = value else { return nil }
        let decoded = try AgentWireDecoder.decode(JSONValue.self, from: json.data, limits: .inlineValue)
        guard case .string(let text) = decoded else { return nil }
        return text
    }

    static func canonicalText(_ text: String) throws -> ExternalOperationBoundaryCompletion {
        try ExternalOperationBoundaryCompletion(
            value: .canonicalJSON(CanonicalJSON(.string(text)))
        )
    }
}

// MARK: - Web Search

/// Adapts the legacy `WebSearchTool` to Tool V2. Every engine fetch crosses the authorization gate as
/// its own bounded network hop; the primary engine is the plan destination and the rest are fallbacks.
public final class AppWebSearchToolAdapter: ToolV2, @unchecked Sendable {
    public let descriptor: AgentToolDescriptor
    private let tool: WebSearchTool
    private let frozenSchema: LLMCore.ToolSchema
    private let engines: [SearchEngine]
    private let baiduEndpoint: @Sendable () -> String
    private let baiduCredential: @Sendable () -> String
    private let maximumResponseBytes: UInt64
    private let timeoutMilliseconds: UInt64

    public init(
        tool: WebSearchTool,
        baiduEndpoint: @escaping @Sendable () -> String = { PhoneWebSearch.baiduEndpoint },
        baiduCredential: @escaping @Sendable () -> String = { PhoneWebSearch.baiduAPIKey },
        providerID: String = "builtin",
        version: SemanticVersion = SemanticVersion("1.0.0")!,
        trustRevision: String,
        timeoutMilliseconds: UInt64 = 30_000,
        maximumResponseBytes: UInt64 = 1 * 1_024 * 1_024
    ) throws {
        let schema = tool.schema
        let inputSchema = try BuiltinToolSchema.inputSchema(for: schema)
        let logicalID = try AgentToolLogicalID(providerID: providerID, name: schema.name)
        descriptor = try AgentToolDescriptor(
            id: AgentToolDescriptorID(
                logicalID: logicalID,
                version: version,
                schemaDigest: inputSchema.digest,
                trustRevision: trustRevision
            ),
            title: schema.name,
            summary: schema.description,
            inputSchema: inputSchema,
            outputSchema: nil,
            effects: [.networkRead],
            requiredCapabilities: AgentCapabilitySet([.networkRead]),
            timeoutPolicy: ToolTimeoutPolicy(maximumMilliseconds: timeoutMilliseconds),
            retryPolicy: .never,
            idempotency: .pureRead,
            supportsProgress: false,
            supportsCancellation: true
        )
        self.tool = tool
        frozenSchema = schema
        engines = tool.engines
        self.baiduEndpoint = baiduEndpoint
        self.baiduCredential = baiduCredential
        self.maximumResponseBytes = maximumResponseBytes
        self.timeoutMilliseconds = timeoutMilliseconds
    }

    public func prepare(
        request: ToolExecutionRequest,
        context: ToolPreparationContext
    ) async throws -> PreparedToolInvocation {
        guard request.descriptor == descriptor,
              request.proposedCall.toolID == descriptor.id.logicalID,
              tool.schema == frozenSchema
        else { throw ToolV2ContractError.descriptorMismatch }
        let query = try Self.query(from: request.sanitizedArguments.string)
        let authority = context.capabilityGrant.authority
        let billable = try AgentDataCategory(rawValue: "web.search.billable")
        let routes = try searchRoutes(query: query, granted: authority.destinations,
                                      allowBillable: authority.dataCategories.contains(billable))
        let destinations = routes.map(\.destination)
        guard let first = destinations.first else { throw AgentContractError.capabilityEscalation([]) }
        var categories = [try AgentDataCategory(rawValue: "web.search")]
        var preview = "Search the web for: \(query)"
        if routes.contains(where: \.isBillable) {
            categories.append(billable)
            preview += " · Baidu Search API may incur charges."
        }
        let plan = try ExternalOperationPlan(
            kind: .tool,
            subjectID: descriptor.id.logicalID.description,
            canonicalArguments: request.sanitizedArguments,
            destination: first,
            allowedFallbacks: Array(destinations.dropFirst()),
            dataCategories: categories,
            payloadDigest: request.sanitizedArguments.fingerprint,
            executionConstraintDigest: Self.routeDigest(routes),
            effects: descriptor.effects,
            requiredCapabilities: descriptor.requiredCapabilities,
            maximumRequestBytes: request.maximumArgumentBytes,
            maximumResponseBytes: maximumResponseBytes,
            timeoutMilliseconds: timeoutMilliseconds,
            retryPolicy: descriptor.retryPolicy,
            idempotency: descriptor.idempotency,
            userPreview: preview,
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
        AsyncThrowingStream<ToolExecutionEvent, Error>(bufferingPolicy: .unbounded) { continuation in
            let task = Task {
                do {
                    guard prepared.prepared.request.descriptor == descriptor,
                          prepared.prepared.request.proposedCall.toolID == descriptor.id.logicalID,
                          tool.schema == frozenSchema
                    else { throw ToolV2ContractError.executingWrongDescriptor }
                    let request = prepared.prepared.request
                    let query = try Self.query(from: request.sanitizedArguments.string)
                    let plan = prepared.prepared.externalOperation.plan
                    let granted = [plan.destination].compactMap { $0 } + plan.allowedFallbacks
                    let billable = try AgentDataCategory(rawValue: "web.search.billable")
                    let routes = try searchRoutes(query: query, granted: granted,
                                                  allowBillable: plan.dataCategories.contains(billable))
                    let digest = Self.routeDigest(routes)
                    guard digest == plan.executionConstraintDigest,
                          routes.first?.destination == plan.destination,
                          Set(routes.map(\.destination)) == Set(granted)
                    else { throw ToolV2ContractError.preparedPlanMismatch }
                    for route in routes {
                        try Task.checkCancellation()
                        if await context.cancellation.isCancelled() { throw CancellationError() }
                        do {
                            let boundary = try await context.performBoundary(
                                observation: ExternalOperationObservation(
                                    destination: route.destination,
                                    dataCategories: route.isBillable ? plan.dataCategories
                                        : [try AgentDataCategory(rawValue: "web.search")],
                                    effects: [.networkRead],
                                    requestBytes: UInt64(route.request.httpBody?.count ?? route.url.utf8.count),
                                    responseBytesLimit: maximumResponseBytes,
                                    payloadDigest: request.sanitizedArguments.fingerprint,
                                    executionConstraintDigest: digest,
                                    descriptorID: descriptor.id.description,
                                    schemaDigest: descriptor.id.schemaDigest,
                                    trustRevision: descriptor.id.trustRevision
                                ),
                                operation: { control in
                                    let data = try await self.fetch(route)
                                    try await control.consumeResponseBytes(UInt64(data.count))
                                    return try AppToolV2Support.canonicalText(
                                        route.render(data, query: query)
                                    )
                                }
                            )
                            guard let text = try AppToolV2Support.textValue(boundary.value) else {
                                throw AppToolV2Support.ToolAdapterError.invalidBoundaryResult
                            }
                            try Task.checkCancellation()
                            continuation.yield(.completed(try ToolResultCollection([
                                .text(try ToolTextResult(text)),
                            ])))
                            continuation.finish()
                            return
                        } catch is WebSearchTool.ToolNetError {
                            await context.logger.record(
                                code: "tool.web-search.engine-failed",
                                metadata: ["engine": route.engine?.rawValue ?? "baidu"]
                            )
                        }
                    }
                    continuation.yield(.failed(
                        try AppToolV2Support.toolFailure(
                            code: "tool.web-search.unreachable",
                            message: "Web search failed: all search engines returned no results or were unreachable."
                        )
                    ))
                    continuation.finish()
                } catch is CancellationError {
                    do {
                        continuation.yield(.failed(try AppToolV2Support.cancelledFailure()))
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

    private static func query(from argumentsJSON: String) throws -> String {
        guard let data = argumentsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["query"] as? String,
              let query = PhoneWebSearch.publicSearchQuery(raw)
        else { throw ToolV2ContractError.invalidArguments }
        return query
    }

    private struct SearchRoute: Sendable {
        let engine: SearchEngine?
        let request: URLRequest
        let destination: ExternalDestination
        var url: String { request.url?.absoluteString ?? "" }
        var isBillable: Bool { engine == nil }

        init(engine: SearchEngine?, request: URLRequest) throws {
            guard let url = request.url else { throw WebSearchTool.ToolNetError.badURL }
            self.engine = engine
            self.request = request
            destination = try AppToolV2Support.hostOnlyDestination(url)
        }

        func render(_ data: Data, query: String) throws -> String {
            let results: [SearchResult]
            if let engine {
                guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
                else { throw WebSearchTool.ToolNetError.badResponse }
                results = WebSearchTool.parse(engine: engine, html: html)
            } else {
                results = PhoneWebSearch.baiduSearchEvidence(data)?.sources.map {
                    SearchResult(title: $0.title, url: $0.url, snippet: $0.excerpt)
                } ?? []
            }
            guard !results.isEmpty else { throw WebSearchTool.ToolNetError.badResponse }
            return WebSearchTool.render(results, query: query)
        }
    }

    // A destination alone cannot distinguish a configured API path change or a POST from a GET.
    private static func routeDigest(_ routes: [SearchRoute]) -> StableDigest {
        let text = routes.map { "\($0.request.httpMethod ?? "GET") \($0.url)" }.joined(separator: "\n")
        return StableDigest.sha256(Data(text.utf8))
    }

    private func searchRoutes(query: String, granted: [ExternalDestination], allowBillable: Bool) throws -> [SearchRoute] {
        var routes: [SearchRoute] = []
        var remaining = Set(granted)
        if allowBillable, let url = try? Self.baiduURL(baiduEndpoint()) {
            let route = try SearchRoute(engine: nil, request: PhoneWebSearch.baiduSearchRequest(query, url: url))
            if remaining.remove(route.destination) != nil { routes.append(route) }
        }
        // The general phone research pipeline can reformulate queries and open result pages.
        // This itinerary issues only the exact approved query, at most once per origin.
        for (index, engine) in ([SearchEngine.bing] + engines).enumerated() {
            guard let url = PhoneWebSearch.singleSearchURL(engine, query: query, bingChina: index == 0)?.url
            else { throw WebSearchTool.ToolNetError.badURL }
            var request = URLRequest(url: url, timeoutInterval: 10)
            request.setValue(WebSearchTool.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
            request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let route = try SearchRoute(engine: engine, request: request)
            if remaining.remove(route.destination) != nil { routes.append(route) }
        }
        return routes
    }

    private func fetch(_ route: SearchRoute) async throws -> Data {
        var request = route.request
        if route.isBillable {
            guard baiduEndpoint() == route.url else { throw ToolV2ContractError.preparedPlanMismatch }
            let key = baiduCredential()
            guard !key.isEmpty,
                  key != PhoneWebSearch.defaultBaiduAPIKey || route.url == PhoneWebSearch.defaultBaiduEndpoint
            else { throw WebSearchTool.ToolNetError.badURL }
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        try Task.checkCancellation()
        return try await tool.fetchSingleSearch(request, byteLimit: Int(clamping: maximumResponseBytes))
    }

    private static func baiduURL(_ value: String) throws -> URL {
        guard let url = URL(string: value), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { throw WebSearchTool.ToolNetError.badURL }
        return url
    }

    public static func baiduDestination() throws -> ExternalDestination {
        try AppToolV2Support.hostOnlyDestination(baiduURL(PhoneWebSearch.baiduEndpoint))
    }

    public static func bingCNDestination() throws -> ExternalDestination {
        try ExternalDestination(kind: .networkEndpoint, normalizedIdentity: "https://cn.bing.com")
    }

    /// Host-only destination for one engine. Public so the app's run ceiling can enumerate the exact
    /// bounded endpoint set from the user's configured engines.
    public static func destination(engine: SearchEngine) throws -> ExternalDestination {
        // The DESTINATION is the engine host, not the query-specific URL: a run ceiling can enumerate
        // the bounded endpoint set, and the query itself travels as the canonical argument.
        guard let url = WebSearchTool.endpoint(engine: engine, query: "probe"),
              let host = url.host
        else {
            throw WebSearchTool.ToolNetError.badURL
        }
        var components = URLComponents()
        components.scheme = url.scheme ?? "https"
        components.host = host
        if let port = url.port { components.port = port }
        guard let normalized = components.string else { throw WebSearchTool.ToolNetError.badURL }
        return try ExternalDestination(kind: .networkEndpoint, normalizedIdentity: normalized)
    }
}

// MARK: - Wikipedia (networkRead, bounded to the language-specific wikipedia host)

/// Adapts the legacy `WikipediaTool` to Tool V2. The destination is `{lang}.wikipedia.org` chosen from
/// the query, so the run ceiling can enumerate both language hosts exactly; both network steps of the
/// lookup run inside one authorized boundary hop.
public final class AppWikipediaToolAdapter: ToolV2, @unchecked Sendable {
    public let descriptor: AgentToolDescriptor
    private let tool: WikipediaTool
    private let frozenSchema: LLMCore.ToolSchema
    private let maximumResponseBytes: UInt64
    private let timeoutMilliseconds: UInt64

    public init(
        tool: WikipediaTool,
        providerID: String = "builtin",
        version: SemanticVersion = SemanticVersion("1.0.0")!,
        trustRevision: String,
        timeoutMilliseconds: UInt64 = 30_000,
        maximumResponseBytes: UInt64 = 2 * 1_024 * 1_024
    ) throws {
        let schema = tool.schema
        let inputSchema = try BuiltinToolSchema.inputSchema(for: schema)
        let logicalID = try AgentToolLogicalID(providerID: providerID, name: schema.name)
        descriptor = try AgentToolDescriptor(
            id: AgentToolDescriptorID(
                logicalID: logicalID,
                version: version,
                schemaDigest: inputSchema.digest,
                trustRevision: trustRevision
            ),
            title: schema.name,
            summary: schema.description,
            inputSchema: inputSchema,
            outputSchema: nil,
            effects: [.networkRead],
            requiredCapabilities: AgentCapabilitySet([.networkRead]),
            timeoutPolicy: ToolTimeoutPolicy(maximumMilliseconds: timeoutMilliseconds),
            retryPolicy: .never,
            idempotency: .pureRead,
            supportsProgress: false,
            supportsCancellation: true
        )
        self.tool = tool
        frozenSchema = schema
        self.maximumResponseBytes = maximumResponseBytes
        self.timeoutMilliseconds = timeoutMilliseconds
    }

    public static func destination(lang: String) throws -> ExternalDestination {
        guard let url = URL(string: "https://\(lang).wikipedia.org/") else {
            throw WikipediaTool.ToolNetError.badURL
        }
        return try AppToolV2Support.hostOnlyDestination(url)
    }

    public func prepare(
        request: ToolExecutionRequest,
        context: ToolPreparationContext
    ) async throws -> PreparedToolInvocation {
        guard request.descriptor == descriptor,
              request.proposedCall.toolID == descriptor.id.logicalID,
              tool.schema == frozenSchema
        else { throw ToolV2ContractError.descriptorMismatch }
        guard let query = Self.query(from: request.sanitizedArguments.string),
              !query.trimmingCharacters(in: .whitespaces).isEmpty
        else { throw ToolV2ContractError.invalidArguments }
        let lang = WikipediaTool.lang(for: query)
        let plan = try ExternalOperationPlan(
            kind: .tool,
            subjectID: descriptor.id.logicalID.description,
            canonicalArguments: request.sanitizedArguments,
            destination: try Self.destination(lang: lang),
            dataCategories: [try AgentDataCategory(rawValue: "web.wikipedia")],
            payloadDigest: request.sanitizedArguments.fingerprint,
            effects: [.networkRead],
            requiredCapabilities: AgentCapabilitySet([.networkRead]),
            maximumRequestBytes: request.maximumArgumentBytes,
            maximumResponseBytes: maximumResponseBytes,
            timeoutMilliseconds: timeoutMilliseconds,
            retryPolicy: .never,
            idempotency: .pureRead,
            userPreview: "Look up \"\(query)\" on Wikipedia",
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
                          prepared.prepared.request.proposedCall.toolID == descriptor.id.logicalID,
                          tool.schema == frozenSchema
                    else { throw ToolV2ContractError.executingWrongDescriptor }
                    if await context.cancellation.isCancelled() { throw CancellationError() }
                    let arguments = prepared.prepared.request.sanitizedArguments.string
                    guard let query = Self.query(from: arguments) else {
                        throw ToolV2ContractError.invalidArguments
                    }
                    let lang = WikipediaTool.lang(for: query)
                    let boundary = try await context.performBoundary(
                        observation: ExternalOperationObservation(
                            destination: try Self.destination(lang: lang),
                            dataCategories: [try AgentDataCategory(rawValue: "web.wikipedia")],
                            effects: [.networkRead],
                            requestBytes: UInt64(arguments.utf8.count),
                            responseBytesLimit: maximumResponseBytes,
                            payloadDigest: prepared.prepared.request.sanitizedArguments.fingerprint,
                            descriptorID: descriptor.id.description,
                            schemaDigest: descriptor.id.schemaDigest,
                            trustRevision: descriptor.id.trustRevision
                        ),
                        operation: { control in
                            if await context.cancellation.isCancelled() { throw CancellationError() }
                            let limit = Int(clamping: self.maximumResponseBytes)
                            let search = try await self.tool.fetchSearch(query: query, lang: lang, maximumBytes: limit)
                            try await control.consumeResponseBytes(UInt64(search.count))
                            guard let title = WikipediaTool.parseTopTitle(search) else {
                                throw WikipediaTool.ToolNetError.badResponse
                            }
                            try await context.revalidate()
                            let summaryData = try await self.tool.fetchSummary(
                                title: title, lang: lang, maximumBytes: limit - search.count
                            )
                            try await control.consumeResponseBytes(UInt64(summaryData.count))
                            let summary = WikipediaTool.parseSummary(summaryData)
                            let text = summary.isEmpty
                                ? "No Wikipedia article found for \"\(query)\"."
                                : "\(title): \(summary)"
                            return try AppToolV2Support.canonicalText(text)
                        }
                    )
                    let text = try AppToolV2Support.textValue(boundary.value) ?? ""
                    try Task.checkCancellation()
                    if AppToolV2Support.isFailureText(text) {
                        continuation.yield(.failed(try AppToolV2Support.toolFailure(
                            code: "tool.wikipedia.failed",
                            message: text
                        )))
                    } else {
                        continuation.yield(.completed(try ToolResultCollection([
                            .text(try ToolTextResult(text)),
                        ])))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    do {
                        continuation.yield(.failed(try AppToolV2Support.cancelledFailure()))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                } catch let contract as AgentContractError {
                    continuation.finish(throwing: contract)
                } catch {
                    do {
                        continuation.yield(.failed(try AppToolV2Support.toolFailure(
                            code: "tool.wikipedia.failed",
                            message: "Wikipedia lookup failed or returned no article."
                        )))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func query(from argumentsJSON: String) -> String? {
        guard let data = argumentsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let query = object["query"] as? String
        else { return nil }
        return query
    }
}

// MARK: - Webpage reader (networkRead, user-supplied https destination)

/// Adapts the legacy `WebScraperTool` to Tool V2. The destination is the host of the user-supplied
/// URL; the run ceiling covers it with the https-only wildcard, and the tool's SSRF/redirect guards
/// still run inside the authorized boundary before any byte reaches the network.
public final class AppWebScraperToolAdapter: ToolV2, @unchecked Sendable {
    public let descriptor: AgentToolDescriptor
    private let tool: WebScraperTool
    private let frozenSchema: LLMCore.ToolSchema
    private let maximumResponseBytes: UInt64
    private let timeoutMilliseconds: UInt64

    public init(
        tool: WebScraperTool,
        providerID: String = "builtin",
        version: SemanticVersion = SemanticVersion("1.0.0")!,
        trustRevision: String,
        timeoutMilliseconds: UInt64 = 30_000,
        maximumResponseBytes: UInt64 = 2 * 1_024 * 1_024
    ) throws {
        let schema = tool.schema
        let inputSchema = try BuiltinToolSchema.inputSchema(for: schema)
        let logicalID = try AgentToolLogicalID(providerID: providerID, name: schema.name)
        descriptor = try AgentToolDescriptor(
            id: AgentToolDescriptorID(
                logicalID: logicalID,
                version: version,
                schemaDigest: inputSchema.digest,
                trustRevision: trustRevision
            ),
            title: schema.name,
            summary: schema.description,
            inputSchema: inputSchema,
            outputSchema: nil,
            effects: [.networkRead],
            requiredCapabilities: AgentCapabilitySet([.networkRead]),
            timeoutPolicy: ToolTimeoutPolicy(maximumMilliseconds: timeoutMilliseconds),
            retryPolicy: .never,
            idempotency: .pureRead,
            supportsProgress: false,
            supportsCancellation: true
        )
        self.tool = tool
        frozenSchema = schema
        self.maximumResponseBytes = maximumResponseBytes
        self.timeoutMilliseconds = timeoutMilliseconds
    }

    public static func destination(url: URL) throws -> ExternalDestination {
        try AppToolV2Support.hostOnlyDestination(url)
    }

    public func prepare(
        request: ToolExecutionRequest,
        context: ToolPreparationContext
    ) async throws -> PreparedToolInvocation {
        guard request.descriptor == descriptor,
              request.proposedCall.toolID == descriptor.id.logicalID,
              tool.schema == frozenSchema
        else { throw ToolV2ContractError.descriptorMismatch }
        let url = try Self.url(from: request.sanitizedArguments.string)
        let plan = try ExternalOperationPlan(
            kind: .tool,
            subjectID: descriptor.id.logicalID.description,
            canonicalArguments: request.sanitizedArguments,
            destination: try Self.destination(url: url),
            dataCategories: [try AgentDataCategory(rawValue: "web.page")],
            payloadDigest: request.sanitizedArguments.fingerprint,
            effects: [.networkRead],
            requiredCapabilities: AgentCapabilitySet([.networkRead]),
            maximumRequestBytes: request.maximumArgumentBytes,
            maximumResponseBytes: maximumResponseBytes,
            timeoutMilliseconds: timeoutMilliseconds,
            retryPolicy: .never,
            idempotency: .pureRead,
            userPreview: "Read \(url.absoluteString)",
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
                          prepared.prepared.request.proposedCall.toolID == descriptor.id.logicalID,
                          tool.schema == frozenSchema
                    else { throw ToolV2ContractError.executingWrongDescriptor }
                    if await context.cancellation.isCancelled() { throw CancellationError() }
                    let arguments = prepared.prepared.request.sanitizedArguments.string
                    let url = try Self.url(from: arguments)
                    let boundary = try await context.performBoundary(
                        observation: ExternalOperationObservation(
                            destination: try Self.destination(url: url),
                            dataCategories: [try AgentDataCategory(rawValue: "web.page")],
                            effects: [.networkRead],
                            requestBytes: UInt64(arguments.utf8.count),
                            responseBytesLimit: maximumResponseBytes,
                            payloadDigest: prepared.prepared.request.sanitizedArguments.fingerprint,
                            descriptorID: descriptor.id.description,
                            schemaDigest: descriptor.id.schemaDigest,
                            trustRevision: descriptor.id.trustRevision
                        ),
                        operation: { control in
                            if await context.cancellation.isCancelled() { throw CancellationError() }
                            let page = try await self.tool.fetchPage(url: url)
                            try await control.consumeResponseBytes(UInt64(page.body.count))
                            return try AppToolV2Support.canonicalText(self.tool.renderReadable(page: page))
                        }
                    )
                    let text = try AppToolV2Support.textValue(boundary.value) ?? ""
                    try Task.checkCancellation()
                    if AppToolV2Support.isFailureText(text) {
                        continuation.yield(.failed(try AppToolV2Support.toolFailure(
                            code: "tool.webpage.failed",
                            message: text
                        )))
                    } else {
                        continuation.yield(.completed(try ToolResultCollection([
                            .text(try ToolTextResult(text)),
                        ])))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    do {
                        continuation.yield(.failed(try AppToolV2Support.cancelledFailure()))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                } catch let contract as AgentContractError {
                    continuation.finish(throwing: contract)
                } catch {
                    do {
                        continuation.yield(.failed(try AppToolV2Support.toolFailure(
                            code: "tool.webpage.failed",
                            message: "Couldn't read that web page."
                        )))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// https-only on the agent path: the https wildcard destination is the security boundary, and
    /// plaintext http is not authorized by it.
    private static func url(from argumentsJSON: String) throws -> URL {
        guard let data = argumentsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["url"] as? String,
              let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host,
              !host.isEmpty,
              !WebScraperTool.isBlockedHost(host)
        else { throw ToolV2ContractError.invalidArguments }
        return url
    }
}

// MARK: - Private device data

/// The frozen catalog and live provider use the same effects, destination and schema.
enum AppPrivateTool: CaseIterable, Sendable {
    case remember, recall, createEvent, listEvents, createReminder, location

    enum Store: String, Sendable {
        case memory, calendar, reminders, location
    }

    struct Definition: Sendable {
        let schema: ToolSchema
        let store: Store
        let effect: AgentEffect
        let preview: String

        func descriptor(trustRevision: String) throws -> AgentToolDescriptor {
            try BuiltinToolSchema.descriptor(for: schema, effect: effect, trustRevision: trustRevision,
                                             timeoutMilliseconds: store == .location ? 15_000 : 5_000)
        }
    }

    var definition: Definition {
        switch self {
        case .remember:
            Definition(schema: RememberTool.schema, store: .memory, effect: .localWrite,
                       preview: "Save a lasting fact to the user's on-device memory")
        case .recall:
            Definition(schema: RecallTool.schema, store: .memory, effect: .localRead,
                       preview: "Search the user's on-device memory")
        case .createEvent:
            Definition(schema: CreateCalendarEventTool.schema, store: .calendar, effect: .localWrite,
                       preview: "Add an event to the default calendar or first writable calendar")
        case .listEvents:
            Definition(schema: ListCalendarEventsTool.schema, store: .calendar, effect: .localRead,
                       preview: "List the user's upcoming calendar events")
        case .createReminder:
            Definition(schema: CreateReminderTool.schema, store: .reminders, effect: .localWrite,
                       preview: "Create a reminder in the default reminders list")
        case .location:
            Definition(schema: CurrentLocationTool.schema, store: .location, effect: .localRead,
                       preview: "Get the user's approximate current location")
        }
    }

    func implementation(memory: (any MemoryStoring)?, events: (any EventStoring)?,
                        location: (any LocationProviding)?) -> (any LLMCore.Tool)? {
        switch self {
        case .remember: memory.map { RememberTool(store: $0) }
        case .recall: memory.map { RecallTool(store: $0) }
        case .createEvent: events.map { CreateCalendarEventTool(store: $0) }
        case .listEvents: events.map { ListCalendarEventsTool(store: $0) }
        case .createReminder: events.map { CreateReminderTool(store: $0) }
        case .location: location.map { CurrentLocationTool(provider: $0) }
        }
    }
}

struct AppPrivateToolAdapter: ToolV2 {
    let descriptor: AgentToolDescriptor
    private let tool: any LLMCore.Tool
    private let definition: AppPrivateTool.Definition
    private let destination: ExternalDestination
    private let category: AgentDataCategory
    private let maximumResponseBytes: UInt64 = 64 * 1_024

    init?(_ operation: AppPrivateTool, memory: (any MemoryStoring)?, events: (any EventStoring)?,
          location: (any LocationProviding)?) throws {
        guard let tool = operation.implementation(memory: memory, events: events, location: location) else { return nil }
        let definition = operation.definition
        guard tool.schema == definition.schema else { throw ToolV2ContractError.descriptorMismatch }
        self.tool = tool
        self.definition = definition
        descriptor = try definition.descriptor(trustRevision: "builtin.v1")
        destination = try ExternalDestination(kind: .privateDataStore, normalizedIdentity: "mobilellm.\(definition.store.rawValue)")
        category = try AgentDataCategory(rawValue: "user.\(definition.store.rawValue)")
    }

    private var isMemory: Bool { definition.store == .memory }

    private func preview(_ request: ToolExecutionRequest) throws -> String {
        if isMemory { return definition.preview }
        let arguments = try AgentWireDecoder.decode(
            JSONValue.self, from: request.sanitizedArguments.data, limits: .inlineValue
        )
        guard case .object(let values) = arguments else { throw ToolV2ContractError.invalidArguments }
        let fields = try definition.schema.parameters.compactMap { parameter -> String? in
            guard let value = values[parameter.name] else { return nil }
            let label = parameter.name == "daysAhead" ? "Days ahead" : parameter.name.capitalized
            return "\(label) \(try CanonicalJSON(value).string)"
        }
        return ([definition.preview] + fields).joined(separator: " · ")
    }

    func prepare(
        request: ToolExecutionRequest,
        context: ToolPreparationContext
    ) async throws -> PreparedToolInvocation {
        guard request.descriptor == descriptor,
              request.proposedCall.toolID == descriptor.id.logicalID,
              tool.schema == definition.schema
        else { throw ToolV2ContractError.descriptorMismatch }
        let plan = try ExternalOperationPlan(
            kind: .tool,
            subjectID: descriptor.id.logicalID.description,
            canonicalArguments: request.sanitizedArguments,
            destination: destination,
            dataCategories: [category],
            payloadDigest: request.sanitizedArguments.fingerprint,
            executionConstraintDigest: isMemory ? request.userSourceTextDigest : nil,
            effects: descriptor.effects,
            requiredCapabilities: descriptor.requiredCapabilities,
            maximumRequestBytes: request.maximumArgumentBytes + UInt64(isMemory ? request.userSourceText?.utf8.count ?? 0 : 0),
            maximumResponseBytes: maximumResponseBytes,
            timeoutMilliseconds: descriptor.timeoutPolicy.maximumMilliseconds,
            retryPolicy: descriptor.retryPolicy,
            idempotency: descriptor.idempotency,
            userPreview: preview(request),
            descriptorID: descriptor.id.description,
            schemaDigest: descriptor.id.schemaDigest,
            trustRevision: descriptor.id.trustRevision
        )
        return try PreparedToolInvocation(request: request, context: context, plan: plan)
    }

    func execute(
        prepared: AuthorizedToolInvocation,
        context: ToolExecutionContext
    ) -> AsyncThrowingStream<ToolExecutionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard prepared.prepared.request.descriptor == descriptor,
                          prepared.prepared.request.proposedCall.toolID == descriptor.id.logicalID,
                          tool.schema == definition.schema
                    else { throw ToolV2ContractError.executingWrongDescriptor }
                    if await context.cancellation.isCancelled() { throw CancellationError() }
                    let request = prepared.prepared.request
                    let arguments = request.sanitizedArguments.string
                    if definition.effect == .localWrite,
                       try preview(request) != prepared.prepared.externalOperation.plan.userPreview {
                        throw ToolV2ContractError.preparedPlanMismatch
                    }
                    let source = isMemory ? request.userSourceText : nil
                    let boundary = try await context.performBoundary(
                        observation: ExternalOperationObservation(
                            destination: destination,
                            dataCategories: [category],
                            effects: descriptor.effects,
                            requestBytes: UInt64(arguments.utf8.count + (source?.utf8.count ?? 0)),
                            responseBytesLimit: maximumResponseBytes,
                            payloadDigest: prepared.prepared.request.sanitizedArguments.fingerprint,
                            executionConstraintDigest: isMemory ? request.userSourceTextDigest : nil,
                            descriptorID: descriptor.id.description,
                            schemaDigest: descriptor.id.schemaDigest,
                            trustRevision: descriptor.id.trustRevision
                        ),
                        operation: { control in
                            if await context.cancellation.isCancelled() { throw CancellationError() }
                            let text: String
                            if let remember = self.tool as? RememberTool {
                                text = await remember.execute(argumentsJSON: arguments,
                                    userSourceText: source)
                            } else { text = await self.tool.execute(argumentsJSON: arguments) }
                            try await control.consumeResponseBytes(UInt64(text.utf8.count))
                            return try AppToolV2Support.canonicalText(text)
                        }
                    )
                    guard let text = try AppToolV2Support.textValue(boundary.value) else {
                        throw AppToolV2Support.ToolAdapterError.invalidBoundaryResult
                    }
                    try Task.checkCancellation()
                    if AppToolV2Support.isFailureText(text) {
                        continuation.yield(.failed(try AppToolV2Support.toolFailure(
                            code: isMemory ? "tool.memory.failed" : "tool.system-data.failed",
                            message: text
                        )))
                    } else {
                        continuation.yield(.completed(try ToolResultCollection([
                            .text(try ToolTextResult(text)),
                        ])))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    do {
                        continuation.yield(.failed(try AppToolV2Support.cancelledFailure()))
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
}

// MARK: - ESPA web tools (web_search / web_fetch, aligned with the Mac's OpenCode agent)

/// Tool V2 adapter for the ESPA server's two web tools, as the phone's agent loop runs them. Names, arguments,
/// sources and result text come from `ESPAWebTools`, the Swift copy of `server/espa/web-tools.mjs`.
///
/// Authorization: `web_search` names Bing China as its destination and the other search sites the run ceiling
/// granted as fallbacks; one boundary covers the parallel query, as the earlier fast path did. `web_fetch` names the
/// page's host. The phone's ceiling grants https pages only, so an http URL is read over https.
public final class AppESPAWebToolAdapter: ToolV2, @unchecked Sendable {
    public enum Operation: Sendable { case search, fetch }

    public let descriptor: AgentToolDescriptor
    private let operation: Operation
    private let baidu: @Sendable () -> ESPAWebTools.BaiduConfig?
    private let maximumResponseBytes: UInt64
    private let timeoutMilliseconds: UInt64
    private let pageTextLimit: Int

    public static func operation(named name: String) -> Operation? {
        name == ESPAWebTools.searchToolName ? .search : name == ESPAWebTools.fetchToolName ? .fetch : nil
    }

    public static func schema(_ operation: Operation) -> LLMCore.ToolSchema {
        operation == .search ? ESPAWebTools.searchSchema : ESPAWebTools.fetchSchema
    }

    public init(
        operation: Operation,
        providerID: String = "builtin",
        version: SemanticVersion = SemanticVersion("1.0.0")!,
        trustRevision: String,
        baidu: @escaping @Sendable () -> ESPAWebTools.BaiduConfig? = AppESPAWebToolAdapter.phoneBaiduConfig,
        pageTextLimit: Int = ESPAWebTools.pageTextLimit
    ) throws {
        let schema = Self.schema(operation)
        let inputSchema = try BuiltinToolSchema.inputSchema(for: schema)
        let timeout: UInt64 = operation == .search ? 45_000 : 30_000
        descriptor = try AgentToolDescriptor(
            id: AgentToolDescriptorID(
                logicalID: try AgentToolLogicalID(providerID: providerID, name: schema.name),
                version: version,
                schemaDigest: inputSchema.digest,
                trustRevision: trustRevision
            ),
            title: schema.name,
            summary: schema.description,
            inputSchema: inputSchema,
            outputSchema: nil,
            effects: [.networkRead],
            requiredCapabilities: AgentCapabilitySet([.networkRead]),
            timeoutPolicy: ToolTimeoutPolicy(maximumMilliseconds: timeout),
            retryPolicy: .never,
            idempotency: .pureRead,
            supportsProgress: false,
            supportsCancellation: true
        )
        self.operation = operation
        self.baidu = baidu
        // Within the run's per-operation network ceiling (2 MiB): a larger reservation fails every web_fetch before
        // it starts. The page text kept is at most ESPAWebTools.pageTextLimit characters anyway.
        maximumResponseBytes = operation == .search ? 1 * 1_024 * 1_024 : 2 * 1_024 * 1_024
        timeoutMilliseconds = timeout
        self.pageTextLimit = pageTextLimit
    }

    /// The phone's configured Baidu Search API key, the same one the earlier phone search used.
    public static let phoneBaiduConfig: @Sendable () -> ESPAWebTools.BaiduConfig? = {
        let key = PhoneWebSearch.baiduAPIKey
        return key.isEmpty ? nil : ESPAWebTools.BaiduConfig(apiKey: key, endpoint: PhoneWebSearch.baiduEndpoint)
    }

    /// Every search site as a destination, in the order the tool contacts them.
    public static func searchDestinations() -> [ExternalDestination] {
        let baiduHost = URL(string: PhoneWebSearch.baiduEndpoint)?.host ?? "qianfan.baidubce.com"
        let sites = ["cn.bing.com", "www.so.com", baiduHost, "www.sogou.com", "api.mwmbl.org", "www.bing.com"]
        return sites.compactMap { try? ExternalDestination(kind: .networkEndpoint, normalizedIdentity: "https://" + $0) }
    }

    public func prepare(
        request: ToolExecutionRequest,
        context: ToolPreparationContext
    ) async throws -> PreparedToolInvocation {
        guard request.descriptor == descriptor, request.proposedCall.toolID == descriptor.id.logicalID
        else { throw ToolV2ContractError.descriptorMismatch }
        let arguments = request.sanitizedArguments.string
        let destination: ExternalDestination
        let fallbacks: [ExternalDestination]
        var preview: String
        var categories = [try AgentDataCategory(rawValue: operation == .search ? "web.search" : "web.page")]
        switch operation {
        case .search:
            let authority = context.capabilityGrant.authority
            let billable = try AgentDataCategory(rawValue: "web.search.billable")
            let paid = try AppWebSearchToolAdapter.baiduDestination()
            let allowed = Self.searchDestinations().filter {
                authority.destinations.contains($0) && ($0 != paid || authority.dataCategories.contains(billable))
            }
            guard let first = allowed.first else { throw AgentContractError.capabilityEscalation([]) }
            destination = first
            fallbacks = Array(allowed.dropFirst())
            let query = ESPAWebTools.normalizeQuery(Self.object(arguments)["query"] as? String)
            preview = query.isEmpty ? "Search the web" : "Search the web for: \(query)"
            if allowed.contains(paid) {
                categories.append(billable)
                preview += " · Baidu Search API may incur charges."
            }
        case .fetch:
            let url = try Self.pageURL(arguments)
            destination = try AppToolV2Support.hostOnlyDestination(url)
            fallbacks = []
            preview = "Read \(url.host ?? url.absoluteString)"
        }
        let plan = try ExternalOperationPlan(
            kind: .tool,
            subjectID: descriptor.id.logicalID.description,
            canonicalArguments: request.sanitizedArguments,
            destination: destination,
            allowedFallbacks: fallbacks,
            dataCategories: categories,
            payloadDigest: request.sanitizedArguments.fingerprint,
            effects: descriptor.effects,
            requiredCapabilities: descriptor.requiredCapabilities,
            maximumRequestBytes: request.maximumArgumentBytes,
            maximumResponseBytes: maximumResponseBytes,
            timeoutMilliseconds: timeoutMilliseconds,
            retryPolicy: descriptor.retryPolicy,
            idempotency: descriptor.idempotency,
            userPreview: preview,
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
        AsyncThrowingStream(bufferingPolicy: .unbounded) { continuation in
            let task = Task {
                do {
                    guard prepared.prepared.request.descriptor == descriptor,
                          prepared.prepared.request.proposedCall.toolID == descriptor.id.logicalID
                    else { throw ToolV2ContractError.executingWrongDescriptor }
                    if await context.cancellation.isCancelled() { throw CancellationError() }
                    let request = prepared.prepared.request
                    var arguments = request.sanitizedArguments.string
                    let plan = prepared.prepared.externalOperation.plan
                    guard let destination = plan.destination else { throw ToolV2ContractError.invalidArguments }
                    if operation == .fetch {
                        // Read the authorized https form of the page.
                        let url = try Self.pageURL(arguments)
                        arguments = String(data: try JSONSerialization.data(withJSONObject: ["url": url.absoluteString]),
                                           encoding: .utf8) ?? arguments
                    }
                    let name = Self.schema(operation).name
                    let callArguments = arguments
                    let baidu = self.baidu
                    let paid = plan.dataCategories.contains { $0.rawValue == "web.search.billable" }
                    let allowed = Set([destination] + plan.allowedFallbacks)
                    let permits: @Sendable (URL) -> Bool = { url in
                        guard url.user == nil, url.password == nil,
                              let target = try? AppToolV2Support.hostOnlyDestination(url) else { return false }
                        return allowed.contains(target)
                    }
                    let limit = pageTextLimit
                    let boundary = try await context.performBoundary(
                        observation: ExternalOperationObservation(
                            destination: destination,
                            dataCategories: plan.dataCategories,
                            effects: [.networkRead],
                            requestBytes: UInt64(request.sanitizedArguments.string.utf8.count),
                            responseBytesLimit: maximumResponseBytes,
                            payloadDigest: request.sanitizedArguments.fingerprint,
                            descriptorID: descriptor.id.description,
                            schemaDigest: descriptor.id.schemaDigest,
                            trustRevision: descriptor.id.trustRevision
                        ),
                        operation: { control in
                            if await context.cancellation.isCancelled() { throw CancellationError() }
                            let net = ESPAWebTools.restricted(ESPAWebTools.urlSessionTransport, permits: permits)
                            let result = await ESPAWebTools.call(name, argumentsJSON: callArguments,
                                                                 baidu: paid ? baidu() : nil, net: net,
                                                                 pageTextLimit: limit, validate: { url in
                                guard permits(url) else { throw ToolV2ContractError.invalidArguments }
                                try await ESPAWebTools.defaultValidate(url)
                            })
                            try await control.consumeResponseBytes(UInt64(result.text.utf8.count))
                            // The error flag travels in front of the text and is removed below.
                            return try AppToolV2Support.canonicalText((result.isError ? "\u{1}" : "") + result.text)
                        }
                    )
                    var text = try AppToolV2Support.textValue(boundary.value) ?? ""
                    try Task.checkCancellation()
                    if text.hasPrefix("\u{1}") {
                        text.removeFirst()
                        continuation.yield(.failed(try AppToolV2Support.toolFailure(
                            code: operation == .search ? "tool.web-search.failed" : "tool.web-fetch.failed",
                            message: String(text.prefix(2_000))
                        )))
                    } else {
                        continuation.yield(.completed(try ToolResultCollection([.text(try ToolTextResult(text))])))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    do {
                        continuation.yield(.failed(try AppToolV2Support.cancelledFailure()))
                        continuation.finish()
                    } catch { continuation.finish(throwing: error) }
                } catch let contract as AgentContractError {
                    continuation.finish(throwing: contract)
                } catch ToolV2ContractError.invalidArguments {
                    do {
                        continuation.yield(.failed(try AppToolV2Support.toolFailure(
                            code: "tool.web-fetch.failed", message: "只能读取 http/https 公开网址。")))
                        continuation.finish()
                    } catch { continuation.finish(throwing: error) }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func object(_ json: String) -> [String: Any] {
        (json.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    /// The page as an https URL on a public host name (http is upgraded: the ceiling covers https only).
    static func pageURL(_ json: String) throws -> URL {
        guard let raw = (object(json)["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              var components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              components.user == nil, components.password == nil,
              let host = components.host, !host.isEmpty, !WebScraperTool.isBlockedHost(host)
        else { throw ToolV2ContractError.invalidArguments }
        if scheme == "http" {
            components.scheme = "https"
            if components.port == 80 { components.port = nil }
        }
        guard let url = components.url else { throw ToolV2ContractError.invalidArguments }
        return url
    }
}
