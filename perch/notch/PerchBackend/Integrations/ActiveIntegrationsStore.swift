//
//  ActiveIntegrationsStore.swift
//  Perch
//
//  The view model behind the notch Home tab's "Active integrations" row. It is the
//  single source of truth for two lists the row renders:
//   • `connectedIntegrations` — services the user has already wired up: Composio
//     toolkits (from the capability manifest) and enabled native apps (Word/Excel/
//     Numbers, from EnabledIntegrationsStore).
//   • `connectableIntegrations` — everything not yet connected, shown in the "+"
//     dropdown: the curated catalog PLUS the manifest's full connectable catalog
//     (every app Composio can authorize) — and only when Composio can actually
//     run a connect.
//
//  Selecting a service from the dropdown runs the SAME connect side effect as the
//  proactive offer — it reuses the injected `ServiceConnecting` (ServiceConnectManager):
//  Composio services spawn the OAuth flow and poll the manifest; native apps enable
//  immediately. The chip morphs Connecting… → connected as the outcome lands.
//
//  @MainActor because its only consumers are SwiftUI views and the main-actor
//  connect manager; collaborators are injected so it round-trips in a harness.
//

import Foundation

@MainActor
final class ActiveIntegrationsStore: ObservableObject {

    /// Catalog entries the user has already connected (Composio) or enabled (native),
    /// shown as chips. Recomputed by `refresh()`.
    @Published private(set) var connectedIntegrations: [ServiceCatalogEntry] = []

    /// Toolkit slugs currently mid-connect, so their dropdown row / chip can show a
    /// spinner and ignore repeat taps.
    @Published private(set) var connectingToolkitSlugs: Set<String> = []

    /// The slug whose connect most recently FAILED, so the row can surface a brief
    /// "Couldn't connect" hint. Cleared on the next connect attempt or refresh.
    @Published private(set) var lastFailedToolkitSlug: String?

    private let manifestReader: ComposioManifestReader
    private let enabledStore: EnabledIntegrationsStore
    private let catalog: ServiceCatalog
    private let connector: ServiceConnecting

    init(
        manifestReader: ComposioManifestReader,
        enabledStore: EnabledIntegrationsStore,
        catalog: ServiceCatalog,
        connector: ServiceConnecting
    ) {
        self.manifestReader = manifestReader
        self.enabledStore = enabledStore
        self.catalog = catalog
        self.connector = connector
        refresh()
    }

    // MARK: - Derived lists

    /// Whether Composio can run a connect flow right now (key present, not disabled).
    var composioAvailable: Bool {
        manifestReader.currentState().composioAvailable
    }

