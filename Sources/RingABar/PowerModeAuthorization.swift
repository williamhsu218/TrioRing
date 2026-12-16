import Foundation
import Observation
import os
import PowerModeServiceProtocol
import ServiceManagement

/// How a request to the helper ended.
enum PowerModeHelperReply: Sendable {
    case done
    /// It declined, could not be reached, or took too long.
    case failed
    /// It replied, but its signature is not the one this app requires.
    case untrusted
}

/// What the authorization needs from ServiceManagement and the helper itself.
@MainActor
struct PowerModeHelperService {
    var status: () -> SMAppService.Status
    var register: () throws -> Void
    var unregister: () async throws -> Void
    var ping: () async -> PowerModeHelperReply
    var setMode: (_ mode: Int, _ onAC: Bool) async -> Bool
    var openSystemSettings: () -> Void

    /// Nil when this copy of the app has no helper, or no signature the helper could trust.
    static func bundled() -> Self? {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/TrioRingPowerHelper")
        guard FileManager.default.isExecutableFile(atPath: helper.path),
              let requirement = PowerModeServiceIdentity.requirement(for: PowerModeServiceIdentity.helper,
                                                                     requiringSelf: PowerModeServiceIdentity.app) else { return nil }
        let service = SMAppService.daemon(plistName: PowerModeServiceIdentity.plist)
        return Self(
            status: { service.status },
            register: { try service.register() },
            unregister: { try await service.unregister() },
            ping: { await PowerModeHelperCall.run(.ping, requirement: requirement) },
            setMode: { await PowerModeHelperCall.run(.setMode($0, onAC: $1), requirement: requirement) == .done },
            openSystemSettings: { SMAppService.openSystemSettingsLoginItems() }
        )
    }
}

@MainActor @Observable
final class PowerModeAuthorization {
    enum State: Equatable {
        case unavailable, notSetUp, needsApproval, checking, ready, failed
    }

    private(set) var state: State
    @ObservationIgnored private let service: PowerModeHelperService?
    private let logger = AppIdentity.logger(category: "PowerModeAccess")
    private var lastStatus: SMAppService.Status?
    private var lastProbe: ContinuousClock.Instant?
    private var probeInProgress = false
    private var registrationInProgress = false
    private var untrustedReplies = 0
    @ObservationIgnored private let now: () -> ContinuousClock.Instant

    convenience init() {
        self.init(service: .bundled())
    }

    init(service: PowerModeHelperService?, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.service = service
        self.now = now
        state = service == nil ? .unavailable : .notSetUp
    }

    func setUp() {
        Task { await register() }
    }

    func register() async {
        guard let service, !registrationInProgress, !probeInProgress else { return }
        registrationInProgress = true
        defer { registrationInProgress = false }
        if service.status() == .enabled {
            // Registered, but it did not answer. A slow start needs no change to the user's approval.
            await probe(force: true)
            guard state == .failed else { return }
            // macOS may refuse to launch a helper whose executable changed after it was registered.
            // Only registering it again replaces that record.
            state = .checking
            do { try await service.unregister() }
            catch { logger.error("Could not unregister the helper: \(error.localizedDescription, privacy: .public)") }
        }
        if service.status() != .requiresApproval {
            do {
                try service.register()
            } catch {
                logger.error("Could not register the helper: \(error.localizedDescription, privacy: .public)")
                guard [.enabled, .requiresApproval].contains(service.status()) else {
                    state = .failed
                    return
                }
            }
        }
        await probe(force: true)
        if state == .needsApproval { openSystemSettings() }
    }

    func openSystemSettings() {
        service?.openSystemSettings()
    }

    func refresh(force: Bool = false) async {
        // Registration passes through states that must not be shown as the result.
        guard !registrationInProgress else { return }
        await probe(force: force)
    }

