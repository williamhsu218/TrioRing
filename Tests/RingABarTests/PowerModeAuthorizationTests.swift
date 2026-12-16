import Foundation
import ServiceManagement
import Testing
@testable import RingABar

@MainActor
struct PowerModeAuthorizationTests {
    /// A stand-in for macOS. It never touches the helper registered on this Mac.
    @MainActor
    private final class FakeHelper {
        struct Refused: Error {}
        enum Call: Equatable { case register, unregister, ping, setMode(Int, Bool), openSettings }

        var status: SMAppService.Status
        var answers: Bool
        /// A helper left over from before an update replies, but with a signature that is gone.
        var untrusted = false
        /// What registering leads to.
        var registered: (status: SMAppService.Status, answers: Bool) = (.enabled, true)
        var registerFails = false
        var unregisterFails = false
        var acceptsMode = true
        var duringUnregister: (() async -> Void)?
        var calls: [Call] = []

        init(status: SMAppService.Status, answers: Bool = false) {
            self.status = status
            self.answers = answers
        }

        var service: PowerModeHelperService {
            PowerModeHelperService(
                status: { self.status },
                register: {
                    self.calls.append(.register)
                    if self.registerFails { throw Refused() }
                    (self.status, self.answers) = self.registered
                    self.untrusted = false
                },
                unregister: {
                    self.calls.append(.unregister)
                    if self.unregisterFails { throw Refused() }
                    self.status = .notRegistered
                    self.answers = false
                    await self.duringUnregister?()
                },
                ping: {
                    self.calls.append(.ping)
                    return self.untrusted ? .untrusted : self.answers ? .done : .failed
                },
                setMode: { self.calls.append(.setMode($0, $1)); return self.acceptsMode },
                openSystemSettings: { self.calls.append(.openSettings) }
            )
        }
    }

    @Test func aBuildWithoutATrustedHelperOffersNoSetup() async {
        let authorization = PowerModeAuthorization(service: nil)
        await authorization.register()
        await authorization.refresh(force: true)
        #expect(authorization.state == .unavailable)
        #expect(await authorization.changeMode(1, onAC: true) == false)
    }

    @Test func firstSetupRegistersOnceAndBecomesReady() async {
        let helper = FakeHelper(status: .notRegistered)
        let authorization = PowerModeAuthorization(service: helper.service)
        #expect(authorization.state == .notSetUp)
        await authorization.register()
        #expect(authorization.state == .ready)
        #expect(helper.calls == [.register, .ping])
    }

    @Test func missingApprovalOpensLoginItems() async {
        let helper = FakeHelper(status: .notFound)
        helper.registered = (.requiresApproval, false)
        let authorization = PowerModeAuthorization(service: helper.service)
        await authorization.register()
        #expect(authorization.state == .needsApproval)
        #expect(helper.calls == [.register, .ping, .openSettings])
    }

    @Test func retryReplacesARegistrationWhoseHelperNoLongerAnswers() async {
        let helper = FakeHelper(status: .enabled, answers: false)
        let authorization = PowerModeAuthorization(service: helper.service)
        await authorization.refresh()
        #expect(authorization.state == .failed)
        helper.calls = []

        await authorization.register()
        #expect(helper.calls == [.ping, .unregister, .register, .ping])
        #expect(authorization.state == .ready)
    }

    @Test func retryKeepsTheRegistrationWhenTheHelperAnswersAgain() async {
        let helper = FakeHelper(status: .enabled, answers: false)
        let authorization = PowerModeAuthorization(service: helper.service)
        await authorization.refresh()
        helper.calls = []
        helper.answers = true

        await authorization.register()
        #expect(helper.calls == [.ping], "A helper that only started slowly must not lose its approval")
        #expect(authorization.state == .ready)
    }

