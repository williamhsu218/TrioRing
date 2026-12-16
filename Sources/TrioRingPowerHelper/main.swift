import Darwin
import Foundation
import PowerModeServiceProtocol

final class PowerModeService: NSObject, PowerModeServiceProtocol, NSXPCListenerDelegate, @unchecked Sendable {
    private let work = DispatchQueue(label: "com.willhsu.ring-a-bar.PowerMode.commands")
    private let lifecycle = DispatchQueue(label: "com.willhsu.ring-a-bar.PowerMode.lifecycle")
    // Accessed on work. Keep a timed-out command until Foundation observes its exit.
    private var activeCommand: Process?
    private lazy var idle = DispatchSource.makeTimerSource(queue: lifecycle)
    private var removal: FileRemovalWatch?

    func startIdleTimer() {
        idle.setEventHandler { exit(EXIT_SUCCESS) }
        idle.schedule(deadline: .now() + .seconds(45))
        idle.activate()
    }

    /// An update deletes this executable. Its signature can no longer be checked then, so the app
    /// refuses every reply. Leave after the current command and let launchd start the new helper.
    func quitWhenReplaced() {
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(getpid(), &path, UInt32(path.count))
        guard length > 0 else { return }
        removal = FileRemovalWatch(path: String(decoding: path.prefix(Int(length)), as: UTF8.self), queue: work) {
            exit(EXIT_SUCCESS)
        }
    }

    private func extendLifetime() {
        lifecycle.async {
            self.idle.schedule(deadline: .now() + .seconds(45))
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: PowerModeServiceProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func ping(reply: @escaping (Bool) -> Void) {
        nonisolated(unsafe) let sendReply = reply
        // A check does not extend the lifetime, or an app that keeps checking would keep
        // a helper running that it cannot use.
        work.async { sendReply(true) }
    }

    func setPowerMode(_ mode: Int, onAC: Bool, reply: @escaping (Bool) -> Void) {
        guard (0...2).contains(mode) else { reply(false); return }
        nonisolated(unsafe) let sendReply = reply
        work.async {
            self.extendLifetime()
            guard self.activeCommand?.isRunning != true else { sendReply(false); return }
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            command.arguments = [onAC ? "-c" : "-b", "powermode", String(mode)]
            command.environment = ["PATH": "/usr/bin:/bin"]
            command.standardOutput = FileHandle.nullDevice
            command.standardError = FileHandle.nullDevice
            let finished = DispatchSemaphore(value: 0)
            command.terminationHandler = { completed in
                finished.signal()
                self.work.async {
                    if self.activeCommand === completed { self.activeCommand = nil }
                }
            }
            do {
                try command.run()
                self.activeCommand = command
                if finished.wait(timeout: .now() + .seconds(5)) == .timedOut {
                    if command.isRunning { command.terminate() }
                    _ = finished.wait(timeout: .now() + .seconds(1))
                    self.extendLifetime()
                    sendReply(false)
                    return
                }
                self.extendLifetime()
                sendReply(command.terminationReason == .exit && command.terminationStatus == 0)
            } catch {
                sendReply(false)
            }
        }
    }
}

guard geteuid() == 0,
      let requirement = PowerModeServiceIdentity.requirement(for: PowerModeServiceIdentity.app,
                                                             requiringSelf: PowerModeServiceIdentity.helper) else {
    exit(EXIT_FAILURE)
}
let service = PowerModeService()
let listener = NSXPCListener(machServiceName: PowerModeServiceIdentity.helper)
listener.setConnectionCodeSigningRequirement(requirement)
listener.delegate = service
service.quitWhenReplaced()
service.startIdleTimer()
listener.resume()
RunLoop.main.run()
