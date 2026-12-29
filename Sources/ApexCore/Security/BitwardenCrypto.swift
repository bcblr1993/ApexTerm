import Foundation
import CryptoKit
import CommonCrypto
import Security

/// Bitwarden / Vaultwarden KDF algorithm identifier returned by `/identity/accounts/prelogin`.
public enum BitwardenKDFType: Int, Codable, Equatable, Sendable {
    case pbkdf2SHA256 = 0
    case argon2id = 1
}

/// KDF parameters returned by Bitwarden / Vaultwarden prelogin or token responses.
public struct BitwardenKDFParams: Equatable, Sendable {
    public let type: BitwardenKDFType
    public let iterations: Int
    public let memoryMB: Int?
    public let parallelism: Int?

    public init(
        type: BitwardenKDFType = .pbkdf2SHA256,
        iterations: Int = 600_000,
        memoryMB: Int? = nil,
        parallelism: Int? = nil
    ) {
        self.type = type
        self.iterations = iterations
        self.memoryMB = memoryMB
        self.parallelism = parallelism
    }
}

/// Bitwarden 512-bit (32B AES-256 encKey + 32B HMAC-SHA256 macKey) or legacy 256-bit symmetric key.
public struct BitwardenSymmetricKey: Equatable, Sendable {
    public let encKey: Data
    public let macKey: Data?

    public init(encKey: Data, macKey: Data? = nil) throws {
        guard encKey.count == 32 else {
            throw BitwardenCryptoError.invalidKeyLength(expected: 32, actual: encKey.count)
        }
        if let macKey, macKey.count != 32 {
            throw BitwardenCryptoError.invalidKeyLength(expected: 32, actual: macKey.count)
        }
        self.encKey = encKey
        self.macKey = macKey
    }

    public init(combined: Data) throws {
        if combined.count == 64 {
            self.encKey = Data(combined.prefix(32))
            self.macKey = Data(combined.suffix(32))
        } else if combined.count == 32 {
            self.encKey = combined
            self.macKey = nil
        } else {
            throw BitwardenCryptoError.invalidKeyLength(expected: 64, actual: combined.count)
        }
    }

    public var combinedData: Data {
        if let macKey {
            return encKey + macKey
        }
        return encKey
    }
}

/// Errors thrown by the pure-Swift Bitwarden / Vaultwarden cryptographic engine.
public enum BitwardenCryptoError: LocalizedError, Equatable, Sendable {
    case invalidParameters(String)
    case invalidKeyLength(expected: Int, actual: Int)
    case missingMacKey
    case invalidCipherString(String)
    case unsupportedEncryptionType(Int)
    case macVerificationFailed
    case encryptionFailed(Int32)
    case decryptionFailed(Int32)
    case pbkdf2Failed(Int32)
    case randomGenerationFailed(Int32)
    case invalidUTF8Plaintext

    public var errorDescription: String? {
        switch self {
        case .invalidParameters(let msg):
            return "Bitwarden 加密参数无效：\(msg)"
        case .invalidKeyLength(let expected, let actual):
            return "Bitwarden 密钥长度无效（期望 \(expected) 字节，实际 \(actual) 字节）"
        case .missingMacKey:
            return "缺少 Bitwarden HMAC 校验密钥"
        case .invalidCipherString(let detail):
            return "Bitwarden 密文格式无效：\(detail)"
        case .unsupportedEncryptionType(let encType):
            return "暂不支持的 Bitwarden 加密类型 (\(encType))"
        case .macVerificationFailed:
            return "Bitwarden 密文 MAC 校验失败（主密码错误或数据被篡改）"
        case .encryptionFailed(let status):
            return "AES-256-CBC 加密失败 (CCCryptorStatus=\(status))"
        case .decryptionFailed(let status):
            return "AES-256-CBC 解密失败 (CCCryptorStatus=\(status))"
        case .pbkdf2Failed(let status):
            return "PBKDF2 密钥派生失败 (status=\(status))"
        case .randomGenerationFailed(let status):
            return "安全随机数生成失败 (OSStatus=\(status))"
        case .invalidUTF8Plaintext:
            return "解密结果不是有效的 UTF-8 文本"
        }
    }
}

/// Parsed Bitwarden EncString (`<type>.<iv>|<ct>[|<mac>]`).
public struct BitwardenCipherString: Equatable, Sendable {
    public let encryptionType: Int
    public let iv: Data
    public let ciphertext: Data
    public let mac: Data?

    public init(encryptionType: Int, iv: Data, ciphertext: Data, mac: Data?) {
        self.encryptionType = encryptionType
        self.iv = iv
        self.ciphertext = ciphertext
        self.mac = mac
    }

