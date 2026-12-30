//
//  PasskeyCoordinator.swift
//  PineVault AutoFill 凭据提供程序扩展 — Apple Passkey Provider 注册 / 断言协调器
//
//  职责：
//   * 解析 `ASPasskeyCredentialRequest`（relyingPartyIdentifier、clientDataHash、
//     userName / userHandle / credentialID / recordIdentifier）；
//   * 组装 WebAuthn authenticatorData（rpIdHash ‖ flags ‖ signCount[‖ 注册时附加凭证数据]）；
//   * 经注入闭包调用外部 Rust/Swift P-256（ES256）签名接口；本文件不引用任何外部桥接
//     类名，外部依赖仅通过下方 `PasskeySigningInput` / `PasskeySigningOutput` 两张
//     自包含契约类型交换；
//   * 用纯 Swift CBOR 编码器生成 `fmt="none"` 的 attestationObject；
//   * 返回 SDK 凭据对象，供 `extensionContext.completeRegistrationRequest(using:)` /
//     `completeAssertionRequest(using:)` 回填。
//
//  SDK 核实（iPhoneOS 27.3 SDK，AuthenticationServices）：
//   * 本 SDK 不存在独立的 `ASPasskeyRegistrationRequest` / `ASPasskeyAssertionRequest`
//     类型；注册与断言请求统一为 `ASPasskeyCredentialRequest`（遵循 `ASCredentialRequest`）。
//   * 请求只暴露 `clientDataHash`（SHA-256(clientDataJSON)），不向扩展暴露原始 challenge
//     或 clientDataJSON；签名报文 = `authenticatorData ‖ clientDataHash`。
//   * 断言凭据初始化器（iOS 17）：
//     `ASPasskeyAssertionCredential(userHandle:relyingParty:signature:clientDataHash:
//      authenticatorData:credentialID:)`
//     带 `extensionOutput:` 的重载为 iOS 18+。
//   * 注册凭据初始化器（iOS 17）：
//     `ASPasskeyRegistrationCredential(relyingParty:clientDataHash:credentialID:
//      attestationObject:)`
//     带 `extensionOutput:` 的重载为 iOS 18+。
//   * 签名格式：WebAuthn ECDSA P-256 签名以 ASN.1 DER（RFC 5480）编码；外部 Rust
//     passkey 后端返回 base64 DER，桥接层解码为 `Data` 后经 `PasskeySigningOutput` 传入。
//
//  注意：本文件自包含，独立 `swiftc -typecheck` 阶段不依赖 SharedCore / Flutter / 外部 FFI
//  产物；签名闭包为 nil 时协调器抛出 `.signerUnavailable`，由宿主装配阶段接线。

@preconcurrency import AuthenticationServices
import CryptoKit
import Foundation

// MARK: - 错误

/// Passkey 协调器错误。
public enum PasskeyCoordinatorError: Error, Equatable, Sendable {
    /// 请求未携带可解析的 passkey 身份（或不是 passkey 请求）。
    case missingIdentity
    /// clientDataHash 不是 32 字节 SHA-256 摘要。
    case invalidClientDataHash
    /// 签名 / 密钥生成闭包尚未接线。
    case signerUnavailable
    /// 签名后端执行失败（透传原因字符串）。
    case signerFailed(String)
    /// 签名后端输出形态非法（缺公钥坐标 / 凭证标识 / 签名等）。
    case invalidSignerOutput(String)
}

// MARK: - 签名契约（自包含类型，不引用落盘的外部桥接类型）

/// 签名 / 密钥生成动作模式。
public enum PasskeySigningMode: Sendable {
    /// 注册：生成新的 P-256 密钥对与凭证标识。
    case registration
    /// 断言：用已有私钥对 `authenticatorData ‖ clientDataHash` 做 ES256 签名。
    case assertion
}

