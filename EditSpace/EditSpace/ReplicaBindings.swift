import Foundation

/// The resolved entity projection associated with an application mutation.
///
/// `operation` identifies the edit that caused an incremental mutation. It is
/// `nil` when a replica is replaying its current state into newly attached
/// bindings. `fields` and `arguments` always contain the complete winning
/// values for the entity, so applications never need to retain `SpaceState`.
public struct ReplicaMutationContext: Sendable {
    public let operation: EditOperation?
    public let reference: EntityReference
    public let sourceID: EntityID?
    public let fields: [String: Value]
    /// The winning operation stamp for each value in ``fields``.
    /// Use this to reconcile overlapping application-level representations.
    public let fieldStamps: [String: OperationStamp]
    public let arguments: [String: Value]

    public init(
        operation: EditOperation?,
        reference: EntityReference,
        sourceID: EntityID?,
        fields: [String: Value],
        fieldStamps: [String: OperationStamp] = [:],
        arguments: [String: Value]
    ) {
        self.operation = operation
        self.reference = reference
        self.sourceID = sourceID
        self.fields = fields
        self.fieldStamps = fieldStamps
        self.arguments = arguments
    }

    public var operationID: OperationID? { operation?.operationID }
}

/// Application-owned construction and mutation functions used to project a
/// resolved EditSpace replica directly into an app model or renderer.
///
/// The merge engine retains only the bookkeeping required for convergence.
/// It does not require the application to consume or copy a ``SpaceState``.
public struct ReplicaBindings {
    public var create: (_ context: ReplicaMutationContext) throws -> Void
    public var update: (
        _ context: ReplicaMutationContext,
        _ changedFields: [String: Value],
        _ changedArguments: [String: Value]
    ) throws -> Void
    public var delete: (_ context: ReplicaMutationContext) throws -> Void
    public var setLink: (
        _ context: ReplicaMutationContext,
        _ linkedReference: EntityReference,
        _ isLinked: Bool
    ) throws -> Void

    public init(
        create: @escaping (_ context: ReplicaMutationContext) throws -> Void,
        update: @escaping (
            _ context: ReplicaMutationContext,
            _ changedFields: [String: Value],
            _ changedArguments: [String: Value]
        ) throws -> Void,
        delete: @escaping (_ context: ReplicaMutationContext) throws -> Void,
        setLink: @escaping (
            _ context: ReplicaMutationContext,
            _ linkedReference: EntityReference,
            _ isLinked: Bool
        ) throws -> Void
    ) {
        self.create = create
        self.update = update
        self.delete = delete
        self.setLink = setLink
    }

    /// Source-compatible convenience for applications that do not need the
    /// originating operation or complete resolved entity projection.
    public init(
        create: @escaping (
            _ reference: EntityReference,
            _ sourceID: EntityID?,
            _ fields: [String: Value],
            _ arguments: [String: Value]
        ) throws -> Void,
        update: @escaping (
            _ reference: EntityReference,
            _ changedFields: [String: Value],
            _ changedArguments: [String: Value]
        ) throws -> Void,
        delete: @escaping (_ reference: EntityReference) throws -> Void,
        setLink: @escaping (
            _ reference: EntityReference,
            _ linkedReference: EntityReference,
            _ isLinked: Bool
        ) throws -> Void
    ) {
        self.init(
            create: { context in
                try create(context.reference, context.sourceID, context.fields, context.arguments)
            },
            update: { context, changedFields, changedArguments in
                try update(context.reference, changedFields, changedArguments)
            },
            delete: { context in
                try delete(context.reference)
            },
            setLink: { context, linkedReference, isLinked in
                try setLink(context.reference, linkedReference, isLinked)
            }
        )
    }
}

public struct ReplicaApplicationFailure: Equatable, Sendable {
    public let operationID: OperationID?
    public let reference: EntityReference
    public let message: String

    public init(operationID: OperationID?, reference: EntityReference, message: String) {
        self.operationID = operationID
        self.reference = reference
        self.message = message
    }

