import Foundation
import Testing

@testable import socktainer

/// A container without the creation-timestamp label, such as a shared runtime container, takes its
/// creation time from its directory under the runtime root this bridge was pointed at.
@Suite struct AppleContainerTimestampResolverTests {
    static let root = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "socktainer-timestamp-resolver-tests")

    @Test func aNonDefaultAppRootGivesTheDirectoryCreationTime() throws {
        let id = "cs-shared-stdio-sessions-\(UUID().uuidString.lowercased())"
        let directory = Self.root.appending(path: "containers").appending(path: id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let expected = try #require(try directory.resourceValues(forKeys: [.creationDateKey]).creationDate)
        AppleContainerTimestampResolver.configure(appRoot: Self.root)

        let container = try makeContainerSnapshot(nativeId: id, networks: [], labels: [:])

        #expect(AppleContainerTimestampResolver.containerCreationDate(container) == expected)
        #expect(AppleContainerTimestampResolver.unixTimestampSeconds(AppleContainerTimestampResolver.containerCreationDate(container)) > 0)
    }
}