/// 注入签名接口的输入。由协调器从 SDK 请求组装，字段语义与 WebAuthn 断言一致。
public struct PasskeySigningInput: Sendable {
    /// 动作模式。
    public let mode: PasskeySigningMode
    /// Relying party identifier（域名，不含 scheme）。
    public let relyingPartyIdentifier: String
    /// 32 字节 SHA-256(clientDataJSON)。
    public let clientDataHash: Data
    /// 显示用户名（来自 `ASPasskeyCredentialIdentity.userName`）。
    public let userName: String
    /// 用户句柄（userHandle）。
    public let userHandle: Data
    /// 断言：已有凭证 ID；注册：nil。
    public let credentialID: Data?
    /// 扩展内部记录标识，供后端在库中定位对应私钥条目。
    public let recordIdentifier: String?
    /// 已组装好的 authenticatorData；断言签名报文 = `authenticatorData ‖ clientDataHash`。
    /// 注册（none attestation）不使用该字段做签名。
    public let authenticatorData: Data
    /// 本次使用的签名计数器（大端 4 字节，由协调器给出；后端可在输出中回显）。
    public let signCount: UInt32

    public init(
        mode: PasskeySigningMode,
        relyingPartyIdentifier: String,
        clientDataHash: Data,
        userName: String,
        userHandle: Data,
        credentialID: Data?,
        recordIdentifier: String?,
        authenticatorData: Data,
        signCount: UInt32
    ) {
        self.mode = mode
        self.relyingPartyIdentifier = relyingPartyIdentifier
        self.clientDataHash = clientDataHash
        self.userName = userName
        self.userHandle = userHandle
        self.credentialID = credentialID
        self.recordIdentifier = recordIdentifier
        self.authenticatorData = authenticatorData
        self.signCount = signCount
    }
}

/// 注入签名接口的输出。P-256 / ES256；签名为 ASN.1 DER。
public struct PasskeySigningOutput: Sendable {
    /// ECDSA P-256 签名，ASN.1 DER（RFC 5480）。断言必填。
    public let signatureDER: Data?
    /// 注册：P-256 公钥 x 坐标（32 字节）。
    public let publicKeyX: Data?
    /// 注册：P-256 公钥 y 坐标（32 字节）。
    public let publicKeyY: Data?
    /// 注册：新凭证 ID；缺省时由协调器生成随机 16 字节。
    public let credentialID: Data?
    /// 注册：不透明私钥材料，由宿主持久化；协调器不解析其内部格式。
    public let privateKeyMaterial: Data?
    /// 实际使用的签名计数器；缺省沿用输入值。
    public let signCount: UInt32?

    public init(
        signatureDER: Data? = nil,
        publicKeyX: Data? = nil,
        publicKeyY: Data? = nil,
        credentialID: Data? = nil,
        privateKeyMaterial: Data? = nil,
        signCount: UInt32? = nil
    ) {
        self.signatureDER = signatureDER
        self.publicKeyX = publicKeyX
        self.publicKeyY = publicKeyY
        self.credentialID = credentialID
        self.privateKeyMaterial = privateKeyMaterial
        self.signCount = signCount
    }
}

/// 签名桥接装配点。
///
/// 宿主（SharedCore / FFI 适配器）在装配时注入 Rust/Swift P-256 实现；独立类型检查阶段
/// 为 `nil`，协调器据此抛出 `.signerUnavailable`。闭包内不得在扩展进程内落盘明文私钥。
public enum PasskeyBridge {
    public static var sign: (@Sendable (PasskeySigningInput) throws -> PasskeySigningOutput)?
}

/// 注册成功结果：SDK 凭据 + 需由宿主持久化的凭证材料。
///
/// 注意：`ASPasskeyRegistrationCredential` 在当前 SDK 未标注 `Sendable`，故本结构不
/// 声明 `Sendable`；其生命周期局限于单次扩展回调。
public struct PasskeyRegistrationResult {
    /// 供 `completeRegistrationRequest(using:)` 回填的注册凭据。
    public let credential: ASPasskeyRegistrationCredential
    /// 凭证 ID。
    public let credentialID: Data
    /// P-256 公钥 x 坐标（32 字节）。
    public let publicKeyX: Data
    /// P-256 公钥 y 坐标（32 字节）。
    public let publicKeyY: Data
    /// 不透明私钥材料（宿主持久化，格式由后端约定）。
    public let privateKeyMaterial: Data?
}

