import Foundation
import Testing
@testable import EditSpace

private let generativeSpaceID = SpaceID(rawValue: "scene")
private let generativeObjectID = EntityID(rawValue: "cube")
private let generativeModifierID = EntityID(rawValue: "gen")
private let alice = ActorID(rawValue: "alice")
private let bob = ActorID(rawValue: "bob")

private let protocolRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Protocol")

private func modifierOperation(
    actor: ActorID,
    sequence: Int64,
    action: OperationAction = .update,
    dependencies: [OperationID] = [],
    fields: [String: Value]
) -> EditOperation {
    EditOperation(
        spaceID: generativeSpaceID,
        actorID: actor,
        sequence: sequence,
        dependencies: dependencies,
        action: action,
        entity: .modifier,
        targetID: generativeModifierID,
        fields: fields,
        createdAt: nil
    )
}

private func requestOperation(
    actor: ActorID = alice,
    sequence: Int64 = 1,
    fulfillment: GenerativeFulfillment = .selfFulfilled,
    legacy: Bool = false
) -> EditOperation {
    modifierOperation(
        actor: actor,
        sequence: sequence,
        action: .create,
        fields: GenerativeModifierFields.request(
            objectID: generativeObjectID,
            prompt: "A low-poly fox",
            requester: legacy ? nil : actor,
            fulfillment: fulfillment
        ) ?? [:]
    )
}

private func claimOperation(actor: ActorID, sequence: Int64, epoch: OperationID) -> EditOperation {
    modifierOperation(
        actor: actor,
        sequence: sequence,
        dependencies: [epoch],
        fields: GenerativeModifierFields.claim(
            objectID: generativeObjectID,
            actorID: actor,
            claimID: OperationID(actorID: actor, sequence: sequence)
        )
    )
}

private func lifecycleValue(_ lifecycle: GenerativeLifecycle?) -> Value {
    guard let lifecycle else { return .null }
    func optional(_ value: String?) -> Value { value.map(Value.string) ?? .null }
    let result: Value
    switch lifecycle.result {
    case .csg(let csg, let schemaVersion)?:
        result = .object(["kind": .string("csg"), "csg": .object(csg), "schemaVersion": .number(Double(schemaVersion))])
    case .mesh(let meshID)?:
        result = .object(["kind": .string("mesh"), "meshID": .string(meshID.rawValue)])
    case nil:
        result = .null
    }
    return .object([
        "modifier": .string(lifecycle.modifierID.rawValue),
        "status": .string(lifecycle.status.rawValue),
        "requester": .string(lifecycle.request.requester.rawValue),
        "fulfillment": .string(lifecycle.request.fulfillment.rawValue),
        "epochOperationID": optional(lifecycle.epochOperationID?.rawValue),
        "claimant": optional(lifecycle.claimant?.rawValue),
        "claimID": optional(lifecycle.claimID?.rawValue),
        "responseOperationID": optional(lifecycle.responseOperationID?.rawValue),
        "result": result,
        "error": optional(lifecycle.error),
        "ignoredOperationIDs": .array(lifecycle.ignoredOperationIDs.map { .string($0.rawValue) })
    ])
}

private func jsonData(_ value: Value) throws -> Data {
    try JSONEncoder().encode(value)
}

private func loadJSON(_ relativePath: String) throws -> Value {
    let data = try Data(contentsOf: protocolRoot.appendingPathComponent(relativePath))
    return try JSONDecoder().decode(Value.self, from: data)
}

// MARK: - Conformance vectors