    @Test func retryReportsAHelperThatStaysSilentAndCanBeTriedAgain() async {
        let helper = FakeHelper(status: .enabled, answers: false)
        helper.registered = (.enabled, false)
        let authorization = PowerModeAuthorization(service: helper.service)
        await authorization.register()
        #expect(authorization.state == .failed)
        helper.registered = (.enabled, true)
        await authorization.register()
        #expect(authorization.state == .ready)
    }

    @Test func retryRecoversWhenMacOSRefusesTheSecondRegistration() async {
        let helper = FakeHelper(status: .enabled, answers: false)
        helper.registerFails = true
        let authorization = PowerModeAuthorization(service: helper.service)
        await authorization.register()
        #expect(authorization.state == .failed)
        #expect(helper.status == .notRegistered)

        helper.registerFails = false
        helper.calls = []
        await authorization.register()
        #expect(helper.calls == [.register, .ping])
        #expect(authorization.state == .ready)
    }

    @Test func aFailedUnregisterStillAsksForAFreshRegistration() async {
        let helper = FakeHelper(status: .enabled, answers: false)
        helper.unregisterFails = true
        let authorization = PowerModeAuthorization(service: helper.service)
        await authorization.register()
        #expect(helper.calls == [.ping, .unregister, .register, .ping])
        #expect(authorization.state == .ready)
    }

    @Test func periodicRefreshCannotShowTheGapWhileRegisteringAgain() async {
        let helper = FakeHelper(status: .enabled, answers: false)
        let authorization = PowerModeAuthorization(service: helper.service)
        var shown: PowerModeAuthorization.State?
        helper.duringUnregister = {
            await authorization.refresh()
            shown = authorization.state
        }
        await authorization.register()
        #expect(shown == .checking, "The unregistered moment is not the user's result")
        #expect(authorization.state == .ready)
    }

    @Test func afterAnUpdateThePreviousHelperIsLeftAloneUntilItQuits() async {
        let helper = FakeHelper(status: .enabled, answers: true)
        helper.untrusted = true
        let start = ContinuousClock.now
        var elapsed = 0
        let authorization = PowerModeAuthorization(service: helper.service, now: { start + .seconds(elapsed) })
        await authorization.refresh()
        #expect(authorization.state == .checking, "Nothing is wrong yet, so there is nothing to try again")

        // The open panel refreshes every four seconds. Each request would give helpers up to 0.7.42 another 45.
        while elapsed < 48 {
            elapsed += 4
            await authorization.refresh()
        }
        #expect(helper.calls == [.ping])
        #expect(authorization.state == .checking)

        helper.untrusted = false
        elapsed += 4
        await authorization.refresh()
        #expect(authorization.state == .ready)
        #expect(helper.calls == [.ping, .ping], "The approval must stay as it is")
    }

    @Test func aHelperThatStaysUntrustedCanBeRegisteredAgain() async {
        let helper = FakeHelper(status: .enabled, answers: true)
        helper.untrusted = true
        let start = ContinuousClock.now
        var elapsed = 0
        let authorization = PowerModeAuthorization(service: helper.service, now: { start + .seconds(elapsed) })
        await authorization.refresh()
        elapsed = 50
        await authorization.refresh()
        #expect(authorization.state == .failed)
        elapsed = 58
        await authorization.refresh()
        #expect(authorization.state == .failed, "The result must not alternate with waiting")

        helper.calls = []
        await authorization.register()
        #expect(helper.calls == [.ping, .unregister, .register, .ping])
        #expect(authorization.state == .ready)
    }

    @Test func aRejectedModeChecksTheHelperAgain() async {
        let helper = FakeHelper(status: .enabled, answers: true)
        let authorization = PowerModeAuthorization(service: helper.service)
        await authorization.refresh()
        #expect(authorization.state == .ready)
        #expect(await authorization.changeMode(1, onAC: false))
        helper.acceptsMode = false
        helper.answers = false
        #expect(await authorization.changeMode(2, onAC: true) == false)
        #expect(authorization.state == .failed)
        #expect(helper.calls == [.ping, .setMode(1, false), .setMode(2, true), .ping])
    }
}