    /// A snapshot that could not be joined at all, reported against the space.
    static func snapshotRejected(spaceID: SpaceID, error: Error) -> ReplicaApplicationFailure {
        let message: String
        if case SnapshotJoinError.spaceMismatch(let expected, let actual) = error {
            message = "Snapshot space \(actual.rawValue) does not match replica space \(expected.rawValue)"
        } else {
            message = "Snapshot join failed: \(error)"
        }
        EditSpaceInstrumentation.log(
            "replica.snapshotRejected",
            keywords: ["replica", "snapshot", "merge"],
            "space=\(spaceID.rawValue) problem=\(message)",
            level: .error
        )
        return ReplicaApplicationFailure(
            operationID: nil,
            reference: EntityReference(kind: .space, id: EntityID(rawValue: spaceID.rawValue)),
            message: message
        )
    }
}

public struct ReplicaApplicationReport: Equatable, Sendable {
    public let appliedOperationIDs: [OperationID]
    public let failures: [ReplicaApplicationFailure]

    public init(
        appliedOperationIDs: [OperationID] = [],
        failures: [ReplicaApplicationFailure] = []
    ) {
        self.appliedOperationIDs = appliedOperationIDs
        self.failures = failures
    }
}

/// Owns EditSpace's convergence bookkeeping while projecting resolved changes
/// directly into an application through attached construction and mutation functions.
public final class Replica {
    public let spaceID: SpaceID

    private let materializer: Materializer
    private var state: SpaceState
    private var bindings: ReplicaBindings

    public init(
        spaceID: SpaceID,
        compatibilityPolicy: CompatibilityPolicy = CompatibilityPolicy(),
        bindings: ReplicaBindings
    ) {
        self.spaceID = spaceID
        self.materializer = Materializer(compatibilityPolicy: compatibilityPolicy)
        self.state = SpaceState(spaceID: spaceID)
        self.bindings = bindings
    }

    /// Diagnostic merge results. Applications do not need these to update their model.
    public var conflicts: [Conflict] { state.conflicts }
    public var unappliedOperations: [EditOperation] { state.unappliedOperations }

    /// Exposes resolved entity state for projection diagnostics and guarded
    /// recovery without requiring a full replica replay.
    public func entity(kind: EntityKind, id: EntityID) -> EntityState? {
        state.entity(kind: kind, id: id)
    }

    /// The resolved state of a live entity: nil when it was never created or a
    /// delete has tombstoned it. Producers use it to emit sparse updates that
    /// carry only the fields they actually change, and to choose between
    /// `update` (live) and `create` (missing or deleted).
    public func liveEntity(kind: EntityKind, id: EntityID) -> EntityState? {
        guard !state.isTombstoned(EntityReference(kind: kind, id: id)) else { return nil }
        return state.entity(kind: kind, id: id)
    }

    /// Resolves a batch and invokes the attached functions only for visible changes.
    @discardableResult
    public func apply(_ operations: [EditOperation]) -> ReplicaApplicationReport {
        materializer.apply(operations: operations, onto: &state, using: bindings)
    }

    /// Replaces the application projection and optionally reconstructs it immediately.
    @discardableResult
    public func attach(
        _ bindings: ReplicaBindings,
        replay: Bool = true
    ) -> ReplicaApplicationReport {
        self.bindings = bindings
        return replay ? materializer.replay(state, using: bindings) : ReplicaApplicationReport()
    }

    /// Reconstructs the attached application projection after attachment or failure.
    @discardableResult
    public func replay() -> ReplicaApplicationReport {
        materializer.replay(state, using: bindings)
    }

    /// Captures a mergeable checkpoint of the replica's current resolved state.
    public func snapshot() -> StateSnapshot {
        StateSnapshot(state: state)
    }