    private func probe(force: Bool) async {
        guard let service, !probeInProgress else { return }
        let status = service.status()
        let changed = lastStatus != status
        lastStatus = status
        guard status == .enabled || status == .requiresApproval else {
            if state != .failed { state = .notSetUp }
            lastProbe = nil
            return
        }
        let now = self.now()
        let interval: Duration = if state == .ready { .seconds(60) }
            else if waitsForPreviousHelper { Self.previousHelperLifetime }
            else { .seconds(8) }
        if !force && !changed, let lastProbe, lastProbe.duration(to: now) < interval { return }
        probeInProgress = true
        lastProbe = now
        if state != .ready { state = .checking }
        let reply = await service.ping()
        probeInProgress = false
        untrustedReplies = reply == .untrusted ? untrustedReplies + 1 : 0
        if reply == .done { state = .ready }
        else if status == .requiresApproval { state = .needsApproval }
        else { state = waitsForPreviousHelper ? .checking : .failed }
    }

    /// Right after an update the previous helper can still be running, and its signature went away
    /// with its file. Helpers up to 0.7.42 stay for 45 seconds after every request, so asking again
    /// sooner would keep them alive. A second refusal has another cause.
    private var waitsForPreviousHelper: Bool { untrustedReplies == 1 }
    private static let previousHelperLifetime: Duration = .seconds(50)

    func changeMode(_ mode: Int, onAC: Bool) async -> Bool {
        guard state == .ready, let service else { return false }
        let changed = await service.setMode(mode, onAC)
        if !changed { await refresh(force: true) }
        return changed
    }
}

/// One connection per request. Every failure path shares a single completion.
final class PowerModeHelperCall: @unchecked Sendable {
    private struct Pending: Sendable {
        var continuation: CheckedContinuation<PowerModeHelperReply, Never>?
        var timeout: Task<Void, Never>?
    }

    private let connection: NSXPCConnection
    private let state: OSAllocatedUnfairLock<Pending>

    private init(connection: NSXPCConnection, requirement: String,
                 continuation: CheckedContinuation<PowerModeHelperReply, Never>) {
        state = OSAllocatedUnfairLock(initialState: Pending(continuation: continuation, timeout: nil))
        self.connection = connection
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with: PowerModeServiceProtocol.self)
    }

    private func setTimeout(_ task: Task<Void, Never>) {
        let shouldCancel = state.withLock { pending -> Bool in
            if pending.continuation == nil { return true }
            pending.timeout = task
            return false
        }
        if shouldCancel { task.cancel() }
    }

    private func finish(_ result: PowerModeHelperReply) {
        let (callback, timeout) = state.withLock { pending -> (CheckedContinuation<PowerModeHelperReply, Never>?, Task<Void, Never>?) in
            let current = pending.continuation
            let timer = pending.timeout
            pending.continuation = nil
            pending.timeout = nil
            return (current, timer)
        }
        timeout?.cancel()
        guard let callback else { return }
        connection.invalidate()
        callback.resume(returning: result)
    }

    enum Request: Sendable {
        case ping
        case setMode(Int, onAC: Bool)
    }

    static func run(_ request: Request, requirement: String,
                    connection: NSXPCConnection = .init(machServiceName: PowerModeServiceIdentity.helper,
                                                        options: .privileged)) async -> PowerModeHelperReply {
        await withCheckedContinuation { continuation in
            let call = PowerModeHelperCall(connection: connection, requirement: requirement, continuation: continuation)
            call.connection.invalidationHandler = { [weak call] in call?.finish(.failed) }
            call.connection.interruptionHandler = { [weak call] in call?.finish(.failed) }
            call.connection.resume()
            let deadline: Duration = switch request {
            case .ping: .seconds(3)
            case .setMode: .seconds(8)
            }
            // Own the request until a reply, connection failure, or timeout finishes it.
            let timeout = Task {
                do { try await Task.sleep(for: deadline) }
                catch { return }
                call.finish(.failed)
            }
            call.setTimeout(timeout)
            guard let proxy = call.connection.remoteObjectProxyWithErrorHandler({ [weak call] error in
                let refused = (error as NSError).code == NSXPCConnectionCodeSigningRequirementFailure
                call?.finish(refused ? .untrusted : .failed)
            }) as? PowerModeServiceProtocol else {
                call.finish(.failed)
                return
            }
            let reply: (Bool) -> Void = { [weak call] accepted in call?.finish(accepted ? .done : .failed) }
            switch request {
            case .ping: proxy.ping(reply: reply)
            case let .setMode(mode, onAC): proxy.setPowerMode(mode, onAC: onAC, reply: reply)
            }
        }
    }
}
