import Foundation

protocol ProofProvider: Sendable {
    func makeKey() -> Data
    func sign(method: String, url: URL, key: Data, accessToken: String?) throws -> String
}

#if canImport(CryptoKit)
import CryptoKit

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

struct DeviceProof: ProofProvider {
    func makeKey() -> Data { P256.Signing.PrivateKey().rawRepresentation }

    func sign(method: String, url: URL, key: Data, accessToken: String?) throws -> String {
        guard var target = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw T3Error.invalidLink }
        target.query = nil
        target.fragment = nil
        guard let htu = target.url?.absoluteString else { throw T3Error.invalidLink }
        do {
            let privateKey = try P256.Signing.PrivateKey(rawRepresentation: key)
            let point = privateKey.publicKey.x963Representation
            let jwk = ["kty": "EC", "crv": "P-256", "x": point.subdata(in: 1..<33).base64URL,
                       "y": point.subdata(in: 33..<65).base64URL]
            let header: [String: Any] = ["typ": "dpop+jwt", "alg": "ES256", "jwk": jwk]
            var payload: [String: Any] = ["htm": method, "htu": htu, "jti": UUID().uuidString,
                                          "iat": Int(Date().timeIntervalSince1970)]
            if let accessToken {
                payload["ath"] = Data(SHA256.hash(data: Data(accessToken.utf8))).base64URL
            }
            let encoded = try [header, payload].map { try JSONSerialization.data(withJSONObject: $0).base64URL }
            let input = encoded.joined(separator: ".")
            let signature = try privateKey.signature(for: Data(input.utf8))
            return input + "." + signature.rawRepresentation.base64URL
        } catch {
            throw T3Error.proofRejected
        }
    }
}
#endif
