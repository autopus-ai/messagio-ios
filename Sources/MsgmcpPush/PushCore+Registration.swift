import Foundation
import MsgmcpCDP

extension PushCore {
    static let enrollmentRefusals: Set<String> = ["test_enrollment_invalid", "test_device_limit"]

    /// Sends PCL01 when the token, permission, identity, reset or context differs from the last
    /// acknowledged registration, or when that acknowledgement is a day old. While a retry is
    /// scheduled nothing is sent; the retry re-evaluates with whatever is current by then.
    /// A pending test enrollment forces a send and rides along until the server answers 2xx or
    /// refuses for good; retryable failures keep it for the retry.
    func evaluateRegistration() async {
        guard let token, registrationRetry == nil else { return }
        let anonymousId = await identity.anonymousId()
        let sendable = sendableIdentity()
        // Without a sendable token the last acknowledged user is carried forward: a request with
        // neither user_id nor reset leaves the device where it is, so an expired token never logs
        // a device out (x-semantics.identity).
        let user = pendingReset ? nil : (sendable?.userId ?? acknowledged?.snapshot.userId)
        let current = RegistrationSnapshot(
            token: token, permission: permission, userId: user, reset: pendingReset,
            context: registrationContext, anonymousId: anonymousId
        )
        let decision = RegistrationPlan.decide(acknowledged: acknowledged, current: current, nowMs: nowMs)
        let enrollment = pendingTestEnrollment
        guard decision.send || enrollment != nil else { return }
        let identityToken = pendingReset ? nil : sendable?.token
        let body = RegistrationRequest.body(
            appId: config.pushAppId, snapshot: current, previousToken: decision.previousToken, identityToken: identityToken,
            testEnrollment: enrollment
        )
        if let code = PushRegistrationValidator.validate(body) {
            // A request the server could only refuse would refuse the enrollment too.
            pendingTestEnrollment = nil
            return report(.registrationInvalid(code: code))
        }
        switch await client.send(path: PushClient.devicesPath, body: body) {
        case .ok(let answer):
            registrationAttempt = 0
            pendingTestEnrollment = nil
            var stored = current
            stored.reset = false
            let object = answer?.objectValue
            var subscribed: Bool?
            if case .bool(let flag)? = object?["subscribed"] { subscribed = flag }
            acknowledged = AcknowledgedRegistration(
                snapshot: stored, atMs: nowMs,
                deviceId: object?["device_id"]?.stringValue ?? acknowledged?.deviceId, subscribed: subscribed
            )
            persist(acknowledged, key: Self.registrationKey)
            if pendingReset {
                pendingReset = false
                deps.keyValueStore.removeValue(forKey: Self.pendingResetKey)
            }
            // Consent changes made before the device had an id can go out now.
            if !pendingConsents.isEmpty { await flushDeliveries(.manual) }
        case .identityRejected:
            report(.identityTokenRejected)
            setIdentity(userId: nil, token: nil)
            if identityToken != nil { await evaluateRegistration() }
        case .retry(let retryAfter):
            let delay = RetryPolicy.delayMs(
                attempt: registrationAttempt, retryAfterSeconds: retryAfter, random: deps.random.nextUnit()
            )
            registrationAttempt += 1
            report(.registrationRetry(attempt: registrationAttempt, delayMs: delay))
            let trigger = self.trigger
            registrationRetry = deps.scheduler.schedule(after: delay / 1000) { trigger(.registerRetry) }
        case let .drop(status, code):
            pendingTestEnrollment = nil
            report(.registrationFailed(status: status, code: code))
            // test_enrollment_invalid and test_device_limit refuse only the enrollment: whatever
            // else changed still goes out, now without it.
            if enrollment != nil && Self.enrollmentRefusals.contains(code ?? "") { await evaluateRegistration() }
        }
    }
}
