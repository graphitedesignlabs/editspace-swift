import Foundation
import Testing
@testable import EditSpace

@Suite("EditSpace spatial frames")
struct SpatialFrameTests {
    private let spaceID = SpaceID(rawValue: "shared-space")

    @Test("Root and path are deterministic by creation metadata")
    func deterministicRootAndPath() throws {
        let older = Date(timeIntervalSince1970: 10)
        let newer = Date(timeIntervalSince1970: 20)
        let frameA = frame(id: "frame-a", actor: "z", sequence: 9, createdAt: older)
        let frameB = frame(id: "frame-b", actor: "a", sequence: 1, createdAt: newer)
        let bInA = try #require(SpatialMatrix([
            1, 0, 0, 0,
            0, 1, 0, 0,
            0, 0, 1, 0,
            2, 3, 4, 1
        ]))
        let link = EditOperation(
            spaceID: spaceID,
            actorID: ActorID(rawValue: "linker"),
            sequence: 1,
            action: .create,
            entity: .object,
            targetID: EntityID(rawValue: "link"),
            fields: [
                SceneField.objectType.rawValue: .string(SpatialFrameProfile.frameLinkObjectType),
                SceneField.frameA.rawValue: .string("frame-a"),
                SceneField.frameB.rawValue: .string("frame-b"),
                SceneField.bInA.rawValue: .matrix(bInA.values)
            ],
            requiredFeatures: [.spatialFramesV1],
            createdAt: newer
        )

        let graph = SpatialFrameGraph(operations: [frameB, link, frameA])

        #expect(graph.rootFrameID(containing: EntityID(rawValue: "frame-b"))?.rawValue == "frame-a")
        #expect(graph.transformToRoot(from: EntityID(rawValue: "frame-b")) == bInA)
    }

    @Test("Actor breaks equal-time root ties without sequence ordering")
    func rootTieBreak() {
        let date = Date(timeIntervalSince1970: 10)
        let frameZ = frame(id: "frame-z", actor: "z", sequence: 1, createdAt: date)
        let frameA = frame(id: "frame-a", actor: "a", sequence: 99, createdAt: date)

        #expect(SpatialFrameGraph(operations: [frameZ, frameA]).rootFrameID?.rawValue == "frame-a")
    }

    @Test("Frames and links survive a state-snapshot join and resolve from state")
    func framesSurviveSnapshotJoin() throws {
        let date = Date(timeIntervalSince1970: 10)
        let frameA = frame(id: "frame-a", actor: "iphone", sequence: 1, createdAt: date)
        let frameB = frame(id: "frame-b", actor: "vision", sequence: 1, createdAt: date)
        let bInA = try #require(SpatialMatrix([
            0, 0, -1, 0,
            0, 1, 0, 0,
            1, 0, 0, 0,
            2, 0, 1, 1
        ]))
        let link = link(id: "link-ab", actor: "iphone", sequence: 2, a: "frame-a", b: "frame-b", bInA: bInA)
        for operation in [frameA, frameB, link] {
            #expect(CompatibilityPolicy().problems(for: operation, expectedSpaceID: spaceID).isEmpty)
        }

        let left = StateSnapshot(state: Materializer().materialize(spaceID: spaceID, operations: [frameA, link]))
        let right = StateSnapshot(state: Materializer().materialize(spaceID: spaceID, operations: [frameB]))
        let joined = try StateSnapshotCodec.decode(StateSnapshotCodec.encode(left.merging(right)))
        #expect(joined == (try right.merging(left)))

        let graph = SpatialFrameGraph(state: SpaceState(snapshot: joined))
        #expect(Set(graph.frames.keys) == [EntityID(rawValue: "frame-a"), EntityID(rawValue: "frame-b")])
        #expect(graph.links.map(\.id.rawValue) == ["link-ab"])
        #expect(graph.links.first?.method == .aprilTag)
        #expect(graph.rootFrameID(containing: EntityID(rawValue: "frame-b"))?.rawValue == "frame-a")
        #expect(graph.transform(from: EntityID(rawValue: "frame-b"), to: EntityID(rawValue: "frame-a")) == bInA)
    }

    @Test("A newer link between the same frame pair supersedes the older one")
    func newerLinkSupersedes() throws {
        let date = Date(timeIntervalSince1970: 10)
        let frameA = frame(id: "frame-a", actor: "iphone", sequence: 1, createdAt: date)
        let frameB = frame(id: "frame-b", actor: "vision", sequence: 1, createdAt: date.addingTimeInterval(1))
        let first = try #require(SpatialMatrix([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 0, 1]))
        let second = try #require(SpatialMatrix([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 5, 0, 0, 1]))
        // The newer link's wall clock is older, so supersession must follow the stamp.
        let older = link(id: "link-1", actor: "iphone", sequence: 2, a: "frame-a", b: "frame-b",
                         bInA: first, createdAt: date.addingTimeInterval(100))
        let newer = link(id: "link-2", actor: "vision", sequence: 3, a: "frame-a", b: "frame-b",
                         bInA: second, createdAt: date.addingTimeInterval(2))
        let b = EntityID(rawValue: "frame-b")
        let a = EntityID(rawValue: "frame-a")

        for operations in [[frameA, frameB, older, newer], [newer, older, frameB, frameA]] {
            let graph = SpatialFrameGraph(operations: operations)
            #expect(graph.links.map(\.id.rawValue) == ["link-2"])
            #expect(graph.transform(from: b, to: a) == second)
            let stateGraph = SpatialFrameGraph(state: Materializer().materialize(spaceID: spaceID, operations: operations))
            #expect(stateGraph.links.map(\.id.rawValue) == ["link-2"])
            #expect(stateGraph.transform(from: b, to: a) == second)
        }

        // A newer link measured in the reverse direction also supersedes.
        let reversed = link(id: "link-3", actor: "iphone", sequence: 4, a: "frame-b", b: "frame-a",
                            bInA: try #require(first.inverted))
        let graph = SpatialFrameGraph(operations: [frameA, frameB, older, newer, reversed])
        #expect(graph.links.map(\.id.rawValue) == ["link-3"])
        let resolved = try #require(graph.transform(from: b, to: a))
        #expect(zip(resolved.values, first.values).allSatisfy { abs($0 - $1) < 1e-9 })
    }

    @Test("Object frameID must be a non-empty identifier or null")
    func frameIDValidation() {
        func object(_ value: Value) -> EditOperation {
            EditOperation(
                spaceID: spaceID,
                actorID: ActorID(rawValue: "a"),
                sequence: 1,
                action: .create,
                entity: .object,
                targetID: EntityID(rawValue: "cube"),
                fields: [SceneField.frameID.rawValue: value]
            )
        }
        #expect(SceneField.frameID.rawValue == "frameID")
        #expect(SceneFieldValidator.errors(for: object(.string("frame-a"))).isEmpty)
        #expect(SceneFieldValidator.errors(for: object(.null)).isEmpty)
        #expect(!SceneFieldValidator.errors(for: object(.string(""))).isEmpty)
        #expect(!SceneFieldValidator.errors(for: object(.number(1))).isEmpty)
    }

    private func link(
        id: String,
        actor: String,
        sequence: Int64,
        a: String,
        b: String,
        bInA: SpatialMatrix,
        createdAt: Date = Date(timeIntervalSince1970: 20)
    ) -> EditOperation {
        EditOperation(
            spaceID: spaceID,
            actorID: ActorID(rawValue: actor),
            sequence: sequence,
            action: .create,
            entity: .object,
            targetID: EntityID(rawValue: id),
            fields: [
                SceneField.objectType.rawValue: .string(SpatialFrameProfile.frameLinkObjectType),
                SceneField.parentID.rawValue: .null,
                SceneField.transform.rawValue: .matrix(SpatialMatrix.identity.values),
                SceneField.visible.rawValue: .bool(false),
                SceneField.frameA.rawValue: .string(a),
                SceneField.frameB.rawValue: .string(b),
                SceneField.bInA.rawValue: .matrix(bInA.values),
                SceneField.alignmentMethod.rawValue: .string(SpatialAlignmentMethod.aprilTag.rawValue)
            ],
            requiredFeatures: [.spatialFramesV1],
            createdAt: createdAt
        )
    }

    private func frame(id: String, actor: String, sequence: Int64, createdAt: Date) -> EditOperation {
        EditOperation(
            spaceID: spaceID,
            actorID: ActorID(rawValue: actor),
            sequence: sequence,
            action: .create,
            entity: .object,
            targetID: EntityID(rawValue: id),
            fields: [
                SceneField.objectType.rawValue: .string(SpatialFrameProfile.frameObjectType),
                SceneField.transform.rawValue: .matrix(SpatialMatrix.identity.values),
                SceneField.parentID.rawValue: .null
            ],
            requiredFeatures: [.spatialFramesV1],
            createdAt: createdAt
        )
    }
}
