import ContainerResource
import ContainerizationArchive
import ContainerizationEXT4
import Foundation
import Logging
import Synchronization
import SystemPackage
import Testing

@testable import socktainer

@Suite("VolumeCopyUp — Docker's copy-up onto an empty named volume")
final class VolumeCopyUpTests {
    private let logger = Logger(label: "test")

    @Test("a fresh volume counts as empty, one with contents does not")
    func recognisesAnEmptyVolume() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }

        try fixture.makeVolume()
        #expect(VolumeCopyUp.isEmpty(volumeImagePath: fixture.volume.path))

        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/seed.txt", "hello\n", mode: 0o640)
        }
        try await VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        #expect(!VolumeCopyUp.isEmpty(volumeImagePath: fixture.volume.path))
    }

    @Test("copy-up preserves recovered files inside lost+found")
    func lostAndFoundContentsAreData() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        let formatter = try EXT4.Formatter(FilePath(fixture.volume.path), blockSize: 4096, minDiskSize: 8 * 1024 * 1024)
        try fixture.writeFile(formatter, "/lost+found/recovered", "recovered", mode: 0o600)
        try formatter.close()
        #expect(!VolumeCopyUp.isEmpty(volumeImagePath: fixture.volume.path))
    }

    @Test(
        "copy-up rejects an unclean superblock and unsupported incompatible features",
        arguments: [(UInt64(0x3A), UInt8(0)), (UInt64(0x63), UInt8(0x80))])
    func unsafeSuperblockIsNotEmpty(offset: UInt64, value: UInt8) throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        let handle = try FileHandle(forWritingTo: fixture.volume)
        try handle.seek(toOffset: 1024 + offset)
        try handle.write(contentsOf: Data([value]))
        try handle.close()
        #expect(!VolumeCopyUp.isEmpty(volumeImagePath: fixture.volume.path))
    }

    @Test("create leaves an image named by another container untouched", arguments: [RuntimeStatus.running, .stopping, .unknown], [false, true])
    func createSkipsVolumeNamedByAnotherContainer(status: RuntimeStatus, matchByName: Bool) async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/seed", "seed", mode: 0o600)
        }
        let created = try makeContainerSnapshot(nativeId: "created", networks: [], labels: [:])
        let configuration = fixture.directory.appendingPathComponent("containers/created/runtime-configuration.json")
        try FileManager.default.createDirectory(at: configuration.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["containerRootFilesystem": ["source": fixture.rootfs.path]]).write(to: configuration)
        var existing = try makeContainerSnapshot(nativeId: "existing", networks: [], labels: [:], status: status)
        existing.configuration.mounts = [
            .volume(
                name: matchByName ? "volume" : "alias", format: "ext4",
                source: matchByName ? fixture.volume.path + ".other" : fixture.volume.path,
                destination: "/other", options: [], sync: .nosync
            )
        ]
        let before = try FileManager.default.attributesOfItem(atPath: fixture.volume.path)[.systemFileNumber] as? NSNumber
        await ContainerCreateRoute.populateEmptyVolumes(
            [(name: "volume", source: fixture.volume.path, destination: "/data")],
            for: created, logger: logger, appSupport: fixture.directory, listContainers: { [created, existing] }
        )
        let after = try FileManager.default.attributesOfItem(atPath: fixture.volume.path)[.systemFileNumber] as? NSNumber
        #expect(after == before)
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        #expect(!reader.exists(FilePath("/seed")))
        #expect(reader.exists(FilePath("/lost+found")))
    }

    @Test("copy-up seeds a volume with no other users, including the creating container's own mount", arguments: [false, true])
    func createSeedsEmptyVolume(includeSelf: Bool) async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeSeededRootfs()
        let created = try fixture.makeVolumeContainer(id: "created")
        let listedSelf = try fixture.makeVolumeContainer(id: "created", status: .unknown)
        let listReads = ReadCounter()
        await ContainerCreateRoute.populateEmptyVolumes(
            fixture.candidates, for: created, logger: logger, appSupport: fixture.directory,
            listContainers: {
                listReads.increment()
                return includeSelf ? [listedSelf] : []
            }
        )
        #expect(try fixture.seedContents() == Data("seed".utf8))
        #expect(listReads.count == 2, "copy-up must check for users again before replacing the image")
    }

    @Test("copy-up seeds a volume also named by a stopped container")
    func createSeedsVolumeNamedByStoppedContainer() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeSeededRootfs()
        let created = try fixture.makeVolumeContainer(id: "created")
        let stopped = try fixture.makeVolumeContainer(id: "stopped")
        await ContainerCreateRoute.populateEmptyVolumes(
            fixture.candidates, for: created, logger: logger, appSupport: fixture.directory,
            listContainers: { [created, stopped] }
        )
        #expect(try fixture.seedContents() == Data("seed".utf8))
    }

    @Test("parallel creates seed a shared fresh volume exactly once")
    func parallelCreatesSeedOnce() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeSeededRootfs()
        let first = try fixture.makeVolumeContainer(id: "first")
        let second = try fixture.makeVolumeContainer(id: "second")
        let copies = ReadCounter()
        let inCopy = Mutex(false)
        let (copyStarted, announceCopy) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (secondReady, announceSecond) = AsyncStream<Void>.makeStream()
        let logger = self.logger
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { announceCopy.finish() }
                await ContainerCreateRoute.populateEmptyVolumes(
                    fixture.candidates, for: first, logger: logger, appSupport: fixture.directory,
                    listContainers: {
                        if inCopy.withLock({ $0 }) {
                            // Keep the first copy in flight before replacement while the
                            // second request attempts admission. Neither wait pins a worker.
                            var ready = secondReady.makeAsyncIterator()
                            _ = await ready.next()
                            try await Task.sleep(for: .seconds(1))
                            inCopy.withLock { $0 = false }
                        }
                        return [first, second]
                    },
                    fileContents: { reader, path, size in
                        copies.increment()
                        inCopy.withLock { $0 = true }
                        announceCopy.yield(())
                        return VolumeCopyUp.ext4FileContents(reader, path, size)
                    }
                )
            }
            group.addTask {
                var started = copyStarted.makeAsyncIterator()
                guard await started.next() != nil else { return }
                announceSecond.finish()
                await ContainerCreateRoute.populateEmptyVolumes(
                    fixture.candidates, for: second, logger: logger, appSupport: fixture.directory,
                    listContainers: {
                        #expect(!inCopy.withLock { $0 }, "the second create listed containers during the first copy")
                        return [first, second]
                    },
                    fileContents: { reader, path, size in
                        copies.increment()
                        return VolumeCopyUp.ext4FileContents(reader, path, size)
                    }
                )
            }
        }
        #expect(copies.count == 1)
        #expect(try fixture.seedContents() == Data("seed".utf8))
    }

    @Test("copy-up keeps the original image when another container starts during the copy", arguments: [false, true])
    func createSkipsReplaceAfterAnotherContainerStarts(duringBootstrap: Bool) async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeSeededRootfs()
        let created = try fixture.makeVolumeContainer(id: "created")
        let other = try fixture.makeVolumeContainer(id: "other", status: duringBootstrap ? .stopped : .running)
        var finishStart: (() -> Void)?
        defer { finishStart?() }
        let copies = ReadCounter()
        let before = try fixture.imageInode()
        await ContainerCreateRoute.populateEmptyVolumes(
            fixture.candidates, for: created, logger: logger, appSupport: fixture.directory,
            listContainers: {
                guard copies.count != 0 else { return [created] }
                if duringBootstrap { finishStart = VolumeCopyUp.beginStart(id: other.id) }
                return [created, other]
            },
            fileContents: { reader, path, size in
                copies.increment()
                return VolumeCopyUp.ext4FileContents(reader, path, size)
            }
        )
        #expect(copies.count == 1)
        #expect(VolumeCopyUp.isEmpty(volumeImagePath: fixture.volume.path))
        #expect(try fixture.imageInode() == before)
    }

    @Test("contents, ownership and permissions arrive at the volume root")
    func copiesOwnershipAndPermissions() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        try fixture.makeRootfs { formatter in
            try formatter.create(
                path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o750),
                uid: 1000, gid: 1000)
            try fixture.writeFile(formatter, "/data/seed.txt", "hello\n", mode: 0o640, uid: 1000, gid: 1000)
        }

        try await VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        let (_, root) = try reader.stat(FilePath("/"))
        #expect(root.fullUid == 1000)
        #expect(root.fullGid == 1000)
        #expect(root.mode & 0o777 == 0o750)

        let (_, file) = try reader.stat(FilePath("/seed.txt"))
        #expect(file.fullUid == 1000)
        #expect(file.mode & 0o777 == 0o640)
        #expect(try reader.readFile(at: FilePath("/seed.txt")) == Data("hello\n".utf8))
    }

    @Test("the rebuild leaves no /lost+found behind")
    func dropsLostAndFound() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        #expect(
            try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
                .listDirectory(FilePath("/")).contains("lost+found"))

        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
        }
        try await VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let entries = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
            .listDirectory(FilePath("/"))
        #expect(!entries.contains("lost+found"))
    }

    @Test(
        "the rebuild keeps the volume's journal mode, journal size and file size",
        arguments: [
            nil,
            EXT4.JournalConfig(defaultMode: .ordered),
            EXT4.JournalConfig(size: 8 * 1024 * 1024, defaultMode: .writeback),
            EXT4.JournalConfig(defaultMode: .journal),
            EXT4.JournalConfig(),
        ])
    func keepsJournal(journal: EXT4.JournalConfig?) async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume(size: 16 * 1024 * 1024, journal: journal)
        let before = try VolumeImageLayout(fixture.volume)
        #expect(before.hasJournal == (journal != nil))

        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/seed.txt", "hello\n", mode: 0o640)
        }
        try await VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        #expect(try VolumeImageLayout(fixture.volume) == before)
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        #expect(try reader.readFile(at: FilePath("/seed.txt")) == Data("hello\n".utf8))
    }

    @Test("nested directories and symlinks survive the copy")
    func copiesTreeAndSymlinks() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try formatter.create(path: FilePath("/data/nested"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/nested/deep.txt", "deep\n", mode: 0o644)
            try formatter.create(
                path: FilePath("/data/link"), link: FilePath("/nested/deep.txt"),
                mode: EXT4.Inode.Mode(.S_IFLNK, 0o777))
        }

        // The fixture has to hold a symlink before the copy can be blamed for one.
        let sourceReader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.rootfs.path))
        #expect(try sourceReader.listDirectory(FilePath("/data")).contains("link"))

        try await VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        #expect(try reader.readFile(at: FilePath("/nested/deep.txt")) == Data("deep\n".utf8))
        let (_, link) = try reader.stat(FilePath("/link"), followSymlinks: false)
        #expect(link.isSymlink)
    }

    @Test("a file larger than one read buffer arrives whole")
    func copiesLargeFileInChunks() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        let payload = String(repeating: "abcdefgh", count: 200_000)  // 1.6 MB
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/big.bin", payload, mode: 0o644)
        }

        try await VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        #expect(try reader.readFile(at: FilePath("/big.bin")) == Data(payload.utf8))
    }

    @Test("a second name for a file stays a hard link, not a second copy")
    func copiesHardLinksAsLinks() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/original.txt", "shared\n", mode: 0o644)
            try formatter.link(link: FilePath("/data/second.txt"), target: FilePath("/data/original.txt"))
        }

        try await VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        let (firstNumber, first) = try reader.stat(FilePath("/original.txt"))
        let (secondNumber, _) = try reader.stat(FilePath("/second.txt"))
        #expect(firstNumber == secondNumber)
        #expect(first.linksCount == 2)
        #expect(try reader.readFile(at: FilePath("/second.txt")) == Data("shared\n".utf8))
    }

    @Test("an image with nothing at the mount path still yields a usable volume")
    func handlesMissingSourcePath() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/other"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
        }

        try await VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let entries = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
            .listDirectory(FilePath("/"))
        #expect(!entries.contains("lost+found"))
    }

    @Test("copying a file reads its source once per MiB, not once per 4 KiB block")
    func readsSourceOncePerMiB() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume(size: 16 * 1024 * 1024)
        let payload = blockDistinctBytes(count: 8 * 1024 * 1024)
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/lib.jar", payload, mode: 0o644)
        }
        let sourceReads = ReadCounter()

        try await VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger,
            fileContents: { reader, path, size in
                CountingStream(VolumeCopyUp.ext4FileContents(reader, path, size), counter: sourceReads)
            })

        #expect(sourceReads.count == 8)
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        #expect(try reader.readFile(at: FilePath("/lib.jar")) == payload)
    }

    @Test("files sized around the read buffer boundary arrive byte for byte")
    func copiesBufferBoundarySizesExactly() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume(size: 16 * 1024 * 1024)
        let mebibyte = 1024 * 1024
        let files: [String: Data] = [
            "empty.txt": Data(),
            "one-byte.txt": blockDistinctBytes(count: 1),
            "just-under.bin": blockDistinctBytes(count: mebibyte - 1),
            "exact.bin": blockDistinctBytes(count: mebibyte),
            "just-over.bin": blockDistinctBytes(count: mebibyte + 1),
            "several.bin": blockDistinctBytes(count: 3 * mebibyte + mebibyte / 2),
        ]
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            for (name, contents) in files {
                try fixture.writeFile(formatter, "/data/\(name)", contents, mode: 0o644)
            }
        }

        try await VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        for (name, contents) in files {
            #expect(try reader.readFile(at: FilePath("/\(name)")) == contents, "\(name)")
        }
    }

}

