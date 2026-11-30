import Foundation
import Logging
import MCP

/// Removes `params.capabilities.experimental` from inbound `initialize` requests.
///
/// MCP Swift SDK 0.12.1 types client `experimental` capabilities as `[String: String]`, but the
/// spec makes each value an object, so a client like Codex that advertises one fails the handshake
/// (swift-sdk#287, fix in unmerged PR #276). Lekon does not read client experimental capabilities.
/// Delete this type once the SDK decodes nested experimental values.
actor ExperimentalCapabilityStrippingTransport: Transport {
    private let base: StdioTransport

    nonisolated var logger: Logger { base.logger }

    init(base: StdioTransport = StdioTransport()) {
        self.base = base
    }

    func connect() async throws { try await base.connect() }

    func disconnect() async { await base.disconnect() }

    func send(_ data: Data) async throws { try await base.send(data) }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        let base = self.base
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await message in await base.receive() {
                        continuation.yield(Self.removingClientExperimentalCapabilities(from: message))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Returns `message` unchanged unless it is an `initialize` request (or a batch containing one)
    /// that carries client experimental capabilities. Unparseable data passes through for the SDK to reject.
    static func removingClientExperimentalCapabilities(from message: Data) -> Data {
        guard let json = try? JSONSerialization.jsonObject(with: message) else { return message }
        let stripped: Any
        if var request = json as? [String: Any], stripExperimental(from: &request) {
            stripped = request
        } else if let batch = json as? [Any] {
            var changed = false
            stripped = batch.map { item -> Any in
                guard var request = item as? [String: Any], stripExperimental(from: &request) else { return item }
                changed = true
                return request
            }
            guard changed else { return message }
        } else {
            return message
        }
        return (try? JSONSerialization.data(withJSONObject: stripped)) ?? message
    }

    private static func stripExperimental(from request: inout [String: Any]) -> Bool {
        guard request["method"] as? String == "initialize",
              var params = request["params"] as? [String: Any],
              var capabilities = params["capabilities"] as? [String: Any],
              capabilities.removeValue(forKey: "experimental") != nil
        else { return false }
        params["capabilities"] = capabilities
        request["params"] = params
        return true
    }
}
