import Foundation

public enum CompatibilityProblemKind: String, Codable, Sendable {
    case unsupportedSchema
    case unsupportedAction
    case unsupportedEntity
    case unsupportedFeature
    case spaceMismatch
    case invalidOperation
    case operationIDCollision
}

/// A structured reason an operation could not be interpreted safely.
public struct CompatibilityProblem: Error, Codable, Equatable, Sendable, CustomStringConvertible {
    public let kind: CompatibilityProblemKind
    public let operationID: OperationID?
    public let requiredSchema: Int?
    public let requiredFeatures: [Feature]
    public let producer: Producer?
    public let message: String

    public init(
        kind: CompatibilityProblemKind,
        operationID: OperationID? = nil,
        requiredSchema: Int? = nil,
        requiredFeatures: [Feature] = [],
        producer: Producer? = nil,
        message: String
    ) {
        self.kind = kind
        self.operationID = operationID
        self.requiredSchema = requiredSchema
        self.requiredFeatures = requiredFeatures
        self.producer = producer
        self.message = message
    }

    public var description: String { "\(kind.rawValue): \(message)" }
}

/// Declares exactly which extensible protocol tokens an endpoint can materialize.
public struct CompatibilityPolicy: Sendable {
    public let supportedSchemaVersion: Int
    public let supportedActions: Set<OperationAction>
    public let supportedEntities: Set<EntityKind>
    public let supportedFeatures: Set<Feature>

    public init(
        supportedSchemaVersion: Int = EditOperation.currentSchemaVersion,
        supportedActions: Set<OperationAction> = CompatibilityPolicy.defaultSupportedActions,
        supportedEntities: Set<EntityKind> = CompatibilityPolicy.defaultSupportedEntities,
        supportedFeatures: Set<Feature> = CompatibilityPolicy.defaultSupportedFeatures
    ) {
        self.supportedSchemaVersion = supportedSchemaVersion
        self.supportedActions = supportedActions
        self.supportedEntities = supportedEntities
        self.supportedFeatures = supportedFeatures
    }

    public static let defaultSupportedActions: Set<OperationAction> = [
        .create, .update, .delete, .duplicate, .link, .unlink
    ]

    public static let defaultSupportedEntities: Set<EntityKind> = [
        .space, .document, .object, .mesh, .vertex, .face, .modifier,
        .material, .asset, .constraint, .parameter, .dependency, .legacySnapshot
    ]

    public static let defaultSupportedFeatures: Set<Feature> = [
        .coreV1, .scene3DV1, .meshV1, .modifiersV1, .pbrMaterialV1,
        .crudV1, .duplicateV1, .linkedDuplicateV1, .dependencyGraphV1,
        .presenceV1, .spatialFramesV1, .legacySnapshotV1
    ]

    public func problems(for operation: EditOperation, expectedSpaceID: SpaceID? = nil) -> [CompatibilityProblem] {
        var result: [CompatibilityProblem] = []
        func problem(_ kind: CompatibilityProblemKind, _ message: String, features: [Feature] = []) {
            result.append(CompatibilityProblem(
                kind: kind,
                operationID: operation.operationID,
                requiredSchema: kind == .unsupportedSchema ? operation.schemaVersion : nil,
                requiredFeatures: features,
                producer: operation.producer,
                message: message
            ))
        }

        if let expectedSpaceID, expectedSpaceID != operation.spaceID {
            problem(.spaceMismatch, "Space \(operation.spaceID) does not match \(expectedSpaceID)")
        }
        if operation.schemaVersion > supportedSchemaVersion {
            problem(.unsupportedSchema, "Schema \(operation.schemaVersion) is newer than \(supportedSchemaVersion)")
        }
        if !supportedActions.contains(operation.action) {
            problem(.unsupportedAction, "Unsupported action \(operation.action)")
        }
        if !supportedEntities.contains(operation.entity) {
            problem(.unsupportedEntity, "Unsupported entity \(operation.entity)")
        }
        let features = operation.requiredFeatures.filter { !supportedFeatures.contains($0) }
        if !features.isEmpty { problem(.unsupportedFeature, "Unsupported features", features: features) }
        if operation.entity != .space && operation.entity != .document && operation.targetID == nil && operation.action != .link && operation.action != .unlink {
            problem(.invalidOperation, "A non-space operation requires target")
        }
        if operation.action == .duplicate && operation.sourceID == nil {
            problem(.invalidOperation, "Duplicate requires source")
        }
        for message in SceneFieldValidator.errors(for: operation) {
            problem(.invalidOperation, message)
        }
        return result
    }
}

