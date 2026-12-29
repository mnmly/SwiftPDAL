import Testing
import Foundation
import simd
import CxxCOPC
import CxxStdlib
@testable import SwiftPDAL

// Tests for how the driver keeps its decode queue in step with the camera:
// loads that have not started are dropped when the wanted set changes, the
// number in flight is capped, and the queue is topped up as decodes finish.
//
// Like the hierarchy tests, these drive `StreamingDriver` against a synthetic
// octree with no decode workers, so scheduled loads simply sit in the
// `JobQueue` where the test can inspect them, and the test plays the worker by
// calling `beginDecode` / `completeLoad` itself.

// MARK: - Helpers

private func synthChunk(_ id: ChunkID, points: Int) -> ResidentChunk {
    let batch = StreamingRasterBatch(
        state: 1, min: .zero, max: .zero,
        numPoints: UInt32(points), firstPoint: 0, fileIndex: 0
    )
    return ResidentChunk(
        id: id, batches: [batch],
        xyzLow: Data(), xyzMed: Data(), xyzHigh: Data(),
        colors: Data(), levels: Data(), extraScalars: [:]
    )
}

/// Two groups of eight one-slot nodes, far apart along x, so a camera beside
/// one group wants that group and none of the other.
private let leftIDs = (0 ..< 8).map { ChunkID(depth: 4, x: $0, y: 0, z: 0) }
private let rightIDs = (8 ..< 16).map { ChunkID(depth: 4, x: $0, y: 0, z: 0) }

private func twoGroups() -> [NodeMeta] {
    func node(_ id: ChunkID, x: Float) -> NodeMeta {
        let center = SIMD3<Float>(x, 0, 0)
        let half = SIMD3<Float>(repeating: 0.5)
        return NodeMeta(
            id: id, pointCount: 100,
            minXYZ: center - half, maxXYZ: center + half,
            center: center, extent: 1, offset: UInt64(id.x) * 1_000_000, byteSize: 800
        )
    }
    return leftIDs.enumerated().map { node($1, x: -100 - Float($0)) }
        + rightIDs.enumerated().map { node($1, x: 100 + Float($0)) }
}

/// A perspective view ten units in front of the group at `x`. Under
/// `.distanceOnly` the frustum is ignored and a node scores best where
/// `extent * pixelScale / distance` meets the one-pixel target, which is at
/// this distance; the other group, two hundred units away, scores far lower.
private func view(atX x: Float) -> StreamingCameraView {
    var perspective = matrix_identity_float4x4
    perspective.columns.2.w = -1
    perspective.columns.3.w = 0
    return StreamingCameraView(
        position: SIMD3<Float>(x, 0, 10),
        viewProjection: perspective,
        pixelScale: 10,
        depthTolerance: 1
    )
}

private let leftView = view(atX: -100)
private let rightView = view(atX: 100)

/// A driver over ``twoGroups()`` with room for one group (8 of 16 slots), so
/// the scorer runs instead of the whole-file shortcut.
private func makeDriver(maxInFlightLoads: Int) -> (StreamingDriver, UpdateQueue, JobQueue)? {
    guard let path = Bundle.module.path(forResource: "test.copc", ofType: "laz"),
          let reader = swiftpdal.copc.Reader.open(std.string(path), 1)
    else { return nil }
    let options = StreamingOptions(
        maxInFlightLoads: maxInFlightLoads,
        decodeConcurrency: 1,
        prefetchRoot: false,
        evictionDelayTicks: 100,
        driverTickInterval: .milliseconds(10),
        residencyPolicy: .distanceOnly,
        targetChunkScreenSize: 1,
        enforceHierarchyResidency: false
    )
    let queue = UpdateQueue()
    let jobs = JobQueue()
    let driver = StreamingDriver(
        handle: SendableCopcReader(reader: reader), nodes: twoGroups(), originShift: .zero,
        options: options, queue: queue, jobs: jobs,
        budgetBytesPerPoint: 17, pointsPerBatch: 100, isRemote: false
    )
    return (driver, queue, jobs)
}

// MARK: - Tests

@Test func staleLoads_scorerSeparatesTheTwoGroups() async throws {
    // The tests below rely on each view wanting exactly its own group.
    guard let (driver, _, _) = makeDriver(maxInFlightLoads: 100)
    else { Issue.record("fixture reader unavailable"); return }
    let left = await driver._wantedSetForTest(view: leftView, budget: 8)
    let right = await driver._wantedSetForTest(view: rightView, budget: 8)
    #expect(left.set == Set(leftIDs))
    #expect(right.set == Set(rightIDs))
}

