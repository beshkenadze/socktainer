import ContainerAPIClient
import ContainerResource
import ContainerizationError
import Foundation
import Vapor

/// Docker's 409 for a container create that the runtime refused because the name is in use.
///
/// The runtime refuses with `.exists` in two texts: "container already exists: <name>" for the
/// exact name, and (a runtime that reserves state directories) "container '<name>' cannot be created: on this file system
/// its name is the same as that of the existing container '<holder>'" for a name that the
/// case-insensitive data root folds onto another container's. Other `.exists` refusals (a
/// hostname or alias in use, a left-over directory) are not name conflicts and are not mapped.
enum ContainerNameConflict {
    /// The container that holds `name`, as the runtime's refusal names it; nil when `error` is not
    /// a refusal of `name` because it is in use.
    static func holder(of name: String, in error: Error) -> String? {
        let message: String
        if let error = error as? ContainerizationError {
            guard error.code == .exists else { return nil }
            message = error.message
        } else {
            let description = String(describing: error)
            guard description.hasPrefix("exists: ") else { return nil }
            message = String(description.dropFirst("exists: ".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        if message == "container already exists: \(name)" {
            return name
        }
        let prefix = "container '\(name)' cannot be created: on this file system its name is the same as that of the existing container '"
        guard message.hasPrefix(prefix), message.hasSuffix("'"), message.count > prefix.count + 1 else {
            return nil
        }
        return String(message.dropFirst(prefix.count).dropLast())
    }

    static func abort(name: String, holderID: String) -> Abort {
        Abort(
            .conflict,
            reason:
                "Conflict. The container name \"/\(name)\" is already in use by container \"\(holderID)\". You have to remove (or rename) that container to be able to reuse that name."
        )
    }

    /// The 409 for `error` when it is the runtime's refusal of `name`, or nil for any other error.
    ///
    /// The holder's full Docker ID comes from one list call: the container whose native name is
    /// exactly the holder's, and only its stored Docker ID label. Otherwise the 409 names the
    /// holder. No ID-prefix match (it could pick another container) and no derived ID (it can read
    /// the creation date from disk).
    static func conflict(after error: Error, name: String, client: ClientContainerProtocol) async -> Abort? {
        guard let holder = holder(of: name, in: error) else {
            return nil
        }
        let listed = try? await client.list(showAll: true, filters: [:])
        return abort(name: name, holderID: listed?.first { $0.id == holder }.map(holderID(of:)) ?? holder)
    }

    /// How a 409 names `holder`: its stored, well-formed Docker ID label, else its native name.
    static func holderID(of holder: ContainerSnapshot) -> String {
        holder.configuration.labels[DockerContainerID.idLabel].flatMap { DockerContainerID.isWellFormed($0) ? $0 : nil } ?? holder.id
    }
}
