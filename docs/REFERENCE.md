# MsgmcpCDP (iOS)

[설치 안내 · Installation](../README.md)

메시지오 CRM 이벤트 수집(`POST /v1/client/batch`)을 위한 iOS SDK입니다.
The iOS SDK for Messagio CRM event ingest (`POST /v1/client/batch`).

- 지원 환경 / Platforms: iOS 15+, macOS 12+ (Swift 5.9+; also compiles cleanly in Swift 6 language mode)
- 연동 안내 / Integration guide: [Messagio developer guide](https://messag.io/developers)

---

## 한국어 빠른 시작

### 1. 설치 (Swift Package Manager)

Xcode의 **File > Add Package Dependencies…** 에서 https://github.com/autopus-ai/messagio-ios 를 추가하고 `MsgmcpCDP`를 선택하세요.

### 2. 초기화

```swift
import MsgmcpCDP

let cdp = try MsgmcpCDP(configuration: CDPConfiguration(
    publishableKey: "pk_0123456789abcdef0123456789abcdef",
    // endpoint 기본값은 https://api.messag.io 입니다.
    // appId 기본값은 번들 ID이며 Msgmcp-App-Id 헤더로 전송됩니다. 키의 allowed_app_ids에 등록해야 합니다.
    onDiagnostic: { print("msgmcp:", $0) }
))
```

### 3. 동의

동의 전(pending)에는 이벤트를 메모리에만 보관하고 디스크에 저장하거나 전송하지 않습니다.

```swift
cdp.setConsent(analytics: true)                        // 저장과 전송을 시작합니다.
cdp.setConsent(analytics: true, marketingOptOut: true) // 마케팅 수신 거부(DENIED)도 함께 보냅니다.
cdp.setConsent(analytics: false)                       // 큐를 비우고 수집을 멈춥니다.
```

publishable 키로는 마케팅 동의 GRANTED를 보낼 수 없습니다. 마케팅 동의는 고객사 서버가 secret 키로 기록해야 합니다.

### 4. 이벤트 수집

```swift
cdp.track("product.view", properties: ["sku": "A-100", "price": 12000])
```

이벤트 이름은 `^[a-z][a-z0-9_.:]{0,63}$` 형식이어야 하고 숫자가 6자리 이상 연속되면 안 됩니다. 규칙에 맞지 않는 이벤트는 로컬에서 버리고 `onDiagnostic`으로 알립니다. 이벤트 이름이나 속성 키가 전화번호·이메일 같은 개인정보로 보이면 경고만 보내고 전송은 막지 않습니다.

### 5. 사용자 식별 (identity token)

identity token은 반드시 **고객사 백엔드**가 워크스페이스 identity secret(`msk_id_…`)으로 서명해 앱에 내려줘야 합니다. 앱에 secret을 넣으면 안 됩니다.

```swift
// 로그인 후 백엔드에서 받은 토큰 (sub == userId)
cdp.identify(userId: "user-42", token: tokenFromBackend, traits: ["plan": "pro"])

// 로그아웃
cdp.reset() // 새 anonymous id를 만들고 토큰과 큐를 지웁니다.
```

SDK는 토큰 만료까지 30초보다 많이 남아 있을 때만 `user_id`를 붙입니다. 모든 이벤트에는 항상 `anonymous_id`가 들어가므로 토큰이 만료돼도 이벤트는 병합된 프로필에 도달합니다. 서버가 `401 identity_token_invalid`를 반환하면 SDK는 토큰을 지우고, 해당 배치에서 `user_id`와 traits를 뺀 뒤 한 번만 다시 보냅니다.

### 6. 백그라운드 전송 (iOS)

```swift
@MainActor final class AppDelegate: UIResponder, UIApplicationDelegate {
    var flushObserver: BackgroundFlushObserver?
    func application(_ app: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        flushObserver = BackgroundFlushObserver(client: cdp)
        return true
    }
}
```

### 선택 기능 · 제품 행동 분석

`BackgroundFlushObserver`를 메인 액터에서 한 번 생성한 뒤 앱이 실행되는 동안 보관하면 UIKit 전경 진입과 배경 전환을 감지합니다. 직접 생명주기를 연결할 때는 대신 `appOpened()`, `appBackgrounded()`를 호출하세요. 이미 전경에 있을 때 분석 동의를 처음 받았다면 동의 직후에 `appOpened()`를 호출할 수 있습니다.

```swift
var config = CDPConfiguration(publishableKey: "pk_0123456789abcdef0123456789abcdef")
config.productAnalytics = true
let cdp = try MsgmcpCDP(configuration: config)
let observer = BackgroundFlushObserver(client: cdp) // Retain in the app delegate.

// Only after the user grants analytics consent.
cdp.setConsent(analytics: true)
cdp.appOpened()
// At the corresponding navigation and click callbacks.
cdp.screenViewed("checkout")
cdp.elementClicked("pay_button")
```

분석 동의가 있고 `productAnalytics`를 켰을 때만 아래 신호를 기존 이벤트 큐에 넣습니다. 기본값은 꺼짐입니다. 동의 전에 발생한 신호를 나중에 보내지 않습니다. 화면과 버튼은 직접 연결합니다. URL, 화면 제목, 버튼 문구, 사용자 ID, 입력값은 넘기지 마세요. 코드에 정한 고정 키를 사용하세요. 소문자로 시작하는 영문 소문자, 숫자, 밑줄, 점, 하이픈 조합만 64자까지 허용하며 연속된 숫자 6개 이상은 거부합니다.

| 이벤트 | 기록 시점 |
|---|---|
| `session.started` | 첫 활성 신호 직전 및 마지막 활성 신호로부터 30분 이상 지난 다음 활성 신호 직전 |
| `app.opened` | 전경 진입 |
| `app.backgrounded` | 활성 신호가 있었던 앱의 배경 전환 |
| `screen.viewed` | `screenViewed` 호출 시 `screen_key` 기록. 같은 세션에서 동일 화면이 연속되면 생략하고 배경에서 돌아오면 다시 기록 |
| `element.clicked` | `elementClicked` 호출마다 `element_key` 기록 |

활성 신호는 전경 진입, 화면 조회, 버튼 클릭입니다. 일반 `track` 호출은 세션 기준을 바꾸지 않습니다. 세션은 메모리에서만 유지하며 프로세스 재시작, 동의 철회, 로그아웃 시 `reset()`으로 초기화합니다. 배경 전환만으로 새 세션이 시작되지는 않습니다.

분석 동의를 철회하거나 `reset()`을 호출하면 이미 전송을 시작한 요청은 회수할 수 없지만, 남은 배치는 전송하지 않습니다. 바로 다시 동의해도 이전 배치는 재개되지 않습니다.

예를 들어 전경 진입 → 화면 조회 → 버튼 클릭 → 배경 전환은 세션 시작을 포함하여 최대 5건입니다. 수집된 이벤트는 기존 사용량에 포함될 수 있습니다. 같은 행동을 `track`으로 다시 보내지 마세요. 엄격한 스키마를 쓰는 워크스페이스라면 이벤트명과 속성을 먼저 등록하세요.

---

## 앱 푸시 (MsgmcpPush)

`MsgmcpPush` 제품은 메시지오 앱 푸시를 위한 기기 등록(`POST /v1/client/push/devices`), 수신·열람 영수증(`POST /v1/client/push/receipts`), 기기 단위 푸시 광고 동의를 담당합니다. 별도 키가 필요 없으며 `MsgmcpCDP`의 publishable 키, 엔드포인트, 앱 ID, anonymous id를 그대로 씁니다.

- 와이어 계약: [Messagio developer guide](https://messag.io/developers)
- 서버가 `(광고)` 표기, 전송자 명칭, 무료 수신거부 문구를 이미 넣어 보내므로 SDK는 제목과 본문을 그대로 표시합니다.

### 1. 초기화와 기기 등록

```swift
import MsgmcpCDP
import MsgmcpPush

let cdp = try MsgmcpCDP(configuration: CDPConfiguration(publishableKey: "pk_0123456789abcdef0123456789abcdef"))
let push = try MsgmcpPush(cdp: cdp, configuration: PushConfiguration(
    pushAppId: "pap_0123456789abcdef0123456789abcdef", // 콘솔의 푸시 앱 ID
    senderName: "메시지오",                              // 처리 결과 안내의 [전송자]
    appGroup: "group.com.example.shop"                  // NSE와 공유하는 App Group (선택)
))

// AppDelegate
func application(_ app: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    UNUserNotificationCenter.current().delegate = self
    Task {
        await MsgmcpAdCategory.register()                 // MSGMCP_AD 카테고리(수신거부 버튼) 등록
        await push.requestAuthorization(provisional: true) // 임시 권한(Provisional): 묻지 않고 알림 센터에 조용히 표시
    }
    return true
}

func application(_ app: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    push.register(deviceToken: deviceToken)
}
```

- 권한은 `granted` / `denied` / `provisional` / `unknown` 으로 보고됩니다. iOS의 `authorized`, `ephemeral`은 `granted`, `provisional`은 `provisional`이며 둘 다 수신 대상(subscribed)입니다. 앱이 활성화될 때 `await push.refreshPermission()`을 호출하면 설정 앱에서 바뀐 권한이 반영됩니다.
- 토큰·권한·로그인 상태·앱 버전이 바뀌거나 마지막 등록 후 24시간이 지나면 다시 등록합니다. OS가 토큰을 바꾸면 이전 토큰을 `previous_token`으로 보내 같은 `device_id`를 유지합니다.

### 2. 로그인과 로그아웃

```swift
push.identify(userId: "user-42", token: tokenFromBackend) // cdp.identify도 함께 호출됩니다.
push.reset()                                              // 로그아웃: cdp.reset() + reset 등록
```

로그아웃(`reset`)하면 기기가 새 익명 프로필로 옮겨지고, 회원 프로필의 푸시 동의는 더 이상 이 기기에 적용되지 않습니다(KISA Q&A 04-04). 기기에서 직접 받은 동의는 기기에 남습니다. identity token이 만료돼도 기기가 로그아웃되지는 않습니다. 로그아웃은 반드시 `push.reset()`으로 처리하세요.

### 3. 알림 탭과 수신거부 버튼

```swift
func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                            withCompletionHandler done: @escaping () -> Void) {
    switch push.handle(response) {           // 본문·고객 버튼 탭은 opened 영수증을 보냅니다.
    case .open(let tap) where tap.kind == .link:     openURL(tap.target!)
    case .open(let tap) where tap.kind == .deepLink: route(tap.target!)
    case .consentScreen:                     // 광고 푸시의 [수신거부] 버튼: 로그인 없이 바로 동의 화면
        present(MsgmcpConsentView(push: push, origin: .unsubscribeAction))
    case .notMsgmcp:                         // 메시지오 푸시가 아니면 앱이 직접 처리
        handleOther(response)
    default: break
    }
    done()
}
```

광고 푸시는 고객 버튼 최대 2개 뒤에 항상 `수신거부` 버튼이 붙습니다. 이 버튼은 영수증을 보내지 않으며, 동의 화면에서 광고 수신을 끄면 `action_id: msgmcp_unsubscribe`가 함께 기록됩니다.

### 4. Notification Service Extension (이미지, 수신 영수증, 광고 카테고리)

NSE 타깃에 `MsgmcpPush`를 추가하고 principal class를 다음처럼 만듭니다. 서버는 모든 푸시에 `mutable-content: 1`을 넣어 보냅니다.

```swift
import MsgmcpPush

final class NotificationService: MsgmcpNotificationService {
    override var msgmcpConfiguration: MsgmcpServiceConfiguration? {
        MsgmcpServiceConfiguration(
            publishableKey: "pk_0123456789abcdef0123456789abcdef",
            appIdHeader: "com.example.shop",      // 앱 본체의 번들 ID (NSE 번들 ID가 아님)
            appGroup: "group.com.example.shop"
        )
    }
}
```

NSE는 https 이미지를 첨부하고, `delivered` 영수증을 즉시 보내며, 광고 푸시에 `MSGMCP_AD`(또는 고객 버튼이 있으면 버튼과 수신거부를 담은 파생 카테고리)를 적용합니다. 네트워크 실패나 시간 초과로 보내지 못한 영수증은 App Group 폴더에 남기고, 앱이 다음 전송 주기에 대신 보냅니다. 기존 NSE가 있다면 `MsgmcpNotificationContent.prepare(_:payload:)`를 직접 호출해도 됩니다.

영수증은 분석 동의와 무관한 발송 기록이며 CRM 이벤트 한도에 포함되지 않습니다. CDP 배치와 같은 5초 주기로 최대 100개씩 전송되고, 429·5xx·네트워크 오류만 재시도합니다.

### 5. 푸시 광고 수신 동의

```swift
// SwiftUI 기본 화면: 광고 수신 토글 + 야간(21시~08시) 광고 수신 토글 + 처리 결과 안내
MsgmcpConsentView(push: push)

// 직접 만든 화면에서 호출할 때
let outcome = await push.setPushConsent(ad: true)
// .applied(notices: ["메시지오 / 2026-10-14 / 앱 푸시 광고 수신 동의 / 처리 완료"])
```

- 동의 문구 기본값은 `광고성 정보 수신 동의 (앱 푸시)`입니다. `PushConfiguration.consentWording`으로 바꿀 수 있지만 반드시 **"광고"** 가 들어가야 합니다. 없으면 SDK가 경고(`.consentWordingWithoutAd`)를 보내고 기본 문구를 대신 표시·기록합니다("혜택 알림 동의"는 광고 동의로 인정되지 않습니다).
- 표시한 문구의 SHA-256(`wording_hash`)과 화면 ID(`screen_id`, 기본 `msgmcp.consent.v1`)가 동의 증빙으로 함께 기록됩니다.
- 변경 후에는 시행령 제62조의2에 따른 처리 결과 `[전송자] / 날짜(KST) / 앱 푸시 광고 수신 동의(거부) / 처리 완료`를 화면에 띄웁니다.
- 기기 등록 전이거나 네트워크가 끊겨 있으면 `.queued`를 돌려주고, 등록되거나 연결되면 자동으로 다시 보냅니다.
- 로그인 상태(유효한 identity token)라면 회원 프로필의 동의도 함께 기록됩니다. API·콘솔에서 바꾼 동의의 처리 결과 통지는 고객사 책임입니다.

## English quick start

### 1. Install (Swift Package Manager)

Add https://github.com/autopus-ai/messagio-ios in Xcode and select the `MsgmcpCDP` product.

### 2. Configure

```swift
import MsgmcpCDP

let cdp = try MsgmcpCDP(configuration: CDPConfiguration(
    publishableKey: "pk_0123456789abcdef0123456789abcdef",
    onDiagnostic: { print("msgmcp:", $0) }
))
```

`endpoint` defaults to `https://api.messag.io`. `appId` defaults to the bundle id and is sent as `Msgmcp-App-Id`; add it to the key's `allowed_app_ids`. An invalid key format throws `CDPConfigurationError.invalidPublishableKey`.

### 3. Consent

Consent starts **pending**: events are held in memory only, never persisted or sent.
`setConsent(analytics: true)` persists the queue and starts sending; `setConsent(analytics: false)` clears the queue and stops tracking. `marketingOptOut: true` sends marketing `DENIED`. A publishable key can never send marketing `GRANTED`.

### 4. Track

```swift
cdp.track("product.view", properties: ["sku": "A-100", "price": 12000])
```

Invalid events are dropped locally and reported through `onDiagnostic`. Event names or property keys that look like personal data produce a warning only.

### 5. Identify with a server-issued identity token

Your **backend** signs the token with the workspace identity secret; never ship the secret in the app.

```swift
cdp.identify(userId: "user-42", token: tokenFromBackend, traits: ["plan": "pro"])
cdp.reset() // on logout: new anonymous id, token and queue cleared
```

`user_id` is attached only while the token has more than 30 s left; `anonymous_id` is always sent. On `401 identity_token_invalid` the SDK forgets the token, strips `user_id` and traits from that batch and re-queues it once.

### 6. Background flush (iOS)

Keep a `BackgroundFlushObserver(client:)` alive (see the Korean example); it flushes inside a UIKit background task when the app enters the background.

---

## Behaviour

| Area | Behaviour |
| --- | --- |
| Queue | JSONL at `Application Support/msgmcp-cdp/queue.jsonl`, excluded from backup, `completeUntilFirstUserAuthentication` on iOS; max 500 items (oldest dropped) |
| Flush | every 5 s or at 20 queued events; batches cut by `splitBatch` (100 items, 65,536 bytes) |
| Retry | 5xx, network errors and 429 except `profile_cap_reached` only; `min(60000, 1000·2^attempt)` ms with equal jitter, raised by `Retry-After` (cap 60 s); other statuses drop the batch |
| Clock | queued items the server would reject `too_old` (older than 30 days, or 34 days raw) are dropped locally |
| Item results | rejected items in a 200 are never retried; `event_name_unregistered`, `invalid_event_id`, `dropped_consent` and `too_old` are reported once per code as `.serverDropped(code:)`, any other code as `.itemsRejected` |
| Storage | anonymous id and consent in `UserDefaults`; identity token in the Keychain (`AfterFirstUnlockThisDeviceOnly`) |

Every dependency (transport, clock, queue storage, key-value store, token store, random source, UUID generator, scheduler) is injectable through `CDPDependencies` for tests.

## Unverified

These paths compile but have not run on real hardware:

- Running on a real iOS device. The test suite runs on macOS only.
- `BackgroundFlushObserver` and the `beginBackgroundTask` expiry path.
- `KeychainTokenStore` on device. The tests use `InMemoryTokenStore`.
- iOS file protection on the queue file. The macOS tests check only the backup exclusion.
- MsgmcpPush's UIKit and UserNotifications paths: `MsgmcpNotificationService` (image download, category install, the expiry path), `requestAuthorization(provisional:)`, `handle(_:)` and `MsgmcpAdCategory.register()`. They compile for the iOS Simulator SDK; the macOS tests cover the platform-independent logic behind them.