    public init(parsing raw: String) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dotIndex = trimmed.firstIndex(of: ".") else {
            throw BitwardenCryptoError.invalidCipherString("缺少加密类型前缀")
        }
        guard let encType = Int(trimmed[..<dotIndex]) else {
            throw BitwardenCryptoError.invalidCipherString("无效的加密类型编号")
        }
        let body = String(trimmed[trimmed.index(after: dotIndex)...])
        let parts = body.split(separator: "|", omittingEmptySubsequences: false).map(String.init)

        switch encType {
        case 0:
            guard parts.count == 2,
                  let iv = Data(base64Encoded: parts[0]),
                  let ct = Data(base64Encoded: parts[1]),
                  iv.count == kCCBlockSizeAES128 else {
                throw BitwardenCryptoError.invalidCipherString("Type 0 密文段格式错误")
            }
            self.encryptionType = 0
            self.iv = iv
            self.ciphertext = ct
            self.mac = nil
        case 2:
            guard parts.count == 3,
                  let iv = Data(base64Encoded: parts[0]),
                  let ct = Data(base64Encoded: parts[1]),
                  let mac = Data(base64Encoded: parts[2]),
                  iv.count == kCCBlockSizeAES128,
                  mac.count == 32 else {
                throw BitwardenCryptoError.invalidCipherString("Type 2 密文段格式错误")
            }
            self.encryptionType = 2
            self.iv = iv
            self.ciphertext = ct
            self.mac = mac
        default:
            throw BitwardenCryptoError.unsupportedEncryptionType(encType)
        }
    }

    public var encodedString: String {
        if encryptionType == 2, let mac {
            return "2.\(iv.base64EncodedString())|\(ciphertext.base64EncodedString())|\(mac.base64EncodedString())"
        }
        return "\(encryptionType).\(iv.base64EncodedString())|\(ciphertext.base64EncodedString())"
    }
}

/// Pure-Swift Bitwarden / Vaultwarden End-to-End Encryption Engine.
/// Implements PBKDF2-SHA256 (KDF 0), RFC 9106 Argon2id (KDF 1), HKDF-Expand-SHA256,
/// and Encrypt-then-MAC AES-256-CBC + HMAC-SHA256 (`EncString` Type 2 & legacy Type 0).
public enum BitwardenCrypto {

    public static let minimumPBKDF2Iterations: Int = 5_000
    public static let maximumPBKDF2Iterations: Int = 2_000_000
    public static let maximumArgon2Iterations: Int = 100

    /// Derives the 32-byte Master Key from email + masterPassword using the server's KDF parameters.
    public static func deriveMasterKey(
        email: String,
        masterPassword: String,
        kdf: BitwardenKDFParams
    ) throws -> Data {
        let normalizedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedEmail.isEmpty else {
            throw BitwardenCryptoError.invalidParameters("邮箱地址不能为空")
        }
        guard !masterPassword.isEmpty else {
            throw BitwardenCryptoError.invalidParameters("主密码不能为空")
        }
        guard kdf.iterations >= 1 else {
            throw BitwardenCryptoError.invalidParameters("KDF 迭代次数必须大于 0")
        }

        let passwordBytes = Data(masterPassword.utf8)
        let emailBytes = Data(normalizedEmail.utf8)

        switch kdf.type {
        case .pbkdf2SHA256:
            guard kdf.iterations >= minimumPBKDF2Iterations,
                  kdf.iterations <= maximumPBKDF2Iterations else {
                throw BitwardenCryptoError.invalidParameters("PBKDF2 迭代次数超出安全范围 (\(minimumPBKDF2Iterations)-\(maximumPBKDF2Iterations))")
            }
            return try pbkdf2SHA256(
                password: passwordBytes,
                salt: emailBytes,
                iterations: kdf.iterations,
                keyLength: 32
            )
        case .argon2id:
            guard kdf.iterations <= maximumArgon2Iterations else {
                throw BitwardenCryptoError.invalidParameters("Argon2id 迭代次数超出安全范围 (1-\(maximumArgon2Iterations))")
            }
            let memoryMB = kdf.memoryMB ?? 64
            let parallelism = kdf.parallelism ?? 4
            guard memoryMB >= 1, memoryMB <= 1024 else {
                throw BitwardenCryptoError.invalidParameters("Argon2id 内存参数超出安全范围 (1-1024 MB)")
            }
            guard parallelism >= 1, parallelism <= 16 else {
                throw BitwardenCryptoError.invalidParameters("Argon2id 并行度超出安全范围 (1-16)")
            }
            // Bitwarden hashes normalized email with SHA-256 as the 32-byte Argon2id salt.
            let salt = Data(SHA256.hash(data: emailBytes))
            return try BitwardenArgon2id.hash(
                password: passwordBytes,
                salt: salt,
                timeCost: kdf.iterations,
                memoryKiB: memoryMB * 1024,
                parallelism: parallelism,
                tagLength: 32
            )
        }
    }

