import Foundation
import CryptoKit

/// OpenClaw Gateway v4. The private key belongs to one configured computer and
/// stays with its credentials. The challenge is never trusted as a redirect.
enum OpenClawHandshake {
    static func newKey() -> Data { Curve25519.Signing.PrivateKey().rawRepresentation }

    static func deviceID(_ raw: Data) throws -> String {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        return SHA256.hash(data: key.publicKey.rawRepresentation).map { String(format: "%02x", $0) }.joined()
    }

    static func connect(_ challenge: BighelpJSONValue, saved: DirectHermesSavedConnection, id: String) throws -> String {
        guard let raw = saved.openClawDeviceKey, case .bearer(let token, nil, nil) = saved.authentication,
              let frame = challenge.object, frame["type"]?.string == "event",
              frame["event"]?.string == "connect.challenge", let payload = frame["payload"]?.object,
              let ts = payload["ts"]?.integer, ts >= 0,
              let nonce = payload["nonce"]?.string, !nonce.isEmpty, nonce.utf8.count <= 512,
              nonce.utf8.allSatisfy({ (33...126).contains($0) && $0 != 124 }) else {
            throw DirectHermesError.invalidResponse
        }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        let fingerprint = try deviceID(raw)
        var scopes = ["operator.read", "operator.write", "operator.approvals", "operator.questions"]
        if saved.openClawAdmin == true { scopes.append("operator.admin") }
        let client = "gateway-client"
        #if targetEnvironment(macCatalyst)
        let platform = "macos"
        #elseif os(visionOS)
        let platform = "visionos"
        #else
        let platform = "ios"
        #endif
        let message = ["v3", fingerprint, client, "ui", "operator", scopes.joined(separator: ","),
                       String(ts), token, nonce, platform, ""].joined(separator: "|")
        let signature = try key.signature(for: Data(message.utf8))
        let request: BighelpJSONValue = .object([
            "type": .string("req"), "id": .string(id), "method": .string("connect"),
            "params": .object([
                "minProtocol": .integer(4), "maxProtocol": .integer(4), "role": .string("operator"),
                "client": .object(["id": .string(client), "mode": .string("ui"), "displayName": .string("Bighelp"),
                                   "platform": .string(platform), "version": .string("1.0")]),
                "auth": .object(["token": .string(token)]), "scopes": .array(scopes.map(BighelpJSONValue.string)),
                "caps": .array([.string("tool-events"), .string("approvals"), .string("exec-approvals"), .string("plugin-approvals"),
                                 .string("approval-review-evidence"), .string("model-selection-policy"), .string("chat-history-queue-observation")]),
                "device": .object(["id": .string(fingerprint), "nonce": .string(nonce), "signedAt": .integer(ts),
                                   "publicKey": .string(base64URL(key.publicKey.rawRepresentation)),
                                   "signature": .string(base64URL(signature))])
            ])
        ])
        return String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
