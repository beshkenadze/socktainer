import ContainerAPIClient
import ContainerResource
import ContainerizationError
import Foundation
import Logging

// Stores the exit code for each container's init process once it terminates.
// Both ClientContainerService.start() and the stdin-attach bootstrap path
// call process.wait() concurrently; whichever path runs will record the code
// here so ContainerWaitRoute can return the real exit status.
//
// Records are also persisted as JSON under Apple Container's application-support
// root (see `configure(storageDirectory:)`) because the runtime keeps no durable
// exit state of its own: after a runtime restart every snapshot is rebuilt
// stopped with no start date, and without the file each container that had
// exited reported a clean 0 it never earned (issue #20). moby checkpoints the
// same facts per container into containers/<id>/<id>.json and reloads them at
// boot (daemon/container.go); this store is the equivalent for a runtime that
// cannot supply them.
actor ContainerExitCodeStore {
    static let shared = ContainerExitCodeStore()

    /// One recorded exit. `docker ps` renders "Exited (7) 3 seconds ago" from the
    /// pair: the snapshot only carries a start time, so reading that made a container
    /// that ran for hours report its whole runtime as its age.
    struct ExitRecord: Codable, Sendable {
        var code: Int32
        var finishedAt: Date
    }

    private var records: [String: ExitRecord] = [:]
    private var waiters: [String: [CheckedContinuation<Int32, Never>]] = [:]
    private var cancellableWaiters: [String: [UUID: (baseline: Int?, continuation: CheckedContinuation<Int32, Error>)]] = [:]
    private var fileURL: URL?
    private let log = Logger(label: "socktainer.container-exit-codes")

    /// Loads exits recorded by earlier daemon lifetimes from `storageDirectory`
    /// (Apple Container's application-support root), the arrangement
    /// `RestartPolicyOverrideStore` uses. A missing file or undecodable contents
    /// degrade to whatever is already held — a daemon that cannot remember an
    /// exit must still boot, and those containers then read as `unknownExitCode`.
    ///
    /// Entries already held win over the file's: in production this runs once at
    /// boot over an empty store, and the direction only matters so a repeated
    /// call cannot discard live state.
    func configure(storageDirectory: URL) {
        let url = storageDirectory.appendingPathComponent("socktainer-container-exit-codes.json")
        fileURL = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let loaded = try JSONDecoder().decode([String: ExitRecord].self, from: Data(contentsOf: url))
            for (id, record) in loaded where records[id] == nil {
                records[id] = record
            }
        } catch {
            log.error("could not load container exit codes from \(url.path) — exits recorded by earlier runs read as unknown: \(error)")
        }
    }

    private var generations: [String: Int] = [:]
    private var startClears: [String: UUID] = [:]
    /// The code `remove` cleared for a start, which a failed start may keep (`recordFailedStart`).
    private var cleared: [String: Int32] = [:]

    /// Returns the current exit-code generation token for `id`.
    func currentGeneration(id: String) -> Int {
        generations[id, default: 0]
    }

    /// Records `code` only when `generation` still matches the active run for `id`.
    @discardableResult
    func set(id: String, code: Int32, generation: Int) -> Bool {
        guard generations[id, default: 0] == generation else { return false }
        set(id: id, code: code)
        return true
    }

    func set(id: String, code: Int32) {
        set(id: id, record: ExitRecord(code: code, finishedAt: Date()))
    }

    private func set(id: String, record: ExitRecord) {
        records[id] = record
        startClears.removeValue(forKey: id)
        let code = record.code
        persist()
        cleared.removeValue(forKey: id)
        // Resume anyone awaiting this container's exit code (e.g. the die-event observer),
        // delivering the authoritative recorded value rather than a timed-poll fallback.
        if let pending = waiters.removeValue(forKey: id) {
            for continuation in pending { continuation.resume(returning: code) }
        }
        if let pending = cancellableWaiters[id] {
            for (token, waiter) in pending where waiter.baseline != generations[id, default: 0] {
                cancellableWaiters[id]?.removeValue(forKey: token)
                waiter.continuation.resume(returning: code)
            }
            if cancellableWaiters[id]?.isEmpty == true { cancellableWaiters.removeValue(forKey: id) }
        }
    }

    @TaskLocal static var recoveryStart: UUID?

    struct RecoveryExitSnapshot: Sendable {
        let attempt: UUID
        fileprivate let records: [String: ExitRecord]
        fileprivate let generations: [String: Int]
    }

    func recoveryExitSnapshot(nativeId: String, hexId: String) -> RecoveryExitSnapshot {
        let ids = Set([nativeId, hexId])
        let fallback = records[nativeId] ?? records[hexId]
        return RecoveryExitSnapshot(
            attempt: UUID(),
            records: ids.reduce(into: [:]) { $0[$1] = records[$1] ?? fallback },
            generations: ids.reduce(into: [:]) { $0[$1] = currentGeneration(id: $1) }
        )
    }

    func restoreAfterFailedRecoveryStart(_ snapshot: RecoveryExitSnapshot, nativeId: String, legacyCode: Int32?) {
        guard
            snapshot.generations.allSatisfy({ id, before in
                let current = currentGeneration(id: id)
                return current == before || (current == before + 1 && startClears[id] == snapshot.attempt)
            })
        else { return }

        for (id, record) in snapshot.records where records[id] == nil {
            set(id: id, record: record)
        }
        if snapshot.records.isEmpty, let legacyCode, legacyCode >= 0 {
            restoreIfMissing(id: nativeId, code: legacyCode)
        }
    }

    /// A recovery attempt can undo its own clear. A delete or another lifecycle change cannot be undone.
    @discardableResult
    func clearForStart(nativeId: String, hexId: String) -> Int {
        for id in Set([nativeId, hexId]) {
            remove(id: id)
            startClears[id] = Self.recoveryStart
        }
        return currentGeneration(id: nativeId)
    }

    func restoreIfMissing(id: String, code: Int32) {
        guard records[id] == nil else { return }
        set(id: id, code: code)
    }

    /// A wait owned by an HTTP request must release its continuation on cancellation.
    func waitForCodeCancellable(id: String, after baseline: Int? = nil) async throws -> Int32 {
        try Task.checkCancellation()
        if let code = get(id: id, after: baseline) { return code }
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    cancellableWaiters[id, default: [:]][token] = (baseline, continuation)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id, token: token) }
        }
    }

    private func cancelWaiter(id: String, token: UUID) {
        let waiter = cancellableWaiters[id]?.removeValue(forKey: token)
        if cancellableWaiters[id]?.isEmpty == true { cancellableWaiters.removeValue(forKey: id) }
        waiter?.continuation.resume(throwing: CancellationError())
    }

    func get(id: String) -> Int32? {
        records[id]?.code
    }

    func get(id: String, fallback: String) -> Int32? {
        records[id]?.code ?? records[fallback]?.code
    }

    /// For `condition=next-exit`: the generation of a code already recorded when the wait
    /// begins, which belongs to an earlier run; nil when none is recorded.
    func nextExitBaseline(id: String) -> Int? {
        records[id]?.code == nil ? nil : generations[id, default: 0]
    }

    /// The recorded code, unless it is the one `baseline` (from `nextExitBaseline`) marks as
    /// an earlier run's and no new run has started since.
    func get(id: String, after baseline: Int?) -> Int32? {
        if let baseline, generations[id, default: 0] == baseline { return nil }
        return records[id]?.code
    }

    func remove(id: String) {
        startClears.removeValue(forKey: id)
        if let code = records.removeValue(forKey: id)?.code { cleared[id] = code }
        generations[id, default: 0] += 1
        persist()
    }

    /// Drops everything recorded for `id`: a new container reusing a deleted one's name gets
    /// its native id, and must not report that container's exit code.
    func forget(id: String) {
        startClears.removeValue(forKey: id)
        records.removeValue(forKey: id)
        persist()
        cleared.removeValue(forKey: id)
        generations[id, default: 0] += 1
    }

    /// Records a failed start's exit code as moby's `containerStart` does: 127 and 126 always,
    /// a generic failure only over no earlier code or 0, else the earlier code stays. Opens a
    /// new generation, so a `next-exit` wait that began before the start returns, and a late
    /// waiter of an earlier run cannot overwrite it. Returns the recorded code, or nil when a
    /// newer start has opened a generation since `generation` was read.
    func recordFailedStart(id: String, code: Int32, generation: Int) -> Int32? {
        guard generations[id, default: 0] == generation else { return nil }
        let earlier = records[id]?.code ?? cleared[id]
        // Not the wait-failure sentinel (-1): it stands for an unknown code, as 128 does.
        let kept = code == ContainerStartRoute.unknownExitCode ? earlier.flatMap { $0 > 0 ? $0 : nil } : nil
        let recorded = kept ?? code
        generations[id, default: 0] += 1
        set(id: id, code: recorded)
        return recorded
    }

    /// Re-keys a recorded exit, preserving the code and finish time exactly. A
    /// rename here recreates the container under a new native name (and, without
    /// a stored Docker id, a new derived one), but it is the same container to
    /// the client — moby keeps `State` through a rename because the id does not
    /// change — so the record must follow it rather than be dropped.
    func moveRecord(from oldId: String, to newId: String) {
        guard oldId != newId, let record = records.removeValue(forKey: oldId) else { return }
        records[newId] = record
        persist()
    }

    func finishTime(id: String) -> Date? {
        records[id]?.finishedAt
    }

    /// The exit code to report for a container that finished running with no code on
    /// record — it exited while this daemon was down, or before exits were persisted.
    /// Docker's schema has no null `State.ExitCode` (moby marshals an int, zero-valued
    /// at 0 — container/state.go), so "unknown" has to borrow a number:
    ///
    ///   - -1 lies outside the 0-255 a process exit status can carry, so it can never
    ///     be read back as a code the container actually exited with;
    ///   - it is non-zero, so a "did it succeed" check reads it as the failure the exit
    ///     may well have been — reporting 0 here is what made a crashed service inspect
    ///     as cleanly exited (issue #20).
    ///
    /// Same value as `waitFailureSentinel`, the in-lifetime variant of "could not
    /// determine the code".
    static let unknownExitCode: Int32 = -1

    /// Suspends until the exit code for `id` is recorded, returning the exact recorded value.
    /// If a code is already present it returns immediately. This avoids the grace-poll/`?? 0`
    /// race that `wait(condition:)` is subject to under load — the recorder calls `set(id:)`
    /// with the real code once the init process exits, which resumes the waiter deterministically.
    func waitForCode(id: String) async -> Int32 {
        if let code = records[id]?.code { return code }
        return await withCheckedContinuation { continuation in
            waiters[id, default: []].append(continuation)
        }
    }

    /// Sentinel recorded when the init process's exit code could not be obtained after retries.
    /// Distinguishes "wait failed" from a genuine exit code of 0.
    static let waitFailureSentinel: Int32 = -1

    /// Resolves a process's exit code with bounded retry before it is recorded.
    ///
    /// `ClientProcess.wait()` is an XPC round-trip to the Apple Container daemon; under
    /// concurrent load (many containers exiting at once) that round-trip can throw a transient
    /// connection error. The previous recorder collapsed any such throw into `?? 0`, recording
    /// a fake exit code of 0 that then surfaced in the container `die` event (issue #90:
    /// expected 7, observed 0). Retrying the wait yields the authoritative code; a process that
    /// has already exited answers the re-issued wait immediately. After `maxAttempts` failures we
    /// record `waitFailureSentinel` so observers can tell a failed wait from a real exit-0.
    static func resolveExitCode(
        maxAttempts: Int = 5,
        retryDelayNs: UInt64 = 100_000_000,
        logger: Logger? = nil,
        wait: () async throws -> Int32
    ) async -> Int32 {
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try await wait()
            } catch {
                logger?.warning("exit-code wait() threw on attempt \(attempt)/\(maxAttempts): \(error)")
                if attempt >= maxAttempts { return waitFailureSentinel }
                if retryDelayNs > 0 { try? await Task.sleep(nanoseconds: retryDelayNs) }
            }
        }
    }

    /// Records the exit of a container's init process under its native id, once `wait` answers.
    /// Records the code only while `generation` is still the active run for `id`.
    static func recordExit(id: String, generation: Int, logger: Logger? = nil, wait: () async throws -> Int32) async {
        let code = await resolveExitCode(logger: logger, wait: wait)
        await shared.set(id: id, code: code, generation: generation)
    }

    private func persist() {
        guard let fileURL else { return }
        do {
            try JSONEncoder().encode(records).write(to: fileURL, options: .atomic)
        } catch {
            log.error("could not persist container exit codes to \(fileURL.path) — codes are in effect but will not survive a daemon restart: \(error)")
        }
    }
}

