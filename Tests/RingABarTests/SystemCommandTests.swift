import Foundation
import Testing
@testable import RingABar

struct SystemCommandTests {
    @Test func returnsWhatTheToolPrinted() async {
        let data = await SystemCommand.output(of: "/bin/echo", ["ring"])
        #expect(data == Data("ring\n".utf8))
    }

    @Test func failuresReturnNothing() async {
        #expect(await SystemCommand.output(of: "/usr/bin/false", []) == nil)
        #expect(await SystemCommand.output(of: "/no/such/tool", []) == nil)
        #expect(await SystemCommand.output(of: "/bin/sh", ["-c", "echo partial; kill -9 $$"]) == nil)
    }

    @Test func outputOverTheLimitIsRejectedWhole() async {
        #expect(await SystemCommand.output(of: "/bin/echo", ["-n", "1234"], limit: 4) == Data("1234".utf8))
        #expect(await SystemCommand.output(of: "/bin/echo", ["-n", "12345"], limit: 4) == nil)
    }

    @Test func moreOutputThanAPipeHoldsDoesNotStall() async {
        let data = await SystemCommand.output(of: "/usr/bin/head", ["-c", "200000", "/dev/zero"])
        #expect(data?.count == 200_000)
    }

    @Test func aToolThatRunsTooLongIsStopped() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let started = ContinuousClock.now
        let data = await SystemCommand.output(of: "/bin/sh", ["-c", "sleep 3; touch '\(marker.path)'"], timeout: 0.2)
        #expect(data == nil)
        #expect(started.duration(to: .now) < .seconds(2.5))
        try await Task.sleep(for: .seconds(3.2))
        #expect(!FileManager.default.fileExists(atPath: marker.path), "The tool kept running after its time was up")
    }

    /// The old code parked one thread of the shared pool per running tool.
    @Test func slowToolsDoNotOccupyTheThreadPool() async {
        let count = ProcessInfo.processInfo.activeProcessorCount * 4
        let started = ContinuousClock.now
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<count {
                group.addTask { await SystemCommand.output(of: "/bin/sh", ["-c", "sleep 1; echo done"], timeout: 10) != nil }
            }
            for await succeeded in group { #expect(succeeded) }
        }
        #expect(started.duration(to: .now) < .seconds(3), "The tools waited for each other")
    }
}
