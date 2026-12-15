#if canImport(SwiftUI)
import SwiftUI

/// The SDK consent screen: app push ad consent and night ad consent, each with the wording that
/// is hashed as proof, and the processing-result notice after every change. Present it from your
/// settings, and directly (no login) when `MsgmcpPush.handle(_:)` answers `.consentScreen`.
@available(iOS 15.0, macOS 12.0, *)
public struct MsgmcpConsentView: View {
    @StateObject private var model: MsgmcpConsentModel
    private let title: String

    public init(
        push: MsgmcpPush, origin: MsgmcpConsentOrigin = .settings, title: String = "앱 푸시 알림 설정",
        screenId: String = PushIdentifiers.defaultScreenId
    ) {
        _model = StateObject(wrappedValue: MsgmcpConsentModel(push: push, origin: origin, screenId: screenId))
        self.title = title
    }

    public var body: some View {
        Form {
            Section {
                Toggle(isOn: binding(\.adGranted, model.setAd)) {
                    Text(model.adWording.effective)
                }
                Toggle(isOn: binding(\.nightGranted, model.setNight)) {
                    Text(model.nightWording.effective)
                }
                .disabled(!model.adGranted)
            } header: {
                Text(title)
            } footer: {
                Text("야간(21시~08시) 광고성 알림은 야간 수신에도 동의한 경우에만 보내드립니다. 수신 동의는 언제든 무료로 철회할 수 있습니다.")
            }
            if let message = model.errorMessage {
                Section { Text(message).foregroundColor(.secondary) }
            }
            #if DEBUG
            if model.wordingWarning {
                Section {
                    Text("설정한 동의 문구에 '광고'가 없어 기본 문구를 표시합니다.").foregroundColor(.red)
                }
            }
            #endif
        }
        .disabled(model.busy)
        .task { await model.load() }
        .alert("처리 결과", isPresented: noticeShown) {
            Button("확인") { model.notice = nil }
        } message: {
            Text(model.notice ?? "")
        }
    }

    private var noticeShown: Binding<Bool> {
        Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })
    }

    private func binding(
        _ key: KeyPath<MsgmcpConsentModel, Bool>, _ apply: @escaping @MainActor (Bool) async -> Void
    ) -> Binding<Bool> {
        Binding(get: { model[keyPath: key] }, set: { value in Task { await apply(value) } })
    }
}
#endif