    /// Every service not yet connected and eligible to connect, sorted by display
    /// name for the dropdown: the curated catalog's entries PLUS the manifest's
    /// full connectable catalog (every app Composio can authorize, written by the
    /// sidecar). A Composio service is only offered when Composio can actually run
    /// a connect (has a key and isn't disabled). On a pre-v7 manifest the second
    /// list is empty and this degrades to the curated catalog exactly as before.
    var connectableIntegrations: [ServiceCatalogEntry] {
        let manifestState = manifestReader.currentState()
        let curatedConnectable = catalog.entries
            .filter { entry in
                guard !isConnected(entry, manifestState: manifestState) else { return false }
                switch entry.kind {
                case .composio:
                    return manifestState.composioAvailable
                case .native:
                    // Native apps (Word/Excel/Numbers) are no longer surfaced in the
                    // integrations strip — it lists Composio services only.
                    return false
                }
            }

        // The rest of Composio's catalog: everything the curated list doesn't
        // already cover and the user hasn't connected. Curated entries win because
        // they carry richer metadata (brand icons, capability hints, match hosts).
        let curatedSlugs = Set(catalog.entries.map { $0.toolkitSlug.lowercased() })
        let uncuratedConnectable: [ServiceCatalogEntry] = manifestState.composioAvailable
            ? manifestState.connectableToolkits
                .filter { toolkit in
                    !curatedSlugs.contains(toolkit.slug)
                        && !manifestState.connectedToolkitSlugs.contains(toolkit.slug)
                }
                .map(Self.catalogEntry(forConnectableToolkit:))
            : []

        return (curatedConnectable + uncuratedConnectable)
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    // MARK: - Refresh

    /// Re-reads the manifest + enabled store and recomputes the connected list.
    /// Cheap (the manifest reader only re-parses on a file-modification change), so
    /// the Home tab can call it on appear and after each connect outcome.
    func refresh() {
        let manifestState = manifestReader.currentState()
        let curatedConnected = catalog.entries.filter {
            // Composio services only — native apps are excluded from the strip.
            $0.kind == .composio && isConnected($0, manifestState: manifestState)
        }

        // Connected toolkits the curated catalog has never heard of (connected via
        // the agent's offer flow or the full-catalog picker) still get a chip —
        // named from the manifest's connectable catalog when it knows the app,
        // humanized from the slug otherwise.
        let curatedSlugs = Set(catalog.entries.map { $0.toolkitSlug.lowercased() })
        let connectableToolkitsBySlug = Dictionary(
            manifestState.connectableToolkits.map { ($0.slug, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let uncuratedConnected: [ServiceCatalogEntry] = manifestState.connectedToolkitSlugs
            .filter { !curatedSlugs.contains($0) }
            .sorted()
            .map { slug in
                if let connectableToolkit = connectableToolkitsBySlug[slug] {
                    return Self.catalogEntry(forConnectableToolkit: connectableToolkit)
                }
                return catalog.composioEntry(forToolkitSlug: slug)
            }

        connectedIntegrations = curatedConnected + uncuratedConnected
    }

    /// Pull this install's manifest from the Worker (`GET /composio/manifest`,
    /// Supabase-backed) and fold it into the local cache, so the strip reflects
    /// connections that survive a reinstall / were made on another surface.
    /// Cache-first: the local file already drove the initial render; this updates
    /// it in the background. Best-effort — offline, unauthorized, or "no manifest
    /// stored yet" all leave the local file (and thus the UI) untouched.
    func refreshFromRemote() async {
        guard let data = await PerchInstallIdentity.shared.gatewayGet(path: "/composio/manifest")
        else { return }

        // The Worker returns `{}` when the install has no stored manifest yet. Only
        // a real manifest (which always carries `composio_enabled`) should overwrite
        // the local cache, so an empty remote never wipes a good local file — e.g.
        // before the sidecar has published, or mid-rollout.
        guard
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            object["composio_enabled"] != nil
        else { return }

        do {
            try data.write(to: manifestReader.manifestFileURL, options: .atomic)
        } catch {
            return
        }

        // The reader re-parses on the bumped modification date; refresh() then
        // recomputes `connectedIntegrations` (and the computed availability props).
        refresh()
    }

    // MARK: - Connect (from the "+" dropdown)

    /// Begin connecting `entry`, reusing the proactive offer's connect machinery.
    /// No-ops if the service is already connecting. On success, records native
    /// enablement (Composio reflects through the manifest) and refreshes.
    func connect(_ entry: ServiceCatalogEntry) {
        let slug = entry.toolkitSlug
        guard !connectingToolkitSlugs.contains(slug) else { return }
        lastFailedToolkitSlug = nil
        connectingToolkitSlugs.insert(slug)

        let offer = ServiceConnectionOffer(from: entry)
        connector.connect(offer) { [weak self] didSucceed in
            guard let self else { return }
            self.connectingToolkitSlugs.remove(slug)
            if didSucceed {
                self.enabledStore.recordEnabledIfNative(kind: entry.kind, toolkitSlug: slug)
                self.refresh()
            } else {
                self.lastFailedToolkitSlug = slug
            }
        }
    }

    func isConnecting(_ entry: ServiceCatalogEntry) -> Bool {
        connectingToolkitSlugs.contains(entry.toolkitSlug)
    }

    // MARK: - Helpers

    /// A `ServiceCatalogEntry` synthesized from one manifest connectable-toolkit
    /// entry, so an app outside the curated catalog can still be listed, connected
    /// (`toolkitSlug` is a real `--connect` target), and rendered with a chip.
    static func catalogEntry(
        forConnectableToolkit connectableToolkit: ComposioConnectableToolkit
    ) -> ServiceCatalogEntry {
        ServiceCatalogEntry(
            displayName: connectableToolkit.displayName,
            toolkitSlug: connectableToolkit.slug,
            kind: .composio,
            matchHosts: [],
            capabilityHint: "so Perch can finish your task"
        )
    }

    private func isConnected(
        _ entry: ServiceCatalogEntry, manifestState: ComposioManifestState
    ) -> Bool {
        switch entry.kind {
        case .composio:
            return manifestState.connectedToolkitSlugs.contains(entry.toolkitSlug.lowercased())
        case .native:
            return enabledStore.isEnabled(entry.toolkitSlug)
        }
    }
}