protocol ClientContainerProtocol: Sendable {
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot]
    /// Every container of the runtime, as the runtime lists it: DNS sidecars and plugin-owned
    /// containers included, no filter. For checks of the runtime's own names.
    func listEveryRuntimeContainer() async throws -> [ContainerSnapshot]
    func getContainer(id: String) async throws -> ContainerSnapshot?
    func enforceContainerRunning(container: ContainerSnapshot) throws

    func prepareForStart(container: ContainerSnapshot) async throws
    func start(id: String, detachKeys: String?) async throws
    func stop(id: String, signal: String?, timeout: Int?) async throws
    func restart(id: String, signal: String?, timeout: Int?) async throws
    func kill(id: String, signal: String?) async throws
    func delete(id: String) async throws
    func rename(id: String, newName: String) async throws
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64)
}

enum ClientContainerError: Error {
    case notFound(id: String)
    case notRunning(id: String)
    /// A restart whose start failed; `stopped`: it stopped a running container first.
    case startFailed(underlying: any Error, stopped: Bool)
    case ambiguousId(reference: String, matches: [String])
    case unsupportedCondition(ContainerWaitCondition)
    case invalidName(String)
    case nameConflict(String)
    case renameRequiresUnstarted(id: String)
}

extension ClientContainerProtocol {
    /// For fakes that hold only Docker-visible containers.
    func listEveryRuntimeContainer() async throws -> [ContainerSnapshot] {
        try await list(showAll: true, filters: [:])
    }
}