// MARK: - authenticatorData 标志位

/// WebAuthn authenticatorData flags 位（字节级位域）。
private struct AuthenticatorFlags: OptionSet, Sendable {
    let rawValue: UInt8

    /// User Presented（0x01）：用户已完成存在性检测。
    static let userPresented = Self(rawValue: 0x01)
    /// User Verified（0x04）：用户已通过身份验证。
    static let userVerified = Self(rawValue: 0x04)
    /// Attested Credential Data included（0x40）：注册时附加凭证数据。
    static let attestedCredentialIncluded = Self(rawValue: 0x40)
}

// MARK: - 协调器

/// Passkey 注册 / 断言协调器（纯静态、无状态）。
public enum PasskeyCoordinator {

    // MARK: 公开入口 — 断言

    /// 由断言请求生成 `ASPasskeyAssertionCredential`。
    ///
    /// 控制器在 `-prepareInterfaceToProvideCredential(for:)` /
    /// `-provideCredentialWithoutUserInteraction(for:)` 等回调中，确认请求为
    /// passkey 断言后调用本方法；返回值直接交给
    /// `extensionContext.completeAssertionRequest(using:completionHandler:)`。
    @available(iOS 17.0, *)
    public static func makeAssertionCredential(
        from request: ASPasskeyCredentialRequest
    ) throws -> ASPasskeyAssertionCredential {
        let parsed = try parse(request)

        let authenticatorData = try buildAuthenticatorData(
            rpId: parsed.relyingPartyIdentifier,
            flags: [.userPresented, .userVerified],
            signCount: parsed.signCount,
            attestedCredentialData: nil
        )

        let input = PasskeySigningInput(
            mode: .assertion,
            relyingPartyIdentifier: parsed.relyingPartyIdentifier,
            clientDataHash: parsed.clientDataHash,
            userName: parsed.userName,
            userHandle: parsed.userHandle,
            credentialID: parsed.credentialID,
            recordIdentifier: parsed.recordIdentifier,
            authenticatorData: authenticatorData,
            signCount: parsed.signCount
        )

        let output = try invokeSigner(input: input)

        guard let signatureDER = output.signatureDER, !signatureDER.isEmpty else {
            throw PasskeyCoordinatorError.invalidSignerOutput("断言缺少 DER 签名")
        }
        let credentialID = output.credentialID ?? parsed.credentialID
        guard !credentialID.isEmpty else {
            throw PasskeyCoordinatorError.invalidSignerOutput("断言缺少凭证 ID")
        }

        return ASPasskeyAssertionCredential(
            userHandle: parsed.userHandle,
            relyingParty: parsed.relyingPartyIdentifier,
            signature: signatureDER,
            clientDataHash: parsed.clientDataHash,
            authenticatorData: authenticatorData,
            credentialID: credentialID
        )
    }

    /// 重载：接受通用 `any ASCredentialRequest`，内部向下转型为 passkey 请求。
    @available(iOS 17.0, *)
    public static func makeAssertionCredential(
        from request: any ASCredentialRequest
    ) throws -> ASPasskeyAssertionCredential {
        guard let passkeyRequest = request as? ASPasskeyCredentialRequest else {
            throw PasskeyCoordinatorError.missingIdentity
        }
        return try makeAssertionCredential(from: passkeyRequest)
    }

    // MARK: 公开入口 — 注册

