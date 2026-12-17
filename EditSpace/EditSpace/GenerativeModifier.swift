import Foundation

/// Standard lifecycle states for a `generative` modifier.
public enum GenerativeModifierStatus: String, Codable, CaseIterable, Sendable {
    case pending
    case running
    case done
    case failed
}

/// Which actors may claim a generative request (EditSpace specification section 3.6).
public enum GenerativeFulfillment: String, Codable, CaseIterable, Sendable {
    /// Wire value `self`: only the requester may claim the request. This is the default when absent.
    case selfFulfilled = "self"
    /// Wire value `fulfiller`: the requester or an actor advertising the fulfiller capability may claim.
    case fulfiller
}

/// Optional requested local-space bounds for generated geometry, in meters.
public struct GenerativeBounds: Equatable, Sendable {
    public let minimum: [Double]
    public let maximum: [Double]

    public init?(minimum: [Double], maximum: [Double]) {
        guard minimum.count == 3,
              maximum.count == 3,
              minimum.allSatisfy(\.isFinite),
              maximum.allSatisfy(\.isFinite),
              zip(minimum, maximum).allSatisfy({ $0 <= $1 }) else {
            return nil
        }
        self.minimum = minimum
        self.maximum = maximum
    }

    public var value: Value {
        .object([
            "min": .vector(minimum),
            "max": .vector(maximum)
        ])
    }
}

/// The result recorded by an accepted success response.
public enum GenerativeResult: Equatable, Sendable {
    /// Structured CSG owned by the application schema identified by `schemaVersion`. A semantic input.
    case csg([String: Value], schemaVersion: Int)
    /// An authoritative mesh entity published by a mesh-only provider.
    case mesh(EntityID)
}

/// Creates standardized field patches for the generative modifier lifecycle.
public enum GenerativeModifierFields {
    /// Fields that, when changed, must reset the lifecycle.
    public static let inputFields: [SceneField] = [
        .prompt, .units, .bounds, .requester, .fulfillment, .providerPreference
    ]

    /// Fields for a new `modifier` create. Returns nil for an empty prompt.
    ///
    /// New producers should pass their own actor as `requester`. When it is nil the field is
    /// omitted and receivers treat the creating actor as the requester (legacy behavior).
    public static func request(
        objectID: EntityID,
        prompt: String,
        bounds: GenerativeBounds? = nil,
        enabled: Bool = true,
        order: Int64 = 0,
        requester: ActorID? = nil,
        fulfillment: GenerativeFulfillment = .selfFulfilled,
        providerPreference: [String]? = nil,
        entitlement: String? = nil
    ) -> [String: Value]? {
        guard !prompt.isEmpty, order >= 0 else { return nil }
        if let providerPreference, !isValidProviderPreference(providerPreference) { return nil }
        var fields: [String: Value] = [
            SceneField.objectID.rawValue: .string(objectID.rawValue),
            SceneField.modifierType.rawValue: .string(ModifierType.generative.rawValue),
            SceneField.enabled.rawValue: .bool(enabled),
            SceneField.order.rawValue: .number(Double(order)),
            SceneField.prompt.rawValue: .string(prompt),
            SceneField.units.rawValue: .string("meters"),
            SceneField.status.rawValue: .string(GenerativeModifierStatus.pending.rawValue),
            SceneField.fulfillment.rawValue: .string(fulfillment.rawValue)
        ]
        if let bounds {
            fields[SceneField.bounds.rawValue] = bounds.value
        }
        if let requester {
            fields[SceneField.requester.rawValue] = .string(requester.rawValue)
        }
        if let providerPreference {
            fields[SceneField.providerPreference.rawValue] = .array(providerPreference.map(Value.string))
        }
        if let entitlement {
            fields[SceneField.entitlement.rawValue] = .string(entitlement)
        }
        return fields
    }

