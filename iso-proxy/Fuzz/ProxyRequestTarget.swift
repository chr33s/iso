import Foundation
import IsoProxyCore

/// `RequestTarget` and `OperationPolicy` on guest request targets. The guest
/// chooses the path and query; it must never choose the upstream host.
public enum ProxyRequestTargetHarness {
  public static func run(_ bytes: [UInt8]) {
    let text = String(decoding: bytes, as: UTF8.self)
    guard let target = try? RequestTarget(text) else { return }
    let raw = Array(target.raw.utf8)
    require(target.raw == text, "target kept verbatim")
    require(raw.first == 0x2F && !target.raw.hasPrefix("//"), "origin form only")
    require(raw.allSatisfy { $0 > 32 && $0 < 127 && $0 != 0x23 && $0 != 0x5C }, "visible ASCII")
    require(!target.path.contains("?") && target.raw.hasPrefix(target.path), "path precedes query")
    for (index, byte) in raw.enumerated() where byte == 0x25 {
      require(index + 2 < raw.count, "complete percent escape")
    }
    for provider in Provider.allCases {
      for method in ["POST", "GET"] {
        guard OperationPolicy.allows(method: method, target: target, provider: provider) else {
          continue
        }
        require(
          documented(method: method, path: target.path, provider: provider),
          "only the documented operations")
        forwardsExactly(target, to: provider)
      }
    }
  }

  /// Written out independently of `OperationPolicy`, from docs/credential-proxy.md.
  static func documented(method: String, path: String, provider: Provider) -> Bool {
    switch (provider, method) {
    case (.anthropic, "POST"): return ["/v1/messages", "/v1/messages/count_tokens"].contains(path)
    case (.openai, "POST"): return path == "/v1/responses"
    case (.google, "GET"): return path == "/v1beta/models"
    case (.google, "POST"):
      let prefix = "/v1beta/models/"
      guard path.hasPrefix(prefix) else { return false }
      let rest = Array(path.utf8.dropFirst(prefix.count))
      guard let colon = rest.firstIndex(of: 0x3A), (1...128).contains(colon) else { return false }
      let model = rest[..<colon]
      let operation = String(decoding: rest[(colon + 1)...], as: UTF8.self)
      return model.allSatisfy { byte in
        (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte)
          || [0x2D, 0x2E, 0x5F].contains(byte)
      } && ["generateContent", "streamGenerateContent", "countTokens"].contains(operation)
    default: return false
    }
  }

  static func forwardsExactly(_ target: RequestTarget, to provider: Provider) {
    // The same Foundation parse `UpstreamClient.request` and
    // `OwnedHTTPRequest` apply: the host stays fixed and the path exact.
    guard let url = URL(string: "https://" + provider.hostname + target.raw),
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return }
    require(url.host == provider.hostname, "upstream host is fixed")
    require(parts.percentEncodedPath == target.path, "forwarded path is the authorized path")
    let uri = parts.percentEncodedPath + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
    require(uri.utf8.allSatisfy { $0 > 32 && $0 < 127 }, "request line stays one token")
  }
}
