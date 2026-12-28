import Foundation

extension DirectHermesClient {
    /// A pushed page cannot migrate an unfinished edit to a later connection.
    func gatewayAdministration(profile: String, current: @escaping @MainActor () -> Bool) -> OpenClawAdministration? {
        guard let gateway = openClaw else { return nil }
        let secure = endpoint.baseURL.scheme == "https" || endpoint.isLiteralLoopback
        return OpenClawAdministration(gateway: gateway, profile: profile, secureTransport: secure, baseURL: endpoint.baseURL) { [weak self, weak gateway] in
            guard let gateway, let self, self.isConnected, self.openClaw === gateway else { return false }
            return current()
        }
    }
}