@Test func generativeLifecycleMatchesProtocolConformanceVectors() throws {
    let manifest = try loadJSON("conformance/generative-v1/manifest.json")
    let entries = try #require(manifest.objectValue?["vectors"]?.arrayValue)
    #expect(entries.count == 8)

    for entry in entries {
        let path = try #require(entry.objectValue?["path"]?.stringValue)
        let vector = try loadJSON(path).objectValue ?? [:]
        let id = vector["id"]?.stringValue ?? path
        let input = try #require(vector["input"]?.objectValue)
        let modifierID = EntityID(rawValue: try #require(input["modifier"]?.stringValue))
        let envelope = try OperationCodec.decode(try jsonData(try #require(input["operations"])))

        for operation in envelope.operations {
            let problems = CompatibilityPolicy().problems(for: operation, expectedSpaceID: envelope.spaceID)
            #expect(problems.isEmpty, "\(id): \(operation.operationID) was rejected: \(problems)")
        }

        let lifecycle = GenerativeLifecycle.resolve(
            modifierID: modifierID,
            spaceID: envelope.spaceID,
            operations: envelope.operations
        )
        #expect(lifecycleValue(lifecycle) == vector["expected"], "\(id)")
    }
}

@Test func generativeWireFixturesMatchProtocolAcceptance() throws {
    let cases: [(path: String, valid: Bool)] = [
        ("conformance/fixtures/valid/generative-lifecycle.json", true),
        ("conformance/fixtures/invalid/generative-claim-wrong-actor.json", false),
        ("conformance/fixtures/invalid/generative-success-two-results.json", false)
    ]
    for testCase in cases {
        let envelope = try OperationCodec.decode(try jsonData(try loadJSON(testCase.path)))
        let problems = envelope.operations.flatMap {
            CompatibilityPolicy().problems(for: $0, expectedSpaceID: envelope.spaceID)
        }
        if testCase.valid {
            #expect(problems.isEmpty, "\(testCase.path): \(problems)")
        } else {
            #expect(problems.contains { $0.kind == .invalidOperation }, "\(testCase.path)")
        }
    }
}

// MARK: - Claim policy

@Test func claimPolicyRestrictsSelfRequestsToTheRequester() {
    let selfRequest = GenerativeRequest(requester: alice)
    let fulfillerRequest = GenerativeRequest(requester: alice, fulfillment: .fulfiller)

    #expect(GenerativeClaimPolicy.mayClaim(actor: alice, request: selfRequest, actorAdvertisesFulfiller: false))
    #expect(!GenerativeClaimPolicy.mayClaim(actor: bob, request: selfRequest, actorAdvertisesFulfiller: true))
    #expect(GenerativeClaimPolicy.mayClaim(actor: alice, request: fulfillerRequest, actorAdvertisesFulfiller: false))
    #expect(GenerativeClaimPolicy.mayClaim(actor: bob, request: fulfillerRequest, actorAdvertisesFulfiller: true))
    #expect(!GenerativeClaimPolicy.mayClaim(actor: bob, request: fulfillerRequest, actorAdvertisesFulfiller: false))
}

@Test func fulfillerCapabilityTokenIsRegisteredReverseDNS() {
    #expect(GenerativeClaimPolicy.fulfillerCapability == "com.graphite.generative-fulfiller")
    #expect(GenerativeClaimPolicy.advertisesFulfiller(["tcp", "com.graphite.generative-fulfiller"]))
    #expect(!GenerativeClaimPolicy.advertisesFulfiller(["tcp", "history-ranges"]))
    #expect(GenerativeClaimPolicy.recommendedFulfillerPickupTimeout == 5)
    #expect(GenerativeClaimPolicy.recommendedClaimTimeout == 30)
}

@Test func winningClaimIsLowestEligibleStamp() throws {
    let epoch = OperationID(rawValue: "alice:1")
    let request = GenerativeRequest(requester: alice, fulfillment: .fulfiller)
    let late = try #require(GenerativeClaim(operation: claimOperation(actor: ActorID(rawValue: "fa"), sequence: 3, epoch: epoch)))
    let early = try #require(GenerativeClaim(operation: claimOperation(actor: ActorID(rawValue: "fz"), sequence: 2, epoch: epoch)))
    let tie = try #require(GenerativeClaim(operation: claimOperation(actor: ActorID(rawValue: "fb"), sequence: 3, epoch: epoch)))
    let unrelated = try #require(GenerativeClaim(operation: claimOperation(
        actor: ActorID(rawValue: "f0"),
        sequence: 1,
        epoch: OperationID(rawValue: "alice:0")
    )))

    #expect(GenerativeClaimPolicy.winningClaim(among: [late, tie, early], for: request)?.claimID == early.claimID)
    #expect(GenerativeClaimPolicy.winningClaim(among: [tie, late], for: request)?.claimID == late.claimID)
    #expect(GenerativeClaimPolicy.winningClaim(
        among: [late, unrelated],
        for: request,
        epochOperationID: epoch
    )?.claimID == late.claimID)
    #expect(GenerativeClaimPolicy.winningClaim(
        among: [late, early],
        for: GenerativeRequest(requester: alice)
    ) == nil)
}