/// Validates the standardized EditSpace v1 3D field shapes that JSON typing alone cannot express.
public enum SceneFieldValidator {
    /// Fields that must be carried by an operation, rather than merely existing
    /// in previously materialized state. Child ownership is required on every
    /// lifecycle mutation; the remaining fields are required when creating it.
    public static func requiredFields(
        for entity: EntityKind,
        action: OperationAction
    ) -> [String] {
        guard [.create, .update, .delete].contains(action) else { return [] }
        switch entity {
        case .vertex:
            return [SceneField.meshID.rawValue]
                + (action == .create ? [SceneField.position.rawValue] : [])
        case .face:
            return [SceneField.meshID.rawValue]
                + (action == .create ? [SceneField.vertexIDs.rawValue] : [])
        case .modifier:
            return [SceneField.objectID.rawValue]
                + (action == .create ? [
                    SceneField.modifierType.rawValue,
                    SceneField.enabled.rawValue,
                    SceneField.order.rawValue
                ] : [])
        default:
            return []
        }
    }

    public static func errors(for operation: EditOperation) -> [String] {
        let fields = operation.fields
        var errors: [String] = []
        func requireVector(_ key: String, count: Int) {
            guard let value = fields[key] else { return }
            if !isNumberArray(value, count: count) { errors.append("Field \(key) must contain exactly \(count) finite numbers") }
        }
        func requireUnitInterval(_ key: String) {
            guard let number = fields[key]?.numberValue else {
                if fields[key] != nil { errors.append("Field \(key) must be a number") }
                return
            }
            if !number.isFinite || !(0...1).contains(number) { errors.append("Field \(key) must be in 0...1") }
        }
        func requireIdentifier(_ key: String) {
            guard let value = fields[key] else { return }
            if value.stringValue?.isEmpty != false { errors.append("Field \(key) must be a non-empty identifier") }
        }

        for key in requiredFields(for: operation.entity, action: operation.action)
        where fields[key] == nil || fields[key] == .null {
            errors.append("A \(operation.action.rawValue) \(operation.entity.rawValue) operation requires field \(key)")
        }

        switch operation.entity {
        case .object:
            if let value = fields[SceneField.anchorID.rawValue], value != .null, value.stringValue?.isEmpty != false {
                errors.append("Field anchorID must be a non-empty identifier or null")
            }
            if let value = fields[SceneField.frameID.rawValue], value != .null, value.stringValue?.isEmpty != false {
                errors.append("Field frameID must be a non-empty identifier or null")
            }
            requireVector(SceneField.transform.rawValue, count: 16)
            requireVector(SceneField.pivot.rawValue, count: 16)
            requireVector(SceneField.position.rawValue, count: 3)
            requireVector(SceneField.orientation.rawValue, count: 4)
            requireVector(SceneField.quaternion.rawValue, count: 4)
            requireVector(SceneField.scale.rawValue, count: 3)
            requireUnitInterval(SceneField.opacity.rawValue)
            errors.append(contentsOf: spatialFrameErrors(operation))
        case .mesh:
            errors.append(contentsOf: meshErrors(fields))
        case .vertex:
            requireIdentifier(SceneField.meshID.rawValue)
            requireVector(SceneField.position.rawValue, count: 3)
        case .face:
            requireIdentifier(SceneField.meshID.rawValue)
            if let value = fields[SceneField.vertexIDs.rawValue] {
                guard let vertexIDs = value.arrayValue,
                      vertexIDs.count >= 3,
                      vertexIDs.allSatisfy({ $0.stringValue?.isEmpty == false }) else {
                    errors.append("Field vertexIDs must contain at least three non-empty identifiers")
                    break
                }
            }
        case .material:
            for key in [SceneField.baseColor.rawValue, "emissiveColor"] {
                guard let value = fields[key] else { continue }
                if !isColor(value) { errors.append("Field \(key) must be an sRGB RGBA color") }
            }
            requireUnitInterval(SceneField.metallic.rawValue)
            requireUnitInterval(SceneField.roughness.rawValue)
            requireUnitInterval(SceneField.opacity.rawValue)
        case .modifier:
            requireIdentifier(SceneField.objectID.rawValue)
            if let value = fields[SceneField.modifierType.rawValue], value.stringValue?.isEmpty != false {
                errors.append("Field modifierType must be a non-empty token")
            }
            if let value = fields[SceneField.enabled.rawValue], value.boolValue == nil {
                errors.append("Field enabled must be a boolean")
            }
            if let value = fields[SceneField.order.rawValue], !isNonNegativeInteger(value) {
                errors.append("Field order must be a non-negative integer")
            }
            errors.append(contentsOf: generativeModifierErrors(operation))
        default:
            break
        }
        return errors
    }

