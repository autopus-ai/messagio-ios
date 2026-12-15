import Foundation

enum UploadOutcome {
    case accepted(rejected: [(index: Int, code: String)])
    case tokenRejected
    case retry(retryAfterSeconds: Double?)
    case drop(status: Int, code: String?)
}

/// Builds the CIG04 request and maps the response onto the SDK's retry rules.
struct Uploader: Sendable {
    let endpoint: URL
    let publishableKey: String
    let appId: String?
    let transport: HTTPTransport

    static func envelope(items: [JSONValue], sentAt: String, identityToken: String?) -> JSONValue {
        var body: [String: JSONValue] = ["batch": .array(items), "sent_at": .string(sentAt)]
        if let identityToken { body["identity_token"] = .string(identityToken) }
        return .object(body)
    }

    func request(items: [JSONValue], sentAt: String, identityToken: String?) -> URLRequest {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + "/v1/client/batch"
        components.queryItems = [URLQueryItem(name: "k", value: publishableKey)]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let appId { request.setValue(appId, forHTTPHeaderField: "Msgmcp-App-Id") }
        request.httpBody = JSONWriter.data(Self.envelope(items: items, sentAt: sentAt, identityToken: identityToken))
        return request
    }

    func send(items: [JSONValue], sentAt: String, identityToken: String?) async -> UploadOutcome {
        let response: HTTPResponse
        do {
            response = try await transport.send(request(items: items, sentAt: sentAt, identityToken: identityToken))
        } catch {
            return .retry(retryAfterSeconds: nil)
        }
        let body = try? JSONValue.parse(response.body)
        switch response.status {
        case 200...299:
            return .accepted(rejected: Self.rejections(in: body))
        case 401 where Self.errorCode(in: body) == "identity_token_invalid":
            return .tokenRejected
        case let status where RetryPolicy.isRetryable(status: status, code: Self.errorCode(in: body)):
            return .retry(retryAfterSeconds: RetryPolicy.parseRetryAfter(response.header("Retry-After")))
        default:
            return .drop(status: response.status, code: Self.errorCode(in: body))
        }
    }

    private static func errorCode(in body: JSONValue?) -> String? {
        body?.objectValue?["error"]?.objectValue?["code"]?.stringValue
    }

    private static func rejections(in body: JSONValue?) -> [(index: Int, code: String)] {
        guard case .array(let rejected)? = body?.objectValue?["rejected"] else { return [] }
        return rejected.compactMap { entry in
            guard let object = entry.objectValue, case .number(let index)? = object["index"],
                  let code = object["code"]?.stringValue else { return nil }
            return (Int(index), code)
        }
    }
}