// MARK: - Fixture

private struct CopyUpFixture {
    let directory: URL
    let volume: URL
    let rootfs: URL

    init() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copyup-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        volume = directory.appendingPathComponent("volume.img")
        rootfs = directory.appendingPathComponent("rootfs.ext4")
    }

    var candidates: [(name: String, source: String, destination: String)] {
        [("volume", volume.path, "/data")]
    }

    func makeSeededRootfs() throws {
        try makeVolume()
        try makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try writeFile(formatter, "/data/seed", "seed", mode: 0o600)
        }
    }

    func makeVolumeContainer(id: String, status: RuntimeStatus = .stopped) throws -> ContainerSnapshot {
        var snapshot = try makeContainerSnapshot(nativeId: id, networks: [], labels: [:], status: status)
        snapshot.configuration.mounts = [
            .volume(name: "volume", format: "ext4", source: volume.path, destination: "/data", options: [], sync: .nosync)
        ]
        let configuration = directory.appendingPathComponent("containers/\(id)/runtime-configuration.json")
        try FileManager.default.createDirectory(at: configuration.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["containerRootFilesystem": ["source": rootfs.path]]).write(to: configuration)
        return snapshot
    }

    func imageInode() throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: volume.path)
        return try #require(attributes[.systemFileNumber] as? NSNumber).uint64Value
    }

    func seedContents() throws -> Data? {
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(volume.path))
        let seed = FilePath("/seed")
        return reader.exists(seed) ? try reader.readFile(at: seed) : nil
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A volume as Apple Container hands it over: empty apart from /lost+found.
    func makeVolume(size: UInt64 = 8 * 1024 * 1024, journal: EXT4.JournalConfig? = nil) throws {
        try Self.formatEmptyVolume(at: volume, size: size, journal: journal)
    }

    private static func formatEmptyVolume(at url: URL, size: UInt64, journal: EXT4.JournalConfig? = nil) throws {
        let formatter = try EXT4.Formatter(FilePath(url.path), blockSize: 4096, minDiskSize: size, journal: journal)
        try formatter.close()
    }

    func makeRootfs(_ build: (EXT4.Formatter) throws -> Void) throws {
        let formatter = try EXT4.Formatter(FilePath(rootfs.path), blockSize: 4096, minDiskSize: 32 * 1024 * 1024)
        try build(formatter)
        try formatter.close()
    }

    func writeFile(
        _ formatter: EXT4.Formatter, _ path: String, _ contents: String,
        mode: UInt16, uid: UInt32 = 0, gid: UInt32 = 0
    ) throws {
        try writeFile(formatter, path, Data(contents.utf8), mode: mode, uid: uid, gid: gid)
    }

    func writeFile(
        _ formatter: EXT4.Formatter, _ path: String, _ contents: Data,
        mode: UInt16, uid: UInt32 = 0, gid: UInt32 = 0
    ) throws {
        let stream = InputStream(data: contents)
        stream.open()
        defer { stream.close() }
        try formatter.create(
            path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, mode),
            buf: stream, uid: uid, gid: gid)
    }
}

private func blockDistinctBytes(count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 12)) })
}

private final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }

    func increment() {
        lock.withLock { value += 1 }
    }
}

private final class CountingStream: ReadableStream {
    private let base: any ReadableStream
    private let counter: ReadCounter

    init(_ base: any ReadableStream, counter: ReadCounter) {
        self.base = base
        self.counter = counter
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int {
        let read = base.read(buffer, maxLength: maxLength)
        if read > 0 { counter.increment() }
        return read
    }
}

/// What a rebuild of a volume image has to leave as it was, read straight from the superblock.
private struct VolumeImageLayout: Equatable {
    let hasJournal: Bool
    let mountOptions: UInt32
    let journalSize: UInt64
    let fileSize: UInt64

    init(_ image: URL) throws {
        let superBlock = try EXT4.EXT4Reader(blockDevice: FilePath(image.path)).superBlock
        hasJournal = superBlock.featureCompat & 0x4 != 0
        mountOptions = superBlock.defaultMountOpts
        journalSize = UInt64(superBlock.journalBlocks.15) << 32 | UInt64(superBlock.journalBlocks.16)
        let attributes = try FileManager.default.attributesOfItem(atPath: image.path)
        fileSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    }
}
