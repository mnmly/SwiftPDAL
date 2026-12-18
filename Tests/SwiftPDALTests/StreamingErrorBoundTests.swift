import Testing
import Foundation
import simd
import CxxCOPC
import CxxStdlib
@testable import SwiftPDAL

// Tests for the residency error bound (see
// `StreamingOptions.minimumChunkScreenSize`): a node projecting smaller than
// the bound is not a candidate, whatever the budget allows.
//
// Like the hierarchy-residency tests these drive `StreamingDriver` against a
// synthetic octree. A COPC reader handle is required to construct the driver;
// it is opened from the bundled fixture but never used by the scorer.

// MARK: - Helpers

private func node(
    _ id: ChunkID, extent: Float, center: SIMD3<Float> = .zero, points: Int = 100
) -> NodeMeta {
    let half = SIMD3<Float>(repeating: extent * 0.5)
    return NodeMeta(
        id: id, pointCount: points,
        minXYZ: center - half, maxXYZ: center + half,
        center: center, extent: extent, offset: 0, byteSize: points * 8
    )
}

private func makeDriver(nodes: [NodeMeta], options: StreamingOptions) -> StreamingDriver? {
    guard let path = Bundle.module.path(forResource: "test.copc", ofType: "laz"),
          let reader = swiftpdal.copc.Reader.open(std.string(path), 1)
    else { return nil }
    // 100-point nodes at 100 points per batch: every node costs one slot.
    return StreamingDriver(
        handle: SendableCopcReader(reader: reader), nodes: nodes, originShift: .zero,
        options: options, queue: UpdateQueue(), jobs: JobQueue(),
        budgetBytesPerPoint: 17, pointsPerBatch: 100, isRemote: false
    )
}

private func options(minimum: Float, policy: ResidencyPolicy = .distanceOnly) -> StreamingOptions {
    StreamingOptions(
        maxInFlightLoads: 100,
        decodeConcurrency: 1,
        prefetchRoot: false,
        evictionDelayTicks: 100,
        driverTickInterval: .milliseconds(10),
        residencyPolicy: policy,
        targetChunkScreenSize: 1,
        minimumChunkScreenSize: minimum
    )
}

private let root = ChunkID(depth: 0, x: 0, y: 0, z: 0)
private let a1 = ChunkID(depth: 1, x: 0, y: 0, z: 0)
private let b1 = ChunkID(depth: 1, x: 1, y: 0, z: 0)
private let a2 = ChunkID(depth: 2, x: 0, y: 0, z: 0)
private let a3 = ChunkID(depth: 3, x: 0, y: 0, z: 0)

/// A root → depth-3 chain plus one sibling, extents halving with depth.
private func chain() -> [NodeMeta] {
    [
        node(root, extent: 8),
        node(a1, extent: 4),
        node(b1, extent: 4),
        node(a2, extent: 2),
        node(a3, extent: 1),
    ]
}

/// Orthographic identity view at unit pixel scale: on-screen size == extent.
private func orthoView() -> StreamingCameraView {
    StreamingCameraView(position: .zero, viewProjection: matrix_identity_float4x4, pixelScale: 1, depthTolerance: 1)
}

/// Any projection with a non-trivial w row reads as perspective to the scorer.
private func perspectiveView(position: SIMD3<Float>, pixelScale: Float) -> StreamingCameraView {
    var m = matrix_identity_float4x4
    m.columns.2.w = -1
    m.columns.3.w = 0
    return StreamingCameraView(position: position, viewProjection: m, pixelScale: pixelScale, depthTolerance: 1)
}

// MARK: - Tests

@Test func errorBound_off_keepsFillingTheBudget() async throws {
    guard let driver = makeDriver(nodes: chain(), options: options(minimum: 0))
    else { Issue.record("fixture reader unavailable"); return }
    let w = await driver._wantedSetForTest(views: [orthoView()], budget: 100)
    #expect(w.set.count == 5)
    #expect(w.demand == 5)
}

@Test func errorBound_dropsNodesBelowIt_evenWithBudgetToSpare() async throws {
    // Bound 3: only the root (8) and the depth-1 nodes (4) project large
    // enough. The budget would hold the whole file, so without the bound the
    // whole-file shortcut wants all five.
    guard let driver = makeDriver(nodes: chain(), options: options(minimum: 3))
    else { Issue.record("fixture reader unavailable"); return }
    let w = await driver._wantedSetForTest(views: [orthoView()], budget: 100)
    #expect(w.set == [root, a1, b1])
    #expect(w.demand == 3, "demand counts only what the bound lets through")
    #expect(!w.budgetLimited)
}

@Test func errorBound_stillClampedByBudget() async throws {
    guard let driver = makeDriver(nodes: chain(), options: options(minimum: 3))
    else { Issue.record("fixture reader unavailable"); return }
    let w = await driver._wantedSetForTest(views: [orthoView()], budget: 2)
    #expect(w.set.count == 2)
    #expect(w.set.contains(root))
    #expect(w.demand == 3)
}