    private static func spatialFrameErrors(_ operation: EditOperation) -> [String] {
        let fields = operation.fields
        guard let objectType = fields[SceneField.objectType.rawValue]?.stringValue,
              objectType == SpatialFrameProfile.frameObjectType
                || objectType == SpatialFrameProfile.frameLinkObjectType else { return [] }

        var errors: [String] = []
        if operation.action != .create {
            errors.append("Spatial frames and frame links are immutable create records")
        }
        if operation.createdAt == nil {
            errors.append("A spatial frame record requires createdAt")
        }
        if !operation.requiredFeatures.contains(.spatialFramesV1) {
            errors.append("A spatial frame record requires spatialFrames.v1")
        }
        if fields[SceneField.parentID.rawValue] != .null {
            errors.append("A spatial frame record requires null parentID")
        }
        if fields[SceneField.transform.rawValue] != .matrix(SpatialMatrix.identity.values) {
            errors.append("A spatial frame record requires identity transform")
        }

        guard objectType == SpatialFrameProfile.frameLinkObjectType else { return errors }
        if fields[SceneField.visible.rawValue] != .bool(false) {
            errors.append("A frame link requires visible false")
        }
        for field in [SceneField.frameA, .frameB] {
            if fields[field.rawValue]?.stringValue?.isEmpty != false {
                errors.append("A frame link requires \(field.rawValue)")
            }
        }
        if let value = fields[SceneField.bInA.rawValue] {
            if !isNumberArray(value, count: 16) {
                errors.append("A frame link bInA must contain exactly 16 finite numbers")
            }
        } else {
            errors.append("A frame link requires bInA")
        }
        if fields[SceneField.alignmentMethod.rawValue]?.stringValue?.isEmpty != false {
            errors.append("A frame link requires alignmentMethod")
        }
        return errors
    }