    /// A complete claim patch. `claimID` must be the ID of the operation carrying this patch, and
    /// that operation must list the current epoch's opening operation in its dependencies.
    public static func claim(
        objectID: EntityID,
        actorID: ActorID,
        claimID: OperationID
    ) -> [String: Value] {
        [
            SceneField.objectID.rawValue: .string(objectID.rawValue),
            SceneField.status.rawValue: .string(GenerativeModifierStatus.running.rawValue),
            SceneField.claimant.rawValue: .string(actorID.rawValue),
            SceneField.claimID.rawValue: .string(claimID.rawValue),
            SceneField.responseToClaimID.rawValue: .null,
            SceneField.resultCSG.rawValue: .null,
            SceneField.resultSchemaVersion.rawValue: .null,
            SceneField.resultMeshID.rawValue: .null,
            SceneField.error.rawValue: .null
        ]
    }

    /// A successful mesh-only response. The carrying operation must depend on the claim and
    /// should depend on the operation that created the result mesh.
    public static func success(
        objectID: EntityID,
        claimID: OperationID,
        resultMeshID: EntityID
    ) -> [String: Value] {
        [
            SceneField.objectID.rawValue: .string(objectID.rawValue),
            SceneField.status.rawValue: .string(GenerativeModifierStatus.done.rawValue),
            SceneField.responseToClaimID.rawValue: .string(claimID.rawValue),
            SceneField.resultCSG.rawValue: .null,
            SceneField.resultSchemaVersion.rawValue: .null,
            SceneField.resultMeshID.rawValue: .string(resultMeshID.rawValue),
            SceneField.error.rawValue: .null
        ]
    }

    /// A successful CSG response. The carrying operation must depend on the claim.
    /// Returns nil when `resultSchemaVersion` is not positive.
    public static func success(
        objectID: EntityID,
        claimID: OperationID,
        resultCSG: [String: Value],
        resultSchemaVersion: Int
    ) -> [String: Value]? {
        guard resultSchemaVersion >= 1 else { return nil }
        return [
            SceneField.objectID.rawValue: .string(objectID.rawValue),
            SceneField.status.rawValue: .string(GenerativeModifierStatus.done.rawValue),
            SceneField.responseToClaimID.rawValue: .string(claimID.rawValue),
            SceneField.resultCSG.rawValue: .object(resultCSG),
            SceneField.resultSchemaVersion.rawValue: .number(Double(resultSchemaVersion)),
            SceneField.resultMeshID.rawValue: .null,
            SceneField.error.rawValue: .null
        ]
    }

    /// Edits the CSG result of a `done` request without restarting the lifecycle. The carrying
    /// operation must depend on the accepted response or an earlier accepted result edit.
    /// Returns nil when `resultSchemaVersion` is supplied and not positive.
    public static func resultEdit(
        objectID: EntityID,
        resultCSG: [String: Value],
        resultSchemaVersion: Int? = nil
    ) -> [String: Value]? {
        var fields: [String: Value] = [
            SceneField.objectID.rawValue: .string(objectID.rawValue),
            SceneField.resultCSG.rawValue: .object(resultCSG)
        ]
        if let resultSchemaVersion {
            guard resultSchemaVersion >= 1 else { return nil }
            fields[SceneField.resultSchemaVersion.rawValue] = .number(Double(resultSchemaVersion))
        }
        return fields
    }

    /// Fields for a `create` that reinstates an already-completed request, for example when
    /// undoing the deletion of a generated object. `request` is the request field set (see
    /// ``request(objectID:prompt:bounds:enabled:order:requester:fulfillment:providerPreference:entitlement:)``)
    /// and must name a requester. The carrying operation needs no claim dependency.
    /// Returns nil when `resultSchemaVersion` is not positive or the request has no requester.
    public static func completed(
        request: [String: Value],
        claimant: ActorID,
        claimID: OperationID,
        resultCSG: [String: Value],
        resultSchemaVersion: Int
    ) -> [String: Value]? {
        guard request[SceneField.requester.rawValue]?.stringValue?.isEmpty == false,
              let objectID = request[SceneField.objectID.rawValue]?.stringValue,
              let response = success(
                objectID: EntityID(rawValue: objectID),
                claimID: claimID,
                resultCSG: resultCSG,
                resultSchemaVersion: resultSchemaVersion
              ) else { return nil }
        var fields = request
        fields.merge(response) { _, completed in completed }
        fields[SceneField.claimant.rawValue] = .string(claimant.rawValue)
        fields[SceneField.claimID.rawValue] = .string(claimID.rawValue)
        return fields
    }