    /// Derives the Base64 Master Password Hash sent only during password-grant login
    /// (never sent when using Personal API Key login).
    public static func deriveMasterPasswordHash(
        masterKey: Data,
        masterPassword: String
    ) throws -> String {
        guard masterKey.count == 32 else {
            throw BitwardenCryptoError.invalidKeyLength(expected: 32, actual: masterKey.count)
        }
        let hash = try pbkdf2SHA256(
            password: masterKey,
            salt: Data(masterPassword.utf8),
            iterations: 1,
            keyLength: 32
        )
        return hash.base64EncodedString()
    }

    /// Stretches the 32-byte Master Key into a 64-byte Symmetric Key (encKey + macKey)
    /// using Bitwarden's HKDF-Expand-only (RFC 5869 Expand without Extract) with info `"enc"` and `"mac"`.
    public static func stretchMasterKey(_ masterKey: Data) throws -> BitwardenSymmetricKey {
        guard masterKey.count == 32 else {
            throw BitwardenCryptoError.invalidKeyLength(expected: 32, actual: masterKey.count)
        }
        let prk = SymmetricKey(data: masterKey)
        let encKey = hkdfExpandSingleBlock(prk: prk, info: Data("enc".utf8))
        let macKey = hkdfExpandSingleBlock(prk: prk, info: Data("mac".utf8))
        return try BitwardenSymmetricKey(encKey: encKey, macKey: macKey)
    }

    /// Decrypts the user's protected vault symmetric key (`profile.key` / token `Key`) with the stretched Master Key.
    public static func decryptUserSymmetricKey(
        protectedKey: String,
        stretchedMasterKey: BitwardenSymmetricKey
    ) throws -> BitwardenSymmetricKey {
        let rawKey = try decrypt(protectedKey, key: stretchedMasterKey)
        return try BitwardenSymmetricKey(combined: rawKey)
    }

    /// Decrypts a per-cipher key (`cipher.key`) using the user's vault symmetric key.
    public static func decryptCipherKey(
        _ encryptedCipherKey: String,
        userKey: BitwardenSymmetricKey
    ) throws -> BitwardenSymmetricKey {
        let rawKey = try decrypt(encryptedCipherKey, key: userKey)
        return try BitwardenSymmetricKey(combined: rawKey)
    }

    /// Encrypts raw bytes into a Bitwarden Type 2 (`AesCbc256_HmacSha256_B64`) EncString.
    public static func encrypt(
        _ plaintext: Data,
        key: BitwardenSymmetricKey,
        iv explicitIV: Data? = nil
    ) throws -> String {
        guard let macKey = key.macKey else {
            throw BitwardenCryptoError.missingMacKey
        }
        let iv: Data
        if let explicitIV {
            guard explicitIV.count == kCCBlockSizeAES128 else {
                throw BitwardenCryptoError.invalidParameters("IV 必须为 16 字节")
            }
            iv = explicitIV
        } else {
            iv = try secureRandomBytes(count: kCCBlockSizeAES128)
        }

        let ciphertext = try aes256CBCCrypt(
            operation: CCOperation(kCCEncrypt),
            data: plaintext,
            key: key.encKey,
            iv: iv
        )
        let mac = computeHMACSHA256(key: macKey, iv: iv, ciphertext: ciphertext)
        return BitwardenCipherString(encryptionType: 2, iv: iv, ciphertext: ciphertext, mac: mac).encodedString
    }

    /// Encrypts a UTF-8 string into a Bitwarden Type 2 EncString.
    public static func encryptString(
        _ plaintext: String,
        key: BitwardenSymmetricKey
    ) throws -> String {
        try encrypt(Data(plaintext.utf8), key: key)
    }

    /// Decrypts a Bitwarden Type 2 (or legacy Type 0 when key has no macKey) EncString after constant-time HMAC verification.
    public static func decrypt(
        _ cipherString: String,
        key: BitwardenSymmetricKey
    ) throws -> Data {
        let parsed = try BitwardenCipherString(parsing: cipherString)
        if let macKey = key.macKey {
            guard parsed.encryptionType == 2, let providedMAC = parsed.mac else {
                throw BitwardenCryptoError.macVerificationFailed
            }
            let expectedMAC = computeHMACSHA256(key: macKey, iv: parsed.iv, ciphertext: parsed.ciphertext)
            guard constantTimeEqual(providedMAC, expectedMAC) else {
                throw BitwardenCryptoError.macVerificationFailed
            }
        } else if parsed.encryptionType == 2 {
            throw BitwardenCryptoError.missingMacKey
        }
        return try aes256CBCCrypt(
            operation: CCOperation(kCCDecrypt),
            data: parsed.ciphertext,
            key: key.encKey,
            iv: parsed.iv
        )
    }

