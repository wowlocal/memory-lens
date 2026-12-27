#if canImport(CryptoKit)
import CryptoKit
import Foundation
#else
import Crypto
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
#endif

/// An X25519 key pair identifying an agent or a client. The public half is the identity.
public struct IdentityKey: Sendable {
    public static let length = 32
    fileprivate let key: Curve25519.KeyAgreement.PrivateKey

    public init() { key = Curve25519.KeyAgreement.PrivateKey() }

    public init?(raw: [UInt8]) {
        guard raw.count == Self.length,
              let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw) else { return nil }
        self.key = key
    }

    public var raw: [UInt8] { Array(key.rawRepresentation) }
    public var publicKey: [UInt8] { Array(key.publicKey.rawRepresentation) }

    fileprivate func agree(with remote: [UInt8]) throws -> [UInt8] {
        guard let remote = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote),
              let secret = try? key.sharedSecretFromKeyAgreement(with: remote) else { throw WireError.cryptography }
        return secret.withUnsafeBytes { Array($0) }
    }
}

public enum Digest {
    public static func sha256(_ bytes: [UInt8]) -> [UInt8] { Array(SHA256.hash(data: bytes)) }
}

/// `Noise_IK_25519_ChaChaPoly_SHA256`, revision 34 of the Noise specification: the handshake
/// WireGuard builds on. The client already knows the agent's key from the pairing link, so
///
/// - the agent answers nobody who does not know its public key, not even with an error;
/// - each side proves it holds its private key, and the client's identity travels encrypted;
/// - session keys come from ephemeral keys, so a stolen identity key does not open old traffic.
///
/// The tests check this file against the published Noise vectors.
private struct CipherState: Sendable {
    let key: SymmetricKey
    var counter: UInt64 = 0

    private mutating func nonce() throws -> ChaChaPoly.Nonce {
        guard counter < .max else { throw WireError.cryptography }
        var bytes = [UInt8](repeating: 0, count: 12)
        for index in 0..<8 { bytes[4 + index] = UInt8(truncatingIfNeeded: counter >> UInt64(8 * index)) }
        counter += 1
        return try ChaChaPoly.Nonce(data: bytes)
    }

    mutating func encrypt(_ plaintext: [UInt8], authenticating data: [UInt8] = []) throws -> [UInt8] {
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce(), authenticating: data)
        var result = [UInt8]()
        result.reserveCapacity(plaintext.count + 16)
        result.append(contentsOf: box.ciphertext)
        result.append(contentsOf: box.tag)
        return result
    }

    mutating func decrypt(_ ciphertext: [UInt8], authenticating data: [UInt8] = []) throws -> [UInt8] {
        guard ciphertext.count >= 16 else { throw WireError.cryptography }
        let nonce = try nonce()
        do {
            let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
            return Array(try ChaChaPoly.open(box, using: key, authenticating: data))
        } catch {
            throw WireError.cryptography
        }
    }
}

private struct SymmetricState: Sendable {
    var hash: [UInt8]
    var chainingKey: [UInt8]
    var cipher: CipherState?

    init(prologue: [UInt8], responderStatic: [UInt8]) {
        // The name is exactly 32 bytes long, so the specification uses it unhashed.
        hash = Array("Noise_IK_25519_ChaChaPoly_SHA256".utf8)
        chainingKey = hash
        mixHash(prologue)
        mixHash(responderStatic)
    }

    mutating func mixHash(_ data: [UInt8]) { hash = Digest.sha256(hash + data) }