    /// 由注册请求生成注册凭据与需持久化的凭证材料。
    ///
    /// 控制器在 `-prepareInterfaceForPasskeyRegistration:` 回调中调用；返回的
    /// `credential` 交给 `extensionContext.completeRegistrationRequest(using:
    /// completionHandler:)`，其余字段由宿主写入 vault 与最小索引。
    @available(iOS 17.0, *)
    public static func makeRegistrationResult(
        from request: ASPasskeyCredentialRequest
    ) throws -> PasskeyRegistrationResult {
        let parsed = try parse(request)

        // none attestation：注册阶段不对外签名，先让后端生成 P-256 密钥对与凭证 ID。
        let provisionalAuthenticatorData = try buildAuthenticatorData(
            rpId: parsed.relyingPartyIdentifier,
            flags: [.userPresented, .userVerified, .attestedCredentialIncluded],
            signCount: 0,
            attestedCredentialData: nil
        )

        let input = PasskeySigningInput(
            mode: .registration,
            relyingPartyIdentifier: parsed.relyingPartyIdentifier,
            clientDataHash: parsed.clientDataHash,
            userName: parsed.userName,
            userHandle: parsed.userHandle,
            credentialID: nil,
            recordIdentifier: parsed.recordIdentifier,
            authenticatorData: provisionalAuthenticatorData,
            signCount: 0
        )

        let output = try invokeSigner(input: input)

        guard let publicKeyX = output.publicKeyX, publicKeyX.count == 32,
              let publicKeyY = output.publicKeyY, publicKeyY.count == 32 else {
            throw PasskeyCoordinatorError.invalidSignerOutput(
                "注册缺少 32 字节 P-256 公钥坐标（x/y）"
            )
        }
        let credentialID = output.credentialID ?? randomCredentialID()
        guard !credentialID.isEmpty else {
            throw PasskeyCoordinatorError.invalidSignerOutput("注册缺少凭证 ID")
        }

        // 注册 authenticatorData：rpIdHash ‖ flags(UP|UV|AT) ‖ signCount(BE u32) ‖ 附加凭证数据。
        let cosePublicKey = try CborEncoder.encodeCosePublicKey(x: publicKeyX, y: publicKeyY)
        let attestedCredentialData = buildAttestedCredentialData(
            credentialID: credentialID,
            cosePublicKey: cosePublicKey
        )
        let authenticatorData = try buildAuthenticatorData(
            rpId: parsed.relyingPartyIdentifier,
            flags: [.userPresented, .userVerified, .attestedCredentialIncluded],
            signCount: 0,
            attestedCredentialData: attestedCredentialData
        )
        let attestationObject = try CborEncoder.encodeAttestationObject(
            authenticatorData: authenticatorData
        )

        let credential = ASPasskeyRegistrationCredential(
            relyingParty: parsed.relyingPartyIdentifier,
            clientDataHash: parsed.clientDataHash,
            credentialID: credentialID,
            attestationObject: attestationObject
        )

        return PasskeyRegistrationResult(
            credential: credential,
            credentialID: credentialID,
            publicKeyX: publicKeyX,
            publicKeyY: publicKeyY,
            privateKeyMaterial: output.privateKeyMaterial
        )
    }

    /// 重载：接受通用 `any ASCredentialRequest`，内部向下转型为 passkey 请求。
    @available(iOS 17.0, *)
    public static func makeRegistrationResult(
        from request: any ASCredentialRequest
    ) throws -> PasskeyRegistrationResult {
        guard let passkeyRequest = request as? ASPasskeyCredentialRequest else {
            throw PasskeyCoordinatorError.missingIdentity
        }
        return try makeRegistrationResult(from: passkeyRequest)
    }

    // MARK: 内部辅助

    /// 调用注入的签名闭包；统一包装未接线 / 后端失败错误。
    private static func invokeSigner(input: PasskeySigningInput) throws -> PasskeySigningOutput {
        guard let signer = PasskeyBridge.sign else {
            throw PasskeyCoordinatorError.signerUnavailable
        }
        do {
            return try signer(input)
        } catch {
            throw PasskeyCoordinatorError.signerFailed("\(error)")
        }
    }