@Test func claimRequiresSelfIdentifyingRunningOperation() {
    let epoch = OperationID(rawValue: "alice:1")
    #expect(GenerativeClaim(operation: claimOperation(actor: alice, sequence: 2, epoch: epoch)) != nil)
    let forged = modifierOperation(
        actor: bob,
        sequence: 2,
        dependencies: [epoch],
        fields: GenerativeModifierFields.claim(
            objectID: generativeObjectID,
            actorID: alice,
            claimID: OperationID(rawValue: "bob:2")
        )
    )
    #expect(GenerativeClaim(operation: forged) == nil)
    #expect(GenerativeClaim(operation: requestOperation()) == nil)
}

@Test func staleClaimResetIsRequesterOnlyAfterTimeout() {
    let running = GenerativeLifecycle(
        modifierID: generativeModifierID,
        status: .running,
        request: GenerativeRequest(requester: alice),
        claimant: alice,
        claimID: OperationID(rawValue: "alice:2")
    )
    #expect(GenerativeClaimPolicy.mayResetStaleClaim(actor: alice, lifecycle: running, claimantAbsence: 31))
    #expect(!GenerativeClaimPolicy.mayResetStaleClaim(actor: alice, lifecycle: running, claimantAbsence: 10))
    #expect(!GenerativeClaimPolicy.mayResetStaleClaim(actor: bob, lifecycle: running, claimantAbsence: 120))
    #expect(GenerativeClaimPolicy.mayResetStaleClaim(actor: alice, lifecycle: running, claimantAbsence: 3, claimTimeout: 2))
}

// MARK: - Field helpers

@Test func requestHelperPreservesLegacyCallSitesAndAddsNewFields() throws {
    let legacy = try #require(GenerativeModifierFields.request(objectID: generativeObjectID, prompt: "A gear"))
    #expect(legacy[SceneField.requester.rawValue] == nil)
    #expect(legacy[SceneField.fulfillment.rawValue] == .string("self"))
    #expect(legacy[SceneField.providerPreference.rawValue] == nil)
    #expect(legacy[SceneField.entitlement.rawValue] == nil)

    let full = try #require(GenerativeModifierFields.request(
        objectID: generativeObjectID,
        prompt: "A gear",
        requester: alice,
        fulfillment: .fulfiller,
        providerPreference: ["apple.foundation-models", "graphite.server"],
        entitlement: "opaque"
    ))
    #expect(full[SceneField.requester.rawValue] == .string("alice"))
    #expect(full[SceneField.fulfillment.rawValue] == .string("fulfiller"))
    #expect(full[SceneField.providerPreference.rawValue] == .array([.string("apple.foundation-models"), .string("graphite.server")]))
    #expect(full[SceneField.entitlement.rawValue] == .string("opaque"))
    #expect(SceneFieldValidator.errors(for: modifierOperation(actor: alice, sequence: 1, action: .create, fields: full)).isEmpty)

    #expect(GenerativeModifierFields.request(objectID: generativeObjectID, prompt: "A gear", providerPreference: ["a", "a"]) == nil)
    #expect(GenerativeModifierFields.request(objectID: generativeObjectID, prompt: "A gear", providerPreference: [""]) == nil)

    let request = GenerativeRequest(fields: legacy, creatorActorID: bob)
    #expect(request.requester == bob)
    #expect(request.fulfillment == .selfFulfilled)
    #expect(GenerativeRequest(fields: full, creatorActorID: bob).requester == alice)
}

@Test func resultHelpersProduceValidResponses() throws {
    let claimID = OperationID(rawValue: "alice:2")
    let csg: [String: Value] = ["parts": .array([.object(["shape": .string("cube")])])]
    let csgSuccess = try #require(GenerativeModifierFields.success(
        objectID: generativeObjectID,
        claimID: claimID,
        resultCSG: csg,
        resultSchemaVersion: 1
    ))
    #expect(csgSuccess[SceneField.resultMeshID.rawValue] == .null)
    #expect(GenerativeModifierFields.success(objectID: generativeObjectID, claimID: claimID, resultCSG: csg, resultSchemaVersion: 0) == nil)

    let meshSuccess = GenerativeModifierFields.success(
        objectID: generativeObjectID,
        claimID: claimID,
        resultMeshID: EntityID(rawValue: "gen-mesh")
    )
    #expect(meshSuccess[SceneField.resultCSG.rawValue] == .null)

    let edit = try #require(GenerativeModifierFields.resultEdit(objectID: generativeObjectID, resultCSG: csg, resultSchemaVersion: 2))
    #expect(edit[SceneField.status.rawValue] == nil)

    for fields in [csgSuccess, meshSuccess] {
        let operation = modifierOperation(actor: alice, sequence: 3, dependencies: [claimID], fields: fields)
        #expect(SceneFieldValidator.errors(for: operation).isEmpty)
    }
    #expect(SceneFieldValidator.errors(for: modifierOperation(actor: bob, sequence: 4, fields: edit)).isEmpty)

    var both = csgSuccess
    both[SceneField.resultMeshID.rawValue] = .string("gen-mesh")
    #expect(!SceneFieldValidator.errors(for: modifierOperation(actor: alice, sequence: 3, dependencies: [claimID], fields: both)).isEmpty)
    var missingVersion = csgSuccess
    missingVersion[SceneField.resultSchemaVersion.rawValue] = .null
    #expect(!SceneFieldValidator.errors(for: modifierOperation(actor: alice, sequence: 3, dependencies: [claimID], fields: missingVersion)).isEmpty)
}

