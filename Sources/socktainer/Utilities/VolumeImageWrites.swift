import ContainerResource
import Foundation
import Logging
import Synchronization

/// The host-side writes to volume images that a container create makes: the copy-up, and nothing
/// else. It happens after the native create has succeeded, so a create that the runtime refuses
/// changes no volume.
///
/// Every mount without `nocopy` is a copy-up candidate, in the order of the request (Binds, then
/// Mounts, then the image's declared volumes, as on 166bbd5). Each candidate is judged again by
/// `VolumeImageEligibility` right before its write: a volume that an earlier candidate filled is
/// skipped, and one that an earlier candidate left empty gets the next. The copy-up builds a new
/// image with what the container's image has at the mount path (nothing when the path is absent),
/// without `/lost+found`. A mount with `nocopy` is never a candidate: the volume is not touched
/// for it, as in Docker.
///
/// Copy-up serializes the decision and replacement for each backing image. It checks for
/// active users after native create and again before replacement, and skips writes when
/// the container list is unavailable. A volume that holds data is left without a warning.
enum VolumeImageWrites {
    private actor Admission {
        private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

        func withImage<T: Sendable>(_ path: String, _ operation: @Sendable () async -> T) async -> T {
            await acquire(path)
            defer { release(path) }
            return await operation()
        }

        private func acquire(_ path: String) async {
            if waiters[path] == nil {
                waiters[path] = []
            } else {
                await withCheckedContinuation { waiters[path, default: []].append($0) }
            }
        }

        private func release(_ path: String) {
            if waiters[path]?.isEmpty == false {
                waiters[path]?.removeFirst().resume()
            } else {
                waiters.removeValue(forKey: path)
            }
        }
    }

    private static let admission = Admission()
    private static let starts = Mutex<[String: Int]>([:])

    /// The runtime can report stopped while bootstrap has the volume open.
    static func beginStart(id: String) -> @Sendable () -> Void {
        starts.withLock { $0[id, default: 0] += 1 }
        return {
            starts.withLock {
                if let count = $0[id], count > 1 {
                    $0[id] = count - 1
                } else {
                    $0.removeValue(forKey: id)
                }
            }
        }
    }

    static func isStarting(id: String) -> Bool {
        starts.withLock { $0[id] != nil }
    }

    /// An ext4 volume that the new container mounts.
    struct Volume: Equatable, Sendable {
        let name: String
        let source: String
        let destination: String
        let labels: [String: String]
        /// `nocopy` (bind option) or `VolumeOptions.NoCopy` (mount): no copy-up.
        let noCopy: Bool
    }

    /// What touches images; replaced in tests.
    protocol Writer: Sendable {
        func verdict(imagePath: String) -> VolumeImageEligibility.Verdict
        /// Copies up each mount in order, judging each again right before its write; returns why
        /// each volume that was not prepared was not, keyed by its image path.
        func copyUp(
            _ mounts: [(source: String, destination: String)], into container: ContainerSnapshot, beforeReplace: () async throws -> Void
        ) async -> [String: VolumeCopyUp.Failure]
    }

    struct Production: Writer {
        let logger: Logger
        let appRoot: URL

        func verdict(imagePath: String) -> VolumeImageEligibility.Verdict {
            VolumeImageEligibility.check(imagePath: imagePath)
        }

        func copyUp(
            _ mounts: [(source: String, destination: String)], into container: ContainerSnapshot, beforeReplace: () async throws -> Void
        ) async -> [String: VolumeCopyUp.Failure] {
            await ContainerCreateRoute.populateEmptyVolumes(mounts, for: container, appRoot: appRoot, logger: logger, beforeReplace: beforeReplace)
        }
    }

    static let listAttempts = 3
    static let listPause = Duration.milliseconds(200)

    /// Splits the `nocopy` option off a named volume's options: it is not a mount option.
    static func splitNoCopy(_ options: [String]) -> (options: [String], noCopy: Bool) {
        let kept = options.filter { $0.lowercased() != "nocopy" }
        return (kept, kept.count != options.count)
    }

    /// The `PGDATA` value of the container, when it sets one.
    static func pgdata(_ mergedEnv: [String]) -> String? {
        mergedEnv.first { $0.hasPrefix("PGDATA=") }.map { String($0.dropFirst("PGDATA=".count)) }
    }

