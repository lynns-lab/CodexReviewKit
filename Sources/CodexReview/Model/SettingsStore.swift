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
        effectiveModelItem?.cyberAccessProgram(daybreak: selectedDaybreak)
    }

    package func invalidateModelCatalog(fallbackModel: String?, errorMessage: String? = nil) {
        self.fallbackModel = fallbackModel
        models.removeAll()
        lastErrorMessage = errorMessage
        isLoading = errorMessage == nil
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
                catalog: snapshot.models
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
        baseline: Selection? = nil,
        revalidate: Bool = false
    ) -> Selection {
        let effectiveModel = selection.model ?? fallbackModel
        guard let effectiveModel,
              let selectedModel = catalog.first(where: { $0.model == effectiveModel })
        else {
            // A choice from a previous catalog may outlive its model. Keep
            // explicit resets and the global Daybreak preference independent.
            guard revalidate, let baseline else { return selection }
            var result = selection
            if selection.model != nil { result.model = baseline.model }
            if selection.reasoningEffort != nil { result.reasoningEffort = baseline.reasoningEffort }
            if selection.serviceTier != nil { result.serviceTier = baseline.serviceTier }
            return result
        }

        var result = selection
        let modelChanged = baseline.map { $0.model != selection.model } ?? false
        let reasoningEffort = selection.reasoningEffort
        let validateReasoningEffort = modelChanged || (revalidate && reasoningEffort != baseline?.reasoningEffort)
        let supportedReasoningEfforts = selectedModel.supportedReasoningEfforts.map(\.reasoningEffort)
        if validateReasoningEffort, let reasoningEffort, !supportedReasoningEfforts.contains(reasoningEffort) {
            result.reasoningEffort = nil
        }

        if let serviceTier = selection.serviceTier, serviceTier != .normal {
            // Already configured tiers can be unavailable. Only offer and save
            // a new tier when the model and the active configuration allow it.
            let tierChanged = baseline.map { $0.serviceTier != serviceTier } ?? false
            let options = tierChanged ? selectedModel.availableServiceTiers : selectedModel.serviceTiers
            if let supported = options.first(where: {
                $0.id == serviceTier || ($0.id.isFast && serviceTier.isFast)
            }) {
                result.serviceTier = supported.id
            } else if modelChanged || (revalidate && tierChanged) {
                result.serviceTier = nil
            } else if tierChanged {
                result.serviceTier = baseline?.serviceTier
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