@Test func resetAndInputChangeHelpersClearBookkeeping() throws {
    let reset = GenerativeModifierFields.reset(objectID: generativeObjectID, fulfillment: .selfFulfilled)
    for field in [SceneField.claimant, .claimID, .responseToClaimID, .resultCSG, .resultSchemaVersion, .resultMeshID, .error] {
        #expect(reset[field.rawValue] == .null)
    }
    #expect(reset[SceneField.fulfillment.rawValue] == .string("self"))
    #expect(SceneFieldValidator.errors(for: modifierOperation(actor: alice, sequence: 5, fields: reset)).isEmpty)

    let change = try #require(GenerativeModifierFields.inputChange(
        objectID: generativeObjectID,
        requester: bob,
        prompt: "A sitting fox",
        providerPreference: ["graphite.server"]
    ))
    #expect(change[SceneField.status.rawValue] == .string("pending"))
    #expect(change[SceneField.requester.rawValue] == .string("bob"))
    #expect(SceneFieldValidator.errors(for: modifierOperation(actor: bob, sequence: 5, fields: change)).isEmpty)
    #expect(GenerativeModifierFields.inputChange(objectID: generativeObjectID, requester: bob, prompt: "") == nil)

    let unreset = modifierOperation(actor: bob, sequence: 5, fields: [
        SceneField.objectID.rawValue: .string(generativeObjectID.rawValue),
        SceneField.providerPreference.rawValue: .array([.string("graphite.server")])
    ])
    #expect(SceneFieldValidator.errors(for: unreset).contains("Generative input changes must reset status to pending"))
}

@Test func claimWithResultIsRejected() {
    var fields = GenerativeModifierFields.claim(
        objectID: generativeObjectID,
        actorID: alice,
        claimID: OperationID(rawValue: "alice:2")
    )
    fields[SceneField.resultCSG.rawValue] = .object([:])
    let operation = modifierOperation(actor: alice, sequence: 2, fields: fields)
    #expect(SceneFieldValidator.errors(for: operation).contains("A generative claim must clear response fields"))
}

// MARK: - Resolution

@Test func failedRequestIsTerminalUntilReset() throws {
    let request = requestOperation()
    let claim = claimOperation(actor: alice, sequence: 2, epoch: request.operationID)
    let failure = modifierOperation(
        actor: alice,
        sequence: 3,
        dependencies: [claim.operationID],
        fields: GenerativeModifierFields.failure(objectID: generativeObjectID, claimID: claim.operationID, error: "No geometry") ?? [:]
    )
    let lateClaim = claimOperation(actor: alice, sequence: 4, epoch: request.operationID)
    let failed = try #require(GenerativeLifecycle.resolve(
        modifierID: generativeModifierID,
        spaceID: generativeSpaceID,
        operations: [request, claim, failure, lateClaim]
    ))
    #expect(failed.status == .failed)
    #expect(failed.error == "No geometry")
    #expect(failed.ignoredOperationIDs == [lateClaim.operationID])

    let reset = modifierOperation(
        actor: alice,
        sequence: 5,
        dependencies: [lateClaim.operationID],
        fields: GenerativeModifierFields.reset(objectID: generativeObjectID)
    )
    let retry = claimOperation(actor: alice, sequence: 6, epoch: reset.operationID)
    let retried = try #require(GenerativeLifecycle.resolve(
        modifierID: generativeModifierID,
        spaceID: generativeSpaceID,
        operations: [request, claim, failure, lateClaim, reset, retry]
    ))
    #expect(retried.status == .running)
    #expect(retried.epochOperationID == reset.operationID)
    #expect(retried.claimID == retry.operationID)
    #expect(retried.error == nil)
}

