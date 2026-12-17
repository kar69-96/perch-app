//
//  ProductToggles.swift
//  Perch
//
//  Features that ship in the code but are switched off for users until flipped
//  here. Every build reads these exact values; there is no per-build override.
//  Turning one on is a reviewed code change that reaches users in the next release.
//

enum ProductToggles {
    /// The on-computer browser lane (local Playwright / Chrome). When on, the app
    /// injects PERCH_LOCAL_BROWSER_ENABLED=1 so the sidecar registers the `browser` tool.
    static let localBrowserEnabled = false

    /// The `build` tool: a coding subagent that WRITES AND EXECUTES code, sandboxed to
    /// its project folder, and publishes web projects. When on, the app injects
    /// PERCH_BUILDER_ENABLED=1 and the companion prompt offers to build things.
    static let builderEnabled = false

    /// The capability broker: the one door out of the build sandbox, letting a built
    /// project's code call Perch's tools with the user's accounts. Kept separate from
    /// `builderEnabled` because running model-written code and letting it act for the
    /// user are different risks. When on, the app injects PERCH_BROKER_ENABLED=1.
    static let brokerEnabled = false

    /// Spawn the browser sidecar at launch instead of on the first agent action.
    static let warmSidecarOnLaunch = false

    /// Reach Composio directly with the sidecar's own `browser-subagent/.env` key
    /// instead of through the Worker proxy. Off means every Composio call goes through
    /// the Worker, which holds the real project key and keeps each install's tenant apart.
    static let composioDirect = false

    /// Route background tasks to the v5 agent service (a local process at the
    /// Info.plist `PerchAgentPath`) instead of the browser sidecar.
    static let agentV5Enabled = false
}
