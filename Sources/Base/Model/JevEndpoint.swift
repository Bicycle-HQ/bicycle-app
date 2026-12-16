import Foundation

/// Where a Jev call goes: URL, model id, and bearer token when the route has one.
public struct JevEndpoint: Sendable, Equatable {
    public var url: URL
    public var model: String
    public var token: String?

    public init(url: URL, model: String, token: String?) {
        self.url = url
        self.model = model
        self.token = token
    }
}
