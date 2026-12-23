// SPDX-License-Identifier: MIT

import Foundation
import AgentContracts
import AgentRuntime
import AppRuntime
import LLMCore
import MobileLLMUI

// MARK: - Tool catalog

/// The app's Tool V2 catalog: every built-in the UI can enable has a Tool V2 adapter, so the agent
/// runtime advertises exactly what it can execute. Network tools (web search, Wikipedia, webpage
/// reading) cross approved network boundaries; memory/calendar/reminders/location cross private-data
/// boundaries gated on their app seams; MCP tools come from explicit discovery.
final class AppToolCatalog: ExecutableToolCatalog, @unchecked Sendable {
    static let adaptedToolNames = AppLocalToolIDs.names

    let snapshot: ToolCatalogSnapshot
    let adapters: [AgentToolDescriptorID: any ToolV2]
    private let mcpCache: MCPDiscoveryCache
    private let session: URLSession
    private let deepSeekAPIKey: DeepSeekAPIKeyResolver
    private let sandboxTools: OpenSandboxToolService?

    static func catalog(
        enabledToolNames: [String],
        memoryAvailable: Bool,
        eventSeamAvailable: Bool,
        locationSeamAvailable: Bool,
        mcpDescriptors: [AgentToolDescriptor] = [],
        trustRevision: String = "builtin.v1",
        deepSeekWebServiceID: String? = nil,
        sandboxConnection: OpenSandboxConnection? = nil
    ) throws -> ToolCatalogSnapshot {
        let builtIns = ToolRegistry.standard.tools
        var descriptors: [AgentToolDescriptor] = []
        var unavailable: [UnavailableTool] = []
        for tool in builtIns {
            let logicalID = try AgentToolLogicalID(providerID: "builtin", name: tool.schema.name)
            let enabled = enabledToolNames.contains(tool.schema.name)
                && (deepSeekWebServiceID == nil || tool.schema.name != ESPAWebTools.fetchToolName)
            if Self.adaptedToolNames.contains(tool.schema.name), enabled {
                if let operation = BuiltinPureTool.Operation(rawValue: tool.schema.name) {
                    descriptors.append(try BuiltinPureTool(operation, trustRevision: trustRevision).descriptor)
                    continue
                }
                if let serviceID = deepSeekWebServiceID,
                   let operation = [DeepSeekWebOperation.search, .fetch].first(where: { $0.toolName == tool.schema.name }) {
                    descriptors.append(try AppDeepSeekWebToolAdapter.makeDescriptor(operation: operation, serviceID: serviceID))
                    continue
                }
                if let operation = AppESPAWebToolAdapter.operation(named: tool.schema.name) {
                    #if os(macOS)
                    if operation == .search {
                        descriptors.append(try AppWebSearchToolAdapter(tool: WebSearchTool(), trustRevision: trustRevision).descriptor)
                        continue
                    }
                    #endif
                    descriptors.append(try AppESPAWebToolAdapter(operation: operation, trustRevision: trustRevision).descriptor)
                    continue
                }
                guard tool.schema.name == "wikipedia" || tool.schema.name == "fetch_webpage" else {
                    throw ToolV2ContractError.descriptorMismatch
                }
                descriptors.append(try BuiltinToolSchema.descriptor(
                    for: tool.schema, effect: .networkRead, trustRevision: trustRevision, timeoutMilliseconds: 30_000
                ))
            } else {
                unavailable.append(UnavailableTool(logicalID: logicalID, reason: .providerUnavailable))
            }
        }
        for operation in AppPrivateTool.allCases {
            let definition = operation.definition
            let available = switch definition.store {
            case .memory: memoryAvailable
            case .calendar, .reminders: eventSeamAvailable
            case .location: locationSeamAvailable
            }
            if available, enabledToolNames.contains(definition.schema.name) {
                descriptors.append(try definition.descriptor(trustRevision: trustRevision))
            } else {
                let id = try AgentToolLogicalID(providerID: "builtin", name: definition.schema.name)
                unavailable.append(UnavailableTool(logicalID: id, reason: .providerUnavailable))
            }
        }
        descriptors.append(contentsOf: mcpDescriptors.sorted { $0.id.description < $1.id.description })
        if let sandboxConnection { descriptors += try OpenSandboxTool.descriptors(connection: sandboxConnection) }
        return try ToolCatalogSnapshot(
            revision: 1,
            descriptors: descriptors,
            unavailable: unavailable
        )
    }