    /// Decrypts a Bitwarden EncString into a UTF-8 string.
    public static func decryptString(
        _ cipherString: String,
        key: BitwardenSymmetricKey
    ) throws -> String {
        let data = try decrypt(cipherString, key: key)
        guard let decoded = String(data: data, encoding: .utf8) else {
            throw BitwardenCryptoError.invalidUTF8Plaintext
        }
        return decoded
    }

    /// Generates cryptographically secure random bytes.
    public static func secureRandomBytes(count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { buf -> Int32 in
            guard let base = buf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        guard status == errSecSuccess else {
            throw BitwardenCryptoError.randomGenerationFailed(status)
        }
        return bytes
    }

    // MARK: - Primitives

    private static func pbkdf2SHA256(
        password: Data,
        salt: Data,
        iterations: Int,
        keyLength: Int
    ) throws -> Data {
        guard let rounds = UInt32(exactly: iterations), rounds >= 1 else {
            throw BitwardenCryptoError.invalidParameters("PBKDF2 迭代次数超出有效范围")
        }
        var derived = Data(count: keyLength)
        let status: Int32 = derived.withUnsafeMutableBytes { derivedPtr in
            password.withUnsafeBytes { pwdPtr in
                salt.withUnsafeBytes { saltPtr in
                    let pwdBase = pwdPtr.bindMemory(to: Int8.self).baseAddress
                    let saltBase = saltPtr.bindMemory(to: UInt8.self).baseAddress
                    let outBase = derivedPtr.bindMemory(to: UInt8.self).baseAddress
                    return CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwdBase,
                        password.count,
                        saltBase,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        rounds,
                        outBase,
                        keyLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw BitwardenCryptoError.pbkdf2Failed(status)
        }
        return derived
    }

    private static func hkdfExpandSingleBlock(prk: SymmetricKey, info: Data) -> Data {
        var input = info
        input.append(0x01)
        return Data(HMAC<SHA256>.authenticationCode(for: input, using: prk))
    }

    private static func computeHMACSHA256(key: Data, iv: Data, ciphertext: Data) -> Data {
        var macData = Data(capacity: iv.count + ciphertext.count)
        macData.append(iv)
        macData.append(ciphertext)
        return Data(HMAC<SHA256>.authenticationCode(for: macData, using: SymmetricKey(data: key)))
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhs[lhs.startIndex.advanced(by: i)] ^ rhs[rhs.startIndex.advanced(by: i)]
        }
        return diff == 0
    }

    private static func aes256CBCCrypt(
        operation: CCOperation,
        data: Data,
        key: Data,
        iv: Data
    ) throws -> Data {
        let outCapacity = data.count + kCCBlockSizeAES128
        var outBuffer = Data(count: outCapacity)
        var outMoved = 0

        let status: CCCryptorStatus = outBuffer.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress,
                            key.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress,
                            data.count,
                            outPtr.baseAddress,
                            outCapacity,
                            &outMoved
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            if operation == CCOperation(kCCEncrypt) {
                throw BitwardenCryptoError.encryptionFailed(status)
            } else {
                throw BitwardenCryptoError.decryptionFailed(status)
            }
        }
        outBuffer.count = outMoved
        return outBuffer
    }
}

// MARK: - Pure Swift RFC 7693 BLAKE2b & RFC 9106 Argon2id

/// Pure-Swift RFC 9106 Argon2id (v0x13) implementation verified against official RFC 9106 test vectors.
public enum BitwardenArgon2id {
    private static let blockQWords = 128 // 1024 bytes = 128 UInt64 words
    private static let syncPoints = 4
    private static let argon2Version: UInt32 = 0x13
    private static let argon2idType: UInt32 = 2