@Test func errorBound_alwaysKeepsTheRoot() async throws {
    // Nothing reaches a bound of 1000, but a cloud too far away to resolve
    // must still show its coarsest level.
    guard let driver = makeDriver(nodes: chain(), options: options(minimum: 1000))
    else { Issue.record("fixture reader unavailable"); return }
    let w = await driver._wantedSetForTest(views: [orthoView()], budget: 100)
    #expect(w.set == [root])
}

@Test func errorBound_appliesUnderFrustumPolicyToo() async throws {
    guard let driver = makeDriver(
        nodes: chain(), options: options(minimum: 3, policy: .frustumFirstThenHalo)
    ) else { Issue.record("fixture reader unavailable"); return }
    let w = await driver._wantedSetForTest(views: [orthoView()], budget: 100)
    #expect(!w.set.contains(a2))
    #expect(!w.set.contains(a3))
    #expect(w.set.contains(root))
}

@Test func errorBound_measuresToTheNearestPointOfANode() async throws {
    // A 100-unit node whose centre is 60 away but whose near face is only 10
    // away. At pixelScale 100 it projects to 1000 px at its nearest point and
    // 167 px at its centre; a bound of 500 must keep it.
    let big = ChunkID(depth: 1, x: 0, y: 0, z: 0)
    let far = ChunkID(depth: 1, x: 1, y: 0, z: 0)
    let nodes = [
        node(root, extent: 400, center: SIMD3<Float>(0, 0, -60)),
        node(big, extent: 100, center: SIMD3<Float>(0, 0, -60)),
        // Same size, but 1000 away: 100 px. Below the bound.
        node(far, extent: 100, center: SIMD3<Float>(0, 0, -1050)),
    ]
    guard let driver = makeDriver(nodes: nodes, options: options(minimum: 500))
    else { Issue.record("fixture reader unavailable"); return }
    let w = await driver._wantedSetForTest(
        views: [perspectiveView(position: .zero, pixelScale: 100)], budget: 100
    )
    #expect(w.set.contains(big))
    #expect(!w.set.contains(far))
}

@Test func errorBound_unionAcrossViews() async throws {
    // Too small for the first view, large enough for the second: wanted.
    let near = ChunkID(depth: 1, x: 0, y: 0, z: 0)
    let nodes = [
        node(root, extent: 400, center: SIMD3<Float>(0, 0, -1000)),
        node(near, extent: 10, center: SIMD3<Float>(0, 0, -1000)),
    ]
    guard let driver = makeDriver(nodes: nodes, options: options(minimum: 50))
    else { Issue.record("fixture reader unavailable"); return }
    let farView = perspectiveView(position: .zero, pixelScale: 100)                       // ~1 px
    let closeView = perspectiveView(position: SIMD3<Float>(0, 0, -985), pixelScale: 100)  // 100 px
    let alone = await driver._wantedSetForTest(views: [farView], budget: 100)
    #expect(!alone.set.contains(near))
    let both = await driver._wantedSetForTest(views: [farView, closeView], budget: 100)
    #expect(both.set.contains(near))
}

@Test func errorBound_ancestorsOfAnAdmittedNodeComeWithIt() async throws {
    // The depth-1 parent sits far away and fails the bound on its own, but
    // its child is close and passes; hierarchy residency pulls the parent in.
    let parent = ChunkID(depth: 1, x: 0, y: 0, z: 0)
    let child = ChunkID(depth: 2, x: 0, y: 0, z: 0)
    let nodes = [
        node(root, extent: 4000, center: SIMD3<Float>(0, 0, -5000)),
        node(parent, extent: 20, center: SIMD3<Float>(0, 0, -5000)),
        node(child, extent: 10, center: SIMD3<Float>(0, 0, -15)),
    ]
    guard let driver = makeDriver(nodes: nodes, options: options(minimum: 50))
    else { Issue.record("fixture reader unavailable"); return }
    let w = await driver._wantedSetForTest(
        views: [perspectiveView(position: .zero, pixelScale: 100)], budget: 100
    )
    #expect(w.set == [root, parent, child])
}

@Test func errorBound_canBeChangedLive() async throws {
    guard let driver = makeDriver(nodes: chain(), options: options(minimum: 0))
    else { Issue.record("fixture reader unavailable"); return }
    await driver.setMinimumChunkScreenSize(3)
    let tight = await driver._wantedSetForTest(views: [orthoView()], budget: 100)
    #expect(tight.set == [root, a1, b1])
    await driver.setMinimumChunkScreenSize(1.5)
    let looser = await driver._wantedSetForTest(views: [orthoView()], budget: 100)
    #expect(looser.set == [root, a1, b1, a2])
    await driver.setMinimumChunkScreenSize(-5)
    let off = await driver._wantedSetForTest(views: [orthoView()], budget: 100)
    #expect(off.set.count == 5)
}