    init(
        enabledToolNames: [String],
        memoryStore: (any MemoryStoring)?,
        eventStore: (any EventStoring)?,
        locationProvider: (any LocationProviding)?,
        mcpCache: MCPDiscoveryCache,
        session: URLSession = .shared,
        deepSeekAPIKey: @escaping DeepSeekAPIKeyResolver = { _ in nil },
        workflowAgents: WorkflowAgentToolService? = nil,
        sandboxTools: OpenSandboxToolService? = nil
    ) throws {
        // Public lookups must not inherit browser cookies, cached pages or unrelated credentials.
        let configuration = session.configuration
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpAdditionalHeaders = nil
        let webSession = URLSession(configuration: configuration)
        self.session = webSession
        self.deepSeekAPIKey = deepSeekAPIKey
        self.sandboxTools = sandboxTools
        let enabled = Set(enabledToolNames)
        var adapters: [AgentToolDescriptorID: any ToolV2] = [:]
        func register(_ adapter: any ToolV2) {
            adapters[adapter.descriptor.id] = adapter
        }
        if enabled.contains("calculator") {
            try register(BuiltinPureTool(.calculator))
        }
        if enabled.contains("current_datetime") {
            try register(BuiltinPureTool(.currentDateTime))
        }
        if enabled.contains("web_search") {
            #if os(macOS)
            try register(AppWebSearchToolAdapter(
                tool: WebSearchTool(session: webSession),
                trustRevision: "builtin.v1"
            ))
            #else
            try register(AppESPAWebToolAdapter(operation: .search, trustRevision: "builtin.v1"))
            #endif
        }
        if enabled.contains("web_fetch") {
            try register(AppESPAWebToolAdapter(operation: .fetch, trustRevision: "builtin.v1"))
        }
        if enabled.contains("wikipedia") {
            try register(AppWikipediaToolAdapter(
                tool: WikipediaTool(session: webSession),
                trustRevision: "builtin.v1"
            ))
        }
        if enabled.contains("fetch_webpage") {
            try register(AppWebScraperToolAdapter(
                tool: WebScraperTool(session: webSession),
                trustRevision: "builtin.v1"
            ))
        }
        for operation in AppPrivateTool.allCases where enabled.contains(operation.definition.schema.name) {
            if let adapter = try AppPrivateToolAdapter(operation, memory: memoryStore, events: eventStore,
                                                       location: locationProvider) {
                register(adapter)
            }
        }
        var teamDescriptors: [AgentToolDescriptor] = []
        if let workflowAgents {
            for operation in WorkflowAgentToolOperation.allCases {
                let tool = try WorkflowAgentTool(operation: operation, service: workflowAgents)
                register(tool); teamDescriptors.append(tool.descriptor)
            }
            // Exact old frozen descriptors remain executable, but only the current schema is
            // advertised on fresh admission. Both versions use the same execution implementation.
            try register(WorkflowAgentTool(operation: .sendMessage, service: workflowAgents, legacyMessageSchema: true))
        }
        let builtins = try Self.catalog(
            enabledToolNames: enabledToolNames,
            memoryAvailable: memoryStore != nil,
            eventSeamAvailable: eventStore != nil,
            locationSeamAvailable: locationProvider != nil
        )
        self.snapshot = try ToolCatalogSnapshot(revision: builtins.revision,
            descriptors: builtins.descriptors + teamDescriptors,
            unavailable: builtins.unavailable)
        self.adapters = adapters
        self.mcpCache = mcpCache
    }

    func localSnapshot() async throws -> ToolCatalogSnapshot { snapshot }

    func tool(for descriptorID: AgentToolDescriptorID) async throws -> (any ToolV2)? {
        if Bundle.main.object(forInfoDictionaryKey: "DAPA_LOCAL_ONLY") as? Bool == true {
            let id = descriptorID.logicalID
            let localNames: Set<String> = ["calculator", "current_datetime", "remember", "recall",
                                           "create_calendar_event", "list_calendar_events", "create_reminder"]
            guard id.providerID == "agent" || (id.providerID == "builtin" && localNames.contains(id.name)) else {
                return nil
            }
        }
        if let adapter = adapters[descriptorID] { return adapter }
        if descriptorID.logicalID.providerID == "sandbox" { return try await sandboxTools?.adapter(for: descriptorID) }
        if let serviceID = AppDeepSeekWebToolAdapter.serviceID(from: descriptorID),
           let operation = [DeepSeekWebOperation.search, .fetch].first(where: { $0.toolName == descriptorID.logicalID.name }) {
            let adapter = try AppDeepSeekWebToolAdapter(operation: operation, serviceID: serviceID,
                                                      session: session,
                                                      enrichedSearch: AppDeepSeekWebToolAdapter.usesSearchContent(descriptorID),
                                                      resolveKey: deepSeekAPIKey)
            return adapter.descriptor.id == descriptorID ? adapter : nil
        }
        // MCP adapters are built lazily from the explicit discovery cache; a descriptor can only
        // appear in a frozen run if the user's setup/refresh flow discovered that server.
        let providerPrefix = "mcp."
        let providerID = descriptorID.logicalID.providerID
        guard providerID.hasPrefix(providerPrefix),
              let stableID = UUID(uuidString: String(providerID.dropFirst(providerPrefix.count))),
              let server = mcpCache.server(serverStableID: stableID)
        else { return nil }
        guard let spec = mcpCache.specs(serverStableID: stableID).first(where: {
            $0.name == descriptorID.logicalID.name
        }) else { return nil }
        return try MCPToolV2Adapter(
            client: MCPClient(server: server),
            spec: spec,
            serverStableID: stableID,
            trustRevision: "mcp.v1"
        )
    }
}