/// Runs a lifecycle operation behind a durable intent, so a failed runtime call
/// never leaves recovery with a pending stop/remove and a successful one is
/// always marked complete. Keeping this in one place lets tests exercise the
/// exact production path without an injectable fake runtime client.
enum LifecycleIntent {
    static func run<T>(
        hexId: String,
        store: RestartPolicyOverrideStore = .shared,
        record: () async -> Void,
        operation: () async throws -> T,
        complete: () async -> Void
    ) async throws -> T {
        await record()
        do {
            let value = try await operation()
            await complete()
            return value
        } catch {
            try? await store.clearPendingAction(id: hexId)
            throw error
        }
    }
}

struct ClientContainerService: ClientContainerProtocol {
    private let containerClient = ReconnectingContainerClient(makeClient: { ContainerClient() })

    func listEveryRuntimeContainer() async throws -> [ContainerSnapshot] {
        try await containerClient.withClient { try await $0.list() }
    }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] {
        let allContainers = Self.withoutDNSSidecars(try await containerClient.withClient { try await $0.list() })
        return Self.listing(allContainers, showAll: showAll, filters: filters)
    }

    /// The `list(showAll:filters:)` result for `allContainers`, DNS sidecars already removed.
    static func listing(_ allContainers: [ContainerSnapshot], showAll: Bool, filters: [String: [String]]) -> [ContainerSnapshot] {
        let visible = withoutPluginContainers(allContainers, unlessLabelFilters: filters["label"])
        let running = showAll ? visible : visible.filter { $0.status == .running }
        return applyFilters(running, filters: filters, allContainers: allContainers)
    }

    static func withoutDNSSidecars(_ snapshots: [ContainerSnapshot]) -> [ContainerSnapshot] {
        snapshots.filter { !isDNSSidecar($0) }
    }

    /// Containers owned by an Apple Container plugin (`container k8s` cluster nodes,
    /// `container machine` VMs) are managed through that plugin, and removing one from
    /// under it breaks what it manages, so they stay out of Docker listings and prunes —
    /// much as `container ls` hides machines. A `label` filter that names the plugin
    /// label brings them back, but a prune never deletes a cluster node
    /// (`ClusterNodeGuard`). Lookups by name or ID still find them.
    static func isPluginContainer(_ snapshot: ContainerSnapshot) -> Bool {
        snapshot.configuration.labels[ResourceLabelKeys.plugin] != nil
    }

    static func withoutPluginContainers(_ snapshots: [ContainerSnapshot], unlessLabelFilters labelFilters: [String]?) -> [ContainerSnapshot] {
        guard !namesPluginLabel(labelFilters ?? []) else { return snapshots }
        return snapshots.filter { !isPluginContainer($0) }
    }

    /// Whether any `key`, `key=value` or `key!=value` label filter has the plugin label as its key.
    static func namesPluginLabel(_ labelFilters: [String]) -> Bool {
        labelFilters.contains { filter in
            let key: Substring
            if let notEqual = filter.range(of: "!=") {
                key = filter[..<notEqual.lowerBound]
            } else {
                key = filter.prefix { $0 != "=" }
            }
            return key == ResourceLabelKeys.plugin
        }
    }

    static func isDNSSidecar(_ snapshot: ContainerSnapshot) -> Bool {
        snapshot.configuration.labels[NetworkDNSManager.roleLabel] == NetworkDNSManager.dnsRole
    }

    /// Applies parsed Docker container filters to a snapshot list.
    /// `allContainers` is the unfiltered set used by `before`/`since` for
    /// relative ordering; defaults to `containers` when not available.
    static func applyFilters(
        _ containers: [ContainerSnapshot],
        filters: [String: [String]],
        allContainers: [ContainerSnapshot] = []
    ) -> [ContainerSnapshot] {
        let referencePool = allContainers.isEmpty ? containers : allContainers
        var result = containers
        for (key, values) in filters {
            switch key {
            case "status":
                // `--filter status=created` has to find a container that never ran, and
                // `status=exited` must not: Compose decides what to start from this.
                result = result.filter { values.contains($0.mobyStateString) }
            case "exited":
                result = result.filter { container in
                    // A container that never ran has no exit code, and Docker
                    // does not match it on `exited=0`.
                    guard container.status == .stopped, !container.hasNeverStarted else { return false }
                    return values.contains("0") || values.isEmpty
                }
            case "label":
                result = result.filter { container in
                    let labels = container.configuration.labels
                    return values.allSatisfy { labelFilter in
                        guard let eqIdx = labelFilter.firstIndex(of: "=") else {
                            return LabelNormalization.filterContainsKey(labelFilter, in: labels)
                        }
                        let k = String(labelFilter.prefix(upTo: eqIdx))
                        let v = String(labelFilter.suffix(from: labelFilter.index(after: eqIdx)))
                        return LabelNormalization.filterValue(in: labels, forKey: k) == v
                    }
                }
            case "name":
                // Docker matches both the API name (with a leading slash)
                // and the familiar name, allowing anchored patterns for either.
                let matcher = DockerContainerNameMatcher(patterns: values)
                result = result.filter { matcher.matches($0.id) }
            case "id":
                result = result.filter { container in
                    values.contains { value in
                        container.id == value || DockerContainerID.hexId(for: container).hasPrefix(value)
                    }
                }
            case "ancestor":
                result = result.filter { values.contains($0.configuration.image.reference) }
            case "before":
                result = result.filter { container in
                    for beforeId in values {
                        if let beforeContainer = referencePool.first(where: {
                            $0.id == beforeId || $0.id.hasPrefix(beforeId)
                                || DockerContainerID.hexId(for: $0).hasPrefix(beforeId)
                        }) {
                            if let beforeTimestamp = AppleContainerTimestampResolver.containerCreationDate(beforeContainer),
                                let containerTimestamp = AppleContainerTimestampResolver.containerCreationDate(container)
                            {
                                return containerTimestamp < beforeTimestamp
                            }
                            return container.id < beforeContainer.id
                        }
                    }
                    return false
                }
            case "since":
                result = result.filter { container in
                    for sinceId in values {
                        if let sinceContainer = referencePool.first(where: {
                            $0.id == sinceId || $0.id.hasPrefix(sinceId)
                                || DockerContainerID.hexId(for: $0).hasPrefix(sinceId)
                        }) {
                            if let sinceTimestamp = AppleContainerTimestampResolver.containerCreationDate(sinceContainer),
                                let containerTimestamp = AppleContainerTimestampResolver.containerCreationDate(container)
                            {
                                return containerTimestamp > sinceTimestamp
                            }
                            return container.id > sinceContainer.id
                        }
                    }
                    return false
                }
            case "health":
                // Health filtering requires the HealthCheckManager (available in
                // ContainerListRoute). The filter is applied there after this call
                // so we skip it here to avoid a stale heuristic.
                break
            case "volume":
                result = result.filter { _ in false }
            case "expose":
                result = result.filter { container in
                    let exposedPorts = container.configuration.publishedPorts.map { "\($0.containerPort)/\($0.proto.rawValue)" }
                    return values.allSatisfy { port in exposedPorts.contains { $0.contains(port) } }
                }
            case "isolation":
                result = result.filter { container in
                    let isolation = container.configuration.platform.os == "linux" ? "process" : "hyperv"
                    return values.contains(isolation)
                }
            case "is-task":
                result = result.filter { container in
                    let isTask = container.configuration.labels["com.docker.swarm.task.id"] != nil
                    return values.contains(isTask ? "true" : "false")
                }
            case "network":
                result = result.filter { container in
                    let networkNames = container.networks.map { $0.network }
                    return values.allSatisfy { networkNames.contains($0) }
                }
            case "publish":
                result = result.filter { container in
                    let publishedPorts = container.configuration.publishedPorts.map { "\($0.hostPort):\($0.containerPort)" }
                    return values.allSatisfy { portMapping in publishedPorts.contains { $0.contains(portMapping) } }
                }
            default:
                continue
            }
        }
        return result
    }

    func getContainer(id: String) async throws -> ContainerSnapshot? {
        // A pre-start injection briefly removes the native container. Keep
        // lookups (including /start's lookup) outside that replacement window.
        try await Self.preStartInjectionAdmission.withSlot {
            try await self.getContainerWithoutPreparationWait(id: id)
        }
    }

    private func getContainerWithoutPreparationWait(id: String) async throws -> ContainerSnapshot? {
        let sanitizedId = ContainerNameUtility.sanitize(id)
        do {
            let snapshot = try await containerClient.withClient { try await $0.get(id: sanitizedId) }
            return Self.isDNSSidecar(snapshot) ? nil : snapshot
        } catch let error as ContainerizationError where error.code == .notFound {
            // The reference may be a Docker-shaped hex ID, or a truncated
            // prefix of one fed back from `docker ps` output; resolve it
            // against the derived IDs of all containers. Use the original
            // unsanitized reference: sanitize() mangles 64-char hex IDs into
            // non-hex strings (containing "-"), which breaks hex prefix matching.
            let allContainers = Self.withoutDNSSidecars(try await containerClient.withClient { try await $0.list() })
            let entries = allContainers.map { (nativeId: $0.id, hexId: DockerContainerID.hexId(for: $0)) }
            switch DockerContainerID.resolve(reference: id, entries: entries) {
            case .match(let nativeId):
                return allContainers.first { $0.id == nativeId }
            case .ambiguous(let matches):
                throw ClientContainerError.ambiguousId(reference: id, matches: matches)
            case .none:
                // A rename recreates the container under a new id, retiring its Docker ID.
                // Clients keep using the id they inspected — Compose deletes the moved-aside
                // container by it — so a retired id resolves to the container it became.
                guard let renamed = await ContainerRenameMap.shared.nativeId(forRetiredHexId: id) else {
                    return nil
                }
                return allContainers.first { $0.id == renamed }
            }
        }
    }

    func enforceContainerRunning(container: ContainerSnapshot) throws {
        guard container.status == .running else {
            throw ClientContainerError.notRunning(id: container.id)
        }
    }

    // Apple Container's Virtualization.framework has been observed to fail to service
    // virtio-net queues promptly (guest kernel NETDEV WATCHDOG timeouts cascading into
    // DNS/connect failures, and in the worst case a guest kernel panic) when many VMs boot
    // or tear down at once — e.g. `docker compose up`/`down` firing many concurrent
    // create+start or stop calls. start/stop/restart all hold a VMLifecycleAdmission slot for
    // their full VM-transition duration; excess calls queue rather than piling onto the storm.

    func start(id: String, detachKeys: String?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }

        if container.status == .running {
            return
        }

        try await VMLifecycleAdmission.shared.withSlot {
            try await self.startInternal(container: container)
        }
    }

    /// Rebuild a container so it carries the files copied into it before it was
    /// ever started.
    ///
    /// There is no API to add a mount to a container that already exists, so the
    /// only way to put the files where the guest will see them is to create it
    /// again with the mounts included. The name is kept, and the creation
    /// timestamp travels in a label, so the id the client holds does not change.
    private static let preStartInjectionAdmission = VMLifecycleAdmission(limit: 1)

    func prepareForStart(container: ContainerSnapshot) async throws {
        let staged = try await PreStartInjectionStore.shared.mounts(containerId: container.id)
        guard !staged.isEmpty else { return }

        try await Self.preStartInjectionAdmission.withSlot {
            try await Self.prepareRefreshed(
                id: container.id,
                current: { try await self.getContainerWithoutPreparationWait(id: $0) },
                rebuild: { try await self.applyPreStartInjections(container: $0, staged: staged) })
        }
    }

    /// The part of the preparation under the gate. Docker can issue /start while attach is
    /// preparing the same container, so the container is looked up again here: a stale snapshot
    /// cannot recreate it twice.
    static func prepareRefreshed(
        id: String,
        current: (String) async throws -> ContainerSnapshot?,
        rebuild: (ContainerSnapshot) async throws -> Void
    ) async throws {
        guard let refreshed = try await current(id) else {
            throw ClientContainerError.notFound(id: id)
        }
        guard refreshed.status == .stopped else { return }
        // A node can take the name before this lookup; it is never rebuilt.
        try ClusterNodeGuard.refuse(refreshed)
        try await rebuild(refreshed)
    }

    /// The mounts for a container rebuilt to carry `staged`, or nil when every staged file
    /// is already mounted. A staged file never replaces a mount the client asked for, but
    /// it does replace the generated `/.dockerenv` marker. Destinations are compared
    /// normalized, so a client mount at `/.dockerenv/` still counts as `/.dockerenv`.
    static func mountsWithPreStartInjections(_ mounts: [Filesystem], staged: [Filesystem]) -> [Filesystem]? {
        let mounts = DockerEnvFile.yielding(mounts, to: staged)
        let existing = Set(mounts.map { DockerEnvFile.normalized($0.destination) })
        let additions = staged.filter { !existing.contains(DockerEnvFile.normalized($0.destination)) }
        guard !additions.isEmpty else { return nil }
        return mounts + additions
    }

    private func applyPreStartInjections(container: ContainerSnapshot, staged: [Filesystem]) async throws {
        var configuration = container.configuration
        guard let mounts = Self.mountsWithPreStartInjections(configuration.mounts, staged: staged) else { return }
        configuration.mounts = mounts
        let rebuilt = configuration

        let kernel = try await ClientKernel.getDefaultKernel(for: .current)
        let options = await PreStartInjectionStore.shared.createOptions(containerId: container.id)

        try await containerClient.withClient { try await $0.delete(id: container.id, force: true) }
        do {
            try await containerClient.withClient {
                try await $0.create(configuration: rebuilt, options: options, kernel: kernel)
            }
        } catch {
            // The container is gone and could not be put back. Say so plainly:
            // a client told only that start failed would look everywhere else.
            throw ClientContainerError.notFound(id: container.id)
        }
    }

    private func startInternal(container: ContainerSnapshot) async throws {
        // A client that attached before this start (`docker run`, `docker start -a`, attached
        // `docker compose up`) parked its pipes; boot with them so its stream gets the output.
        // Claimed before anything can fail, so every failure below reaches the waiting attach.
        try ClusterNodeGuard.refuse(container)
        let finishVolumeStart = VolumeImageWrites.beginStart(id: container.id)
        defer { finishVolumeStart() }
        let attached = await PendingAttachStart.shared.claim(containerId: container.id)
        let hexContainerId = DockerContainerID.hexId(for: container)

        do {
            try await prepareForStart(container: container)
            try DockerEnvFile.restore(for: container.configuration.mounts)
        } catch {
            if let attached {
                attached.closeAll()
                await PendingAttachStart.shared.finish(containerId: container.id, result: .failure(error))
            }
            throw error
        }

        let process: ClientProcess
        do {
            try? await RestartPolicyOverrideStore.shared.recordStartIntent(id: hexContainerId)
            process = try await containerClient.withBootstrapStdio(attached) { client, stdio in
                try await client.bootstrap(id: container.id, stdio: stdio)
            }
        } catch {
            if attached != nil {
                await PendingAttachStart.shared.finish(containerId: container.id, result: .failure(error))
            }
            // A container that is already booted was started by an earlier request.
            if Self.isAlreadyStarted(error) { return }
            throw error
        }

        let codeGeneration: Int
        do {
            // Clear any exit code recorded by a previous run of this container so
            // /wait blocks for the new init process rather than immediately
            // returning the stale code (e.g. after a restart). Both keys: the monitor records under
            // the native id and the Docker-shaped hex id, and readers fall back from one to the
            // other — leaving the hex entry behind let a restarted container report its previous
            // run's exit code until the new one finished.
            codeGeneration = await ContainerExitCodeStore.shared.clearForStart(nativeId: container.id, hexId: hexContainerId)
            try await ExtraHostsFile.refresh(containerId: container.id)
            try await process.start()
            try? await RestartPolicyOverrideStore.shared.recordStarted(id: hexContainerId)
            // An automatic restart (the restart-policy observer marks the instance
            // pending before it calls start) must spend one unit of the same durable
            // budget instead of resetting it, so the retry count survives this daemon.
            if await ContainerRestartState.shared.isPendingRestart(id: container.id) {
                let attempt = await ContainerRestartState.shared.count(id: container.id)
                try? await RestartPolicyOverrideStore.shared.recordRestarted(id: hexContainerId, attempt: attempt)
            }
        } catch {
            if let attached {
                attached.closeAfterHandoff()
                await PendingAttachStart.shared.finish(containerId: container.id, result: .failure(error))
            }
            if Self.isAlreadyStarted(error) { return }
            throw error
        }

        if attached != nil {
            // The attach stream takes it from here, including recording the exit code.
            await PendingAttachStart.shared.finish(containerId: container.id, result: .success(process))
            return
        }

        // Wait for the init process in the background so we can capture its
        // real exit code without blocking the /start response.
        let containerId = container.id
        let exitLogger = Logger(label: "socktainer.exitcode")
        Task.detached {
            // A newer run of this container may have started while the wait was in
            // flight; its exit code must not be clobbered by this run's late one.
            await ContainerExitCodeStore.recordExit(id: containerId, generation: codeGeneration, logger: exitLogger) {
                try await process.wait()
            }
        }
    }

    private static func isAlreadyStarted(_ error: Error) -> Bool {
        let errorMessage = error.localizedDescription
        return errorMessage.contains("booted") || errorMessage.contains("expected to be in created state")
    }

    func stop(id: String, signal: String?, timeout: Int?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        let hexId = DockerContainerID.hexId(for: container)

        try ClusterNodeGuard.refuse(container)
        try await LifecycleIntent.run(
            hexId: hexId,
            record: {
                try? await RestartPolicyOverrideStore.shared.recordStopIntent(
                    id: hexId, hasStarted: container.status == .running || container.status == .stopping)
            },
            operation: {
                try await Self.withExplicitStop(id: container.id) {
                    try await self.stopInternal(container: container, signal: signal, timeout: timeout)
                }
            },
            complete: { try? await RestartPolicyOverrideStore.shared.recordStopped(id: hexId) }
        )
    }

    static func withExplicitStop(id: String, operation: @Sendable () async throws -> Void) async throws {
        // Mark before issuing the request: a stop that throws because the VM already died
        // on its own should still suppress restart-policy auto-restart for that exit.
        await ContainerRestartState.shared.markExplicitlyStopped(id: id)
        try await VMLifecycleAdmission.shared.withSlot {
            try await operation()
        }
    }

    private func stopInternal(container: ContainerSnapshot, signal: String?, timeout: Int?) async throws {
        let signal = signal ?? "SIGTERM"
        let options = ContainerStopOptions(timeoutInSeconds: Int32(timeout ?? 5), signal: signal)
        try await Self.stopPreservingExitCode(
            signal: signal,
            timeout: .seconds(timeout ?? 5),
            sendSignal: { signal in
                try await self.containerClient.withClient { try await $0.kill(id: container.id, signal: signal) }
            },
            waitForExit: { try await ContainerExitCodeStore.shared.waitForCodeCancellable(id: container.id) },
            stop: { try await containerClient.withClient { try await $0.stop(id: container.id, opts: options) } }
        )
    }

    static func stopPreservingExitCode(
        signal: String,
        timeout: Duration,
        sendSignal: @escaping @Sendable (String) async throws -> Void,
        waitForExit: @escaping @Sendable () async throws -> Int32,
        stop: @Sendable () async throws -> Void
    ) async throws {
        // Apple's stop API removes the wait endpoint during VM cleanup.
        // Let the exit recorder finish before that endpoint is removed.
        do {
            try await sendSignal(signal)
        } catch {
            try await stop()
            return
        }
        await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try await waitForExit()
            }
            if timeout >= .zero {
                group.addTask {
                    try await Task.sleep(for: timeout)
                    try? await sendSignal("SIGKILL")
                    try await Task.sleep(for: .seconds(1))
                }
            }
            _ = try? await group.next()
            group.cancelAll()
        }
        try await stop()
    }

    func kill(id: String, signal: String?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }

        guard container.status == .running else {
            throw ClientContainerError.notRunning(id: container.id)
        }

        let signal = signal ?? "SIGKILL"
        let hexId = DockerContainerID.hexId(for: container)

        try await LifecycleIntent.run(
            hexId: hexId,
            record: {
                try? await RestartPolicyOverrideStore.shared.recordStopIntent(id: hexId, hasStarted: true)
                await ContainerRestartState.shared.markExplicitlyStopped(id: container.id)
            },
            operation: {
                try await containerClient.withClient { try await $0.kill(id: container.id, signal: signal) }
            },
            complete: {
                try? await RestartPolicyOverrideStore.shared.recordStopped(id: hexId)
            }
        )
    }

    func restart(id: String, signal: String?, timeout: Int?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }

        try ClusterNodeGuard.refuse(container)
        let wasRunning = container.status == .running
        if wasRunning {
            await ContainerRestartState.shared.markExplicitlyStopped(id: container.id)
        }

        // Hold a single slot across stop+start: acquiring separately would let other queued
        // work run in between, leaving the container stopped longer than necessary.
        try await VMLifecycleAdmission.shared.withSlot {
            if wasRunning {
                try await self.stopInternal(container: container, signal: signal, timeout: timeout)
            }
            do {
                try await self.startInternal(container: container)
            } catch {
                throw ClientContainerError.startFailed(underlying: error, stopped: wasRunning)
            }
        }
    }

    func delete(id: String) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        try ClusterNodeGuard.refuse(container)
        try await Self.removeInstance(hexId: DockerContainerID.hexId(for: container), nativeId: container.id) {
            try await containerClient.withClient { try await $0.delete(id: container.id) }
        }
        // After the delete, and by the native id: the reference a client holds may
        // be a derived Docker id, and a delete that failed leaves a container that
        // still needs its uploads.
        try await PreStartInjectionStore.shared.clear(containerId: container.id)
        ExtraHostsFile.remove(labels: container.configuration.labels)
    }

    /// Removes a container the way `delete(id:)` and `prune(filters:)` both must: the
    /// remove intent precedes the native delete, so a daemon that dies mid-delete can't
    /// let the next startup restore an instance the user asked to remove, and a
    /// successful delete forgets the container's network-connect aliases.
    static func removeInstance(
        hexId: String,
        nativeId: String,
        store: RestartPolicyOverrideStore = .shared,
        _ nativeDelete: () async throws -> Void
    ) async throws {
        try await LifecycleIntent.run(
            hexId: hexId,
            store: store,
            record: {
                try? await store.recordRemoveIntent(id: hexId)
            },
            operation: {
                try await deleteNative(nativeId: nativeId, nativeDelete)
            },
            complete: {
                await store.remove(id: hexId)
            }
        )
    }

    /// Runs the native delete, then forgets the container's network-connect aliases,
    /// before any later cleanup that can throw. A failed delete keeps them for the next start.
    static func deleteNative(nativeId: String, _ nativeDelete: () async throws -> Void) async throws {
        try await nativeDelete()
        ConnectedNetworkAliases.shared.forget(nativeId: nativeId)
    }

    /// Apple Container has no rename and identifies containers by name, so a
    /// rename rebuilds the container under the new name, the same way staged
    /// files are applied before start. Only a container that never booted can
    /// be rebuilt without losing anything: one that ran has a private rootfs
    /// the rebuild would discard. That covers Compose's recreate, which renames
    /// its freshly created replacement before starting it.
    func rename(id: String, newName: String) async throws {
        let newId = ContainerNameUtility.sanitize(newName)
        guard ManagedContainer.nameValid(newId) else {
            throw ClientContainerError.invalidName(newName)
        }
        try await Self.preStartInjectionAdmission.withSlot {
            guard let container = try await self.getContainerWithoutPreparationWait(id: id) else {
                throw ClientContainerError.notFound(id: id)
            }
            let oldId = container.id
            guard newId != oldId else { return }
            if try await self.getContainerWithoutPreparationWait(id: newId)?.id == newId {
                throw ClientContainerError.nameConflict(newId)
            }
            let rootfs = AppleContainerTimestampResolver.appSupportURL
                .appendingPathComponent("containers").appendingPathComponent(oldId)
                .appendingPathComponent("rootfs.ext4")
            guard container.status == .stopped, container.startedDate == nil,
                !FileManager.default.fileExists(atPath: rootfs.path)
            else {
                throw ClientContainerError.renameRequiresUnstarted(id: oldId)
            }

            // Keep the Docker id: clients hold it across the rename (Compose starts by it).
            // Pin the creation time too: without the label it is read from the
            // container's directory, which the rebuild replaces.
            var original = container.configuration
            let timestampLabel = AppleContainerTimestampResolver.legacyCreationTimestampLabel
            if original.labels[timestampLabel] == nil,
                let created = AppleContainerTimestampResolver.containerCreationDate(container)
            {
                original.labels[timestampLabel] = String(created.timeIntervalSince1970)
            }
            let restore = original
            var configuration = original
            configuration.id = newId
            configuration.labels[DockerContainerID.idSeedLabel] = original.labels[DockerContainerID.idSeedLabel] ?? oldId
            let renamed = configuration

            let kernel = try await ClientKernel.getDefaultKernel(for: .current)
            let options = await PreStartInjectionStore.shared.createOptions(containerId: oldId)
            // Staged files and create options move first, while the container is
            // untouched: a move that fails then fails the rename with nothing changed,
            // where moving them last would leave a renamed container without them,
            // and a retry with the same name has nothing left to rename.
            try await PreStartInjectionStore.shared.move(from: oldId, to: newId)
            do {
                try await self.containerClient.withClient { try await $0.delete(id: oldId, force: true) }
            } catch {
                try? await PreStartInjectionStore.shared.move(from: newId, to: oldId)
                throw error
            }
            do {
                try await self.containerClient.withClient {
                    try await $0.create(configuration: renamed, options: options, kernel: kernel)
                }
            } catch {
                // Put the original back so a failed rename does not lose the container.
                try? await PreStartInjectionStore.shared.move(from: newId, to: oldId)
                do {
                    try await self.containerClient.withClient {
                        try await $0.create(configuration: restore, options: options, kernel: kernel)
                    }
                } catch {
                    throw ClientContainerError.notFound(id: oldId)
                }
                throw error
            }
        }
    }

    // Poll until the container is no longer running, then return the real exit
    // code recorded by the background waiter started in start() (or by the
    // stdin-attach bootstrap path).
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        try Task.checkCancellation()
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        // Poll by the native ID; the request reference may have been a hex ID
        // or a truncated prefix of one.
        let id = container.id

        return try await Self.waitForExit(id: id, condition: condition) { id in
            do {
                // get(id:) sends an ID filter to the server before snapshots are encoded.
                return try await containerClient.withClient { try await $0.get(id: id) }
            } catch let error as ContainerizationError where error.code == .notFound {
                return nil
            }
        }
    }

    /// Wait using an already resolved native ID; the lookup is kept separate from reference resolution.
    static func waitForExit(
        id: String,
        condition: ContainerWaitCondition,
        pollIntervalNs: UInt64 = 1_000_000_000,
        lookup: @escaping @Sendable (String) async throws -> ContainerSnapshot?
    ) async throws -> RESTContainerWait {
        // `docker run` issues /wait BEFORE /start, so the container is still in
        // `.created` state when we arrive here — we must NOT treat "not running"
        // as "exited". Instead poll until the init process actually finishes and
        // its real exit code is recorded by the background waiter in start().
        // The container persists for the duration of /wait (docker removes it
        // only after /wait returns), so disappearing means a race/out-of-band
        // removal and we fall back to the recorded code (or 0).
        let baseline = condition == .nextExit ? await ContainerExitCodeStore.shared.nextExitBaseline(id: id) : nil
        switch condition {
        case .healthy:
            // ContainerWaitRoute intercepts condition=healthy and polls HealthCheckManager
            // directly — this branch in the service should never be reached in production.
            throw ClientContainerError.unsupportedCondition(.healthy)

        case .notRunning, .nextExit, .removed:
            // Wait until the init process exits and its code is recorded. For
            // `--rm` the container can be deleted the instant it exits (racing
            // the recorder), so also stop once it's gone, then grace-poll the
            // store below.
            // The store wakes this phase immediately when the recorder publishes a code.
            // Only disappearance detection needs a periodic runtime lookup. Keep removal
            // itself as the polling phase below, including when no exit code is available.
            try await withThrowingTaskGroup(of: Void.self) { group in
                defer { group.cancelAll() }
                group.addTask { _ = try await ContainerExitCodeStore.shared.waitForCodeCancellable(id: id, after: baseline) }
                group.addTask {
                    while await ContainerExitCodeStore.shared.get(id: id, after: baseline) == nil {
                        try Task.checkCancellation()
                        let current = try await lookup(id)
                        if current == nil {
                            var graceTries = 0
                            while await ContainerExitCodeStore.shared.get(id: id, after: baseline) == nil && graceTries < 30 {
                                try await Task.sleep(nanoseconds: 100_000_000)  // 100ms
                                graceTries += 1
                            }
                            break
                        }
                        try await Task.sleep(nanoseconds: pollIntervalNs)  // Snapshot fallback; exit-store notification is immediate.
                    }
                }
                _ = try await group.next()
            }

            // `removed` must block until the container is actually gone, not just
            // exited — otherwise the requested condition was never satisfied.
            if condition == .removed {
                while true {
                    try Task.checkCancellation()
                    guard try await lookup(id) != nil else { break }
                    try await Task.sleep(nanoseconds: pollIntervalNs)
                }
            }
        }

        try Task.checkCancellation()
        let code = await ContainerExitCodeStore.shared.get(id: id, after: baseline) ?? 0
        return RESTContainerWait(statusCode: Int64(code))
    }

    /// The containers `prune(filters:)` deletes from `allContainers`, DNS sidecars already removed.
    static func pruneCandidates(_ allContainers: [ContainerSnapshot], filters: [String: [String]]) -> [ContainerSnapshot] {
        // A label filter can bring back plugin containers, but never a node of a Kubernetes cluster.
        var containersToDelete: [ContainerSnapshot] = withoutPluginContainers(allContainers, unlessLabelFilters: filters["label"])
            .filter { $0.status == .stopped && !ClusterNodeGuard.isNode($0) }

        for (key, values) in filters {
            switch key {
            case "until":
                containersToDelete = containersToDelete.filter { container in
                    guard let creationDate = AppleContainerTimestampResolver.containerCreationDate(container) else {
                        // If label is not present or invalid, don't prune
                        return false
                    }

                    for timestamp in values {
                        let untilDate: Date?
                        let dateFormatter = ISO8601DateFormatter()
                        if let date = dateFormatter.date(from: timestamp) {
                            untilDate = date
                        } else if let unixTimestamp = TimeInterval(timestamp) {
                            untilDate = Date(timeIntervalSince1970: unixTimestamp)
                        } else {
                            untilDate = nil
                        }

                        if let untilDate = untilDate {
                            if creationDate < untilDate {
                                return true  // Prune if created before the 'until' timestamp
                            }
                        }
                    }
                    return false
                }
            case "label":
                containersToDelete = containersToDelete.filter { container in
                    let labels = container.configuration.labels
                    return values.allSatisfy { labelFilter in
                        if labelFilter.contains("!=") {
                            if let eqIdx = labelFilter.range(of: "!=") {
                                let key = String(labelFilter.prefix(upTo: eqIdx.lowerBound))
                                let suffix = String(labelFilter.suffix(from: eqIdx.upperBound))
                                guard suffix.isEmpty else {
                                    return LabelNormalization.filterValue(in: labels, forKey: key) != suffix
                                }
                                return !LabelNormalization.filterContainsKey(key, in: labels)
                            }
                            return false
                        } else if labelFilter.contains("=") {
                            if let eqIdx = labelFilter.firstIndex(of: "=") {
                                let k = String(labelFilter.prefix(upTo: eqIdx))
                                let v = String(labelFilter.suffix(from: labelFilter.index(after: eqIdx)))
                                return LabelNormalization.filterValue(in: labels, forKey: k) == v
                            }
                            return false
                        } else {
                            return LabelNormalization.filterContainsKey(labelFilter, in: labels)
                        }
                    }
                }
            default:
                continue
            }
        }
        return containersToDelete
    }

    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) {
        let allContainers = Self.withoutDNSSidecars(try await containerClient.withClient { try await $0.list() })
        let containersToDelete = Self.pruneCandidates(allContainers, filters: filters)

        // NOTE: Apple container doesn't return the size of the container, only the
        //       image descriptor size (manifest) is logged.
        //       Perhaps we should fetch the image size ourselves.
        let spaceReclaimed: Int64 = 0

        let deletedIds = await Self.deleteCandidates(
            containersToDelete,
            current: { id in try await containerClient.withClient { try await $0.get(id: id) } },
            delete: { container in
                try await Self.removeInstance(hexId: DockerContainerID.hexId(for: container), nativeId: container.id) {
                    try await containerClient.withClient { try await $0.delete(id: container.id) }
                }
                // Pruning reclaims a container, so it reclaims what was staged for
                // it too: those files are whatever a client uploaded, secrets
                // included.
                try await PreStartInjectionStore.shared.clear(containerId: container.id)
                ExtraHostsFile.remove(labels: container.configuration.labels)
            })

        return (deletedContainers: deletedIds, spaceReclaimed: spaceReclaimed)
    }

    /// Deletes each prune candidate and returns the names of those deleted. A candidate whose
    /// delete fails is left out, and the prune goes on. So is a candidate that is a node of a
    /// Kubernetes cluster when its delete starts: a node can take the name after the listing.
    /// Only a lookup that shows a node skips a candidate; a failed lookup does not.
    static func deleteCandidates(
        _ candidates: [ContainerSnapshot],
        current: (String) async throws -> ContainerSnapshot?,
        delete: (ContainerSnapshot) async throws -> Void
    ) async -> [String] {
        var deleted: [String] = []
        for candidate in candidates {
            if let container = try? await current(candidate.id), ClusterNodeGuard.isNode(container) { continue }
            do {
                try await delete(candidate)
                deleted.append(candidate.id)
            } catch {
                continue
            }
        }
        return deleted
    }
}