    /// A failed terminal response. Returns nil for an empty diagnostic message.
    public static func failure(
        objectID: EntityID,
        claimID: OperationID,
        error: String
    ) -> [String: Value]? {
        guard !error.isEmpty else { return nil }
        return [
            SceneField.objectID.rawValue: .string(objectID.rawValue),
            SceneField.status.rawValue: .string(GenerativeModifierStatus.failed.rawValue),
            SceneField.responseToClaimID.rawValue: .string(claimID.rawValue),
            SceneField.resultCSG.rawValue: .null,
            SceneField.resultSchemaVersion.rawValue: .null,
            SceneField.resultMeshID.rawValue: .null,
            SceneField.error.rawValue: .string(error)
        ]
    }

    /// Clears claim and response bookkeeping and opens a new lifecycle epoch.
    ///
    /// Pass `requester` and/or `fulfillment` to change them in the same reset, for example
    /// to fall back from `fulfiller` to `self` after the fulfiller pickup timeout.
    public static func reset(
        objectID: EntityID,
        requester: ActorID? = nil,
        fulfillment: GenerativeFulfillment? = nil
    ) -> [String: Value] {
        var fields: [String: Value] = [
            SceneField.objectID.rawValue: .string(objectID.rawValue),
            SceneField.status.rawValue: .string(GenerativeModifierStatus.pending.rawValue),
            SceneField.claimant.rawValue: .null,
            SceneField.claimID.rawValue: .null,
            SceneField.responseToClaimID.rawValue: .null,
            SceneField.resultCSG.rawValue: .null,
            SceneField.resultSchemaVersion.rawValue: .null,
            SceneField.resultMeshID.rawValue: .null,
            SceneField.error.rawValue: .null
        ]
        if let requester {
            fields[SceneField.requester.rawValue] = .string(requester.rawValue)
        }
        if let fulfillment {
            fields[SceneField.fulfillment.rawValue] = .string(fulfillment.rawValue)
        }
        return fields
    }

    /// A reset that changes request inputs. Nil arguments leave the input unchanged.
    /// The editing actor becomes the requester. Returns nil for an empty prompt or invalid preference.
    public static func inputChange(
        objectID: EntityID,
        requester: ActorID,
        prompt: String? = nil,
        bounds: GenerativeBounds? = nil,
        providerPreference: [String]? = nil,
        fulfillment: GenerativeFulfillment? = nil
    ) -> [String: Value]? {
        if prompt?.isEmpty == true { return nil }
        if let providerPreference, !isValidProviderPreference(providerPreference) { return nil }
        var fields = reset(objectID: objectID, requester: requester, fulfillment: fulfillment)
        if let prompt { fields[SceneField.prompt.rawValue] = .string(prompt) }
        if let bounds { fields[SceneField.bounds.rawValue] = bounds.value }
        if let providerPreference {
            fields[SceneField.providerPreference.rawValue] = .array(providerPreference.map(Value.string))
        }
        return fields
    }

    static func isValidProviderPreference(_ preference: [String]) -> Bool {
        !preference.contains(where: \.isEmpty) && Set(preference).count == preference.count
    }
}

/// The request inputs that govern who may claim, with protocol defaults applied.
public struct GenerativeRequest: Equatable, Sendable {
    public let requester: ActorID
    public let fulfillment: GenerativeFulfillment
    public let providerPreference: [String]
    /// Opaque; EditSpace never interprets it.
    public let entitlement: String?

    public init(
        requester: ActorID,
        fulfillment: GenerativeFulfillment = .selfFulfilled,
        providerPreference: [String] = [],
        entitlement: String? = nil
    ) {
        self.requester = requester
        self.fulfillment = fulfillment
        self.providerPreference = providerPreference
        self.entitlement = entitlement
    }