    /// 从 SDK 请求解析协调器所需的非敏感字段。
    private static func parse(_ request: ASPasskeyCredentialRequest) throws -> ParsedRequest {
        guard let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity else {
            throw PasskeyCoordinatorError.missingIdentity
        }

        let clientDataHash = request.clientDataHash
        guard clientDataHash.count == 32 else {
            throw PasskeyCoordinatorError.invalidClientDataHash
        }
        guard !identity.relyingPartyIdentifier.isEmpty else {
            throw PasskeyCoordinatorError.missingIdentity
        }

        return ParsedRequest(
            relyingPartyIdentifier: identity.relyingPartyIdentifier,
            clientDataHash: clientDataHash,
            userName: identity.userName,
            userHandle: identity.userHandle,
            credentialID: identity.credentialID,
            recordIdentifier: identity.recordIdentifier,
            signCount: 0
        )
    }

    /// 组装 authenticatorData。
    ///
    /// 结构：`rpIdHash(32) ‖ flags(1) ‖ signCount(4, BE u32) ‖ [attestedCredentialData]`。
    private static func buildAuthenticatorData(
        rpId: String,
        flags: AuthenticatorFlags,
        signCount: UInt32,
        attestedCredentialData: Data?
    ) throws -> Data {
        var data = Data()

        let rpIdHash = SHA256.hash(data: Data(rpId.utf8))
        data.append(contentsOf: rpIdHash)

        data.append(flags.rawValue)

        var countBytes = signCount.bigEndian
        withUnsafeBytes(of: &countBytes) { buffer in
            data.append(contentsOf: buffer)
        }

        if let attestedCredentialData {
            data.append(attestedCredentialData)
        }
        return data
    }

    /// 组装注册时的附加凭证数据：
    /// `aaguid(16) ‖ credentialLength(2, BE) ‖ credentialID ‖ COSE 公钥(CBOR)`。
    /// 无企业 AAGUID 时写 16 字节 0x00（WebAuthn/CTAP2 规范布局）。
    private static func buildAttestedCredentialData(
        credentialID: Data,
        cosePublicKey: Data
    ) -> Data {
        var data = Data()

        // AAGUID：16 字节，本实现不具备真实企业 AAGUID，填零。
        data.append(contentsOf: [UInt8](repeating: 0, count: 16))

        let length = UInt16(credentialID.count)
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(credentialID)
        data.append(cosePublicKey)
        return data
    }

    /// 生成随机凭证 ID（16 字节）；后端未自带凭证 ID 时使用。
    private static func randomCredentialID() -> Data {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in bytes.indices {
            bytes[index] = rng.next()
        }
        return Data(bytes)
    }
}

/// 解析后的请求字段（内部值类型）。
private struct ParsedRequest {
    let relyingPartyIdentifier: String
    let clientDataHash: Data
    let userName: String
    let userHandle: Data
    let credentialID: Data
    let recordIdentifier: String?
    let signCount: UInt32
}

// MARK: - 纯 Swift CBOR 编码器（map / bytes / int / text）

/// 最小 CBOR 编码器，仅覆盖 WebAuthn / COSE 公钥与 attestationObject 所需类型。
///
/// 支持：无符号整数（major 0）、负整数（major 1）、字节串（major 2）、文本串
/// （major 3）、map（major 5）；不实现数组 / 标签 / 浮点等本流程不需要的类型。
enum CborEncoder {

    /// 编码 COSE_Key 公钥（不含私钥 d）：
    /// `{1: 2, 3: -7, -1: 1, -2: x, -3: y}`
    /// （kty=EC2，alg=ES256(-7)，crv=P-256(1)，x/y 为未压缩坐标字节串）。
    static func encodeCosePublicKey(x: Data, y: Data) throws -> Data {
        let map: [CborKey: CborValue] = [
            .int(1): .unsignedInt(2),    // kty = EC2
            .int(3): .negativeInt(6),    // alg = ES256 = -7（CBOR major 1：负整数编码 n 表示 -1 - n，故 -7 取 n=6）
            .int(-1): .unsignedInt(1),   // crv = P-256 = 1
            .int(-2): .bytes(x),          // x 坐标
            .int(-3): .bytes(y),          // y 坐标
        ]
        return try encodeMap(map)
    }

