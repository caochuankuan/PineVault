import CryptoKit
import Foundation
import LocalAuthentication
import Security

private func reply(_ obj: [String: Any]) -> UnsafeMutablePointer<CChar>? {
    let data = try? JSONSerialization.data(withJSONObject: obj)
    let str = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false,\"error\":\"encode failed\"}"
    return strdup(str)
}

@_cdecl("pv_se_unwrap_vault_key")
public func pv_se_unwrap_vault_key() -> UnsafeMutablePointer<CChar>? {
    do {
        let file = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/app.pinevault.client/PineVault/device_unlock_macos.json")
        let data = try Data(contentsOf: file)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pkB64 = obj["privateKey"] as? String,
              let peerB64 = obj["peerPublicKey"] as? String,
              let saltB64 = obj["salt"] as? String,
              let sealedB64 = obj["sealedVaultKey"] as? String,
              let pkData = Data(base64Encoded: pkB64),
              let peerData = Data(base64Encoded: peerB64),
              let salt = Data(base64Encoded: saltB64),
              let sealed = Data(base64Encoded: sealedB64)
        else {
            return reply(["ok": false, "error": "设备解锁未开启或绑定文件无效，请先在松匣中开启设备解锁"])
        }

        let ctx = LAContext()
        ctx.localizedReason = "验证身份以在浏览器中解锁松匣"
        ctx.localizedFallbackTitle = "使用系统密码"

        let privateKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(
            dataRepresentation: pkData,
            authenticationContext: ctx
        )
        let peerPublicKey = try P256.KeyAgreement.PublicKey(x963Representation: peerData)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peerPublicKey)
        let symKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("PineVault macOS device unlock v1".utf8),
            outputByteCount: 32
        )
        let box = try AES.GCM.SealedBox(combined: sealed)
        let vaultKey = try AES.GCM.open(box, using: symKey)
        return reply(["ok": true, "key": vaultKey.base64EncodedString()])
    } catch {
        let nsError = error as NSError
        return reply(["ok": false, "error": nsError.localizedDescription])
    }
}

@_cdecl("pv_se_free_string")
public func pv_se_free_string(ptr: UnsafeMutablePointer<CChar>?) {
    free(ptr)
}
