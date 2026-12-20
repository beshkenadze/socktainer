import Testing

@testable import socktainer

@Suite("CLIOptions")
struct CLIOptionsTests {

    @Test("parses startup-housekeeping flags")
    func parsesStartupHousekeepingFlags() throws {
        let enabled = try CLIOptions.parse(["--startup-housekeeping"])
        #expect(enabled.startupHousekeeping == true)

        let disabled = try CLIOptions.parse(["--no-startup-housekeeping"])
        #expect(disabled.startupHousekeeping == false)
    }

    @Test("restart recovery is on by default and supports both flag forms")
    func parsesRestartRecoveryFlags() throws {
        #expect(try CLIOptions.parse([]).restartRecovery)
        #expect(try CLIOptions.parse(["--restart-recovery"]).restartRecovery)
        #expect(try CLIOptions.parse(["--no-restart-recovery"]).restartRecovery == false)
    }

    @Test("custom socket does not alter startup-housekeeping")
    func customSocketDoesNotChangeHousekeeping() throws {
        let options = try CLIOptions.parse(["--socket", "/tmp/scratch.sock"])
        #expect(options.startupHousekeeping == true)
    }
}