    public static func hash(
        password: Data,
        salt: Data,
        timeCost: Int,
        memoryKiB: Int,
        parallelism: Int,
        tagLength: Int = 32,
        secret: Data = Data(),
        associatedData: Data = Data()
    ) throws -> Data {
        guard parallelism >= 1 else {
            throw BitwardenCryptoError.invalidParameters("Argon2id parallelism 必须 >= 1")
        }
        guard timeCost >= 1 else {
            throw BitwardenCryptoError.invalidParameters("Argon2id iterations 必须 >= 1")
        }
        guard tagLength >= 4 else {
            throw BitwardenCryptoError.invalidParameters("Argon2id tagLength 必须 >= 4")
        }
        let minMemory = 8 * parallelism
        guard memoryKiB >= minMemory else {
            throw BitwardenCryptoError.invalidParameters("Argon2id memoryKiB 必须 >= \(minMemory)")
        }

        let lanes = parallelism
        let memoryBlocks = (memoryKiB / (syncPoints * lanes)) * (syncPoints * lanes)
        let laneLength = memoryBlocks / lanes
        let segmentLength = laneLength / syncPoints

        // H0 = BLAKE2b-512(LE32(p) || LE32(T) || LE32(m) || LE32(t) || LE32(v) || LE32(y)
        //                  || LE32(|P|) || P || LE32(|S|) || S || LE32(|K|) || K || LE32(|X|) || X)
        var h0Input = Data()
        h0Input.reserveCapacity(40 + password.count + salt.count + secret.count + associatedData.count)
        appendLE32(&h0Input, UInt32(lanes))
        appendLE32(&h0Input, UInt32(tagLength))
        appendLE32(&h0Input, UInt32(memoryKiB))
        appendLE32(&h0Input, UInt32(timeCost))
        appendLE32(&h0Input, argon2Version)
        appendLE32(&h0Input, argon2idType)
        appendLE32(&h0Input, UInt32(password.count))
        h0Input.append(password)
        appendLE32(&h0Input, UInt32(salt.count))
        h0Input.append(salt)
        appendLE32(&h0Input, UInt32(secret.count))
        h0Input.append(secret)
        appendLE32(&h0Input, UInt32(associatedData.count))
        h0Input.append(associatedData)

        let h0 = Blake2b.hash(h0Input, digestLength: 64)

        let totalWords = memoryBlocks * blockQWords
        let memoryPtr = UnsafeMutablePointer<UInt64>.allocate(capacity: totalWords)
        memoryPtr.initialize(repeating: 0, count: totalWords)
        defer {
            // Scrub working memory before freeing.
            memoryPtr.initialize(repeating: 0, count: totalWords)
            memoryPtr.deallocate()
        }

        // Initialize B[i][0] and B[i][1] for every lane.
        for lane in 0..<lanes {
            for blockIndex in 0..<2 {
                var seed = Data(capacity: 72)
                seed.append(h0)
                appendLE32(&seed, UInt32(blockIndex))
                appendLE32(&seed, UInt32(lane))
                let blockBytes = variableLengthHash(seed, outputLength: 1024)
                let dst = memoryPtr.advanced(by: (lane * laneLength + blockIndex) * blockQWords)
                loadBlock(from: blockBytes, into: dst)
            }
        }

        // Fill memory across passes and slices; lanes within a slice are independent and run in parallel.
        let memoryAddress = UInt(bitPattern: memoryPtr)
        for pass in 0..<timeCost {
            for slice in 0..<syncPoints {
                if lanes > 1 {
                    DispatchQueue.concurrentPerform(iterations: lanes) { lane in
                        let basePtr = UnsafeMutablePointer<UInt64>(bitPattern: memoryAddress)!
                        fillSegment(
                            memory: basePtr,
                            pass: pass,
                            lane: lane,
                            slice: slice,
                            lanes: lanes,
                            laneLength: laneLength,
                            segmentLength: segmentLength,
                            memoryBlocks: memoryBlocks,
                            timeCost: timeCost
                        )
                    }
                } else {
                    fillSegment(
                        memory: memoryPtr,
                        pass: pass,
                        lane: 0,
                        slice: slice,
                        lanes: 1,
                        laneLength: laneLength,
                        segmentLength: segmentLength,
                        memoryBlocks: memoryBlocks,
                        timeCost: timeCost
                    )
                }
            }
        }

        // Finalize: C = XOR of last block in each lane; tag = H'(C, tagLength).
        var finalBlock = [UInt64](repeating: 0, count: blockQWords)
        for lane in 0..<lanes {
            let src = memoryPtr.advanced(by: (lane * laneLength + (laneLength - 1)) * blockQWords)
            for i in 0..<blockQWords {
                finalBlock[i] ^= src[i]
            }
        }
        var finalBytes = Data(count: 1024)
        finalBytes.withUnsafeMutableBytes { rawBuf in
            let out = rawBuf.bindMemory(to: UInt8.self)
            for i in 0..<blockQWords {
                var le = finalBlock[i].littleEndian
                withUnsafeBytes(of: &le) { wordBytes in
                    for b in 0..<8 {
                        out[i * 8 + b] = wordBytes[b]
                    }
                }
            }
        }
        return variableLengthHash(finalBytes, outputLength: tagLength)
    }