@Test func claimWithoutEpochDependencyIsIgnored() throws {
    let request = requestOperation()
    let reset = modifierOperation(
        actor: alice,
        sequence: 2,
        dependencies: [request.operationID],
        fields: GenerativeModifierFields.reset(objectID: generativeObjectID)
    )
    let staleEpochClaim = claimOperation(actor: alice, sequence: 3, epoch: request.operationID)
    let lifecycle = try #require(GenerativeLifecycle.resolve(
        modifierID: generativeModifierID,
        spaceID: generativeSpaceID,
        operations: [request, reset, staleEpochClaim]
    ))
    #expect(lifecycle.status == .pending)
    #expect(lifecycle.ignoredOperationIDs == [staleEpochClaim.operationID])
}

@Test func nonGenerativeOrDeletedModifiersDoNotResolve() {
    let request = requestOperation()
    let delete = modifierOperation(
        actor: alice,
        sequence: 2,
        action: .delete,
        dependencies: [request.operationID],
        fields: [SceneField.objectID.rawValue: .string(generativeObjectID.rawValue)]
    )
    #expect(GenerativeLifecycle.resolve(
        modifierID: generativeModifierID,
        spaceID: generativeSpaceID,
        operations: [request, delete]
    ) == nil)
    #expect(GenerativeLifecycle.resolve(
        modifierID: EntityID(rawValue: "missing"),
        spaceID: generativeSpaceID,
        operations: [request]
    ) == nil)
}

@Test func registerEvaluationAppliesStaticClaimRules() {
    var fields = GenerativeModifierFields.request(objectID: generativeObjectID, prompt: "A fox", requester: alice) ?? [:]
    fields.merge(GenerativeModifierFields.claim(
        objectID: generativeObjectID,
        actorID: bob,
        claimID: OperationID(rawValue: "bob:2")
    )) { $1 }
    let foreign = GenerativeLifecycle.resolve(modifierID: generativeModifierID, registers: fields, creatorActorID: alice)
    #expect(foreign.status == .pending)
    #expect(foreign.epochOperationID == nil)

    fields[SceneField.fulfillment.rawValue] = .string("fulfiller")
    #expect(GenerativeLifecycle.resolve(modifierID: generativeModifierID, registers: fields, creatorActorID: alice).status == .running)

    fields.merge(GenerativeModifierFields.success(
        objectID: generativeObjectID,
        claimID: OperationID(rawValue: "someone-else:9"),
        resultMeshID: EntityID(rawValue: "gen-mesh")
    )) { $1 }
    #expect(GenerativeLifecycle.resolve(modifierID: generativeModifierID, registers: fields, creatorActorID: alice).status == .running)

    fields[SceneField.responseToClaimID.rawValue] = .string("bob:2")
    let done = GenerativeLifecycle.resolve(modifierID: generativeModifierID, registers: fields, creatorActorID: alice)
    #expect(done.status == .done)
    #expect(done.result == .mesh(EntityID(rawValue: "gen-mesh")))
}

@Test func duplicatedDoneModifierUsesRegisterEvaluation() throws {
    let request = requestOperation()
    let claim = claimOperation(actor: alice, sequence: 2, epoch: request.operationID)
    let csg: [String: Value] = ["parts": .array([])]
    let success = modifierOperation(
        actor: alice,
        sequence: 3,
        dependencies: [claim.operationID],
        fields: GenerativeModifierFields.success(
            objectID: generativeObjectID,
            claimID: claim.operationID,
            resultCSG: csg,
            resultSchemaVersion: 1
        ) ?? [:]
    )
    let copyID = EntityID(rawValue: "gen-copy")
    let duplicate = EditOperation(
        spaceID: generativeSpaceID,
        actorID: bob,
        sequence: 4,
        dependencies: [success.operationID],
        action: .duplicate,
        entity: .modifier,
        targetID: copyID,
        sourceID: generativeModifierID,
        fields: [SceneField.objectID.rawValue: .string("cube-copy")],
        createdAt: nil
    )
    let copy = try #require(GenerativeLifecycle.resolve(
        modifierID: copyID,
        spaceID: generativeSpaceID,
        operations: [request, claim, success, duplicate]
    ))
    #expect(copy.status == .done)
    #expect(copy.request.requester == alice)
    #expect(copy.result == .csg(csg, schemaVersion: 1))
    #expect(copy.epochOperationID == nil)
}
