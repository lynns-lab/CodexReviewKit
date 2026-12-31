import Foundation
import Observation

@MainActor
@Observable
package final class SettingsStore {
    package struct Selection: Equatable {
        var model: String?
        var reasoningEffort: CodexReviewSettings.ReasoningEffort?
        var serviceTier: CodexReviewSettings.ServiceTier?
        var daybreak: Bool?
    }

    package private(set) var selectedModel: String?
    package private(set) var selectedReasoningEffort: CodexReviewSettings.ReasoningEffort?
    package private(set) var selectedServiceTier: CodexReviewSettings.ServiceTier?
    package private(set) var selectedDaybreak: Bool?
    package private(set) var fallbackModel: String?
    package private(set) var models: [CodexReviewSettings.ModelCatalogItem]
    package private(set) var isLoading = false
    package private(set) var lastErrorMessage: String?

    package init(snapshot: CodexReviewSettings.Snapshot) {
        models = snapshot.models
        apply(snapshot: snapshot)
    }

    package var displayedModels: [CodexReviewSettings.ModelCatalogItem] {
        var displayedModels = models.filter { modelItem in
            modelItem.hidden == false || modelItem.model == effectiveModel
        }
        if let effectiveModel,
           displayedModels.contains(where: { $0.model == effectiveModel }) == false
        {
            displayedModels.append(
                .init(
                    id: effectiveModel,
                    model: effectiveModel,
                    displayName: effectiveModel,
                    hidden: false,
                    supportedReasoningEfforts: [],
                    defaultReasoningEffort: .medium,
                    supportedServiceTiers: []
                )
            )
        }
        return displayedModels
    }

    package var effectiveModel: String? {
        selectedModel ?? fallbackModel
    }

    package var effectiveModelItem: CodexReviewSettings.ModelCatalogItem? {
        models.first(where: { $0.model == effectiveModel })
    }

    package var availableReasoningOptions: [CodexReviewSettings.ReasoningOption] {
        effectiveModelItem?.supportedReasoningEfforts ?? []
    }

    package var availableServiceTiers: [CodexReviewSettings.ServiceTierOption] {
        effectiveModelItem?.availableServiceTiers ?? []
    }

    package var effectiveCyberAccessProgram: CodexReviewSettings.CyberAccessProgram? {
        cyberAccessProgram(for: effectiveModel, daybreak: selectedDaybreak)
    }

    func cyberAccessProgram(for model: String?, daybreak: Bool?) -> CodexReviewSettings.CyberAccessProgram? {
        guard let daybreak, let item = models.first(where: { $0.model == model }) else { return nil }
        if daybreak { return item.daybreakProgram }
        return item.supportedCyberAccessPrograms.contains(.standard) ? .standard : nil
    }

    func invalidateModelCatalog() {
        models.removeAll()
        beginLoading()
    }

    package var effectiveReasoningEffort: CodexReviewSettings.ReasoningEffort? {
        selectedReasoningEffort ?? effectiveModelItem?.defaultReasoningEffort
    }

    package func loadForTesting(snapshot: CodexReviewSettings.Snapshot) {
        apply(snapshot: snapshot)
        lastErrorMessage = nil
        isLoading = false
    }

    package func beginLoading() {
        isLoading = true
    }

    package func finishLoading(errorMessage: String?) {
        lastErrorMessage = errorMessage
        isLoading = false
    }

    package func apply(snapshot: CodexReviewSettings.Snapshot) {
        fallbackModel = snapshot.fallbackModel
        applyNormalizedSelection(
            normalizeSelection(
                .init(
                    model: snapshot.model,
                    reasoningEffort: snapshot.reasoningEffort,
                    serviceTier: snapshot.serviceTier,
                    daybreak: snapshot.daybreak
                ),
                catalog: snapshot.models,
                clearIncompatibleOverrides: false
            ),
            catalog: snapshot.models
        )
    }

    package func currentSelection() -> Selection {
        .init(
            model: selectedModel,
            reasoningEffort: selectedReasoningEffort,
            serviceTier: selectedServiceTier,
            daybreak: selectedDaybreak
        )
    }

    package func normalizeSelection(
        _ selection: Selection,
        catalog: [CodexReviewSettings.ModelCatalogItem],
        clearIncompatibleOverrides: Bool
    ) -> Selection {
        let effectiveModel = selection.model ?? fallbackModel
        guard let effectiveModel,
              let selectedModel = catalog.first(where: { $0.model == effectiveModel })
        else {
            return selection
        }

        var result = selection
        let reasoningEffort = selection.reasoningEffort
        let supportedReasoningEfforts = selectedModel.supportedReasoningEfforts.map(\.reasoningEffort)
        if clearIncompatibleOverrides, let reasoningEffort, !supportedReasoningEfforts.contains(reasoningEffort) {
            result.reasoningEffort = nil
        }

        if let serviceTier = selection.serviceTier, serviceTier != .normal {
            if let supported = selectedModel.supportedServiceTiers.first(where: {
                $0 == serviceTier || ($0.isFast && serviceTier.isFast)
            }) {
                result.serviceTier = supported
            } else if clearIncompatibleOverrides {
                result.serviceTier = nil
            }
        }
        return result
    }

    package func applyNormalizedSelection(
        _ selection: Selection,
        catalog: [CodexReviewSettings.ModelCatalogItem]
    ) {
        models = catalog
        selectedModel = selection.model
        selectedReasoningEffort = selection.reasoningEffort
        selectedServiceTier = selection.serviceTier
        selectedDaybreak = selection.daybreak
    }
}
