import ContainerResource
import ContainerizationError
import Testing
import Vapor

@testable import socktainer

struct VolumeCreateConflictTests {
    @Test func foldedNameReportsTheOwnerInsteadOfInspectingTheWrongName() throws {
        let message = "volume 'DATA' already exists as 'data': on this file system the two names are the same"
        let error = ContainerizationError(.exists, message: message)
        let conflict = try #require(VolumeCreateRoute.nameConflict(error, name: "DATA"))
        #expect(conflict.status == .conflict)
        #expect(conflict.reason == message)
        #expect(VolumeCreateRoute.nameConflict(error, name: "other") == nil)
        #expect(VolumeCreateRoute.nameConflict(ContainerizationError(.internalError, message: message), name: "DATA") == nil)
        #expect(VolumeCreateRoute.nameConflict(VolumeError.volumeAlreadyExists("DATA"), name: "DATA") == nil)
    }
}
