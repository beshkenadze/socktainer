import ArgumentParser
import BuildInfo
import ContainerResource
import Foundation
import Vapor

// Do this before CLI parsing, tasks, or event loops can start.
ignoreSIGPIPE()

// CLI options
struct CLIOptions: ParsableArguments {
    @ArgumentParser.Flag(name: .long, help: "Show version")
    var version: Bool = false

    @ArgumentParser.Flag(name: .long, inversion: .prefixedNo, help: "Check Apple Container compatibility and exit")
    var checkCompatibility: Bool = true

    @ArgumentParser.Flag(name: .long, inversion: .prefixedNo, help: "Start Apple Container's service automatically if it isn't already running")
    var autoStart: Bool = true

    @ArgumentParser.Flag(name: .long, inversion: .prefixedNo, help: "Create or update the 'socktainer' Docker context on startup")
    var dockerContext: Bool = true

    @ArgumentParser.Flag(
        name: .long, inversion: .prefixedNo,
        help:
            "Run startup housekeeping (DNS-sidecar adoption and orphaned-network reaping) on this bridge. Disable only when another process owns the runtime's startup maintenance."
    )
    var startupHousekeeping: Bool = true

    @ArgumentParser.Flag(
        name: .long, inversion: .prefixedNo,
        help: "Recover containers according to their restart policies during startup housekeeping."
    )
    var restartRecovery: Bool = true

    @ArgumentParser.Flag(
        name: .long,
        help:
            "Run eligible `docker run -i --rm` requests of the groups in ~/.containerstack/runtime-groups.json as sessions in shared containers. Off by default."
    )
    var sharedRuntimes: Bool = false

    @ArgumentParser.Option(
        name: .long,
        help:
            "Sync mode for named volumes: nosync (default, ~1.5x faster for write-heavy workloads), fsync (honors guest fsyncs for durability), full (fully synchronous writes). Override per-volume with: docker volume create -o sync=fsync <name>"
    )
    var volumeSync: String = "nosync"

    @ArgumentParser.Option(
        name: .long,
        help:
            "Apple Container's application data root, matching its own `container system start --app-root`. Defaults to ~/Library/Application Support/com.apple.container. There is no environment override: the default comes from NSHomeDirectory(), which ignores $HOME, so a runtime started on a throwaway root needs this flag for the bridge to follow it."
    )
    var appRoot: String?

    @ArgumentParser.Option(
        name: .long,
        help:
            "Path of the unix socket to serve. Defaults to ~/.socktainer/container.sock. A second bridge needs its own; it also leaves the shared `socktainer` Docker context alone, because that context names one socket and the machine's usual one is not a second instance's to repoint."
    )
    var socket: String?

    @ArgumentParser.Option(
        name: .long,
        help: ArgumentHelp(
            "Upstream DNS server for non-container names, as an IPv4 address with optional port (<ipv4[:port]>, port defaults to 53), or 'auto' to follow the host's DNS resolvers as they change. Overrides SOCKTAINER_DNS_UPSTREAM. Default: the 'default' network's vmnet gateway.",
            valueName: "ipv4[:port]|auto")
    )
    var dnsUpstream: String?

    mutating func validate() throws {
        if let dnsUpstream, !DNSUpstream.isAuto(dnsUpstream) {
            do {
                _ = try DNSUpstream.parse(dnsUpstream)
            } catch {
                throw ArgumentParser.ValidationError("Invalid --dns-upstream: \(error)")
            }
        }
    }

    @ArgumentParser.Option(
        name: .long,
        help:
            "DNS resolution mode: socktainer-dns (default) or apple-dns (resolve via apple/container's built-in DNS). Also settable via SOCKTAINER_DNS_MODE."
    )
    var dnsMode: String?
}

// Parse CLI before starting the app
let options = CLIOptions.parseOrExit()

if options.version {
    print("socktainer: \(getBuildVersion()) (git commit: \(getBuildGitCommit()))")
    exit(0)
}

let dnsMode: DNSMode
do {
    dnsMode = try DNSMode.resolve(flag: options.dnsMode)
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(64)  // EX_USAGE
}

if options.autoStart {
    await AppleContainerBootstrap.ensureRunning()
}

if options.checkCompatibility {
    await AppleContainerVersionCheck.performCompatibilityCheck()
}

// Ignore real CLI args for Vapor: always behave like `socktainer serve`
let executable = CommandLine.arguments.first ?? "socktainer"
let vaporArgs = [executable, "serve"]

// Detect environment and set up logging
var env = try Environment.detect(arguments: vaporArgs)
try LoggingSystem.bootstrap(from: &env)

// Create and configure the Vapor application
let app = try await Application.make(env)
let homeDirectory = ProcessInfo.processInfo.environment["HOME"]
let runtimeLocation = try RuntimeLocation(
    appRootOption: options.appRoot, socketOption: options.socket, homeDirectory: homeDirectory)
try prepareUnixSocket(for: app, at: runtimeLocation.socketPath)
// A second bridge answers on its own socket and leaves the shared context pointing at the machine's
// usual one: the context names a single socket, and repointing it would take the runtime out from
// under whoever is using it.
if options.dockerContext, !runtimeLocation.hasCustomSocket,
    let homeDir = homeDirectory,
    !homeDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
{
    DockerContextSetup.install(homeDirectory: homeDir)
}
app.storage[VolumeSyncModeKey.self] = Filesystem.SyncMode.resolve(from: options.volumeSync)
app.storage[DNSModeKey.self] = dnsMode
do {
    try await configure(
        app, location: runtimeLocation, performsStartupHousekeeping: options.startupHousekeeping,
        restartRecovery: options.restartRecovery, sharedRuntimes: options.sharedRuntimes, dnsUpstreamCLI: options.dnsUpstream)
} catch {
    // Report the reason and exit; an error thrown from top level would
    // otherwise abort the process with a Swift runtime trap.
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(78)  // EX_CONFIG
}

// Start the app
try await app.startup()
do {
    try openSocketToAllUsers(at: runtimeLocation.socketPath)
} catch {
    try? await app.asyncShutdown()
    throw error
}
try await app.running?.onStop.get()
// A bridge that stops (SIGTERM, SIGINT) removes its shared containers.
if let sharedRuntimes = app.storage[SharedRuntimeServiceKey.self] {
    let report = await sharedRuntimes.shutdown()
    app.logger.info("shared runtimes: shutdown: \(report)")
}
