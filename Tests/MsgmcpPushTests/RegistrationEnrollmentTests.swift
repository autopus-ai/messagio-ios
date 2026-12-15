import Foundation
import XCTest
@testable import MsgmcpCDP
@testable import MsgmcpPush

/// Console test-device enrollment (x-semantics.test_enrollment) on top of PCL01.
final class RegistrationEnrollmentTests: XCTestCase {
    private let tokenA = Data([0xa1, 0xb2, 0xc3, 0xd4])
    private let enrollment = "pte1.eyJ3IjoidzEifQ.c2lnbmF0dXJl"

    private func registered() async throws -> PushHarness {
        let h = try PushHarness()
        h.push.setPermission(.granted)
        h.push.register(deviceToken: tokenA)
        await h.push.drain()
        XCTAssertEqual(h.transport.bodies(PushClient.devicesPath).count, 1)
        return h
    }

    func testEnrollmentForcesOneRegistration() async throws {
        let h = try await registered()
        defer { h.cleanUp() }
        XCTAssertTrue(h.push.enrollTestDevice(enrollment))
        await h.push.drain()
        var bodies = h.transport.bodies(PushClient.devicesPath)
        XCTAssertEqual(bodies.count, 2, "sent although nothing else changed")
        XCTAssertEqual(bodies[1]["test_enrollment"]?.string, enrollment)
        XCTAssertNil(PushRegistrationValidator.validate(bodies[1]))
        XCTAssertNil(bodies[0]["test_enrollment"])

        // After the 200 the token is spent: neither resent nor persisted.
        h.push.setPermission(.granted)
        h.clock.advance(ms: 86_400_000)
        h.push.register(deviceToken: tokenA)
        await h.push.drain()
        bodies = h.transport.bodies(PushClient.devicesPath)
        XCTAssertEqual(bodies.count, 3)
        XCTAssertNil(bodies[2]["test_enrollment"])
        let stored = try XCTUnwrap(h.store.string(forKey: PushCore.registrationKey))
        XCTAssertFalse(stored.contains(enrollment))
    }

    func testRefusalClearsTheEnrollment() async throws {
        let h = try await registered()
        defer { h.cleanUp() }
        h.transport.enqueue(PushClient.devicesPath, response(403, #"{"error":{"code":"test_enrollment_invalid","message":"x"}}"#))
        h.push.enrollTestDevice(enrollment)
        await h.push.drain()
        XCTAssertEqual(h.transport.bodies(PushClient.devicesPath).count, 2)
        XCTAssertEqual(h.scheduler.pendingDelays, [])
        XCTAssertTrue(h.diagnostics.all.contains(.registrationFailed(status: 403, code: "test_enrollment_invalid")))

        h.clock.advance(ms: 86_400_000)
        h.push.register(deviceToken: tokenA)
        await h.push.drain()
        let bodies = h.transport.bodies(PushClient.devicesPath)
        XCTAssertEqual(bodies.count, 3)
        XCTAssertNil(bodies[2]["test_enrollment"], "a refused token is not resent")
    }

    func testLimitRefusalStillRegistersOtherChanges() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        h.transport.enqueue(PushClient.devicesPath, response(409, #"{"error":{"code":"test_device_limit","message":"x"}}"#))
        h.push.enrollTestDevice(enrollment)
        h.push.setPermission(.granted)
        h.push.register(deviceToken: tokenA)
        await h.push.drain()
        let bodies = h.transport.bodies(PushClient.devicesPath)
        XCTAssertEqual(bodies.count, 2)
        XCTAssertNotNil(bodies[0]["test_enrollment"])
        XCTAssertNil(bodies[1]["test_enrollment"])
        let deviceId = await h.push.state().deviceId
        XCTAssertEqual(deviceId, FakeTransport.deviceId)
    }

    func testRetryableFailureKeepsTheEnrollment() async throws {
        let h = try await registered()
        defer { h.cleanUp() }
        h.transport.enqueue(PushClient.devicesPath, response(503))
        h.push.enrollTestDevice(enrollment)
        await h.push.drain()
        XCTAssertEqual(h.scheduler.pendingDelays, [0.5])

        await h.fireTimers()
        var bodies = h.transport.bodies(PushClient.devicesPath)
        XCTAssertEqual(bodies.count, 3)
        XCTAssertEqual(bodies[1]["test_enrollment"]?.string, enrollment)
        XCTAssertEqual(bodies[2]["test_enrollment"]?.string, enrollment, "the retry carries it again")

        h.push.setPermission(.granted)
        await h.push.drain()
        bodies = h.transport.bodies(PushClient.devicesPath)
        XCTAssertEqual(bodies.count, 3)
    }

    func testMalformedTokenIsRejectedLocally() async throws {
        let h = try await registered()
        defer { h.cleanUp() }
        for bad in ["", "pte1.a b", String(repeating: "A", count: 1025), "pte1.é"] {
            XCTAssertFalse(h.push.enrollTestDevice(bad))
        }
        XCTAssertTrue(h.push.enrollTestDevice(String(repeating: "A", count: 1024)))
        await h.push.drain()
        XCTAssertEqual(h.transport.bodies(PushClient.devicesPath).count, 2)
        XCTAssertEqual(h.diagnostics.all.filter { $0 == .registrationInvalid(code: "validation_error") }.count, 4)
    }

    func testEnrollmentWaitsForTheDeviceToken() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        h.push.enrollTestDevice(enrollment)
        await h.push.drain()
        XCTAssertTrue(h.transport.bodies(PushClient.devicesPath).isEmpty)
        h.push.register(deviceToken: tokenA)
        await h.push.drain()
        XCTAssertEqual(h.transport.bodies(PushClient.devicesPath).first?["test_enrollment"]?.string, enrollment)
    }
}