    /// Atomically replaces the replica's resolved state and reconciles the
    /// attached application projection once.
    @discardableResult
    public func apply(_ snapshot: StateSnapshot) -> ReplicaApplicationReport {
        guard snapshot.spaceID == spaceID else { return spaceMismatchReport(snapshot) }
        return materializer.replace(&state, with: snapshot, using: bindings)
    }

    /// Joins a snapshot into the current replica and projects only the winning
    /// changes. Applying the same snapshot repeatedly is projection-idempotent.
    @discardableResult
    public func merge(_ snapshot: StateSnapshot) -> ReplicaApplicationReport {
        guard snapshot.spaceID == spaceID else { return spaceMismatchReport(snapshot) }
        return materializer.merge(&state, with: snapshot, using: bindings)
    }

    /// A snapshot for another space is rejected as a failure rather than an
    /// empty report, so callers can't mistake it for a successful no-op join.
    private func spaceMismatchReport(_ snapshot: StateSnapshot) -> ReplicaApplicationReport {
        ReplicaApplicationReport(failures: [
            ReplicaApplicationFailure.snapshotRejected(
                spaceID: spaceID,
                error: SnapshotJoinError.spaceMismatch(expected: spaceID, actual: snapshot.spaceID)
            )
        ])
    }
}

public extension Materializer {
    func merge(
        _ state: inout SpaceState,
        with snapshot: StateSnapshot,
        using bindings: ReplicaBindings
    ) -> ReplicaApplicationReport {
        let previousEntities = state.visibleEntities
        let previousOperationIDs = state.appliedOperationIDs
        do {
            try state.merge(snapshot)
        } catch {
            return ReplicaApplicationReport(failures: [
                ReplicaApplicationFailure.snapshotRejected(spaceID: state.spaceID, error: error)
            ])
        }

        var failures: [ReplicaApplicationFailure] = []
        emitChanges(
            from: previousEntities,
            to: state.visibleEntities,
            operation: nil,
            using: bindings,
            failures: &failures
        )
        return ReplicaApplicationReport(
            appliedOperationIDs: Array(
                state.appliedOperationIDs.subtracting(previousOperationIDs)
            ).sorted(),
            failures: failures
        )
    }

    func replace(
        _ state: inout SpaceState,
        with snapshot: StateSnapshot,
        using bindings: ReplicaBindings
    ) -> ReplicaApplicationReport {
        let previousEntities = state.visibleEntities
        state = SpaceState(snapshot: snapshot)
        let nextEntities = state.visibleEntities
        var failures: [ReplicaApplicationFailure] = []

        for reference in previousEntities.keys where nextEntities[reference] == nil {
            guard let entity = previousEntities[reference] else { continue }
            let context = ReplicaMutationContext(
                operation: nil,
                reference: reference,
                sourceID: entity.sourceID,
                fields: entity.fields,
                fieldStamps: entity.fieldRegisters.mapValues(\.stamp),
                arguments: entity.arguments
            )
            perform(reference: reference, operationID: nil, failures: &failures) {
                try bindings.delete(context)
            }
        }

        let replayReport = replay(state, using: bindings)
        failures.append(contentsOf: replayReport.failures)
        return ReplicaApplicationReport(failures: failures)
    }

