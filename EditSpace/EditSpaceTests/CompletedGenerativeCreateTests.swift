import Foundation
import Testing
@testable import EditSpace

/// A `create` of an already-completed generative modifier restores a stored result
/// (for example undo of a delete) without a new request → claim → response round.
@Suite("Completed generative create")
struct CompletedGenerativeCreateTests {
    private let spaceID = SpaceID(rawValue: "scene")
    private let objectID = EntityID(rawValue: "cube")
    private let modifierID = EntityID(rawValue: "gen")
    private let alice = ActorID(rawValue: "alice")
    private let bob = ActorID(rawValue: "bob")
    private let csg: [String: Value] = ["parts": .array([.object(["shape": .string("cube")])])]

    private func operation(
        actor: ActorID,
        sequence: Int64,
        action: OperationAction = .update,
        dependencies: [OperationID] = [],
        fields: [String: Value]
    ) -> EditOperation {
        EditOperation(
            spaceID: spaceID,
            actorID: actor,
            sequence: sequence,
            dependencies: dependencies,
            action: action,
            entity: .modifier,
            targetID: modifierID,
            fields: fields,
            createdAt: nil
        )
    }

    private func requestFields(requester: ActorID? = nil) -> [String: Value] {
        GenerativeModifierFields.request(
            objectID: objectID,
            prompt: "A low-poly fox",
            order: 2,
            requester: requester ?? alice
        ) ?? [:]
    }

    private func completedFields(
        claimant: ActorID? = nil,
        claimID: OperationID = OperationID(rawValue: "alice:2")
    ) -> [String: Value] {
        GenerativeModifierFields.completed(
            request: requestFields(),
            claimant: claimant ?? alice,
            claimID: claimID,
            resultCSG: csg,
            resultSchemaVersion: 1
        ) ?? [:]
    }

    private func errors(_ operation: EditOperation) -> [String] {
        SceneFieldValidator.errors(for: operation)
    }