    /// Reads a request from materialized modifier fields. An absent `requester` defaults to
    /// `creatorActorID` (the actor that created the modifier's current incarnation) and an
    /// absent `fulfillment` defaults to `self`.
    public init(fields: [String: Value], creatorActorID: ActorID) {
        requester = fields[SceneField.requester.rawValue]?.stringValue.map(ActorID.init(rawValue:)) ?? creatorActorID
        fulfillment = fields[SceneField.fulfillment.rawValue]?.stringValue
            .flatMap(GenerativeFulfillment.init(rawValue:)) ?? .selfFulfilled
        providerPreference = fields[SceneField.providerPreference.rawValue]?.arrayValue?
            .compactMap(\.stringValue) ?? []
        entitlement = fields[SceneField.entitlement.rawValue]?.stringValue
    }
}

/// A well-formed claim operation on a generative modifier.
public struct GenerativeClaim: Equatable, Sendable {
    public let claimant: ActorID
    public let claimID: OperationID
    public let stamp: OperationStamp
    public let dependencies: [OperationID]

    public init(claimant: ActorID, claimID: OperationID, stamp: OperationStamp, dependencies: [OperationID]) {
        self.claimant = claimant
        self.claimID = claimID
        self.stamp = stamp
        self.dependencies = dependencies
    }

    /// Returns nil unless the operation writes `status = running` and identifies its own actor and ID.
    public init?(operation: EditOperation) {
        let fields = operation.fields
        guard fields[SceneField.status.rawValue]?.stringValue == GenerativeModifierStatus.running.rawValue,
              fields[SceneField.claimant.rawValue]?.stringValue == operation.actorID.rawValue,
              fields[SceneField.claimID.rawValue]?.stringValue == operation.operationID.rawValue else {
            return nil
        }
        self.init(
            claimant: operation.actorID,
            claimID: operation.operationID,
            stamp: operation.stamp,
            dependencies: operation.dependencies
        )
    }
}

/// Claim eligibility and competing-claim resolution (EditSpace specification section 3.6).
public enum GenerativeClaimPolicy {
    /// Network capability advertised by endpoints whose actors fulfil other actors' `fulfiller` requests.
    public static let fulfillerCapability = "com.graphite.generative-fulfiller"
    /// Recommended time a requester waits for a fulfiller claim before resetting to `self`.
    public static let recommendedFulfillerPickupTimeout: TimeInterval = 5
    /// Recommended time a claimant may be absent before the requester may reset a running request.
    public static let recommendedClaimTimeout: TimeInterval = 30

    /// Whether an endpoint's advertised capabilities include ``fulfillerCapability``.
    public static func advertisesFulfiller<S: Sequence>(_ capabilities: S) -> Bool where S.Element == String {
        capabilities.contains(fulfillerCapability)
    }

    /// Whether `actor` may publish a claim. Producers call this before claiming; requesters call
    /// it to check capability admission of a winning claimant.
    public static func mayClaim(
        actor: ActorID,
        request: GenerativeRequest,
        actorAdvertisesFulfiller: Bool
    ) -> Bool {
        if actor == request.requester { return true }
        return request.fulfillment == .fulfiller && actorAdvertisesFulfiller
    }

    /// Materialization-level eligibility. Capabilities are session state and are not checked here,
    /// so every receiver reaches the same result. When `epochOperationID` is supplied the claim
    /// must list it in its dependencies.
    public static func isEligible(
        _ claim: GenerativeClaim,
        for request: GenerativeRequest,
        epochOperationID: OperationID? = nil
    ) -> Bool {
        if let epochOperationID, !claim.dependencies.contains(epochOperationID) { return false }
        return claim.claimant == request.requester || request.fulfillment == .fulfiller
    }

    /// The eligible claim with the least operation stamp, that is, the lowest `(seq, actor, op)`.
    public static func winningClaim(
        among claims: [GenerativeClaim],
        for request: GenerativeRequest,
        epochOperationID: OperationID? = nil
    ) -> GenerativeClaim? {
        claims
            .filter { isEligible($0, for: request, epochOperationID: epochOperationID) }
            .min { $0.stamp < $1.stamp }
    }

