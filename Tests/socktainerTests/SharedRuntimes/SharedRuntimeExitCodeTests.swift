import ContainerResource
import Foundation
import Testing

@testable import socktainer

/// A stopped shared container reports the exit code of its init process when the runtime gave one,
/// and an unknown exit (-1) when it did not.
@Suite(.timeLimit(.minutes(1))) struct SharedRuntimeExitCodeTests {
    private static func join(_ client: FakeSharedRuntimeClient, sleeper: ManualSleeper = ManualSleeper()) async throws -> (
        SharedRuntimeManager, SharedRuntimeManager.SharedContainer
    ) {
        let manager = SharedRuntimeManagerTests.manager(client, sleeper: sleeper, suffix: UUID().uuidString.lowercased())
        let container = try await manager.join(
            sessionID: "s1", group: SharedRuntimeManagerTests.group, key: SharedRuntimeManagerTests.key(),
            image: SharedRuntimeManagerTests.image)
        return (manager, container)
    }

    private static func recordedCode(_ id: String, until condition: @Sendable (Int32?) -> Bool) async -> Int32? {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            let code = await ContainerExitCodeStore.shared.get(id: id)
            if condition(code) { return code }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await ContainerExitCodeStore.shared.get(id: id)
    }

    private static func stoppedSnapshot(_ id: String) throws -> ContainerSnapshot {
        try RunHistoryFixture.markRan(id)
        return try makeContainerSnapshot(nativeId: id, networks: [], labels: [:], status: .stopped)
    }

    @Test func aCleanExitOfTheInitProcessIsReportedAsZero() async throws {
        let client = FakeSharedRuntimeClient()
        let (_, container) = try await Self.join(client)
        try #require(await client.initProcesses[container.nativeID]).exit(0)

        #expect(await Self.recordedCode(container.nativeID) { $0 != nil } == 0)
        #expect(await MobyContainerStatus.exitCode(for: try Self.stoppedSnapshot(container.nativeID)) == 0)
        #expect(await MobyContainerStatus.statusString(for: try Self.stoppedSnapshot(container.nativeID)).hasPrefix("Exited (0)"))
    }

    @Test func anExitTheRuntimeDidNotReportStaysUnknown() async throws {
        let client = FakeSharedRuntimeClient()
        let (_, container) = try await Self.join(client)
        try #require(await client.initProcesses[container.nativeID]).failWait()

        #expect(await Self.recordedCode(container.nativeID) { $0 != nil } == ContainerExitCodeStore.unknownExitCode)
        #expect(await MobyContainerStatus.exitCode(for: try Self.stoppedSnapshot(container.nativeID)) == -1)
    }

    @Test func aSharedContainerWithNoObservedExitStaysUnknown() async throws {
        let client = FakeSharedRuntimeClient()
        let (_, container) = try await Self.join(client)

        #expect(await ContainerExitCodeStore.shared.get(id: container.nativeID) == nil)
        #expect(await MobyContainerStatus.exitCode(for: try Self.stoppedSnapshot(container.nativeID)) == -1)
    }

    @Test func removingTheContainerDropsItsRecord() async throws {
        let client = FakeSharedRuntimeClient()
        let sleeper = ManualSleeper()
        let (manager, container) = try await Self.join(client, sleeper: sleeper)
        try #require(await client.initProcesses[container.nativeID]).exit(0)
        #expect(await Self.recordedCode(container.nativeID) { $0 != nil } == 0)

        await manager.leave(sessionID: "s1")
        await sleeper.waitUntil { $0.pending.count == 1 }
        sleeper.fireAll()
        await client.waitUntil { $0.removed == [container.nativeID] }

        #expect(await Self.recordedCode(container.nativeID) { $0 == nil } == nil)
    }

    @Test func anExitThatArrivesAfterRemovalIsNotRecorded() async throws {
        let client = FakeSharedRuntimeClient()
        let (_, container) = try await Self.join(client)
        await ContainerExitCodeStore.shared.remove(id: container.nativeID)
        let initProcess = try #require(await client.initProcesses[container.nativeID])
        initProcess.exit(0)

        #expect(await Self.recordedCode(container.nativeID) { $0 != nil } == nil)
    }

    @Test func cleanupAtStartDropsTheRecordOfALeftover() async throws {
        let client = FakeSharedRuntimeClient()
        let leftover = "cs-shared-stdio-sessions-\(UUID().uuidString.lowercased())"
        await client.configure {
            $0.records = [SharedRuntimeContainerRecord(nativeID: leftover, labels: [SharedRuntimeLabels.sharedSocket: SharedRuntimeManagerTests.socket])]
        }
        await ContainerExitCodeStore.shared.set(id: leftover, code: 0)
        let manager = SharedRuntimeManagerTests.manager(client)

        #expect(try await manager.cleanupAtStart() == [leftover])
        #expect(await ContainerExitCodeStore.shared.get(id: leftover) == nil)
    }
}
