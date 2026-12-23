// SPDX-License-Identifier: MIT

/// The caller checks permissions and derives the public query before choosing one execution path.
enum ChatTurnRoute {
    case searchOnly(String)
    case host
    case agent(AgentRunStore)
    case direct(browseRequest: String?)

    init?(readyForTurn: Bool, usesHost: Bool, agentRuns: AgentRunStore?,
          browseRequest: String?, hasWebContext: Bool = false) {
        if !readyForTurn {
            guard let browseRequest else { return nil }
            self = .searchOnly(browseRequest)
        } else if usesHost {
            self = .host
        } else if let agentRuns, browseRequest == nil, !hasWebContext {
            self = .agent(agentRuns)
        } else {
            // The durable journal must not retain transient search evidence.
            self = .direct(browseRequest: browseRequest)
        }
    }
}