    /// Resolves operations and immediately projects only winning changes through
    /// application-supplied functions. Binding failures do not roll back the
    /// canonical merge index; call ``replay(_:using:)`` to rebuild the projection.
    func apply(
        operations: [EditOperation],
        onto state: inout SpaceState,
        using bindings: ReplicaBindings
    ) -> ReplicaApplicationReport {
        var appliedOperationIDs: [OperationID] = []
        var failures: [ReplicaApplicationFailure] = []

        func applyAndProject(_ operation: EditOperation) -> Bool {
            let wasApplied = state.appliedOperationIDs.contains(operation.operationID)
            let before = state.visibleEntities
            materialize(operations: [operation], onto: &state)
            let after = state.visibleEntities

            guard !wasApplied, state.appliedOperationIDs.contains(operation.operationID) else {
                return false
            }
            appliedOperationIDs.append(operation.operationID)
            emitChanges(
                from: before,
                to: after,
                operation: operation,
                using: bindings,
                failures: &failures
            )
            return true
        }

        for operation in Self.orderedOperations(operations) {
            _ = applyAndProject(operation)
        }

        // Network delivery is allowed to split and reorder accepted operations.
        // Retry only failures that can become valid when their target or source
        // arrives, continuing until a pass makes no progress so dependency chains
        // recover without replaying the complete permanent history.
        while true {
            let pending = Self.orderedOperations(state.transientlyUnappliedOperations)
            guard !pending.isEmpty else { break }

            var recoveredCount = 0
            for operation in pending {
                state.prepareTransientRetry(operation)
                if applyAndProject(operation) {
                    recoveredCount += 1
                    EditSpaceInstrumentation.log(
                        "replica.pendingRecovered",
                        keywords: ["replica", "dependency", "network"],
                        "space=\(state.spaceID.rawValue) op=\(operation.operationID.rawValue) action=\(operation.action.rawValue) entity=\(operation.entity.rawValue)"
                    )
                }
            }

            guard recoveredCount > 0 else { break }
        }

        return ReplicaApplicationReport(
            appliedOperationIDs: appliedOperationIDs,
            failures: failures
        )
    }

    /// Reconstructs an application projection from the current resolved replica.
    /// Call this after attaching new bindings or recovering from a binding failure.
    func replay(
        _ state: SpaceState,
        using bindings: ReplicaBindings
    ) -> ReplicaApplicationReport {
        var failures: [ReplicaApplicationFailure] = []
        let entities = replayOrderedEntities(in: state)
        for entity in entities {
            let reference = entity.reference
            let context = ReplicaMutationContext(
                operation: nil,
                reference: reference,
                sourceID: entity.sourceID,
                fields: entity.fields,
                fieldStamps: entity.fieldRegisters.mapValues(\.stamp),
                arguments: entity.arguments
            )
            perform(reference: reference, operationID: nil, failures: &failures) {
                try bindings.create(context)
            }
        }

        // Links are projected only after every entity has had a construction
        // opportunity. This avoids requiring applications to buffer links whose
        // source entity sorts after their target.
        for entity in entities {
            let reference = entity.reference
            let context = ReplicaMutationContext(
                operation: nil,
                reference: reference,
                sourceID: entity.sourceID,
                fields: entity.fields,
                fieldStamps: entity.fieldRegisters.mapValues(\.stamp),
                arguments: entity.arguments
            )
            for linkedReference in entity.links.sorted() {
                perform(reference: reference, operationID: nil, failures: &failures) {
                    try bindings.setLink(context, linkedReference, true)
                }
            }
        }
        return ReplicaApplicationReport(failures: failures)
    }

    private func replayOrderedEntities(in state: SpaceState) -> [EntityState] {
        let visibleEntities = state.visibleEntities
        var ordered: [EntityState] = []
        var emitted: Set<EntityReference> = []
        var visiting: Set<EntityReference> = []

        func append(_ reference: EntityReference) {
            guard !emitted.contains(reference),
                  let entity = visibleEntities[reference] else { return }
            guard visiting.insert(reference).inserted else { return }

            if let sourceID = entity.sourceID {
                let sourceKind = entity.arguments["sourceEntity"]?.stringValue
                    .map(EntityKind.init(rawValue:)) ?? entity.reference.kind
                let sourceReference = EntityReference(kind: sourceKind, id: sourceID)
                append(sourceReference)
            }

            visiting.remove(reference)
            guard emitted.insert(reference).inserted else { return }
            ordered.append(entity)
        }

        for reference in visibleEntities.keys.sorted() {
            append(reference)
        }
        return ordered
    }