    @Test("A completed create is accepted and resolves done with its result")
    func completedCreateResolvesDone() throws {
        let create = operation(actor: bob, sequence: 7, action: .create, fields: completedFields())
        #expect(errors(create).isEmpty, "\(errors(create))")
        #expect(CompatibilityPolicy().problems(for: create, expectedSpaceID: spaceID).isEmpty)

        let lifecycle = try #require(GenerativeLifecycle.resolve(
            modifierID: modifierID,
            spaceID: spaceID,
            operations: [create]
        ))
        #expect(lifecycle.status == .done)
        #expect(lifecycle.result == .csg(csg, schemaVersion: 1))
        #expect(lifecycle.claimant == alice)
        #expect(lifecycle.claimID == OperationID(rawValue: "alice:2"))
        #expect(lifecycle.responseOperationID == create.operationID)
        #expect(lifecycle.epochOperationID == create.operationID)
        #expect(lifecycle.request.requester == alice)

        let registers = GenerativeLifecycle.resolve(
            modifierID: modifierID,
            registers: create.fields,
            creatorActorID: bob
        )
        #expect(registers.status == .done)
        #expect(registers.result == .csg(csg, schemaVersion: 1))
    }

    @Test("A completed create accepts absent error and unused result fields")
    func absentFieldsCountAsNull() {
        var fields = completedFields()
        fields.removeValue(forKey: SceneField.error.rawValue)
        fields.removeValue(forKey: SceneField.resultMeshID.rawValue)
        #expect(errors(operation(actor: alice, sequence: 9, action: .create, fields: fields)).isEmpty)
    }

    @Test("Result edits after a completed create overlay its result")
    func resultEditAfterCompletedCreate() throws {
        let create = operation(actor: alice, sequence: 7, action: .create, fields: completedFields())
        let edited: [String: Value] = ["parts": .array([])]
        let edit = operation(
            actor: alice,
            sequence: 8,
            dependencies: [create.operationID],
            fields: GenerativeModifierFields.resultEdit(objectID: objectID, resultCSG: edited) ?? [:]
        )
        let lifecycle = try #require(GenerativeLifecycle.resolve(
            modifierID: modifierID,
            spaceID: spaceID,
            operations: [edit, create]
        ))
        #expect(lifecycle.status == .done)
        #expect(lifecycle.result == .csg(edited, schemaVersion: 1))
        #expect(lifecycle.ignoredOperationIDs.isEmpty)
    }

    @Test("A completed create without a result is rejected")
    func missingResultRejected() {
        var fields = completedFields()
        fields[SceneField.resultCSG.rawValue] = .null
        fields[SceneField.resultSchemaVersion.rawValue] = .null
        let create = operation(actor: alice, sequence: 7, action: .create, fields: fields)
        #expect(!errors(create).isEmpty)
        #expect(GenerativeLifecycle.resolve(modifierID: modifierID, spaceID: spaceID, operations: [create]) == nil)
    }

    @Test("A completed create with a mismatched responseToClaimID is rejected")
    func mismatchedResponseRejected() {
        var fields = completedFields()
        fields[SceneField.responseToClaimID.rawValue] = .string("alice:3")
        #expect(!errors(operation(actor: alice, sequence: 7, action: .create, fields: fields)).isEmpty)
    }

    @Test("A completed create needs an eligible claimant and a requester")
    func claimantMustBeEligible() {
        let foreign = completedFields(claimant: bob, claimID: OperationID(rawValue: "bob:2"))
        #expect(!errors(operation(actor: alice, sequence: 7, action: .create, fields: foreign)).isEmpty)

        var fulfilled = foreign
        fulfilled[SceneField.fulfillment.rawValue] = .string(GenerativeFulfillment.fulfiller.rawValue)
        #expect(errors(operation(actor: alice, sequence: 7, action: .create, fields: fulfilled)).isEmpty)

        var legacy = completedFields()
        legacy.removeValue(forKey: SceneField.requester.rawValue)
        #expect(!errors(operation(actor: alice, sequence: 7, action: .create, fields: legacy)).isEmpty)
    }

    @Test("A create with status done but no claim fields is rejected")
    func doneCreateWithoutClaimRejected() {
        var fields = requestFields()
        fields.merge(GenerativeModifierFields.success(
            objectID: objectID,
            claimID: OperationID(rawValue: "alice:2"),
            resultCSG: csg,
            resultSchemaVersion: 1
        ) ?? [:]) { $1 }
        fields.removeValue(forKey: SceneField.responseToClaimID.rawValue)
        #expect(!errors(operation(actor: alice, sequence: 7, action: .create, fields: fields)).isEmpty)

        var runningCreate = requestFields()
        runningCreate[SceneField.status.rawValue] = .string(GenerativeModifierStatus.running.rawValue)
        #expect(errors(operation(actor: alice, sequence: 7, action: .create, fields: runningCreate))
            .contains("A generative request must begin pending"))

        var failedCreate = completedFields()
        failedCreate[SceneField.status.rawValue] = .string(GenerativeModifierStatus.failed.rawValue)
        failedCreate[SceneField.error.rawValue] = .string("No geometry")
        failedCreate[SceneField.resultCSG.rawValue] = .null
        failedCreate[SceneField.resultSchemaVersion.rawValue] = .null
        #expect(!errors(operation(actor: alice, sequence: 7, action: .create, fields: failedCreate)).isEmpty)
    }

    @Test("Updates writing done still need the claim dependency")
    func responseUpdateStillNeedsDependency() {
        let fields = GenerativeModifierFields.success(
            objectID: objectID,
            claimID: OperationID(rawValue: "alice:2"),
            resultCSG: csg,
            resultSchemaVersion: 1
        ) ?? [:]
        #expect(errors(operation(actor: alice, sequence: 3, fields: fields))
            .contains("A generative response must depend on its claim"))
    }

    @Test("Delete then a newer completed create restores the same modifier with its result")
    func deleteThenCompletedCreateRestores() throws {
        let request = operation(actor: alice, sequence: 1, action: .create, fields: requestFields())
        let claimID = OperationID(actorID: alice, sequence: 2)
        let claim = operation(
            actor: alice,
            sequence: 2,
            dependencies: [request.operationID],
            fields: GenerativeModifierFields.claim(objectID: objectID, actorID: alice, claimID: claimID)
        )
        let success = operation(
            actor: alice,
            sequence: 3,
            dependencies: [claim.operationID],
            fields: GenerativeModifierFields.success(
                objectID: objectID,
                claimID: claimID,
                resultCSG: csg,
                resultSchemaVersion: 1
            ) ?? [:]
        )
        let delete = operation(
            actor: bob,
            sequence: 4,
            action: .delete,
            dependencies: [success.operationID],
            fields: [SceneField.objectID.rawValue: .string(objectID.rawValue)]
        )
        let restore = operation(
            actor: bob,
            sequence: 5,
            action: .create,
            dependencies: [delete.operationID],
            fields: completedFields(claimID: claimID)
        )
        #expect(errors(restore).isEmpty, "\(errors(restore))")

        let reference = EntityReference(kind: .modifier, id: modifierID)
        let deleted = Materializer().materialize(spaceID: spaceID, operations: [request, claim, success, delete])
        #expect(deleted.visibleEntities[reference] == nil)

        for operations in [
            [request, claim, success, delete, restore],
            [restore, delete, success, request, claim]
        ] {
            let state = Materializer().materialize(spaceID: spaceID, operations: operations)
            #expect(state.visibleEntities[reference]?.createdBy == restore.operationID)
            #expect(state.tombstones[reference]?.deletedBy == delete.operationID)
            let lifecycle = try #require(GenerativeLifecycle.resolve(
                modifierID: modifierID,
                operations: operations,
                state: state
            ))
            #expect(lifecycle.status == .done)
            #expect(lifecycle.result == .csg(csg, schemaVersion: 1))
            #expect(lifecycle.claimID == claimID)
        }

        // Stamp (4, alice) is not newer than the tombstone (4, bob).
        let stale = operation(actor: alice, sequence: 4, action: .create, fields: completedFields(claimID: claimID))
        let rejected = Materializer().materialize(spaceID: spaceID, operations: [request, claim, success, delete, stale])
        #expect(rejected.visibleEntities[reference] == nil)
    }
}