    /// Whether `actor` may reset a running request because its claimant has been absent
    /// (no unexpired presence record) for at least `claimantAbsence`.
    public static func mayResetStaleClaim(
        actor: ActorID,
        lifecycle: GenerativeLifecycle,
        claimantAbsence: TimeInterval,
        claimTimeout: TimeInterval = recommendedClaimTimeout
    ) -> Bool {
        actor == lifecycle.request.requester
            && lifecycle.status == .running
            && claimantAbsence > claimTimeout
    }
}

/// A generative modifier's lifecycle resolved from its operations or registers.
public struct GenerativeLifecycle: Equatable, Sendable {
    public let modifierID: EntityID
    public let status: GenerativeModifierStatus
    public let request: GenerativeRequest
    /// The current epoch's opening operation; nil when resolved from registers.
    public let epochOperationID: OperationID?
    public let claimant: ActorID?
    public let claimID: OperationID?
    /// The accepted response; nil when unresolved or resolved from registers.
    public let responseOperationID: OperationID?
    public let result: GenerativeResult?
    public let error: String?
    /// Claims, responses, and result edits of the current epoch that did not take effect, in replay order.
    public let ignoredOperationIDs: [OperationID]

    public init(
        modifierID: EntityID,
        status: GenerativeModifierStatus,
        request: GenerativeRequest,
        epochOperationID: OperationID? = nil,
        claimant: ActorID? = nil,
        claimID: OperationID? = nil,
        responseOperationID: OperationID? = nil,
        result: GenerativeResult? = nil,
        error: String? = nil,
        ignoredOperationIDs: [OperationID] = []
    ) {
        self.modifierID = modifierID
        self.status = status
        self.request = request
        self.epochOperationID = epochOperationID
        self.claimant = claimant
        self.claimID = claimID
        self.responseOperationID = responseOperationID
        self.result = result
        self.error = error
        self.ignoredOperationIDs = ignoredOperationIDs
    }

    /// Materializes `operations` and resolves the modifier. Returns nil unless it is a live
    /// `generative` modifier.
    public static func resolve(
        modifierID: EntityID,
        spaceID: SpaceID,
        operations: [EditOperation],
        materializer: Materializer = Materializer()
    ) -> GenerativeLifecycle? {
        let state = materializer.materialize(spaceID: spaceID, operations: operations)
        return resolve(modifierID: modifierID, operations: operations, state: state)
    }

    /// Resolves the modifier from accepted `operations` and the `state` materialized from them.
    /// Falls back to register evaluation when the current incarnation has no epoch-opening
    /// operation in `operations` (for example after a `duplicate` or a snapshot load).
    public static func resolve(
        modifierID: EntityID,
        operations: [EditOperation],
        state: SpaceState
    ) -> GenerativeLifecycle? {
        let reference = EntityReference(kind: .modifier, id: modifierID)
        guard let entity = state.visibleEntities[reference],
              entity.fields[SceneField.modifierType.rawValue]?.stringValue == ModifierType.generative.rawValue else {
            return nil
        }
        let fields = entity.fields
        let request = GenerativeRequest(fields: fields, creatorActorID: entity.creationStamp.actorID)

        let ordered = Materializer.orderedOperations(operations)
        guard let creatorIndex = ordered.firstIndex(where: { $0.operationID == entity.createdBy }) else {
            return resolve(modifierID: modifierID, registers: fields, creatorActorID: entity.creationStamp.actorID)
        }
        let history = ordered[creatorIndex...].filter {
            $0.targetReference == reference && state.appliedOperationIDs.contains($0.operationID)
        }
        guard let epochIndex = history.lastIndex(where: { writesStatus($0, .pending) }) else {
            if let creator = history.first, creator.action == .create,
               let completed = resolveCompletedCreate(creator, modifierID: modifierID, members: Array(history.dropFirst()), request: request) {
                return completed
            }
            return resolve(modifierID: modifierID, registers: fields, creatorActorID: entity.creationStamp.actorID)
        }
        let epoch = history[epochIndex]
        let members = Array(history[(epochIndex + 1)...])

        let claims = members.compactMap(GenerativeClaim.init(operation:))
        let winner = GenerativeClaimPolicy.winningClaim(
            among: claims,
            for: request,
            epochOperationID: epoch.operationID
        )
        let response = winner.flatMap { winner in
            members.filter { operation in
                isResponse(operation)
                    && operation.fields[SceneField.responseToClaimID.rawValue]?.stringValue == winner.claimID.rawValue
                    && operation.actorID == winner.claimant
                    && operation.dependencies.contains(winner.claimID)
                    && responseResult(operation.fields) != nil
            }.min { $0.stamp < $1.stamp }
        }

        var accepted = Set<OperationID>()
        var status = GenerativeModifierStatus.pending
        var result: GenerativeResult?
        var error: String?
        if let winner {
            accepted.insert(winner.claimID)
            status = .running
        }
        if let response, let outcome = responseResult(response.fields) {
            accepted.insert(response.operationID)
            status = outcome.status
            result = outcome.result
            error = outcome.error
            if let responseIndex = members.firstIndex(of: response) {
                result = applyResultEdits(
                    to: result,
                    response: response,
                    following: members[(responseIndex + 1)...],
                    accepted: &accepted
                )
            }
        }

        let ignored = members.filter { operation in
            (writesStatus(operation, .running) || isResponse(operation) || isResultEdit(operation))
                && !accepted.contains(operation.operationID)
        }.map(\.operationID)

        return GenerativeLifecycle(
            modifierID: modifierID,
            status: status,
            request: request,
            epochOperationID: epoch.operationID,
            claimant: winner?.claimant,
            claimID: winner?.claimID,
            responseOperationID: response?.operationID,
            result: result,
            error: error,
            ignoredOperationIDs: ignored
        )
    }

