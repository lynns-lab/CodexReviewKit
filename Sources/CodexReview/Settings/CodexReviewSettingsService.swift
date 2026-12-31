import Foundation

@MainActor
package protocol CodexReviewSettingsBackend: AnyObject {
    var currentSettingsSnapshot: CodexReviewSettings.Snapshot { get }

    func refreshSettings() async throws -> CodexReviewSettings.Snapshot

    func updateSettings(_ edits: [CodexReviewSettings.Edit]) async throws
}

@MainActor
package final class CodexReviewSettingsSubmissionReceipt {
    private var isCompleted = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    fileprivate init() {}

    package func waitUntilCompleted() async {
        if isCompleted {
            return
        }
        await withCheckedContinuation { continuation in
            if isCompleted {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    fileprivate func complete() {
        precondition(
            isCompleted == false,
            "CodexReviewSettingsService must complete each submission receipt exactly once."
        )
        isCompleted = true
        let waiters = waiters
        self.waiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }
}

@MainActor
package final class CodexReviewSettingsService {
    package struct RuntimeCutoverToken: Equatable, Sendable {
        fileprivate let ownerID: UUID
        fileprivate let id: UUID
        fileprivate let sourceEpoch: UInt64
        fileprivate let targetEpoch: UInt64
    }

    package enum RuntimeCutoverError: Error, Equatable {
        case settingsStoreUnavailable
        case cutoverAlreadyInProgress
        case foreignToken
        case tokenAlreadyConsumed
        case staleToken
        case conflictingCommitSnapshot
        case epochExhausted
    }

    package enum RuntimeCutoverStatus: Equatable, Sendable {
        case active
        case draining
        case awaitingCommit
        case awaitingRecovery
    }

    private enum SettingsIntent {
        case refresh(onlyIfInvalidated: Bool)
        case model(String?)
        case reasoningEffort(CodexReviewSettings.ReasoningEffort?)
        case serviceTier(CodexReviewSettings.ServiceTier?)
        case daybreak(Bool?)

        var isRefresh: Bool {
            if case .refresh = self { true } else { false }
        }

        var needsModelCatalog: Bool {
            switch self {
            case .model(.some), .reasoningEffort(.some), .serviceTier(.some): true
            case .refresh, .daybreak, .model(nil), .reasoningEffort(nil), .serviceTier(nil): false
            }
        }
    }

    private struct QueuedIntent {
        let epoch: UInt64
        let intent: SettingsIntent
        let deferred: Bool
        let hadCatalogSelection: Bool
        let receipt: CodexReviewSettingsSubmissionReceipt

        @MainActor func requiresCatalogRevalidation(in store: SettingsStore) -> Bool {
            deferred && (hadCatalogSelection || store.effectiveModelItem != nil)
        }
    }

    private enum RuntimeCutoverPhase {
        case active(epoch: UInt64, lastConsumedTokenID: UUID?)
        case draining(RuntimeCutoverToken)
        case awaitingCommit(
            RuntimeCutoverToken,
            priorErrorMessage: String?
        )
        case committing(RuntimeCutoverToken)
        case awaitingRecovery(
            committedEpoch: UInt64,
            deferredEpoch: UInt64,
            lastConsumedTokenID: UUID
        )

        var status: RuntimeCutoverStatus {
            switch self {
            case .active:
                .active
            case .draining:
                .draining
            case .awaitingCommit, .committing:
                .awaitingCommit
            case .awaitingRecovery:
                .awaitingRecovery
            }
        }

        var admissionEpoch: UInt64 {
            switch self {
            case .active(let epoch, _):
                epoch
            case .draining(let token), .awaitingCommit(let token, _), .committing(let token):
                token.targetEpoch
            case .awaitingRecovery(_, let deferredEpoch, _):
                deferredEpoch
            }
        }

        func permitsDispatch(for epoch: UInt64) -> Bool {
            switch self {
            case .active(let activeEpoch, _):
                activeEpoch == epoch
            case .draining(let token):
                token.sourceEpoch == epoch
            case .committing(let token):
                token.targetEpoch == epoch
            case .awaitingCommit, .awaitingRecovery:
                false
            }
        }

        func permitsSubmittedIntentDrain(for epoch: UInt64) -> Bool {
            guard case .active(let activeEpoch, _) = self else {
                return false
            }
            return activeEpoch == epoch
        }

        func ownsCommitResult(for token: RuntimeCutoverToken) -> Bool {
            switch self {
            case .committing(let currentToken):
                currentToken == token
            case .active(let epoch, let lastConsumedTokenID):
                epoch == token.targetEpoch && lastConsumedTokenID == token.id
            case .awaitingRecovery(_, _, let lastConsumedTokenID):
                lastConsumedTokenID == token.id
            case .draining, .awaitingCommit:
                false
            }
        }

        func isDrainingSource(_ epoch: UInt64) -> Bool {
            guard case .draining(let token) = self else {
                return false
            }
            return token.sourceEpoch == epoch
        }

        func consumedTokenID() -> UUID? {
            switch self {
            case .active(_, let tokenID):
                tokenID
            case .awaitingRecovery(_, _, let tokenID):
                tokenID
            case .committing(let token):
                token.id
            case .draining, .awaitingCommit:
                nil
            }
        }
    }

    private typealias RuntimeCommitResult = Result<Void, any Error>

    private enum RuntimeCommitPublication {
        case published
        case replayPending
        case superseded
    }

    private enum RuntimeCommitOperation {
        case running(
            id: UUID,
            token: RuntimeCutoverToken,
            snapshot: CodexReviewSettings.Snapshot,
            task: Task<RuntimeCommitResult, Never>
        )
        case completed(
            id: UUID,
            token: RuntimeCutoverToken,
            snapshot: CodexReviewSettings.Snapshot,
            result: RuntimeCommitResult
        )

        var id: UUID {
            switch self {
            case .running(let id, _, _, _), .completed(let id, _, _, _):
                id
            }
        }

        var token: RuntimeCutoverToken {
            switch self {
            case .running(_, let token, _, _), .completed(_, let token, _, _):
                token
            }
        }

        var snapshot: CodexReviewSettings.Snapshot {
            switch self {
            case .running(_, _, let snapshot, _), .completed(_, _, let snapshot, _):
                snapshot
            }
        }
    }

    let initialSnapshot: CodexReviewSettings.Snapshot

    private let backend: any CodexReviewSettingsBackend
    private let cutoverOwnerID = UUID()
    private weak var settingsStore: SettingsStore?
    private var lastPersistedSelection: SettingsStore.Selection
    private var cutoverPhase: RuntimeCutoverPhase = .active(
        epoch: 0,
        lastConsumedTokenID: nil
    )
    private var queuedIntents: [QueuedIntent] = []
    private var processingEpoch: UInt64?
    private var epochDrainWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]
    private var runtimeCommitOperation: RuntimeCommitOperation?

    @MainActor
    package final class ReviewSelection {
        private var configuredModel: String?
        private(set) var daybreak: Bool?
        private var pendingModel: Bool
        private var pendingDaybreak: Bool
        var usesCatalogDefault: Bool { !pendingModel && configuredModel == nil }
        var needsModelCatalog: Bool { configuredModel == nil || pendingDaybreak || daybreak != nil }

        fileprivate init(
            snapshot: CodexReviewSettings.Snapshot, pendingModel: Bool = false, pendingDaybreak: Bool = false
        ) {
            self.pendingModel = pendingModel
            self.pendingDaybreak = pendingDaybreak
            configuredModel = pendingModel ? nil : snapshot.configuredModel
            daybreak = pendingDaybreak ? nil : snapshot.daybreak
        }

        fileprivate func resolve(_ snapshot: CodexReviewSettings.Snapshot) {
            if pendingModel { configuredModel = snapshot.configuredModel }
            if pendingDaybreak { daybreak = snapshot.daybreak }
            pendingModel = false
            pendingDaybreak = false
        }

        // Explicit selections belong to the accepted job. The catalog default
        // belongs to the account that executes it.
        func model(in snapshot: CodexReviewSettings.Snapshot) -> String? {
            usesCatalogDefault ? snapshot.catalogDefaultModel : configuredModel
        }
    }

    // Jobs accepted after an ambiguous write share its result, even when
    // another edit is queued before they start running.
    private var pendingReviewSelection: ReviewSelection?

    package func beginReviewSettingsReadback(model: Bool, daybreak: Bool) {
        pendingReviewSelection = ReviewSelection(
            snapshot: backend.currentSettingsSnapshot, pendingModel: model, pendingDaybreak: daybreak
        )
    }

    func finishReviewSettingsReadback() -> Bool {
        guard let pendingReviewSelection else { return false }
        pendingReviewSelection.resolve(backend.currentSettingsSnapshot)
        self.pendingReviewSelection = nil
        return true
    }

    var confirmedReviewSettings: ReviewSelection {
        pendingReviewSelection ?? ReviewSelection(snapshot: backend.currentSettingsSnapshot)
    }

    package var runtimeCutoverStatus: RuntimeCutoverStatus {
        cutoverPhase.status
    }

    package init(
        initialSnapshot: CodexReviewSettings.Snapshot,
        backend: any CodexReviewSettingsBackend
    ) {
        self.initialSnapshot = initialSnapshot
        self.backend = backend
        lastPersistedSelection = .init(
            model: initialSnapshot.model,
            reasoningEffort: initialSnapshot.reasoningEffort,
            serviceTier: initialSnapshot.serviceTier,
            daybreak: initialSnapshot.daybreak
        )
    }

    package func attach(settings: SettingsStore) {
        settingsStore = settings
        lastPersistedSelection = settings.currentSelection()
    }

    package func beginRuntimeCutover() async throws -> RuntimeCutoverToken {
        guard let settingsStore else {
            throw RuntimeCutoverError.settingsStoreUnavailable
        }

        let token: RuntimeCutoverToken
        switch cutoverPhase {
        case .active(let epoch, _):
            guard epoch < UInt64.max else {
                throw RuntimeCutoverError.epochExhausted
            }
            token = .init(
                ownerID: cutoverOwnerID,
                id: UUID(),
                sourceEpoch: epoch,
                targetEpoch: epoch + 1
            )
            discardCompletedRuntimeCommitForSuccessor()
            cutoverPhase = .draining(token)

            if processingEpoch == nil {
                await drainIntents(for: token.sourceEpoch)
            } else {
                await waitUntilEpochDrained(token.sourceEpoch)
            }
            guard case .draining(token) = cutoverPhase else {
                throw RuntimeCutoverError.staleToken
            }
            cutoverPhase = .awaitingCommit(
                token,
                priorErrorMessage: settingsStore.lastErrorMessage
            )

        case .awaitingRecovery(let committedEpoch, let deferredEpoch, _):
            token = .init(
                ownerID: cutoverOwnerID,
                id: UUID(),
                sourceEpoch: committedEpoch,
                targetEpoch: deferredEpoch
            )
            discardCompletedRuntimeCommitForSuccessor()
            cutoverPhase = .awaitingCommit(
                token,
                priorErrorMessage: settingsStore.lastErrorMessage
            )

        case .draining, .awaitingCommit, .committing:
            throw RuntimeCutoverError.cutoverAlreadyInProgress
        }

        settingsStore.beginLoading()
        return token
    }

    package func commitRuntimeSnapshot(
        token: RuntimeCutoverToken,
        snapshot: CodexReviewSettings.Snapshot
    ) async throws {
        if let operation = runtimeCommitOperation,
           operation.token == token,
           cutoverPhase.ownsCommitResult(for: token)
        {
            guard operation.snapshot == snapshot else {
                throw RuntimeCutoverError.conflictingCommitSnapshot
            }
            let result = await runtimeCommitResult(for: operation)
            clearCompletedRuntimeCommit(id: operation.id)
            try result.get()
            return
        }

        _ = try requireCurrentCutoverToken(token)
        guard settingsStore != nil else {
            throw RuntimeCutoverError.settingsStoreUnavailable
        }

        cutoverPhase = .committing(token)
        let operationID = UUID()
        let task = Task { @MainActor [self] in
            await performRuntimeCommit(
                id: operationID,
                token: token,
                snapshot: snapshot
            )
        }
        runtimeCommitOperation = .running(
            id: operationID,
            token: token,
            snapshot: snapshot,
            task: task
        )
        let result = await task.value
        clearCompletedRuntimeCommit(id: operationID)
        try result.get()
    }

    private func runtimeCommitResult(
        for operation: RuntimeCommitOperation
    ) async -> RuntimeCommitResult {
        switch operation {
        case .running(_, _, _, let task):
            await task.value
        case .completed(_, _, _, let result):
            result
        }
    }

    private func publishRuntimeCommitCompletion(
        id: UUID,
        token: RuntimeCutoverToken,
        snapshot: CodexReviewSettings.Snapshot,
        result: RuntimeCommitResult
    ) -> RuntimeCommitPublication {
        guard case .running(let runningID, let runningToken, _, _) = runtimeCommitOperation,
              runningID == id,
              runningToken == token
        else {
            return .superseded
        }
        if case .success = result,
           processingEpoch != nil || queuedIntents.contains(where: { $0.epoch == token.targetEpoch })
        {
            return .replayPending
        }

        switch result {
        case .success:
            cutoverPhase = .active(
                epoch: token.targetEpoch,
                lastConsumedTokenID: token.id
            )
        case .failure:
            cutoverPhase = .awaitingRecovery(
                committedEpoch: token.targetEpoch,
                deferredEpoch: token.targetEpoch,
                lastConsumedTokenID: token.id
            )
        }
        runtimeCommitOperation = .completed(
            id: id,
            token: token,
            snapshot: snapshot,
            result: result
        )
        return .published
    }

    private func clearCompletedRuntimeCommit(id: UUID) {
        guard case .completed(let completedID, _, _, _) = runtimeCommitOperation,
              completedID == id
        else {
            return
        }
        runtimeCommitOperation = nil
    }

    private func discardCompletedRuntimeCommitForSuccessor() {
        guard case .completed = runtimeCommitOperation else {
            return
        }
        runtimeCommitOperation = nil
    }

    private func performRuntimeCommit(
        id: UUID,
        token: RuntimeCutoverToken,
        snapshot: CodexReviewSettings.Snapshot
    ) async -> RuntimeCommitResult {
        do {
            guard let settingsStore else {
                throw RuntimeCutoverError.settingsStoreUnavailable
            }

            applyPersistedSnapshot(snapshot, to: settingsStore)

            while true {
                if let error = await drainIntents(
                    for: token.targetEpoch,
                    retainingFailedIntents: true
                ) {
                    throw error
                }
                let result: RuntimeCommitResult = .success(())
                switch publishRuntimeCommitCompletion(
                    id: id,
                    token: token,
                    snapshot: snapshot,
                    result: result
                ) {
                case .published, .superseded:
                    return result
                case .replayPending:
                    continue
                }
            }
        } catch {
            if let settingsStore {
                replayQueuedSelectionIntents(
                    for: token.targetEpoch,
                    settingsStore: settingsStore
                )
                settingsStore.finishLoading(errorMessage: error.localizedDescription)
            }
            let result: RuntimeCommitResult = .failure(error)
            _ = publishRuntimeCommitCompletion(
                id: id,
                token: token,
                snapshot: snapshot,
                result: result
            )
            return result
        }
    }

    package func abortRuntimeCutover(
        token: RuntimeCutoverToken,
        message: String
    ) throws {
        _ = try requireCurrentCutoverToken(token)
        guard let settingsStore else {
            throw RuntimeCutoverError.settingsStoreUnavailable
        }

        cutoverPhase = .awaitingRecovery(
            committedEpoch: token.sourceEpoch,
            deferredEpoch: token.targetEpoch,
            lastConsumedTokenID: token.id
        )
        replayQueuedSelectionIntents(for: token.targetEpoch, settingsStore: settingsStore)
        let normalizedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        settingsStore.finishLoading(
            errorMessage: normalizedMessage.isEmpty
                ? "Runtime settings publication failed."
                : normalizedMessage
        )
    }

    package func cancelRuntimeCutover(
        token: RuntimeCutoverToken
    ) throws {
        let priorErrorMessage = try requireCurrentCutoverToken(token)
        guard let settingsStore else {
            throw RuntimeCutoverError.settingsStoreUnavailable
        }
        guard token.targetEpoch < UInt64.max else {
            throw RuntimeCutoverError.epochExhausted
        }

        let deferredEpoch = token.targetEpoch + 1
        queuedIntents = queuedIntents.map { queuedIntent in
            guard queuedIntent.epoch == token.targetEpoch else {
                return queuedIntent
            }
            return .init(
                epoch: deferredEpoch,
                intent: queuedIntent.intent,
                deferred: queuedIntent.deferred,
                hadCatalogSelection: queuedIntent.hadCatalogSelection,
                receipt: queuedIntent.receipt
            )
        }
        cutoverPhase = .awaitingRecovery(
            committedEpoch: token.sourceEpoch,
            deferredEpoch: deferredEpoch,
            lastConsumedTokenID: token.id
        )
        replayQueuedSelectionIntents(for: deferredEpoch, settingsStore: settingsStore)
        settingsStore.finishLoading(errorMessage: priorErrorMessage)
    }

    package func refreshIfRunning(serverState: CodexReviewServerState) async {
        guard case .running = serverState else {
            return
        }
        await refresh()
    }

    package func refresh() async {
        _ = await submitRefresh()
    }

    package func submitRefresh(onlyIfInvalidated: Bool = false) async -> CodexReviewSettingsSubmissionReceipt {
        await submit(.refresh(onlyIfInvalidated: onlyIfInvalidated))
    }

    package func updateModel(_ model: String?) async {
        _ = await submitModel(model)
    }

    package func submitModel(_ model: String?) async -> CodexReviewSettingsSubmissionReceipt {
        await submit(.model(model))
    }

    package func clearModelOverride() async {
        await updateModel(nil)
    }

    package func updateReasoningEffort(_ reasoningEffort: CodexReviewSettings.ReasoningEffort?) async {
        _ = await submitReasoningEffort(reasoningEffort)
    }

    package func submitReasoningEffort(
        _ reasoningEffort: CodexReviewSettings.ReasoningEffort?
    ) async -> CodexReviewSettingsSubmissionReceipt {
        await submit(.reasoningEffort(reasoningEffort))
    }

    package func updateServiceTier(_ serviceTier: CodexReviewSettings.ServiceTier?) async {
        _ = await submitServiceTier(serviceTier)
    }

    package func submitServiceTier(
        _ serviceTier: CodexReviewSettings.ServiceTier?
    ) async -> CodexReviewSettingsSubmissionReceipt {
        await submit(.serviceTier(serviceTier))
    }

    package func submitDaybreak(_ enabled: Bool?) async -> CodexReviewSettingsSubmissionReceipt {
        await submit(.daybreak(enabled))
    }

    private func submit(_ intent: SettingsIntent) async -> CodexReviewSettingsSubmissionReceipt {
        let receipt = CodexReviewSettingsSubmissionReceipt()
        guard let settingsStore else {
            receipt.complete()
            return receipt
        }

        let epoch = cutoverPhase.admissionEpoch
        if intent.isRefresh == false {
            let selection = composedSelection(
                from: [intent],
                baseline: settingsStore.currentSelection(),
                settingsStore: settingsStore
            )
            settingsStore.applyNormalizedSelection(selection, catalog: settingsStore.models)
        }
        queuedIntents.append(.init(
            epoch: epoch,
            intent: intent,
            deferred: cutoverPhase.status != .active || processingEpoch != nil,
            hadCatalogSelection: settingsStore.effectiveModelItem != nil
                || backend.currentSettingsSnapshot.catalogState != .current,
            receipt: receipt
        ))

        guard cutoverPhase.permitsSubmittedIntentDrain(for: epoch),
              processingEpoch == nil
        else {
            return receipt
        }
        await drainIntents(for: epoch)
        return receipt
    }

    private func drainIntents(for epoch: UInt64) async {
        _ = await drainIntents(for: epoch, retainingFailedIntents: false)
    }

    private func drainIntents(
        for epoch: UInt64,
        retainingFailedIntents: Bool
    ) async -> (any Error)? {
        guard processingEpoch == nil else {
            await waitUntilEpochDrained(epoch)
            return nil
        }

        processingEpoch = epoch
        defer {
            processingEpoch = nil
            resumeEpochDrainWaiters(epoch)
        }

        var retainedSelectionIntents: [QueuedIntent] = []
        while cutoverPhase.permitsDispatch(for: epoch) {
            let refreshIntents = takeQueuedRefreshIntents(for: epoch)
            if refreshIntents.isEmpty == false {
                // A dependent settings write may already have handled a queued notification.
                let requested = refreshIntents.contains { if case .refresh(false) = $0.intent { true } else { false } }
                if !cutoverPhase.isDrainingSource(epoch),
                   requested || backend.currentSettingsSnapshot.catalogState == .invalidated {
                    if let error = await performRefresh() {
                        if retainingFailedIntents {
                            queuedIntents.insert(contentsOf: refreshIntents, at: 0)
                            queuedIntents.insert(contentsOf: retainedSelectionIntents, at: 0)
                            return error
                        } else {
                            completeSubmissions(refreshIntents)
                            continue
                        }
                    }
                }
                completeSubmissions(refreshIntents)
                continue
            }

            let selectionIntents = takeQueuedSelectionIntents(for: epoch)
            guard selectionIntents.isEmpty == false else {
                completeSubmissions(retainedSelectionIntents)
                return nil
            }
            retainedSelectionIntents.append(contentsOf: selectionIntents)
            // Only a runtime cutover needs to replay earlier overrides against a later model.
            let edits = retainingFailedIntents ? retainedSelectionIntents : selectionIntents
            if let error = await persistSelectionIntents(edits) {
                if retainingFailedIntents {
                    queuedIntents.insert(contentsOf: retainedSelectionIntents, at: 0)
                    return error
                }
                completeSubmissions(retainedSelectionIntents)
                retainedSelectionIntents.removeAll(keepingCapacity: true)
            }
        }
        completeSubmissions(retainedSelectionIntents)
        return nil
    }

    private func completeSubmissions(_ intents: [QueuedIntent]) {
        for intent in intents {
            intent.receipt.complete()
        }
    }

    private func performRefresh() async -> (any Error)? {
        guard let settingsStore else {
            return RuntimeCutoverError.settingsStoreUnavailable
        }

        settingsStore.beginLoading()
        do {
            let snapshot = try await backend.refreshSettings()
            applyPersistedSnapshot(snapshot, to: settingsStore)
            return nil
        } catch {
            applyPersistedSnapshot(backend.currentSettingsSnapshot, to: settingsStore, failure: error)
            return error
        }
    }

    private func persistSelectionIntents(_ intents: [QueuedIntent]) async -> (any Error)? {
        guard let settingsStore else {
            return RuntimeCutoverError.settingsStoreUnavailable
        }

        // Model changes and their dependent overrides are atomic. For independent
        // edits, each readback determines the options available to the next write.
        let options = [
            intents.last { if case .reasoningEffort = $0.intent { true } else { false } },
            intents.last { if case .serviceTier = $0.intent { true } else { false } },
            intents.last { if case .daybreak = $0.intent { true } else { false } },
        ].compactMap { $0 }
        if let model = intents.last(where: { if case .model = $0.intent { true } else { false } }),
           case .model(let requested) = model.intent, requested != lastPersistedSelection.model {
            return await persistSelectionBatch([model] + options, to: settingsStore)
        }
        var failures: [any Error] = []
        for option in options {
            if let error = await persistSelectionBatch([option], to: settingsStore) {
                failures.append(error)
            }
        }
        guard let firstFailure = failures.first else { return nil }
        let failure: any Error = failures.count == 1 ? firstFailure
            : CodexReviewAPI.Error.io(failures.map(\.localizedDescription).joined(separator: "\n"))
        settingsStore.finishLoading(errorMessage: failure.localizedDescription)
        return failure
    }

    private func persistSelectionBatch(
        _ intents: [QueuedIntent],
        to settingsStore: SettingsStore
    ) async -> (any Error)? {
        // A confirmed model write can outlive a failed readback. Resolve dependent
        // edits against a fresh catalog while still allowing global preferences.
        let needsRefresh = backend.currentSettingsSnapshot.catalogState != .current
            && backend.currentSettingsSnapshot.models.isEmpty
            && intents.contains { $0.intent.needsModelCatalog }
        var failure = needsRefresh ? await performRefresh() : nil
        let previous = lastPersistedSelection
        let candidate = composedSelection(
            from: intents.compactMap { failure != nil && $0.intent.needsModelCatalog ? nil : $0.intent },
            revalidate: needsRefresh || intents.contains { $0.requiresCatalogRevalidation(in: settingsStore) },
            baseline: previous,
            settingsStore: settingsStore
        )
        settingsStore.applyNormalizedSelection(candidate, catalog: settingsStore.models)
        var edits: [CodexReviewSettings.Edit] = []
        if previous.model != candidate.model {
            edits.append(.model(candidate.model))
        }
        if previous.reasoningEffort != candidate.reasoningEffort {
            edits.append(.reasoningEffort(candidate.reasoningEffort))
        }
        if previous.serviceTier != candidate.serviceTier {
            edits.append(.serviceTier(candidate.serviceTier))
        }
        if previous.daybreak != candidate.daybreak {
            edits.append(.daybreak(candidate.daybreak))
        }

        guard !edits.isEmpty else { return failure }
        settingsStore.beginLoading()
        do {
            try await backend.updateSettings(edits)
        } catch {
            failure = error
        }
        applyPersistedSnapshot(backend.currentSettingsSnapshot, to: settingsStore, failure: failure)
        return failure
    }

    private func applyPersistedSnapshot(
        _ snapshot: CodexReviewSettings.Snapshot,
        to settingsStore: SettingsStore,
        failure: (any Error)? = nil
    ) {
        settingsStore.apply(snapshot: snapshot)
        lastPersistedSelection = settingsStore.currentSelection()
        replayQueuedSelectionIntents(for: cutoverPhase.admissionEpoch, settingsStore: settingsStore)
        settingsStore.finishLoading(errorMessage: failure?.localizedDescription ?? snapshot.modelCatalogErrorMessage)
    }

    private func replayQueuedSelectionIntents(
        for epoch: UInt64,
        settingsStore: SettingsStore
    ) {
        let intents = queuedIntents.filter {
            $0.epoch == epoch && $0.intent.isRefresh == false
        }
        guard intents.isEmpty == false else {
            return
        }
        let selection = composedSelection(
            from: intents.map(\.intent),
            revalidate: intents.contains { $0.requiresCatalogRevalidation(in: settingsStore) },
            baseline: lastPersistedSelection,
            settingsStore: settingsStore
        )
        settingsStore.applyNormalizedSelection(selection, catalog: settingsStore.models)
    }

    private func composedSelection(
        from intents: [SettingsIntent],
        revalidate: Bool = false,
        baseline: SettingsStore.Selection,
        settingsStore: SettingsStore
    ) -> SettingsStore.Selection {
        var selection = baseline
        for intent in intents {
            switch intent {
            case .refresh:
                break
            case .model(let value):
                selection.model = value
            case .reasoningEffort(let value):
                selection.reasoningEffort = value
            case .serviceTier(let value):
                selection.serviceTier = value
            case .daybreak(let value):
                selection.daybreak = value
            }
        }

        // A model change affects both overrides. Deferred edits to individual
        // options must leave other persisted preferences intact.
        let modelChanged = selection.model != baseline.model
        var result = settingsStore.normalizeSelection(
            selection,
            catalog: settingsStore.models,
            baseline: baseline,
            revalidate: revalidate
        )
        // If the intended switch was rejected, an unsupported queued choice
        // is not a request to remove the original model's override.
        if !modelChanged, revalidate, cutoverPhase.status == .active || cutoverPhase.status == .draining {
            if selection.reasoningEffort != nil, result.reasoningEffort == nil {
                result.reasoningEffort = baseline.reasoningEffort
            }
            if selection.serviceTier != nil, result.serviceTier == nil {
                result.serviceTier = baseline.serviceTier
            }
        }
        return result
    }

    private func takeQueuedRefreshIntents(for epoch: UInt64) -> [QueuedIntent] {
        var intents: [QueuedIntent] = []
        queuedIntents.removeAll { queuedIntent in
            guard queuedIntent.epoch == epoch,
                  queuedIntent.intent.isRefresh
            else {
                return false
            }
            intents.append(queuedIntent)
            return true
        }
        return intents
    }

    private func takeQueuedSelectionIntents(for epoch: UInt64) -> [QueuedIntent] {
        var intents: [QueuedIntent] = []
        queuedIntents.removeAll { queuedIntent in
            guard queuedIntent.epoch == epoch,
                  queuedIntent.intent.isRefresh == false
            else {
                return false
            }
            intents.append(queuedIntent)
            return true
        }
        return intents
    }

    private func waitUntilEpochDrained(_ epoch: UInt64) async {
        guard processingEpoch == epoch || queuedIntents.contains(where: { $0.epoch == epoch }) else {
            return
        }
        await withCheckedContinuation { continuation in
            epochDrainWaiters[epoch, default: []].append(continuation)
        }
    }

    private func resumeEpochDrainWaiters(_ epoch: UInt64) {
        let waiters = epochDrainWaiters.removeValue(forKey: epoch) ?? []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func requireCurrentCutoverToken(
        _ token: RuntimeCutoverToken
    ) throws -> String? {
        guard token.ownerID == cutoverOwnerID else {
            throw RuntimeCutoverError.foreignToken
        }
        if cutoverPhase.consumedTokenID() == token.id {
            throw RuntimeCutoverError.tokenAlreadyConsumed
        }
        guard case .awaitingCommit(let currentToken, let priorErrorMessage) = cutoverPhase,
              currentToken == token
        else {
            throw RuntimeCutoverError.staleToken
        }
        return priorErrorMessage
    }
}
