import AppKit
import Foundation
import SwiftUI
import Testing
@_spi(Testing) @testable import CodexReview
@_spi(PreviewSupport) @testable import ReviewUI
import CodexReviewTesting

@Suite(.serialized)
@MainActor
struct ReviewUISettingsTests {
    @Test func settingsSnapshotLoadsEffectiveSelections() {
        let settingsSnapshot = makeSettingsSnapshot(
            model: "gpt-5.4-mini",
            reasoningEffort: .low,
            serviceTier: nil
        )
        let store = CodexReviewStore.makePreviewStore(
            seed: .init(initialSettingsSnapshot: settingsSnapshot)
        )
        store.loadForTesting(
            serverState: .running,
            authState: .signedIn(accountID: "review@example.com"),
            workspaces: [],
            settingsSnapshot: settingsSnapshot
        )

        #expect(store.settings.effectiveModel == "gpt-5.4-mini")
        #expect(store.settings.effectiveReasoningEffort == .low)
        #expect(store.settings.selectedServiceTier == nil)
    }

    @Test func settingsStorePreservesAdvertisedReasoningOrderAndModelDefinedDefault() throws {
        let modelDefined = try #require(CodexReviewSettings.ReasoningEffort(rawValue: "future-effort"))
        let model = CodexReviewSettings.ModelCatalogItem(
            id: "runtime-model",
            model: "runtime-model",
            displayName: "Runtime Model",
            hidden: false,
            supportedReasoningEfforts: [.low, .xhigh, .max, modelDefined, .ultra].map {
                .init(reasoningEffort: $0, description: $0.rawValue)
            },
            defaultReasoningEffort: modelDefined,
            supportedServiceTiers: []
        )
        let store = SettingsStore(snapshot: .init(
            model: "runtime-model",
            models: [model]
        ))

        #expect(store.availableReasoningOptions.map(\.reasoningEffort.rawValue) == [
            "low", "xhigh", "max", "future-effort", "ultra",
        ])
        #expect(store.effectiveReasoningEffort == modelDefined)
    }

    @Test func statusViewDisablesSettingsControlsWhenServerIsNotRunning() {
        let settingsSnapshot = makeSettingsSnapshot()
        let store = CodexReviewStore.makePreviewStore(
            seed: .init(initialSettingsSnapshot: settingsSnapshot)
        )
        store.loadForTesting(
            serverState: .stopped,
            authState: .signedIn(accountID: "review@example.com"),
            workspaces: [],
            settingsSnapshot: settingsSnapshot
        )

        #expect(store.serverState != .running || store.settings.isLoading || store.settings.displayedModels.isEmpty)
    }

    @Test func settingsStoreNormalizesReasoningAndTierWhenModelChanges() async {
        let store = CodexReviewStore.makePreviewStore(
            seed: .init(
                initialSettingsSnapshot: makeSettingsSnapshot(
                    model: "gpt-5.4",
                    reasoningEffort: .high,
                    serviceTier: .fast
                )
            )
        )

        await store.updateSettingsModel("gpt-5.4-mini")

        #expect(store.settings.selectedModel == "gpt-5.4-mini")
        #expect(store.settings.selectedReasoningEffort == nil)
        #expect(store.settings.selectedServiceTier == nil)
        #expect(store.settings.effectiveReasoningEffort == .medium)
    }

    @Test func daybreakAndTierChoicesFollowTheEffectiveModel() async throws {
        var snapshot = makeSettingsSnapshot(model: nil, fallbackModel: "gpt-5.4", serviceTier: nil)
        let red = try #require(snapshot.models.firstIndex { $0.model == "gpt-5.3-codex" })
        snapshot.models[red].supportedCyberAccessPrograms = [.daybreakRed]
        let backend = BlockingSettingsBackend(snapshot: snapshot)
        let store = CodexReviewStore.makeTestingStore(backend: backend)
        let settings = store.settings
        let status = StatusView(store: store)
        let menu = NSHostingMenu(rootView: status.daybreakPicker)
        #expect(settings.effectiveCyberAccessProgram == nil)
        let blue = try #require(menu.items.first { $0.title == "Daybreak Blue" })
        #expect(menu.items.contains { $0.title == "Standard" })
        #expect(settings.availableServiceTiers.map(\.id) == [.fast])

        let action = try #require(blue.action)
        try #require(NSApplication.shared.sendAction(action, to: blue.target, from: blue))
        try await waitForCondition { settings.effectiveCyberAccessProgram == .daybreakBlue }
        await store.updateSettingsModel("gpt-5.4-mini")
        let unsupportedMenu = NSHostingMenu(rootView: status.daybreakPicker)
        #expect(!unsupportedMenu.items.contains { $0.title == "Daybreak Blue" })
        #expect(unsupportedMenu.items.contains { $0.title == "Automatic" })
        #expect(settings.effectiveCyberAccessProgram == nil)
        #expect(settings.availableServiceTiers.isEmpty)

        await store.updateSettingsModel("gpt-5.3-codex")
        #expect(settings.effectiveCyberAccessProgram == .daybreakRed)
        let redMenu = NSHostingMenu(rootView: status.daybreakPicker)
        #expect(redMenu.items.contains { $0.title == "Daybreak Red" && $0.state == .on })
        #expect(settings.availableServiceTiers.map(\.id) == [.fast, .flex])
        await store.clearSettingsModelOverride()
        #expect(settings.effectiveCyberAccessProgram == .daybreakBlue)
        await store.updateSettingsDaybreak(false)
        await store.refreshSettings()
        #expect(settings.effectiveCyberAccessProgram == .standard)
        await store.updateSettingsModel("gpt-5.3-codex")
        let requiredMenu = NSHostingMenu(rootView: status.daybreakPicker)
        requiredMenu.update()
        let unavailable = try #require(requiredMenu.items.first { $0.title == "Standard (Unavailable)" })
        #expect(unavailable.state == .on)
        #expect(!unavailable.isEnabled)
        backend.currentSettingsSnapshot.models[red].programPolicy = .apiKey(enabled: false)
        await store.refreshSettings()
        #expect(NSHostingMenu(rootView: status.daybreakPicker).items.contains { $0.title == "Automatic" })
        backend.currentSettingsSnapshot.models[red].supportedCyberAccessPrograms = [.standard, .daybreakRed]
        backend.currentSettingsSnapshot.daybreak = true
        await store.refreshSettings()
        let restrictedMenu = NSHostingMenu(rootView: status.daybreakPicker)
        #expect(!restrictedMenu.items.contains { $0.title == "Daybreak Red" })
        let automatic = try #require(restrictedMenu.items.first { $0.title == "Automatic" })
        let reset = try #require(automatic.action)
        try #require(NSApplication.shared.sendAction(reset, to: automatic.target, from: automatic))
        try await waitForCondition { backend.daybreakUpdateCalls.count == 3 }
        #expect(settings.selectedDaybreak == nil)
        #expect(settings.effectiveCyberAccessProgram == nil)
        #expect(backend.daybreakUpdateCalls == [true, false, nil])
    }

    @Test func savedStandardCanBeClearedWithoutCatalogMetadata() async throws {
        var snapshot = makeSettingsSnapshot(model: "unlisted-model")
        snapshot.daybreak = false
        let backend = BlockingSettingsBackend(snapshot: snapshot)
        let store = CodexReviewStore.makeTestingStore(backend: backend)
        let status = StatusView(store: store)
        let menu = NSHostingMenu(rootView: status.daybreakPicker)
        let automatic = try #require(menu.items.first { $0.title == "Automatic" })
        let action = try #require(automatic.action)
        try #require(NSApplication.shared.sendAction(action, to: automatic.target, from: automatic))
        try await waitForCondition { backend.daybreakUpdateCalls == [nil] }
        #expect(NSHostingMenu(rootView: status.daybreakPicker).items.isEmpty)
    }

    @Test func settingsStoreKeepsCurrentHiddenModelVisible() {
        let hiddenModel = CodexReviewSettings.ModelCatalogItem(
            id: "gpt-hidden",
            model: "gpt-hidden",
            displayName: "GPT Hidden",
            hidden: true,
            supportedReasoningEfforts: [
                .init(reasoningEffort: .medium, description: "Hidden default.")
            ],
            defaultReasoningEffort: .medium,
            supportedServiceTiers: []
        )
        let visibleModel = CodexReviewSettings.ModelCatalogItem(
            id: "gpt-5.4",
            model: "gpt-5.4",
            displayName: "GPT-5.4",
            hidden: false,
            supportedReasoningEfforts: [
                .init(reasoningEffort: .medium, description: "Visible default.")
            ],
            defaultReasoningEffort: .medium,
            supportedServiceTiers: [.fast]
        )
        let store = CodexReviewStore.makePreviewStore(
            seed: .init(
                initialSettingsSnapshot: .init(
                    model: "gpt-hidden",
                    reasoningEffort: .medium,
                    serviceTier: nil,
                    models: [visibleModel, hiddenModel]
                )
            )
        )

        #expect(store.settings.displayedModels.map(\.model) == ["gpt-5.4", "gpt-hidden"])
    }

    @Test func settingsStoreKeepsConfiguredMissingModelVisible() {
        let visibleModel = CodexReviewSettings.ModelCatalogItem(
            id: "gpt-5.4",
            model: "gpt-5.4",
            displayName: "GPT-5.4",
            hidden: false,
            supportedReasoningEfforts: [
                .init(reasoningEffort: .medium, description: "Visible default.")
            ],
            defaultReasoningEffort: .medium,
            supportedServiceTiers: [.fast]
        )
        let store = CodexReviewStore.makePreviewStore(
            seed: .init(
                initialSettingsSnapshot: .init(
                    model: "gpt-missing",
                    reasoningEffort: nil,
                    serviceTier: nil,
                    models: [visibleModel]
                )
            )
        )

        #expect(store.settings.displayedModels.map(\.model) == ["gpt-5.4", "gpt-missing"])
        #expect(store.settings.effectiveModel == "gpt-missing")
        #expect(store.settings.effectiveModelItem == nil)
    }

    @Test(arguments: [("fast", "priority"), ("default", "default")])
    func settingsStoreRestoresConfiguredTier(configured: String, expected: String) {
        let model = CodexReviewSettings.ModelCatalogItem(
            id: "model", model: "model", displayName: "Model", hidden: false,
            supportedReasoningEfforts: [], defaultReasoningEffort: .medium,
            supportedServiceTiers: [.priority]
        )
        let settings = SettingsStore(snapshot: .init(
            model: model.model, serviceTier: .init(rawValue: configured), models: [model]
        ))
        #expect(settings.selectedServiceTier?.rawValue == expected)
    }

    @Test func settingsStorePreservesIncompatiblePersistedOverridesUntilEdited() {
        let store = CodexReviewStore.makePreviewStore(
            seed: .init(
                initialSettingsSnapshot: makeSettingsSnapshot(
                    model: "gpt-5.4-mini",
                    reasoningEffort: .high,
                    serviceTier: .fast
                )
            )
        )

        #expect(store.settings.selectedReasoningEffort == .high)
        #expect(store.settings.selectedServiceTier == .fast)
        #expect(store.settings.effectiveReasoningEffort == .high)
    }

    @Test func settingsStorePreservesReasoningOverrideWhenModelCatalogOmitsOptions() {
        let modelWithoutReasoningOptions = CodexReviewSettings.ModelCatalogItem(
            id: "gpt-no-options",
            model: "gpt-no-options",
            displayName: "GPT No Options",
            hidden: false,
            supportedReasoningEfforts: [],
            defaultReasoningEffort: .medium,
            supportedServiceTiers: []
        )
        let store = CodexReviewStore.makePreviewStore(
            seed: .init(
                initialSettingsSnapshot: .init(
                    model: "gpt-no-options",
                    fallbackModel: nil,
                    reasoningEffort: .high,
                    serviceTier: nil,
                    models: [modelWithoutReasoningOptions]
                )
            )
        )

        #expect(store.settings.selectedReasoningEffort == .high)
        #expect(store.settings.effectiveReasoningEffort == .high)
    }

    @Test func modelCatalogItemDisplayNamesNormalizeAndCompactGPTNames() {
        let cases: [(displayName: String, normalized: String, compact: String)] = [
            ("gpt-5.4", "GPT-5.4", "5.4"),
            ("gpt-5.6-sol", "GPT-5.6-Sol", "5.6 Sol"),
            ("gpt-5.3-codex", "GPT-5.3-Codex", "5.3"),
            ("gpt-5.3-codex-spark", "GPT-5.3-Codex-Spark", "5.3 Spark"),
            ("GPT-5.3 Codex", "GPT-5.3 Codex", "5.3"),
            ("GPT-5.4-Mini", "GPT-5.4-Mini", "5.4 Mini"),
            ("gpt-5.2", "GPT-5.2", "5.2"),
            ("codex-auto-review", "codex-auto-review", "codex-auto-review"),
        ]

        for testCase in cases {
            let item = CodexReviewSettings.ModelCatalogItem(
                id: testCase.displayName,
                model: testCase.displayName,
                displayName: testCase.displayName,
                hidden: false,
                supportedReasoningEfforts: [
                    .init(reasoningEffort: .medium, description: "Default.")
                ],
                defaultReasoningEffort: .medium,
                supportedServiceTiers: []
            )

            #expect(item.normalizedDisplayName == testCase.normalized)
            #expect(item.compactDisplayName == testCase.compact)
        }
    }

    @Test func settingsStoreAppliesPendingSelectionAfterInFlightSave() async throws {
        let backend = BlockingSettingsBackend(snapshot: makeSettingsSnapshot())
        backend.blockNextModelUpdate()
        let store = CodexReviewStore.makeTestingStore(backend: backend)

        let modelUpdateTask = Task { @MainActor in
            await store.updateSettingsModel("gpt-5.4-mini")
        }
        await backend.waitForBlockedModelUpdateToStart()

        await store.updateSettingsReasoningEffort(.low)
        await backend.resumeBlockedModelUpdate()
        await modelUpdateTask.value

        try await waitForCondition {
            backend.reasoningUpdateCalls == [.low]
        }

        #expect(store.settings.selectedModel == "gpt-5.4-mini")
        #expect(store.settings.selectedReasoningEffort == .low)
        #expect(backend.modelUpdateCalls.count == 1)
    }

    @Test func settingsStorePersistsRevertQueuedDuringInFlightSave() async throws {
        let backend = BlockingSettingsBackend(snapshot: makeSettingsSnapshot())
        backend.blockNextModelUpdate()
        let store = CodexReviewStore.makeTestingStore(backend: backend)

        let modelUpdateTask = Task { @MainActor in
            await store.updateSettingsModel("gpt-5.4-mini")
        }
        await backend.waitForBlockedModelUpdateToStart()

        await store.updateSettingsModel("gpt-5.4")
        await backend.resumeBlockedModelUpdate()
        await modelUpdateTask.value

        try await waitForCondition {
            backend.modelUpdateCalls == ["gpt-5.4-mini", "gpt-5.4"]
        }

        #expect(store.settings.selectedModel == "gpt-5.4")
    }

    @Test func settingsStoreRunsQueuedRefreshAfterCurrentLoad() async throws {
        let backend = BlockingSettingsBackend(snapshot: makeSettingsSnapshot())
        backend.blockNextRefresh()
        let store = CodexReviewStore.makeTestingStore(backend: backend)

        let refreshTask = Task { @MainActor in
            await store.refreshSettings()
        }
        await backend.waitForBlockedRefreshToStart()

        await store.refreshSettings()
        await backend.resumeBlockedRefresh()
        await refreshTask.value

        try await waitForCondition {
            backend.refreshCallCount == 2
        }
    }

    @Test func settingsStorePersistsQueuedReasoningAndTierWithoutWritingModelOverride() async throws {
        let backend = BlockingSettingsBackend(
            snapshot: makeSettingsSnapshot(
                model: "gpt-5.3-codex",
                reasoningEffort: .low,
                serviceTier: .fast
            )
        )
        backend.blockNextReasoningUpdate()
        let store = CodexReviewStore.makeTestingStore(backend: backend)

        let reasoningUpdateTask = Task { @MainActor in
            await store.updateSettingsReasoningEffort(.medium)
        }
        await backend.waitForBlockedReasoningUpdateToStart()

        await store.updateSettingsReasoningEffort(.minimal)
        await store.updateSettingsServiceTier(.flex)
        await backend.resumeBlockedReasoningUpdate()
        await reasoningUpdateTask.value

        try await waitForCondition {
            backend.reasoningUpdateCalls == [.medium, .minimal]
                && backend.serviceTierUpdateCalls == [.flex]
        }

        #expect(backend.modelUpdateCalls.isEmpty)
        #expect(store.settings.selectedReasoningEffort == .minimal)
        #expect(store.settings.selectedServiceTier == .flex)
    }

    @Test func settingsStorePersistsBackToBackObservedSelectionChanges() async throws {
        let backend = BlockingSettingsBackend(
            snapshot: makeSettingsSnapshot(
                model: "gpt-5.3-codex",
                reasoningEffort: .low,
                serviceTier: .fast
            )
        )
        backend.blockNextReasoningUpdate()
        let store = CodexReviewStore.makeTestingStore(backend: backend)

        let reasoningUpdateTask = Task { @MainActor in
            await store.updateSettingsReasoningEffort(.medium)
        }
        await backend.waitForBlockedReasoningUpdateToStart()
        await store.updateSettingsServiceTier(.flex)
        await backend.resumeBlockedReasoningUpdate()
        await reasoningUpdateTask.value

        try await waitForCondition {
            backend.reasoningUpdateCalls == [.medium]
                && backend.serviceTierUpdateCalls == [.flex]
        }

        #expect(store.settings.selectedReasoningEffort == .medium)
        #expect(store.settings.selectedServiceTier == .flex)
    }

    @Test func settingsStoreClearsModelOverrideBackToFallbackModel() async throws {
        let backend = BlockingSettingsBackend(
            snapshot: makeSettingsSnapshot(
                model: "gpt-5.4-mini",
                fallbackModel: "gpt-5.4",
                reasoningEffort: .low,
                serviceTier: nil
            )
        )
        let store = CodexReviewStore.makeTestingStore(backend: backend)

        await store.clearSettingsModelOverride()

        try await waitForCondition {
            backend.modelUpdateCalls == [nil] && backend.currentSettingsSnapshot.reasoningEffort == .low
        }

        #expect(store.settings.selectedModel == nil)
        #expect(store.settings.effectiveModel == "gpt-5.4")
        #expect(store.settings.effectiveModelItem?.model == "gpt-5.4")
    }

    @Test func settingsStoreClearsReasoningOverrideBackToModelDefault() async throws {
        let backend = BlockingSettingsBackend(
            snapshot: makeSettingsSnapshot(
                model: "gpt-5.4",
                reasoningEffort: .high,
                serviceTier: .fast
            )
        )
        let store = CodexReviewStore.makeTestingStore(backend: backend)

        await store.clearSettingsReasoningEffort()

        try await waitForCondition {
            backend.reasoningUpdateCalls == [nil]
        }

        #expect(store.settings.selectedReasoningEffort == nil)
        #expect(store.settings.effectiveReasoningEffort == .medium)
    }
}