    private static func hmac(_ key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        Array(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    private func derive(_ input: [UInt8]) -> ([UInt8], [UInt8]) {
        let temporary = Self.hmac(chainingKey, input)
        let first = Self.hmac(temporary, [1])
        return (first, Self.hmac(temporary, first + [2]))
    }

    mutating func mixKey(_ input: [UInt8]) {
        let (next, key) = derive(input)
        chainingKey = next
        cipher = CipherState(key: SymmetricKey(data: key))
    }

    mutating func encryptAndHash(_ plaintext: [UInt8]) throws -> [UInt8] {
        guard cipher != nil else { throw WireError.cryptography }
        let ciphertext = try cipher!.encrypt(plaintext, authenticating: hash)
        mixHash(ciphertext)
        return ciphertext
    }

    mutating func decryptAndHash(_ ciphertext: [UInt8]) throws -> [UInt8] {
        guard cipher != nil else { throw WireError.cryptography }
        let plaintext = try cipher!.decrypt(ciphertext, authenticating: hash)
        mixHash(ciphertext)
        return plaintext
    }

    func split() -> (CipherState, CipherState) {
        let (first, second) = derive([])
        return (CipherState(key: SymmetricKey(data: first)), CipherState(key: SymmetricKey(data: second)))
    }
}

public struct NoiseInitiator: Sendable {
    private var state: SymmetricState
    private let identity: IdentityKey
    private let ephemeral: IdentityKey
    private let remote: [UInt8]

    public init(identity: IdentityKey, remote: [UInt8], prologue: [UInt8] = Wire.prologue, ephemeral: IdentityKey = IdentityKey()) {
        state = SymmetricState(prologue: prologue, responderStatic: remote)
        self.identity = identity
        self.ephemeral = ephemeral
        self.remote = remote
    }

    /// `-> e, es, s, ss`
    public mutating func start(payload: [UInt8] = []) throws -> [UInt8] {
        var message = ephemeral.publicKey
        state.mixHash(message)
        state.mixKey(try ephemeral.agree(with: remote))
        message += try state.encryptAndHash(identity.publicKey)
        state.mixKey(try identity.agree(with: remote))
        message += try state.encryptAndHash(payload)
        return message
    }

    /// `<- e, ee, se`
    public mutating func finish(_ message: [UInt8]) throws -> (payload: [UInt8], channel: SecureChannel) {
        guard message.count >= Wire.answerLength else { throw WireError.truncated }
        let remoteEphemeral = Array(message[..<32])
        state.mixHash(remoteEphemeral)
        state.mixKey(try ephemeral.agree(with: remoteEphemeral))
        state.mixKey(try identity.agree(with: remoteEphemeral))
        let payload = try state.decryptAndHash(Array(message[32...]))
        let (outgoing, incoming) = state.split()
        return (payload, SecureChannel(outgoing: outgoing, incoming: incoming))
    }
}

public struct NoiseResponder: Sendable {
    private var state: SymmetricState
    private let identity: IdentityKey
    private let ephemeral: IdentityKey
    private var remoteEphemeral: [UInt8] = []
    private var remote: [UInt8] = []

    public init(identity: IdentityKey, prologue: [UInt8] = Wire.prologue, ephemeral: IdentityKey = IdentityKey()) {
        state = SymmetricState(prologue: prologue, responderStatic: identity.publicKey)
        self.identity = identity
        self.ephemeral = ephemeral
    }

    public mutating func receive(_ message: [UInt8]) throws -> (payload: [UInt8], client: [UInt8]) {
        guard message.count >= Wire.greetingLength else { throw WireError.truncated }
        remoteEphemeral = Array(message[..<32])
        state.mixHash(remoteEphemeral)
        state.mixKey(try identity.agree(with: remoteEphemeral))
        remote = try state.decryptAndHash(Array(message[32..<80]))
        state.mixKey(try identity.agree(with: remote))
        return (try state.decryptAndHash(Array(message[80...])), remote)
    }

    public mutating func answer(payload: [UInt8] = []) throws -> (message: [UInt8], channel: SecureChannel) {
        var message = ephemeral.publicKey
        state.mixHash(message)
        state.mixKey(try ephemeral.agree(with: remoteEphemeral))
        state.mixKey(try ephemeral.agree(with: remote))
        message += try state.encryptAndHash(payload)
        let (incoming, outgoing) = state.split()
        return (message, SecureChannel(outgoing: outgoing, incoming: incoming))
    }
}

/// Splits messages into encrypted records and puts them back together.
///
/// A record on the wire is a two-byte big-endian length and that many bytes of ciphertext. The
/// first plaintext byte says whether the message continues in the next record. Records carry an
/// implicit counter, so a dropped, repeated or reordered record fails to decrypt.
public struct SecureChannel: Sendable {
    private static let maximumRecord = 65_535
    private static let maximumChunk = maximumRecord - 17

    private var outgoing: CipherState
    private var incoming: CipherState
    private var buffer: [UInt8] = []
    private var cursor = 0
    private var partial: [UInt8] = []

    fileprivate init(outgoing: CipherState, incoming: CipherState) {
        self.outgoing = outgoing
        self.incoming = incoming
    }

    /// Raw Noise transport messages, for checking against the published vectors.
    mutating func encryptRaw(_ plaintext: [UInt8]) throws -> [UInt8] { try outgoing.encrypt(plaintext) }
    mutating func decryptRaw(_ ciphertext: [UInt8]) throws -> [UInt8] { try incoming.decrypt(ciphertext) }

    public mutating func seal(_ message: [UInt8]) throws -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(message.count + 19 * (message.count / Self.maximumChunk + 1))
        var start = 0
        repeat {
            let end = min(start + Self.maximumChunk, message.count)
            var plaintext: [UInt8] = [end < message.count ? 1 : 0]
            plaintext.append(contentsOf: message[start..<end])
            let ciphertext = try outgoing.encrypt(plaintext)
            result.append(UInt8(ciphertext.count >> 8))
            result.append(UInt8(ciphertext.count & 0xFF))
            result.append(contentsOf: ciphertext)
            start = end
        } while start < message.count
        return result
    }

    public mutating func receive<C: Collection>(_ bytes: C) where C.Element == UInt8 {
        if cursor == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.capacity <= 65_536)
            cursor = 0
        } else if cursor > 65_536 {
            buffer.removeFirst(cursor)
            cursor = 0
        }
        buffer.append(contentsOf: bytes)
    }

    /// The next complete message, or nil until more bytes arrive.
    public mutating func next(limit: Int) throws -> [UInt8]? {
        while buffer.count - cursor >= 2 {
            let length = Int(buffer[cursor]) << 8 | Int(buffer[cursor + 1])
            guard length >= 17 else { throw WireError.malformed }
            guard partial.count + length - 17 <= limit else { throw WireError.tooLarge }
            guard buffer.count - cursor - 2 >= length else { return nil }
            let record = Array(buffer[cursor + 2..<cursor + 2 + length])
            cursor += 2 + length
            let plaintext = try incoming.decrypt(record)
            partial.append(contentsOf: plaintext.dropFirst())
            switch plaintext[0] {
            case 0:
                defer { partial = [] }
                return partial
            case 1: continue
            default: throw WireError.malformed
            }
        }
        return nil
    }
}