    private static func fillSegment(
        memory: UnsafeMutablePointer<UInt64>,
        pass: Int,
        lane: Int,
        slice: Int,
        lanes: Int,
        laneLength: Int,
        segmentLength: Int,
        memoryBlocks: Int,
        timeCost: Int
    ) {
        let dataIndependent = (pass == 0) && (slice < 2)
        let startIndex = (pass == 0 && slice == 0) ? 2 : 0

        var zeroBlock = [UInt64](repeating: 0, count: blockQWords)
        var inputBlock = [UInt64](repeating: 0, count: blockQWords)
        var addressBlock = [UInt64](repeating: 0, count: blockQWords)
        var tmpBlock = [UInt64](repeating: 0, count: blockQWords)

        if dataIndependent {
            inputBlock[0] = UInt64(pass)
            inputBlock[1] = UInt64(lane)
            inputBlock[2] = UInt64(slice)
            inputBlock[3] = UInt64(memoryBlocks)
            inputBlock[4] = UInt64(timeCost)
            inputBlock[5] = UInt64(argon2idType)
            inputBlock[6] = 0
        }

        var currentOffset = lane * laneLength + slice * segmentLength + startIndex
        var prevOffset: Int
        if slice == 0 && startIndex == 0 {
            prevOffset = lane * laneLength + laneLength - 1
        } else {
            prevOffset = currentOffset - 1
        }

        for index in startIndex..<segmentLength {
            let pseudoRand: UInt64
            if dataIndependent {
                let addrIndex = index % blockQWords
                if addrIndex == 0 || (index == startIndex) {
                    let neededCounter = UInt64(index / blockQWords + 1)
                    if inputBlock[6] != neededCounter {
                        inputBlock[6] = neededCounter
                        generateAddressBlock(
                            zeroBlock: &zeroBlock,
                            inputBlock: &inputBlock,
                            tmpBlock: &tmpBlock,
                            addressBlock: &addressBlock
                        )
                    }
                }
                pseudoRand = addressBlock[addrIndex]
            } else {
                pseudoRand = memory[prevOffset * blockQWords]
            }

            let j1 = UInt32(truncatingIfNeeded: pseudoRand)
            let j2 = UInt32(truncatingIfNeeded: pseudoRand >> 32)

            var refLane = Int(j2) % lanes
            if pass == 0 && slice == 0 {
                refLane = lane
            }

            let refIndex = computeRefIndex(
                pass: pass,
                slice: slice,
                index: index,
                sameLane: refLane == lane,
                laneLength: laneLength,
                segmentLength: segmentLength,
                j1: j1
            )
            let refOffset = refLane * laneLength + refIndex

            compressBlock(
                prev: memory.advanced(by: prevOffset * blockQWords),
                ref: memory.advanced(by: refOffset * blockQWords),
                dst: memory.advanced(by: currentOffset * blockQWords),
                xorIntoDestination: pass > 0
            )

            prevOffset = currentOffset
            currentOffset += 1
        }
    }

    private static func computeRefIndex(
        pass: Int,
        slice: Int,
        index: Int,
        sameLane: Bool,
        laneLength: Int,
        segmentLength: Int,
        j1: UInt32
    ) -> Int {
        let referenceAreaSize: Int
        if pass == 0 {
            if slice == 0 {
                referenceAreaSize = index - 1
            } else if sameLane {
                referenceAreaSize = slice * segmentLength + index - 1
            } else {
                referenceAreaSize = slice * segmentLength + (index == 0 ? -1 : 0)
            }
        } else {
            if sameLane {
                referenceAreaSize = laneLength - segmentLength + index - 1
            } else {
                referenceAreaSize = laneLength - segmentLength + (index == 0 ? -1 : 0)
            }
        }

        let x = (UInt64(j1) &* UInt64(j1)) >> 32
        let y = (UInt64(referenceAreaSize) &* x) >> 32
        let relativePosition = UInt64(referenceAreaSize) - 1 - y

        let startPosition: Int
        if pass == 0 || slice == syncPoints - 1 {
            startPosition = 0
        } else {
            startPosition = (slice + 1) * segmentLength
        }
        return (startPosition + Int(relativePosition)) % laneLength
    }

    private static func generateAddressBlock(
        zeroBlock: inout [UInt64],
        inputBlock: inout [UInt64],
        tmpBlock: inout [UInt64],
        addressBlock: inout [UInt64]
    ) {
        zeroBlock.withUnsafeBufferPointer { zPtr in
            inputBlock.withUnsafeBufferPointer { inPtr in
                tmpBlock.withUnsafeMutableBufferPointer { tmpPtr in
                    compressBlock(
                        prev: zPtr.baseAddress!,
                        ref: inPtr.baseAddress!,
                        dst: tmpPtr.baseAddress!,
                        xorIntoDestination: false
                    )
                }
            }
            tmpBlock.withUnsafeBufferPointer { tmpPtr in
                addressBlock.withUnsafeMutableBufferPointer { addrPtr in
                    compressBlock(
                        prev: zPtr.baseAddress!,
                        ref: tmpPtr.baseAddress!,
                        dst: addrPtr.baseAddress!,
                        xorIntoDestination: false
                    )
                }
            }
        }
    }

