import Foundation
import MsgmcpCDP

/// How one push request ended, mapped onto the CDP SDK's retry rules.
enum PushCallOutcome: Equatable {
    /// 2xx with its parsed body.
    case ok(JSONValue?)
    /// 401 identity_token_invalid or 403 identity_token_required: resend without user_id.
    case identityRejected
    /// 429 (time-bound), 5xx or a network failure.
    case retry(retryAfterSeconds: Double?)
    /// Any other answer; a retry cannot change it.
    case drop(status: Int, code: String?)
}

/// Builds PCL01 (devices), PCL03 (receipts) and the CIG04 batch that carries push consent.
/// All three use the publishable key as `k` and send Msgmcp-App-Id, as CIG04 does.
struct PushClient: Sendable {
    let endpoint: URL
    let publishableKey: String
    let appIdHeader: String?
    let transport: HTTPTransport

    static let devicesPath = "/v1/client/push/devices"
    static let receiptsPath = "/v1/client/push/receipts"
    static let batchPath = "/v1/client/batch"

    func request(path: String, body: JSONValue) -> URLRequest {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        let base = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = base + path
        components.queryItems = [URLQueryItem(name: "k", value: publishableKey)]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let appIdHeader { request.setValue(appIdHeader, forHTTPHeaderField: "Msgmcp-App-Id") }
        request.httpBody = JSONWriter.data(body)
        return request
    }

    func send(path: String, body: JSONValue) async -> PushCallOutcome {
        let response: HTTPResponse
        do {
            response = try await transport.send(request(path: path, body: body))
        } catch {
            return .retry(retryAfterSeconds: nil)
        }
        let parsed = try? JSONValue.parse(response.body)
        let code = parsed?.objectValue?["error"]?.objectValue?["code"]?.stringValue
        switch response.status {
        case 200...299:
            return .ok(parsed)
        case 401 where code == "identity_token_invalid", 403 where code == "identity_token_required":
            return .identityRejected
        case let status where RetryPolicy.isRetryable(status: status, code: code):
            return .retry(retryAfterSeconds: RetryPolicy.parseRetryAfter(response.header("Retry-After")))
        default:
            return .drop(status: response.status, code: code)
        }
    }

    /// The first rejection code of a CIG04 answer, if any item was rejected.
    static func firstRejection(_ body: JSONValue?) -> String? {
        guard case .array(let rejected)? = body?.objectValue?["rejected"] else { return nil }
        return rejected.lazy.compactMap { $0.objectValue?["code"]?.stringValue }.first
    }
}