    /// A completed create is both the epoch and the accepted response of its incarnation.
    /// Returns nil when `creator` is not a well-formed completed create.
    private static func resolveCompletedCreate(
        _ creator: EditOperation,
        modifierID: EntityID,
        members: [EditOperation],
        request: GenerativeRequest
    ) -> GenerativeLifecycle? {
        let fields = creator.fields
        guard writesStatus(creator, .done),
              let claimant = fields[SceneField.claimant.rawValue]?.stringValue.map(ActorID.init(rawValue:)),
              let claimID = fields[SceneField.claimID.rawValue]?.stringValue.map(OperationID.init(rawValue:)),
              fields[SceneField.responseToClaimID.rawValue]?.stringValue == claimID.rawValue,
              claimant == request.requester || request.fulfillment == .fulfiller,
              let outcome = responseResult(fields), outcome.status == .done else {
            return nil
        }
        var accepted: Set<OperationID> = [creator.operationID]
        let result = applyResultEdits(to: outcome.result, response: creator, following: members[...], accepted: &accepted)
        let ignored = members.filter { operation in
            (writesStatus(operation, .running) || isResponse(operation) || isResultEdit(operation))
                && !accepted.contains(operation.operationID)
        }.map(\.operationID)
        return GenerativeLifecycle(
            modifierID: modifierID,
            status: .done,
            request: request,
            epochOperationID: creator.operationID,
            claimant: claimant,
            claimID: claimID,
            responseOperationID: creator.operationID,
            result: result,
            error: nil,
            ignoredOperationIDs: ignored
        )
    }

    /// Overlays accepted result edits, in replay order, on a CSG result. An edit is accepted
    /// when it depends on `response` or an earlier accepted edit.
    private static func applyResultEdits(
        to result: GenerativeResult?,
        response: EditOperation,
        following members: ArraySlice<EditOperation>,
        accepted: inout Set<OperationID>
    ) -> GenerativeResult? {
        guard case .csg(var csg, var schemaVersion)? = result else { return result }
        var acceptedEdits: Set<OperationID> = [response.operationID]
        for operation in members where isResultEdit(operation) {
            guard operation.dependencies.contains(where: acceptedEdits.contains) else { continue }
            let editFields = operation.fields
            if let mesh = editFields[SceneField.resultMeshID.rawValue], mesh != .null { continue }
            var editedCSG = csg
            var editedVersion = schemaVersion
            if let value = editFields[SceneField.resultCSG.rawValue] {
                guard let object = value.objectValue else { continue }
                editedCSG = object
            }
            if let value = editFields[SceneField.resultSchemaVersion.rawValue] {
                guard let version = positiveInteger(value) else { continue }
                editedVersion = version
            }
            csg = editedCSG
            schemaVersion = editedVersion
            acceptedEdits.insert(operation.operationID)
            accepted.insert(operation.operationID)
        }
        return .csg(csg, schemaVersion: schemaVersion)
    }