    private static func generativeModifierErrors(_ operation: EditOperation) -> [String] {
        let fields = operation.fields
        let generativeKeys: [SceneField] = [
            .prompt, .status, .requester, .fulfillment, .providerPreference, .entitlement,
            .claimant, .claimID, .responseToClaimID, .resultCSG, .resultSchemaVersion, .resultMeshID, .error
        ]
        let isGenerative = fields[SceneField.modifierType.rawValue]?.stringValue == ModifierType.generative.rawValue
            || generativeKeys.contains(where: { fields[$0.rawValue] != nil })
        guard isGenerative else { return [] }

        func isNull(_ field: SceneField) -> Bool { fields[field.rawValue] == .null }
        func isAbsentOrNull(_ field: SceneField) -> Bool { fields[field.rawValue] == nil || isNull(field) }

        var errors: [String] = []
        let status = fields[SceneField.status.rawValue]?.stringValue
        if let status, GenerativeModifierStatus(rawValue: status) == nil {
            errors.append("Generative status must be pending, running, done, or failed")
        }

        if let bounds = fields[SceneField.bounds.rawValue], bounds != .null {
            guard let object = bounds.objectValue,
                  let minimum = object["min"]?.arrayValue,
                  let maximum = object["max"]?.arrayValue,
                  minimum.count == 3,
                  maximum.count == 3,
                  zip(minimum, maximum).allSatisfy({ pair in
                      guard let lower = pair.0.numberValue, let upper = pair.1.numberValue else { return false }
                      return lower.isFinite && upper.isFinite && lower <= upper
                  }) else {
                errors.append("Generative bounds must contain ordered min and max vec3 values")
                return errors
            }
        }

        if let value = fields[SceneField.requester.rawValue], value.stringValue?.isEmpty != false {
            errors.append("Generative requester must be a non-empty actor ID")
        }
        if let value = fields[SceneField.fulfillment.rawValue],
           value.stringValue.flatMap(GenerativeFulfillment.init(rawValue:)) == nil {
            errors.append("Generative fulfillment must be self or fulfiller")
        }
        if let value = fields[SceneField.providerPreference.rawValue], value != .null {
            let preference = value.arrayValue?.compactMap(\.stringValue)
            if preference == nil || preference?.count != value.arrayValue?.count
                || !GenerativeModifierFields.isValidProviderPreference(preference ?? []) {
                errors.append("Generative providerPreference must be an array of unique non-empty tokens")
            }
        }
        if let value = fields[SceneField.entitlement.rawValue], value != .null, value.stringValue == nil {
            errors.append("Generative entitlement must be a string")
        }
        if let value = fields[SceneField.resultCSG.rawValue], value != .null, value.objectValue == nil {
            errors.append("Generative resultCSG must be an object")
        }
        if let value = fields[SceneField.resultSchemaVersion.rawValue], value != .null,
           !isNonNegativeInteger(value) || value.numberValue == 0 {
            errors.append("Generative resultSchemaVersion must be a positive integer")
        }

        let isGenerativeCreate = operation.action == .create
            && fields[SceneField.modifierType.rawValue]?.stringValue == ModifierType.generative.rawValue
        // A completed create reinstates a stored result (for example undo of a delete)
        // without a new request → claim → response round. It is self-contained, so it
        // carries its inputs with status done and needs no claim dependency.
        let isCompletedCreate = isGenerativeCreate && status == GenerativeModifierStatus.done.rawValue

        let changesInputs = GenerativeModifierFields.inputFields.contains { fields[$0.rawValue] != nil }
        if changesInputs && status != GenerativeModifierStatus.pending.rawValue && !isCompletedCreate {
            errors.append("Generative input changes must reset status to pending")
        }

        if isGenerativeCreate {
            if fields[SceneField.prompt.rawValue]?.stringValue?.isEmpty != false {
                errors.append("A generative request requires a non-empty prompt")
            }
            if fields[SceneField.units.rawValue]?.stringValue != "meters" {
                errors.append("Generative units must be meters")
            }
            if status != GenerativeModifierStatus.pending.rawValue && !isCompletedCreate {
                errors.append("A generative request must begin pending")
            }
            if fields[SceneField.objectID.rawValue]?.stringValue?.isEmpty != false
                || fields[SceneField.enabled.rawValue]?.boolValue == nil
                || !isNonNegativeInteger(fields[SceneField.order.rawValue]) {
                errors.append("A generative request requires objectID, enabled, and a non-negative integer order")
            }
        }

        switch status.flatMap(GenerativeModifierStatus.init(rawValue:)) {
        case .pending where operation.action == .update:
            let cleared = [SceneField.claimant, .claimID, .responseToClaimID, .resultMeshID, .error].allSatisfy(isNull)
            if !cleared { errors.append("A pending reset must clear all claim and response fields") }
        case .running:
            if fields[SceneField.claimant.rawValue]?.stringValue != operation.actorID.rawValue
                || fields[SceneField.claimID.rawValue]?.stringValue != operation.operationID.rawValue {
                errors.append("A generative claim must identify its actor and operation")
            }
            if ![SceneField.responseToClaimID, .resultMeshID, .error].allSatisfy(isNull)
                || !isAbsentOrNull(.resultCSG) || !isAbsentOrNull(.resultSchemaVersion) {
                errors.append("A generative claim must clear response fields")
            }
        case .done where isCompletedCreate:
            errors.append(contentsOf: completedCreateErrors(fields))
        case .done:
            let hasCSG = !isAbsentOrNull(.resultCSG)
            let hasMesh = fields[SceneField.resultMeshID.rawValue]?.stringValue?.isEmpty == false
            guard let claim = fields[SceneField.responseToClaimID.rawValue]?.stringValue,
                  isNull(.error),
                  hasCSG != hasMesh,
                  !hasCSG || (!isAbsentOrNull(.resultSchemaVersion) && isAbsentOrNull(.resultMeshID)) else {
                errors.append("A successful generative response requires claim, exactly one result, and null error")
                break
            }
            if !operation.dependencies.contains(OperationID(rawValue: claim)) {
                errors.append("A generative response must depend on its claim")
            }
        case .failed:
            guard let claim = fields[SceneField.responseToClaimID.rawValue]?.stringValue,
                  isNull(.resultMeshID),
                  isAbsentOrNull(.resultCSG),
                  fields[SceneField.error.rawValue]?.stringValue?.isEmpty == false else {
                errors.append("A failed generative response requires claim, null mesh, and non-empty error")
                break
            }
            if !operation.dependencies.contains(OperationID(rawValue: claim)) {
                errors.append("A generative response must depend on its claim")
            }
        default:
            break
        }
        return errors
    }

