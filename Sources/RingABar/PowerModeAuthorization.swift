import Foundation
import Observation
import os
import PowerModeServiceProtocol
import ServiceManagement

/// What the authorization needs from ServiceManagement and the helper itself.
@MainActor
struct PowerModeHelperService {
    var status: () -> SMAppService.Status
    var register: () throws -> Void
    var unregister: () async throws -> Void
    var ping: () async -> Bool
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
            setMode: { await PowerModeHelperCall.run(.setMode($0, onAC: $1), requirement: requirement) },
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

    convenience init() {
        self.init(service: .bundled())
    }

    init(service: PowerModeHelperService?) {
        self.service = service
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
        let now = ContinuousClock.now
        let interval: Duration = state == .ready ? .seconds(60) : .seconds(8)
        if !force && !changed, let lastProbe, lastProbe.duration(to: now) < interval { return }
        probeInProgress = true
        lastProbe = now
        if state != .ready { state = .checking }
        let reachable = await service.ping()
        probeInProgress = false
        state = reachable ? .ready : (status == .requiresApproval ? .needsApproval : .failed)
    }

    func changeMode(_ mode: Int, onAC: Bool) async -> Bool {
        guard state == .ready, let service else { return false }
        let changed = await service.setMode(mode, onAC)
        if !changed { await refresh(force: true) }
        return changed
    }
}

/// One connection per request. Every failure path shares a single completion.
private final class PowerModeHelperCall: @unchecked Sendable {
    private struct Pending: Sendable {
        var continuation: CheckedContinuation<Bool, Never>?
        var timeout: Task<Void, Never>?
    }

    private let connection: NSXPCConnection
    private let state: OSAllocatedUnfairLock<Pending>

    private init(requirement: String, continuation: CheckedContinuation<Bool, Never>) {
        state = OSAllocatedUnfairLock(initialState: Pending(continuation: continuation, timeout: nil))
        connection = NSXPCConnection(machServiceName: PowerModeServiceIdentity.helper, options: .privileged)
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

    private func finish(_ result: Bool) {
        let (callback, timeout) = state.withLock { pending -> (CheckedContinuation<Bool, Never>?, Task<Void, Never>?) in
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

    static func run(_ request: Request, requirement: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let call = PowerModeHelperCall(requirement: requirement, continuation: continuation)
            call.connection.invalidationHandler = { [weak call] in call?.finish(false) }
            call.connection.interruptionHandler = { [weak call] in call?.finish(false) }
            call.connection.resume()
            let deadline: Duration = switch request {
            case .ping: .seconds(3)
            case .setMode: .seconds(8)
            }
            // Own the request until a reply, connection failure, or timeout finishes it.
            let timeout = Task {
                do { try await Task.sleep(for: deadline) }
                catch { return }
                call.finish(false)
            }
            call.setTimeout(timeout)
            guard let proxy = call.connection.remoteObjectProxyWithErrorHandler({ [weak call] _ in
                call?.finish(false)
            }) as? PowerModeServiceProtocol else {
                call.finish(false)
                return
            }
            let reply: (Bool) -> Void = { [weak call] result in call?.finish(result) }
            switch request {
            case .ping: proxy.ping(reply: reply)
            case let .setMode(mode, onAC): proxy.setPowerMode(mode, onAC: onAC, reply: reply)
            }
        }
    }
}