    private func emitChanges(
        from before: [EntityReference: EntityState],
        to after: [EntityReference: EntityState],
        operation: EditOperation?,
        using bindings: ReplicaBindings,
        failures: inout [ReplicaApplicationFailure]
    ) {
        let operationID = operation?.operationID
        let operationDescription = operationID?.rawValue ?? "snapshot-join"
        let actionDescription = operation?.action.rawValue ?? "merge"
        let sequenceDescription = operation.map { String($0.sequence) } ?? "snapshot"
        let spaceDescription = operation?.spaceID.rawValue ?? "attached"
        let references = Set(before.keys).union(after.keys).sorted()
        for reference in references {
            switch (before[reference], after[reference]) {
            case (nil, let entity?):
                EditSpaceInstrumentation.log(
                    "replica.visibilityCreate",
                    keywords: ["replica", "projection", "visibility", "crud"],
                    "space=\(spaceDescription) op=\(operationDescription) action=\(actionDescription) entity=\(reference.description) sequence=\(sequenceDescription)",
                    level: .info
                )
                let context = mutationContext(operation: operation, entity: entity)
                perform(reference: reference, operationID: operationID, failures: &failures) {
                    try bindings.create(context)
                }
                for linkedReference in entity.links.sorted() {
                    perform(reference: reference, operationID: operationID, failures: &failures) {
                        try bindings.setLink(context, linkedReference, true)
                    }
                }

            case (let previous?, nil):
                EditSpaceInstrumentation.log(
                    "replica.visibilityDelete",
                    keywords: ["replica", "projection", "visibility", "crud"],
                    "space=\(spaceDescription) op=\(operationDescription) action=\(actionDescription) entity=\(reference.description) sequence=\(sequenceDescription)",
                    level: .info
                )
                let context = mutationContext(operation: operation, entity: previous)
                perform(reference: reference, operationID: operationID, failures: &failures) {
                    try bindings.delete(context)
                }

            case (let previous?, let current?):
                let context = mutationContext(operation: operation, entity: current)
                if previous.creationStamp != current.creationStamp {
                    let previousContext = mutationContext(operation: operation, entity: previous)
                    perform(reference: reference, operationID: operationID, failures: &failures) {
                        try bindings.delete(previousContext)
                    }
                    perform(reference: reference, operationID: operationID, failures: &failures) {
                        try bindings.create(context)
                    }
                    for linkedReference in current.links.sorted() {
                        perform(reference: reference, operationID: operationID, failures: &failures) {
                            try bindings.setLink(context, linkedReference, true)
                        }
                    }
                    continue
                }
                let changedFields = current.fields.filter { previous.fields[$0.key] != $0.value }
                let changedArguments = current.arguments.filter {
                    previous.arguments[$0.key] != $0.value
                }
                if !changedFields.isEmpty || !changedArguments.isEmpty {
                    perform(reference: reference, operationID: operationID, failures: &failures) {
                        try bindings.update(context, changedFields, changedArguments)
                    }
                }

                for linkedReference in current.links.subtracting(previous.links).sorted() {
                    perform(reference: reference, operationID: operationID, failures: &failures) {
                        try bindings.setLink(context, linkedReference, true)
                    }
                }
                for linkedReference in previous.links.subtracting(current.links).sorted() {
                    perform(reference: reference, operationID: operationID, failures: &failures) {
                        try bindings.setLink(context, linkedReference, false)
                    }
                }

            case (nil, nil):
                break
            }
        }
    }

    private func mutationContext(
        operation: EditOperation?,
        entity: EntityState
    ) -> ReplicaMutationContext {
        ReplicaMutationContext(
            operation: operation,
            reference: entity.reference,
            sourceID: entity.sourceID,
            fields: entity.fields,
            fieldStamps: entity.fieldRegisters.mapValues(\.stamp),
            arguments: entity.arguments
        )
    }

    private func perform(
        reference: EntityReference,
        operationID: OperationID?,
        failures: inout [ReplicaApplicationFailure],
        action: () throws -> Void
    ) {
        do {
            try action()
        } catch {
            failures.append(
                ReplicaApplicationFailure(
                    operationID: operationID,
                    reference: reference,
                    message: String(describing: error)
                )
            )
        }
    }
}