    /// 编码 `fmt="none"` 的 attestationObject：
    /// `{"fmt": "none", "attStmt": {}, "authData": <authenticatorData>}`。
    static func encodeAttestationObject(authenticatorData: Data) throws -> Data {
        let map: [CborKey: CborValue] = [
            .text("fmt"): .text("none"),
            .text("attStmt"): .map([:]),
            .text("authData"): .bytes(authenticatorData),
        ]
        return try encodeMap(map)
    }

    // MARK: 编码实现

    /// CBOR 值。
    enum CborValue: Sendable {
        case unsignedInt(UInt64)
        /// 负整数的量级 `n = -1 - value`（major 1）。
        case negativeInt(UInt64)
        case bytes(Data)
        case text(String)
        case map([CborKey: CborValue])
    }

    /// CBOR map 键：整数标签或文本键。
    enum CborKey: Hashable, Sendable {
        case int(Int64)
        case text(String)
    }

    private static func encodeMap(_ map: [CborKey: CborValue]) throws -> Data {
        var out = Data()
        appendHead(major: 5, argument: UInt64(map.count), to: &out)

        // 按编码后键字节排序，保证 map 键序确定（RFC 8949 推荐顺序）。
        let orderedKeys = map.keys.sorted { lhs, rhs in
            encodeKey(lhs).lexicographicallyPrecedes(encodeKey(rhs))
        }
        for key in orderedKeys {
            out.append(encodeKey(key))
            guard let value = map[key] else { continue }
            out.append(try encodeValue(value))
        }
        return out
    }

    private static func encodeValue(_ value: CborValue) throws -> Data {
        switch value {
        case .unsignedInt(let n):
            return encodeHead(major: 0, argument: n)
        case .negativeInt(let n):
            return encodeHead(major: 1, argument: n)
        case .bytes(let data):
            var out = encodeHead(major: 2, argument: UInt64(data.count))
            out.append(data)
            return out
        case .text(let string):
            let utf8 = Data(string.utf8)
            var out = encodeHead(major: 3, argument: UInt64(utf8.count))
            out.append(utf8)
            return out
        case .map(let map):
            return try encodeMap(map)
        }
    }

    private static func encodeKey(_ key: CborKey) -> Data {
        switch key {
        case .int(let value):
            if value >= 0 {
                return encodeHead(major: 0, argument: UInt64(value))
            } else {
                // major 1：argument = -1 - value（value 为负）。
                return encodeHead(major: 1, argument: UInt64(-1 - value))
            }
        case .text(let string):
            let utf8 = Data(string.utf8)
            var out = encodeHead(major: 3, argument: UInt64(utf8.count))
            out.append(utf8)
            return out
        }
    }

    /// 编码并写入 CBOR 头部：major type（高 3 位）+ 附加信息（低 5 位）。
    private static func appendHead(major: UInt8, argument: UInt64, to out: inout Data) {
        out.append(contentsOf: encodeHead(major: major, argument: argument))
    }

    private static func encodeHead(major: UInt8, argument: UInt64) -> Data {
        var out = Data()
        let majorBits = (major & 0x07) << 5

        switch argument {
        case ..<24:
            out.append(majorBits | UInt8(argument))
        case ..<0x100:
            out.append(majorBits | 24)
            out.append(UInt8(argument))
        case ..<0x10000:
            out.append(majorBits | 25)
            let value = UInt16(argument).bigEndian
            withUnsafeBytes(of: value) { out.append(contentsOf: $0) }
        case ..<0x100000000:
            out.append(majorBits | 26)
            let value = UInt32(argument).bigEndian
            withUnsafeBytes(of: value) { out.append(contentsOf: $0) }
        default:
            out.append(majorBits | 27)
            let value = argument.bigEndian
            withUnsafeBytes(of: value) { out.append(contentsOf: $0) }
        }
        return out
    }
}