    /// Rules for a `create` of an already-completed generative modifier. Absent and null
    /// are equivalent here because a create starts a fresh field set.
    private static func completedCreateErrors(_ fields: [String: Value]) -> [String] {
        func isAbsentOrNull(_ field: SceneField) -> Bool { fields[field.rawValue] == nil || fields[field.rawValue] == .null }
        func nonEmpty(_ field: SceneField) -> String? {
            fields[field.rawValue]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        }
        var errors: [String] = []
        guard let requester = nonEmpty(.requester),
              let claimant = nonEmpty(.claimant),
              let claimID = nonEmpty(.claimID),
              fields[SceneField.responseToClaimID.rawValue]?.stringValue == claimID else {
            return ["A completed generative create requires requester, claimant, claimID, and responseToClaimID equal to claimID"]
        }
        let fulfillment = fields[SceneField.fulfillment.rawValue]?.stringValue
        if claimant != requester && fulfillment != GenerativeFulfillment.fulfiller.rawValue {
            errors.append("A completed generative create's claimant must be its requester unless fulfillment is fulfiller")
        }
        let hasCSG = !isAbsentOrNull(.resultCSG)
        let hasMesh = nonEmpty(.resultMeshID) != nil
        if !isAbsentOrNull(.error)
            || hasCSG == hasMesh
            || (hasCSG && (isAbsentOrNull(.resultSchemaVersion) || !isAbsentOrNull(.resultMeshID))) {
            errors.append("A completed generative create requires exactly one result and a null error")
        }
        return errors
    }

    private static func isNonNegativeInteger(_ value: Value?) -> Bool {
        guard let number = value?.numberValue else { return false }
        return number.isFinite && number >= 0 && number.rounded() == number
    }

    private static func meshErrors(_ fields: [String: Value]) -> [String] {
        guard let positionValues = fields[SceneField.positions.rawValue]?.arrayValue else {
            return fields[SceneField.positions.rawValue] == nil ? [] : ["Mesh positions must be an array of vec3 values"]
        }
        guard positionValues.allSatisfy({ isNumberArray($0, count: 3) }) else {
            return ["Mesh positions must be an array of vec3 values"]
        }
        var errors: [String] = []
        for key in [SceneField.normals.rawValue] {
            guard let values = fields[key]?.arrayValue else {
                if fields[key] != nil { errors.append("Mesh \(key) must be an array") }
                continue
            }
            if values.count != positionValues.count || !values.allSatisfy({ isNumberArray($0, count: 3) }) {
                errors.append("Mesh \(key) must contain one vec3 per position")
            }
        }
        if let faces = fields[SceneField.faces.rawValue]?.arrayValue {
            for face in faces {
                guard let indices = face.arrayValue, indices.count >= 3 else {
                    errors.append("Every mesh face must contain at least three indices")
                    continue
                }
                if indices.contains(where: { value in
                    guard let number = value.numberValue else { return true }
                    return !number.isFinite || number.rounded() != number || number < 0 || number >= Double(positionValues.count)
                }) {
                    errors.append("Mesh face index is outside positions")
                }
            }
        } else if fields[SceneField.faces.rawValue] != nil {
            errors.append("Mesh faces must be an array")
        }
        return errors
    }

    private static func isNumberArray(_ value: Value, count: Int) -> Bool {
        guard let values = value.arrayValue, values.count == count else { return false }
        return values.allSatisfy { $0.numberValue?.isFinite == true }
    }

    private static func isColor(_ value: Value) -> Bool {
        guard let values = value.arrayValue, values.count == 4 else { return false }
        return values.allSatisfy { component in
            guard let number = component.numberValue else { return false }
            return number.isFinite && (0...1).contains(number)
        }
    }
}
