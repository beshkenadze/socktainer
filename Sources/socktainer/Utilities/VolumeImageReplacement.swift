import ContainerizationEXT4
import Foundation
import Logging
import SystemPackage

/// Replaces a volume's backing image with a new one, built beside it.
///
/// The old image is never opened for writing: the new image is formatted in a staging file in
/// the same directory and moved into place with one rename, so a failure at any step leaves the
/// old image whole. Both checks of `VolumeImageEligibility` (before the build and just before the
/// rename) must find the old image empty and clean. On an error the staging file is removed by
/// the exact path that this call made; nothing is removed by name pattern. A bridge killed during
/// a build leaves its `rebuild-<UUID>.img` beside the image.
enum VolumeImageReplacement {
    struct Refused: Error, CustomStringConvertible {
        let reason: String
        var description: String { reason }
    }

    /// Builds the new image with `build`, which gets a formatter for an empty file system with
    /// `/lost+found`, of the old image's size.
    static func replace(imagePath: String, build: (EXT4.Formatter) throws -> Void) throws {
        try requireReplaceable(imagePath)

        let attributes = try FileManager.default.attributesOfItem(atPath: imagePath)
        guard let size = (attributes[.size] as? NSNumber)?.uint64Value, size >= 4 * 1024 * 1024 else {
            throw Refused(reason: "cannot determine the volume size for \(imagePath)")
        }
        let journal = try journalConfig(imagePath: imagePath, imageSize: size)
        let destination = URL(fileURLWithPath: imagePath)
        let staging = destination.deletingLastPathComponent().appendingPathComponent("rebuild-\(UUID().uuidString).img")
        var placed = false
        defer {
            if !placed { try? FileManager.default.removeItem(at: staging) }
        }

        // The formatter adds the journal to the usable size. Count it only once.
        let formatter = try EXT4.Formatter(
            FilePath(staging.path), blockSize: 4096, minDiskSize: size - (journal?.size ?? 0), journal: journal)
        try build(formatter)
        try formatter.close()

        // The build can take a while: check again right before the old image goes away.
        try requireReplaceable(imagePath)
        _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
        placed = true
    }

    private static func journalConfig(imagePath: String, imageSize: UInt64) throws -> EXT4.JournalConfig? {
        let sb = try EXT4.EXT4Reader(blockDevice: FilePath(imagePath)).superBlock
        guard sb.featureCompat & 0x4 != 0 else { return nil }  // EXT4_FEATURE_COMPAT_HAS_JOURNAL

        // The last two words of the internal journal inode backup hold i_size_high and i_size_low.
        let bytes = UInt64(sb.journalBlocks.15) << 32 | UInt64(sb.journalBlocks.16)
        guard sb.journalDev == 0, sb.journalInum == 8, sb.journalBackupType == 1,
            bytes > 0, bytes < imageSize, bytes.isMultiple(of: 4096)
        else {
            throw Refused(reason: "cannot preserve the ext4 journal of \(imagePath)")
        }
        let mode: EXT4.JournalConfig.JournalMode? =
            switch sb.defaultMountOpts & 0x60 {
            case 0x20: .journal
            case 0x40: .ordered
            case 0x60: .writeback
            default: nil
            }
        return EXT4.JournalConfig(size: bytes, defaultMode: mode)
    }

    private static func requireReplaceable(_ imagePath: String) throws {
        switch VolumeImageEligibility.check(imagePath: imagePath) {
        case .replaceable:
            return
        case .holdsData:
            throw Refused(reason: "\(imagePath) holds data")
        case .doubtful(let reason):
            throw Refused(reason: reason)
        }
    }
}