@Test func staleLoads_viewChangeDropsQueuedLoadsAndRequeuesInNewOrder() async throws {
    guard let (driver, _, jobs) = makeDriver(maxInFlightLoads: 100)
    else { Issue.record("fixture reader unavailable"); return }
    await driver.setBudget(slots: 8)

    await driver.setView(leftView)
    _ = await driver.runOneTick()
    #expect(await driver._inFlightIDsForTest == Set(leftIDs))

    await driver.setView(rightView)
    _ = await driver.runOneTick()
    #expect(await driver._inFlightIDsForTest == Set(rightIDs),
            "loads queued for the old view must not stay in flight")
    #expect(await driver._statsSnapshotForTest().pendingRequests == rightIDs.count)

    let order = await driver._wantedSetForTest(view: rightView, budget: 8).ordered
    let queued = jobs.drainPending()
    #expect(Set(queued) == Set(rightIDs), "the queue should hold exactly the new view's nodes")
    #expect(queued.first == order.first, "the new view's best node should be first in the queue")
}

@Test func staleLoads_unchangedViewLeavesTheQueueAlone() async throws {
    guard let (driver, _, jobs) = makeDriver(maxInFlightLoads: 100)
    else { Issue.record("fixture reader unavailable"); return }
    await driver.setBudget(slots: 8)
    await driver.setView(leftView)
    _ = await driver.runOneTick()
    _ = await driver.runOneTick()
    _ = await driver.runOneTick()
    #expect(await driver._inFlightIDsForTest == Set(leftIDs))
    #expect(jobs.drainPending().count == leftIDs.count, "repeat ticks must not queue a node twice")
}

@Test func staleLoads_inFlightIsCappedAndToppedUpOnCompletion() async throws {
    guard let (driver, queue, _) = makeDriver(maxInFlightLoads: 4)
    else { Issue.record("fixture reader unavailable"); return }
    await driver.setBudget(slots: 8)
    await driver.setView(leftView)

    _ = await driver.runOneTick()
    let first = await driver._inFlightIDsForTest
    #expect(first.count == 4)
    _ = await driver.runOneTick()
    #expect(await driver._inFlightIDsForTest == first, "a second tick must not exceed the cap")

    // Finish two: once half the allowance is free the queue is topped up
    // without waiting for a tick.
    let done = Array(first.prefix(2))
    for id in done {
        #expect(await driver.beginDecode(id: id))
        await driver.completeLoad(id: id, chunk: synthChunk(id, points: 100))
    }
    let after = await driver._inFlightIDsForTest
    #expect(after.count == 4)
    #expect(after.isDisjoint(with: done))
    #expect(await driver._residentIDsForTest == Set(done))
    #expect(Set(queue.drain()?.added.map(\.id) ?? []) == Set(done))

    // Finishing everything leaves all eight resident and nothing in flight.
    while let id = await driver._inFlightIDsForTest.first {
        #expect(await driver.beginDecode(id: id))
        await driver.completeLoad(id: id, chunk: synthChunk(id, points: 100))
    }
    #expect(await driver._residentIDsForTest == Set(leftIDs))
    #expect(await driver._statsSnapshotForTest().pendingRequests == 0)
}

@Test func staleLoads_nodePoppedButNotStartedIsSkippedAfterViewChange() async throws {
    guard let (driver, _, jobs) = makeDriver(maxInFlightLoads: 100)
    else { Issue.record("fixture reader unavailable"); return }
    await driver.setBudget(slots: 8)
    await driver.setView(leftView)
    _ = await driver.runOneTick()

    // A worker pops a cluster, then the camera moves before it starts decoding.
    let cluster = try #require(await jobs.pop())
    let popped = try #require(cluster.first)
    await driver.setView(rightView)
    _ = await driver.runOneTick()

    #expect(await driver.beginDecode(id: popped) == false, "a cancelled node must not be decoded")
    #expect(await driver._inFlightIDsForTest == Set(rightIDs))
    #expect(await driver._statsSnapshotForTest().pendingRequests == rightIDs.count)
}

@Test func staleLoads_decodeAlreadyRunningStillPublishes() async throws {
    guard let (driver, queue, jobs) = makeDriver(maxInFlightLoads: 100)
    else { Issue.record("fixture reader unavailable"); return }
    await driver.setBudget(slots: 8)
    await driver.setView(leftView)
    _ = await driver.runOneTick()

    // The decode has begun when the camera moves, so its result is kept: the
    // work is done, and the eviction hysteresis decides how long it stays.
    let running = try #require(await jobs.pop()?.first)
    #expect(await driver.beginDecode(id: running))
    await driver.setView(rightView)
    _ = await driver.runOneTick()
    await driver.completeLoad(id: running, chunk: synthChunk(running, points: 100))

    #expect(await driver._residentIDsForTest.contains(running))
    #expect(queue.drain()?.added.map(\.id) == [running])
}