    /// Argon2 compression function G(X, Y) = P_col(P_row(X ^ Y)) ^ (X ^ Y).
    private static func compressBlock(
        prev: UnsafePointer<UInt64>,
        ref: UnsafePointer<UInt64>,
        dst: UnsafeMutablePointer<UInt64>,
        xorIntoDestination: Bool
    ) {
        var r = [UInt64](repeating: 0, count: blockQWords)
        var z = [UInt64](repeating: 0, count: blockQWords)
        for i in 0..<blockQWords {
            let v = prev[i] ^ ref[i]
            r[i] = v
            z[i] = v
        }

        z.withUnsafeMutableBufferPointer { zp in
            guard let ptr = zp.baseAddress else { return }
            // Apply Blake2b permutation P row-wise (8 rows of 16 words).
            for row in 0..<8 {
                let b = row * 16
                blake2Round(
                    &ptr[b + 0],  &ptr[b + 1],  &ptr[b + 2],  &ptr[b + 3],
                    &ptr[b + 4],  &ptr[b + 5],  &ptr[b + 6],  &ptr[b + 7],
                    &ptr[b + 8],  &ptr[b + 9],  &ptr[b + 10], &ptr[b + 11],
                    &ptr[b + 12], &ptr[b + 13], &ptr[b + 14], &ptr[b + 15]
                )
            }

            // Apply Blake2b permutation P column-wise (8 column-pairs of 16 words).
            for col in 0..<8 {
                let c = col * 2
                blake2Round(
                    &ptr[c + 0],   &ptr[c + 1],   &ptr[c + 16],  &ptr[c + 17],
                    &ptr[c + 32],  &ptr[c + 33],  &ptr[c + 48],  &ptr[c + 49],
                    &ptr[c + 64],  &ptr[c + 65],  &ptr[c + 80],  &ptr[c + 81],
                    &ptr[c + 96],  &ptr[c + 97],  &ptr[c + 112], &ptr[c + 113]
                )
            }
        }

        if xorIntoDestination {
            for i in 0..<blockQWords {
                dst[i] ^= r[i] ^ z[i]
            }
        } else {
            for i in 0..<blockQWords {
                dst[i] = r[i] ^ z[i]
            }
        }
    }

    @inline(__always)
    private static func fBlaMka(_ x: UInt64, _ y: UInt64) -> UInt64 {
        let m: UInt64 = 0xFFFF_FFFF
        let xy = (x & m) &* (y & m)
        return x &+ y &+ 2 &* xy
    }

    @inline(__always)
    private static func rotr64(_ x: UInt64, _ n: UInt64) -> UInt64 {
        (x >> n) | (x << (64 - n))
    }

    @inline(__always)
    private static func gb(_ a: inout UInt64, _ b: inout UInt64, _ c: inout UInt64, _ d: inout UInt64) {
        a = fBlaMka(a, b); d = rotr64(d ^ a, 32)
        c = fBlaMka(c, d); b = rotr64(b ^ c, 24)
        a = fBlaMka(a, b); d = rotr64(d ^ a, 16)
        c = fBlaMka(c, d); b = rotr64(b ^ c, 63)
    }

    @inline(__always)
    private static func blake2Round(
        _ v0: inout UInt64, _ v1: inout UInt64, _ v2: inout UInt64, _ v3: inout UInt64,
        _ v4: inout UInt64, _ v5: inout UInt64, _ v6: inout UInt64, _ v7: inout UInt64,
        _ v8: inout UInt64, _ v9: inout UInt64, _ v10: inout UInt64, _ v11: inout UInt64,
        _ v12: inout UInt64, _ v13: inout UInt64, _ v14: inout UInt64, _ v15: inout UInt64
    ) {
        gb(&v0, &v4, &v8, &v12)
        gb(&v1, &v5, &v9, &v13)
        gb(&v2, &v6, &v10, &v14)
        gb(&v3, &v7, &v11, &v15)
        gb(&v0, &v5, &v10, &v15)
        gb(&v1, &v6, &v11, &v12)
        gb(&v2, &v7, &v8, &v13)
        gb(&v3, &v4, &v9, &v14)
    }

    /// RFC 9106 Section 3.3 variable-length hash function `H'(X, tau)`.
    private static func variableLengthHash(_ input: Data, outputLength: Int) -> Data {
        var prefix = Data(capacity: 4 + input.count)
        appendLE32(&prefix, UInt32(outputLength))
        prefix.append(input)

        if outputLength <= 64 {
            return Blake2b.hash(prefix, digestLength: outputLength)
        }

        let r = Int(ceil(Double(outputLength) / 32.0)) - 2
        var result = Data(capacity: outputLength)
        var v = Blake2b.hash(prefix, digestLength: 64)
        result.append(v.prefix(32))

        if r >= 2 {
            for _ in 2...r {
                v = Blake2b.hash(v, digestLength: 64)
                result.append(v.prefix(32))
            }
        }

        let remaining = outputLength - 32 * r
        let last = Blake2b.hash(v, digestLength: remaining)
        result.append(last)
        return result
    }

