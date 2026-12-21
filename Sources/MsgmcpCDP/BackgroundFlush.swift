#if canImport(UIKit) && !os(watchOS)
import UIKit

/// Flushes the queue when the app moves to the background, inside a UIKit background task so
/// iOS grants the request a few seconds to finish. Keep a strong reference for as long as the
/// observer should run.
///
/// Unverified on a real device: this file compiles only for UIKit platforms and the package's
/// tests run on macOS, so the expiration path in particular has not been exercised.
@MainActor
public final class BackgroundFlushObserver {
    private let client: MsgmcpCDP
    private let observations: Observations

    public init(client: MsgmcpCDP, center: NotificationCenter = .default) {
        self.client = client
        observations = Observations(center)
        observations.tokens.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushInBackgroundTask() }
        })
        if client.configuration.productAnalytics {
            observations.tokens.append(center.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak client] _ in client?.appOpened() })
            if UIApplication.shared.applicationState != .background { client.appOpened() }
        }
    }

    private func flushInBackgroundTask() {
        if client.configuration.productAnalytics { client.appBackgrounded() }
        let application = UIApplication.shared
        var taskId = UIBackgroundTaskIdentifier.invalid
        // Ending the task twice is harmless to guard against: expiry and completion can race.
        let end = {
            guard taskId != .invalid else { return }
            application.endBackgroundTask(taskId)
            taskId = .invalid
        }
        taskId = application.beginBackgroundTask(withName: "msgmcp-cdp-flush") { end() }
        let client = self.client
        Task { @MainActor in
            await client.flush()
            end()
        }
    }
}

// Tokens are not Sendable. Keep their release in the same non-actor owner
// so disposal works even when the last reference is released off the main actor.
private final class Observations {
    let center: NotificationCenter
    var tokens: [NSObjectProtocol] = []

    init(_ center: NotificationCenter) { self.center = center }

    deinit { for token in tokens { center.removeObserver(token) } }
}
#endif
