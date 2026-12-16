import Foundation
import os
import PowerModeServiceProtocol
import Security
import Testing
@testable import RingABar

/// Calls over a real XPC connection to a service inside this process.
struct PowerModeHelperCallTests {
    private final class Service: NSObject, PowerModeServiceProtocol, NSXPCListenerDelegate, @unchecked Sendable {
        let modes = OSAllocatedUnfairLock(initialState: [String]())
        let listener = NSXPCListener.anonymous()

        override init() {
            super.init()
            listener.delegate = self
            listener.resume()
        }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            connection.exportedInterface = NSXPCInterface(with: PowerModeServiceProtocol.self)
            connection.exportedObject = self
            connection.resume()
            return true
        }

        func ping(reply: @escaping (Bool) -> Void) { reply(true) }

        func setPowerMode(_ mode: Int, onAC: Bool, reply: @escaping (Bool) -> Void) {
            modes.withLock { $0.append("\(mode) \(onAC)") }
            reply(mode != 2)
        }

        func call(_ request: PowerModeHelperCall.Request, requirement: String) async -> PowerModeHelperReply {
            await PowerModeHelperCall.run(request, requirement: requirement,
                                          connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
        }
    }

    /// A requirement that the process running these tests meets.
    private func ownRequirement() throws -> String {
        var code: SecCode?
        var file: SecStaticCode?
        var information: CFDictionary?
        #expect(SecCodeCopySelf([], &code) == errSecSuccess)
        #expect(SecCodeCopyStaticCode(try #require(code), [], &file) == errSecSuccess)
        #expect(SecCodeCopySigningInformation(try #require(file), [], &information) == errSecSuccess)
        let identifier = (information as? [String: Any])?[kSecCodeInfoIdentifier as String] as? String
        return "identifier \"\(try #require(identifier))\""
    }

    @Test func aTrustedHelperIsHeard() async throws {
        let service = Service()
        let requirement = try ownRequirement()
        #expect(await service.call(.ping, requirement: requirement) == .done)
        #expect(await service.call(.setMode(1, onAC: true), requirement: requirement) == .done)
        #expect(await service.call(.setMode(2, onAC: false), requirement: requirement) == .failed)
        #expect(service.modes.withLock { $0 } == ["1 true", "2 false"])
    }

    @Test func aReplyWithAnotherSignatureIsUntrusted() async {
        let service = Service()
        #expect(await service.call(.ping, requirement: "identifier \"com.example.somebody-else\"") == .untrusted)
    }

    @Test func aHelperThatIsGoneFails() async throws {
        let service = Service()
        let endpoint = service.listener.endpoint
        service.listener.invalidate()
        let reply = await PowerModeHelperCall.run(.ping, requirement: try ownRequirement(),
                                                  connection: NSXPCConnection(listenerEndpoint: endpoint))
        #expect(reply == .failed)
    }
}

/// The helper uses this to quit when an update deletes its executable.
struct FileRemovalWatchTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TrioRingRemoval-" + UUID().uuidString)

    private func makeApp(_ name: String) throws -> URL {
        let app = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("helper".utf8).write(to: app.appendingPathComponent("helper"))
        return app
    }

    @Test func replacingTheAppIsNoticedOnceTheOldCopyIsDeleted() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = try makeApp("TrioRing.app"), update = try makeApp("Update.app")
        let trash = folder.appendingPathComponent("Old.app")
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let watch = FileRemovalWatch(path: app.appendingPathComponent("helper").path, queue: .global()) {
            calls.withLock { $0 += 1 }
        }
        #expect(watch != nil)

        try FileManager.default.moveItem(at: app, to: trash)
        try FileManager.default.moveItem(at: update, to: app)
        try await Task.sleep(for: .milliseconds(200))
        #expect(calls.withLock { $0 } == 0, "The moved copy can still be verified")

        try FileManager.default.removeItem(at: trash)
        for _ in 0..<100 where calls.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(calls.withLock { $0 } == 1)
        withExtendedLifetime(watch) {}
    }

    @Test func aMissingFileCannotBeWatched() {
        #expect(FileRemovalWatch(path: folder.appendingPathComponent("nothing").path, queue: .global()) {} == nil)
    }
}