    private static func loadBlock(from bytes: Data, into dst: UnsafeMutablePointer<UInt64>) {
        bytes.withUnsafeBytes { rawBuf in
            let p = rawBuf.bindMemory(to: UInt8.self)
            for i in 0..<blockQWords {
                let o = i * 8
                dst[i] = UInt64(p[o])
                    | (UInt64(p[o + 1]) << 8)
                    | (UInt64(p[o + 2]) << 16)
                    | (UInt64(p[o + 3]) << 24)
                    | (UInt64(p[o + 4]) << 32)
                    | (UInt64(p[o + 5]) << 40)
                    | (UInt64(p[o + 6]) << 48)
                    | (UInt64(p[o + 7]) << 56)
            }
        }
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

/// Pure-Swift RFC 7693 BLAKE2b (unkeyed, 1..64 byte digest).
internal enum Blake2b {
    private static let iv: [UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b,
        0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f,
        0x1f83d9abfb41bd6b, 0x5be0cd19137e2179
    ]

    private static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3]
    ]

    static func hash(_ message: Data, digestLength: Int = 64) -> Data {
        precondition(digestLength >= 1 && digestLength <= 64)
        var h = iv
        h[0] ^= 0x01010000 ^ UInt64(digestLength)

        let bytes = [UInt8](message)
        let total = bytes.count
        var offset = 0
        var counter: UInt64 = 0

        if total == 0 {
            var block = [UInt64](repeating: 0, count: 16)
            compress(&h, &block, t0: 0, t1: 0, isFinal: true)
        } else {
            while offset < total {
                let remaining = total - offset
                let chunkLen = min(128, remaining)
                let isFinal = (offset + chunkLen == total)
                counter &+= UInt64(chunkLen)

                var block = [UInt64](repeating: 0, count: 16)
                for i in 0..<chunkLen {
                    let wordIdx = i >> 3
                    let shift = UInt64((i & 7) * 8)
                    block[wordIdx] |= UInt64(bytes[offset + i]) << shift
                }
                compress(&h, &block, t0: counter, t1: 0, isFinal: isFinal)
                offset += chunkLen
            }
        }

        var out = Data(capacity: digestLength)
        for i in 0..<digestLength {
            let word = h[i >> 3]
            out.append(UInt8(truncatingIfNeeded: word >> UInt64((i & 7) * 8)))
        }
        return out
    }

    @inline(__always)
    private static func rotr64(_ x: UInt64, _ n: UInt64) -> UInt64 {
        (x >> n) | (x << (64 - n))
    }

    @inline(__always)
    private static func g(
        _ v: inout [UInt64],
        _ a: Int, _ b: Int, _ c: Int, _ d: Int,
        _ x: UInt64, _ y: UInt64
    ) {
        v[a] = v[a] &+ v[b] &+ x
        v[d] = rotr64(v[d] ^ v[a], 32)
        v[c] = v[c] &+ v[d]
        v[b] = rotr64(v[b] ^ v[c], 24)
        v[a] = v[a] &+ v[b] &+ y
        v[d] = rotr64(v[d] ^ v[a], 16)
        v[c] = v[c] &+ v[d]
        v[b] = rotr64(v[b] ^ v[c], 63)
    }

    private static func compress(
        _ h: inout [UInt64],
        _ m: inout [UInt64],
        t0: UInt64,
        t1: UInt64,
        isFinal: Bool
    ) {
        var v = [UInt64](repeating: 0, count: 16)
        for i in 0..<8 {
            v[i] = h[i]
            v[i + 8] = iv[i]
        }
        v[12] ^= t0
        v[13] ^= t1
        if isFinal {
            v[14] = ~v[14]
        }

        for r in 0..<12 {
            let s = sigma[r]
            g(&v, 0, 4, 8, 12, m[s[0]], m[s[1]])
            g(&v, 1, 5, 9, 13, m[s[2]], m[s[3]])
            g(&v, 2, 6, 10, 14, m[s[4]], m[s[5]])
            g(&v, 3, 7, 11, 15, m[s[6]], m[s[7]])
            g(&v, 0, 5, 10, 15, m[s[8]], m[s[9]])
            g(&v, 1, 6, 11, 12, m[s[10]], m[s[11]])
            g(&v, 2, 7, 8, 13, m[s[12]], m[s[13]])
            g(&v, 3, 4, 9, 14, m[s[14]], m[s[15]])
        }

        for i in 0..<8 {
            h[i] ^= v[i] ^ v[i + 8]
        }
    }
}