    /// Register evaluation: resolves a lifecycle from materialized fields alone. It cannot apply
    /// the winning-claim rule, so use it only when the current epoch's operations are unavailable.
    public static func resolve(
        modifierID: EntityID,
        registers fields: [String: Value],
        creatorActorID: ActorID
    ) -> GenerativeLifecycle {
        let request = GenerativeRequest(fields: fields, creatorActorID: creatorActorID)
        let pending = GenerativeLifecycle(modifierID: modifierID, status: .pending, request: request)
        guard let status = fields[SceneField.status.rawValue]?.stringValue.flatMap(GenerativeModifierStatus.init(rawValue:)),
              status != .pending,
              let claimant = fields[SceneField.claimant.rawValue]?.stringValue.map(ActorID.init(rawValue:)),
              let claimID = fields[SceneField.claimID.rawValue]?.stringValue.map(OperationID.init(rawValue:)),
              claimant == request.requester || request.fulfillment == .fulfiller else {
            return pending
        }
        let running = GenerativeLifecycle(
            modifierID: modifierID,
            status: .running,
            request: request,
            claimant: claimant,
            claimID: claimID
        )
        guard status != .running,
              fields[SceneField.responseToClaimID.rawValue]?.stringValue == claimID.rawValue,
              let outcome = responseResult(fields),
              outcome.status == status else {
            return running
        }
        return GenerativeLifecycle(
            modifierID: modifierID,
            status: status,
            request: request,
            claimant: claimant,
            claimID: claimID,
            result: outcome.result,
            error: outcome.error
        )
    }

    private static func writesStatus(_ operation: EditOperation, _ status: GenerativeModifierStatus) -> Bool {
        operation.fields[SceneField.status.rawValue]?.stringValue == status.rawValue
    }

    private static func isResponse(_ operation: EditOperation) -> Bool {
        writesStatus(operation, .done) || writesStatus(operation, .failed)
    }

    private static func isResultEdit(_ operation: EditOperation) -> Bool {
        operation.fields[SceneField.status.rawValue] == nil
            && (operation.fields[SceneField.resultCSG.rawValue] != nil
                || operation.fields[SceneField.resultSchemaVersion.rawValue] != nil)
    }

    private static func positiveInteger(_ value: Value) -> Int? {
        guard let number = value.numberValue,
              number.isFinite, number >= 1, number <= 9_007_199_254_740_991,
              number.rounded() == number else { return nil }
        return Int(number)
    }

    /// Interprets response fields (or registers). Returns nil for a malformed response.
    private static func responseResult(
        _ fields: [String: Value]
    ) -> (status: GenerativeModifierStatus, result: GenerativeResult?, error: String?)? {
        func isAbsentOrNull(_ field: SceneField) -> Bool {
            fields[field.rawValue] == nil || fields[field.rawValue] == .null
        }
        switch fields[SceneField.status.rawValue]?.stringValue.flatMap(GenerativeModifierStatus.init(rawValue:)) {
        case .done?:
            guard isAbsentOrNull(.error) else { return nil }
            let csg = fields[SceneField.resultCSG.rawValue]?.objectValue
            let version = fields[SceneField.resultSchemaVersion.rawValue].flatMap(positiveInteger)
            let meshID = fields[SceneField.resultMeshID.rawValue]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            if let csg, let version, isAbsentOrNull(.resultMeshID) {
                return (.done, .csg(csg, schemaVersion: version), nil)
            }
            if let meshID, isAbsentOrNull(.resultCSG) {
                return (.done, .mesh(EntityID(rawValue: meshID)), nil)
            }
            return nil
        case .failed?:
            guard let error = fields[SceneField.error.rawValue]?.stringValue, !error.isEmpty,
                  isAbsentOrNull(.resultMeshID), isAbsentOrNull(.resultCSG) else { return nil }
            return (.failed, nil, error)
        default:
            return nil
        }
    }
}
