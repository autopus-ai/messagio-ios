import Combine
import Foundation

/// Where the consent screen was opened from.
public enum MsgmcpConsentOrigin: Sendable, Equatable {
    /// The app's own settings.
    case settings
    /// The 수신거부 action of an ad push: turning ad push off is sent with action_id
    /// msgmcp_unsubscribe. The screen never asks for a login.
    case unsubscribeAction
}

/// State and actions behind `MsgmcpConsentView`, kept free of SwiftUI so it can be tested and
/// reused by an app that draws its own screen.
@MainActor
public final class MsgmcpConsentModel: ObservableObject {
    @Published public private(set) var adGranted = false
    @Published public private(set) var nightGranted = false
    @Published public private(set) var busy = false
    /// The processing-result notice to show after a change, e.g.
    /// "메시지오 / 2026-10-14 / 앱 푸시 광고 수신 거부 / 처리 완료".
    @Published public var notice: String?
    @Published public var errorMessage: String?

    public let push: MsgmcpPush
    public let origin: MsgmcpConsentOrigin
    public let screenId: String
    public let adWording: PushConsentWording
    public let nightWording: PushConsentWording

    static let queuedMessage = "변경 내용을 저장했습니다. 네트워크에 연결되면 처리됩니다."
    static let failedMessage = "처리하지 못했습니다. 잠시 후 다시 시도해 주세요."

    public init(push: MsgmcpPush, origin: MsgmcpConsentOrigin = .settings, screenId: String = PushIdentifiers.defaultScreenId) {
        self.push = push
        self.origin = origin
        self.screenId = screenId
        adWording = push.configuration.wording(for: .ad)
        nightWording = push.configuration.wording(for: .night)
    }

    /// True when a configured wording lacked 광고 and the default is shown instead. The SDK has
    /// reported `.consentWordingWithoutAd`; the view also flags it in debug builds.
    public var wordingWarning: Bool { adWording.warning || nightWording.warning }

    /// Loads the choices last applied on this device.
    public func load() async {
        let state = await push.state()
        adGranted = state.consent[.ad] ?? false
        nightGranted = state.consent[.night] ?? false
    }

    public func setAd(_ granted: Bool) async {
        await apply(kind: .ad, granted: granted)
    }

    /// Night consent only means something next to ad consent, so it cannot be granted alone.
    public func setNight(_ granted: Bool) async {
        guard !granted || adGranted else { return }
        await apply(kind: .night, granted: granted)
    }

    private func apply(kind: PushConsentKind, granted: Bool) async {
        guard !busy else { return }
        let previous = kind == .ad ? adGranted : nightGranted
        set(kind, granted)
        busy = true
        defer { busy = false }
        let wording = kind == .ad ? adWording : nightWording
        let outcome = await push.setPushConsent(
            ad: kind == .ad ? granted : nil, night: kind == .night ? granted : nil, wording: wording.effective,
            screenId: screenId, fromUnsubscribeAction: origin == .unsubscribeAction && !granted
        )
        switch outcome {
        case .applied(let notices):
            notice = notices.joined(separator: "\n")
            errorMessage = nil
        case .queued:
            notice = nil
            errorMessage = Self.queuedMessage
        case .rejected:
            set(kind, previous)
            notice = nil
            errorMessage = Self.failedMessage
        }
    }

    private func set(_ kind: PushConsentKind, _ granted: Bool) {
        if kind == .ad { adGranted = granted } else { nightGranted = granted }
    }
}
