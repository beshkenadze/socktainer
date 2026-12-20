import ContainerAPIClient
import ContainerResource
import Vapor

struct ContainerListQuery: Content {
    var all: Bool?
    var limit: Int?
    var filters: String?
}

struct ContainerListRoute: RouteCollection {
    let client: ClientContainerProtocol

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.GET, pattern: "/containers/json", use: ContainerListRoute.handler(client: client))
    }
}

extension ContainerListRoute {
    static func handler(client: ClientContainerProtocol) -> @Sendable (Request) async throws -> [RESTContainerSummary] {
        { req in
            let query = try req.query.decode(ContainerListQuery.self)
            let limit = query.limit ?? 0
            // Docker Engine API: limit returns "this number of most recently
            // created containers, including non-running ones", so a positive
            // limit implies the all behavior.
            let showAll = (query.all ?? false) || limit > 0

            let parsedFilters = try DockerContainerFilterUtility.parseContainerFilters(filtersParam: query.filters, logger: req.logger)
            let containers = try await client.list(showAll: showAll, filters: parsedFilters)

            // Apply health filter here using the real HealthCheckManager state.
            // ClientContainerService skips the health filter to avoid a stale heuristic.
            let healthFilter = parsedFilters["health"]
            let healthManager = req.application.storage[HealthCheckManagerKey.self]
            var filteredContainers: [ContainerSnapshot] = []
            for container in containers {
                if let healthFilter, !healthFilter.isEmpty {
                    // Containers with no healthcheck configured report "none"
                    let status =
                        await healthManager?.currentHealth(for: container.id)?.Status ?? "none"
                    guard healthFilter.contains(status) else { continue }
                }
                filteredContainers.append(container)
            }

            // moby returns list responses newest-first regardless of limit.
            // Creation dates are resolved once per container here (the resolver
            // touches the filesystem) and reused for the summary's Created field.
            var decorated = filteredContainers.map {
                (container: $0, created: AppleContainerTimestampResolver.containerCreationDate($0))
            }
            decorated.sort { ($0.created ?? .distantPast) > ($1.created ?? .distantPast) }
            // A positive limit keeps only the N most recently created containers.
            if limit > 0 {
                decorated = Array(decorated.prefix(limit))
            }

            var summaries: [RESTContainerSummary] = []
            for (container, createdDate) in decorated {
                let ports = container.configuration.publishedPorts.map { port in
                    ContainerPort(
                        IP: port.hostAddress.description,
                        PrivatePort: Int(port.containerPort),
                        PublicPort: Int(port.hostPort),
                        type: port.proto.rawValue
                    )
                }

                let networkMode = container.networks.first?.network ?? "default"

                let aliasesByNetwork = container.configuration.endpointAliasesByNetwork(dnsDomain: req.application.dnsDomain)
                let networkSettings = Dictionary(
                    container.networks.map { attachment in
                        (attachment.network, ContainerEndpointSettings.live(attachment, aliases: aliasesByNetwork[attachment.network]))
                    },
                    uniquingKeysWith: { first, _ in first }
                )

                let mounts = DockerEnvFile.reported(container.configuration.mounts).map { mount in
                    let mountType: String
                    let mountName: String?
                    let driver: String?

                    switch mount.type {
                    case .block(_, _, _):
                        mountType = "bind"
                        mountName = nil
                        driver = nil
                    case .volume(let name, _, _, _):
                        mountType = "volume"
                        mountName = name
                        driver = "local"
                    case .virtiofs:
                        mountType = "bind"
                        mountName = nil
                        driver = nil
                    case .tmpfs:
                        mountType = "tmpfs"
                        mountName = nil
                        driver = nil
                    }

                    let isReadOnly = mount.options.readonly
                    let mode = isReadOnly ? "ro" : "rw"

                    return ContainerMountPoint(
                        type: mountType,
                        name: mountName,
                        source: mount.source,
                        destination: mount.destination,
                        driver: driver,
                        mode: mode,
                        rw: !isReadOnly,
                        propagation: ""
                    )
                }

                let createdTimestamp = AppleContainerTimestampResolver.unixTimestampSeconds(createdDate)

                // The status string is shared with /system/df through
                // MobyContainerStatus — dockerd renders both surfaces from one builder
                // (daemon/list.go getContainerSummary), and the two had drifted apart here:
                // the list said "Exited (7) 3 seconds ago" while df said "exited".
                // Switch on the state Docker reports, not on the runtime's own status: a
                // container created and never started is `.stopped` to the runtime, and
                // reading that directly printed "Exited (0)" for something that has never
                // run (issue #16).
                let mobyState = container.mobyStateString
                let baseStatus = await MobyContainerStatus.statusString(for: container)
                let statusStr: String
                if let health = await req.application.storage[HealthCheckManagerKey.self]?.currentHealth(
                    for: container.id)
                {
                    // Match Docker's format: "Up 2 minutes (healthy)" not "(health: healthy)"
                    statusStr = "\(baseStatus) (\(health.Status))"
                } else {
                    statusStr = baseStatus
                }

                let summary = RESTContainerSummary(
                    Id: DockerContainerID.hexId(for: container),
                    Names: ["/" + container.id],
                    Image: container.configuration.image.reference,
                    ImageID: container.configuration.image.digest,
                    ImageManifestDescriptor: nil,
                    Command: ([container.configuration.initProcess.executable] + container.configuration.initProcess.arguments).joined(separator: " "),
                    Created: createdTimestamp,
                    Ports: ports,
                    SizeRw: nil,  // there is no mechanism to retrieve this value from apple container
                    SizeRootFs: nil,  // there is no mechanism to retrieve this value from apple container
                    Labels: LabelNormalization.restore(container.configuration.labels),
                    State: mobyState,
                    Status: statusStr,
                    HostConfig: ContainerHostConfig(NetworkMode: networkMode, Annotations: nil),
                    NetworkSettings: ContainerNetworkSummary(Networks: networkSettings.isEmpty ? nil : networkSettings),
                    Mounts: mounts,
                    Platform: "linux"  // Apple containers always run linux platform
                )
                summaries.append(summary)
            }
            if let sharedRuntimes = req.application.storage[SharedRuntimeServiceKey.self] {
                return SharedRuntimeRouter.listing(
                    summaries, sessions: await sharedRuntimes.manager.allSessions(), showAll: showAll, filters: parsedFilters,
                    limit: limit)
            }
            return summaries
        }
    }

}
