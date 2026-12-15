# Messagio iOS SDK

[![CocoaPods](https://img.shields.io/cocoapods/v/MessagioCDP)](https://cocoapods.org/pods/MessagioCDP)

[한국어](#한국어) · [English](#english)

## 한국어

iOS 15 이상 앱용 이벤트·식별·앱 푸시 SDK입니다. 공개용 키(pk_)만 씁니다.

[소스 설치와 배포 현황](https://github.com/autopus-ai/messagio-docs) · [실행 예제](https://github.com/autopus-ai/messagio-examples) · [에이전트 스킬](https://github.com/autopus-ai/messagio-skills)

### 설치

아래 명령은 해당 버전이 레지스트리에 등록된 뒤 사용하세요. 등록 전에는 위 소스 설치 안내를 이용하세요.

```swift
// Package.swift (Swift Package Manager)
.package(url: "https://github.com/autopus-ai/messagio-ios", from: "0.1.0")
// target: .product(name: "MsgmcpCDP", package: "messagio-ios")

// Podfile (CocoaPods)
pod "MessagioCDP", "~> 0.1.0"
```

### 첫 이벤트 기록하기

키는 콘솔 → 개발자 → 공개용 키(`pk_...`)에서 만듭니다.

```swift
import MsgmcpCDP

let cdp = try MsgmcpCDP(configuration: CDPConfiguration(publishableKey: "pk_your_publishable_key",
                                                     endpoint: URL(string: "https://api.messag.io")!))
cdp.setConsent(analytics: true)
cdp.track("app.open")
```

전체 메서드 목록과 오류·재시도 규칙은 [docs/REFERENCE.md](docs/REFERENCE.md)에 있습니다.

- 문서: https://messag.io/developers
- API: https://api.messag.io
- 버전 정책: 0.x 동안에는 마이너 버전에서 호환되지 않는 변경이 있을 수 있고, CHANGELOG에 적습니다. 1.0.0부터는 SemVer를 따릅니다.
- 보안 문제는 [SECURITY.md](SECURITY.md)의 방법으로 비공개 신고해 주세요.

## English

iOS 15+ SDK for events, identity and app push. Publishable keys (pk_) only.

[Build from source and check availability](https://github.com/autopus-ai/messagio-docs) · [Examples](https://github.com/autopus-ai/messagio-examples) · [Agent skills](https://github.com/autopus-ai/messagio-skills)

### Install

Use the following instructions once the version is listed in the registry. Until then, use the source guide above.

```swift
// Package.swift (Swift Package Manager)
.package(url: "https://github.com/autopus-ai/messagio-ios", from: "0.1.0")
// target: .product(name: "MsgmcpCDP", package: "messagio-ios")

// Podfile (CocoaPods)
pod "MessagioCDP", "~> 0.1.0"
```

### Record your first event

Create the key in the console → Developers → publishable key (`pk_...`).

```swift
import MsgmcpCDP

let cdp = try MsgmcpCDP(configuration: CDPConfiguration(publishableKey: "pk_your_publishable_key",
                                                     endpoint: URL(string: "https://api.messag.io")!))
cdp.setConsent(analytics: true)
cdp.track("app.open")
```

Every method, error and retry rule is listed in [docs/REFERENCE.md](docs/REFERENCE.md).

- Documentation: https://messag.io/developers
- API: https://api.messag.io
- Versioning: while on 0.x a minor release may break compatibility, always noted in the CHANGELOG. From 1.0.0 on the package follows SemVer.
- Report security issues privately as described in [SECURITY.md](SECURITY.md).

## License

Apache License 2.0; see [LICENSE](LICENSE) and [NOTICE](NOTICE). Copyright 2026 주식회사 메시지오 (Messagio Inc.).
