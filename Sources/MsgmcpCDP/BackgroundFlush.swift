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
    private var token: NSObjectProtocol?

    public init(client: MsgmcpCDP, center: NotificationCenter = .default) {
        self.client = client
        token = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushInBackgroundTask() }
        }
    }

    deinit {
        if let token { NotificationCenter.default.removeObserver(token) }
    }

    private func flushInBackgroundTask() {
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
#endif