    /// A path with its empty and `.` components dropped and `..` applied, so that `/data/`,
    /// `/data/.` and `/data` compare equal.
    static func normalised(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." {
                _ = parts.popLast()
            } else {
                parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// The text of a create warning for a volume that was not prepared. It says only what the
    /// check saw: the copy-up part only when a copy-up was wanted (`copyTo` is not empty), and the
    /// /lost+found part only when the check saw one or could not tell.
    static func notPrepared(
        _ name: String, copyTo destinations: [String], reason: String, verdict: VolumeImageEligibility.Verdict
    ) -> String {
        var missed: [String] = []
        var remedies: [String] = []
        if !destinations.isEmpty {
            missed.append("the image's files at \(destinations.joined(separator: " and ")) were not copied into it")
            remedies.append("copy those files in")
        }
        switch verdict {
        case .replaceable(hasLostFound: true):
            missed.append("its /lost+found directory was not removed")
        case .replaceable(hasLostFound: false):
            break
        case .doubtful, .holdsData:
            missed.append("a /lost+found directory, if it has one, was not removed")
        }
        if missed.count > remedies.count {
            remedies.append("run `docker run --rm -v \(name):/v busybox rmdir /v/lost+found`")
        }
        let text = "volume \"\(name)\" was not prepared (\(reason))"
        guard !missed.isEmpty else {
            return text
        }
        return text + ": " + missed.joined(separator: ", and ") + ". If the container needs "
            + (missed.count == 1 ? "this" : "either") + ", stop every container that uses the volume, then "
            + remedies.joined(separator: " or ") + ", or create and start the container that fills the volume first"
    }

    static func create(
        volumes: [Volume],
        mergedEnv: [String],
        listContainers: @Sendable () async throws -> [ContainerSnapshot],
        nativeCreate: () async throws -> ContainerSnapshot,
        writer: Writer,
        logger: Logger
    ) async throws -> (container: ContainerSnapshot, warnings: [String]) {
        let container = try await nativeCreate()

        // The volumes, in the order of their first mount.
        var order: [String] = []
        var mountsOf: [String: [Volume]] = [:]
        for volume in volumes {
            if mountsOf[volume.source] == nil {
                order.append(volume.source)
            }
            mountsOf[volume.source, default: []].append(volume)
        }

        var warnings: [String] = []
        // A relative PGDATA depends on the working directory: it is not compared.
        let pgdata = pgdata(mergedEnv).flatMap { $0.hasPrefix("/") ? normalised($0) : nil }
        for source in order {
            guard let mounts = mountsOf[source], let name = mounts.first?.name else { continue }
            let path = VolumeImageWriters.normalized(source)
            let warning: String? = await admission.withImage(path) {
                let verdict = writer.verdict(imagePath: source)
                if case .holdsData = verdict { return nil }

                let copyTo = mounts.filter { !$0.noCopy }.map(\.destination)
                guard !copyTo.isEmpty else {
                    if case .replaceable(hasLostFound: true) = verdict, let pgdata,
                        mounts.contains(where: { normalised($0.destination) == pgdata })
                    {
                        return notPrepared(name, copyTo: [], reason: "nocopy is set", verdict: verdict)
                    }
                    return nil
                }
                if case .doubtful(let reason) = verdict {
                    return notPrepared(name, copyTo: copyTo, reason: "its image could not be judged: \(reason)", verdict: verdict)
                }

                func checkUsers() async throws {
                    var list: [ContainerSnapshot]?
                    for attempt in 1...listAttempts where list == nil {
                        list = try? await listContainers()
                        if list == nil, attempt < listAttempts {
                            try? await Task.sleep(for: listPause)
                        }
                    }
                    guard let list else {
                        throw VolumeImageReplacement.Refused(reason: "the container list could not be read")
                    }
                    let named = VolumeImageWriters.named(by: list, except: container.id)
                    guard mounts.allSatisfy({ VolumeImageWriters.mayWrite(name: $0.name, source: source, named: named) }) else {
                        throw VolumeImageReplacement.Refused(reason: "another container names it and is active or starting")
                    }
                }

                do {
                    try await checkUsers()
                } catch {
                    return notPrepared(name, copyTo: copyTo, reason: String(describing: error), verdict: verdict)
                }
                let failures = await writer.copyUp(copyTo.map { (source, $0) }, into: container, beforeReplace: checkUsers)
                return failures[source].map {
                    notPrepared(name, copyTo: copyTo, reason: $0.reason, verdict: $0.verdict)
                }
            }
            if let warning { warnings.append(warning) }
        }
        for warning in warnings {
            logger.warning("[volume-prepare] \(warning)")
        }
        return (container, warnings)
    }
}
