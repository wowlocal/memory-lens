import Testing
@testable import LensWire

/// Published by the cacophony project for `Noise_IK_25519_ChaChaPoly_SHA256`.
@Test func noiseMatchesPublishedVectors() throws {
    func hex(_ text: String) -> [UInt8] { Hex.decode(text)! }
    let prologue = hex("4a6f686e2047616c74")
    let responderKey = try #require(IdentityKey(raw: hex("4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893")))
    #expect(responderKey.publicKey == hex("31e0303fd6418d2f8c0e78b91f22e8caed0fbe48656dcf4767e4834f701b8f62"))
    let initiatorKey = try #require(IdentityKey(raw: hex("e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1")))
    var initiator = NoiseInitiator(
        identity: initiatorKey, remote: responderKey.publicKey, prologue: prologue,
        ephemeral: IdentityKey(raw: hex("893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a"))!)
    var responder = NoiseResponder(
        identity: responderKey, prologue: prologue,
        ephemeral: IdentityKey(raw: hex("bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b"))!)

    let first = try initiator.start(payload: hex("4c756477696720766f6e204d69736573"))
    #expect(first == hex("ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c7944718da798efbcd91528520204f904b9bd6c7413dccdc214d951e15253e39987f18146e8cd0873654207148333479d4d16c289f0294b29960a72f48e0b7bba2e89083169825e59642148d492020664ccf7"))
    let received = try responder.receive(first)
    #expect(received.payload == hex("4c756477696720766f6e204d69736573"))
    #expect(received.client == initiatorKey.publicKey)

    var (second, agent) = try responder.answer(payload: hex("4d757272617920526f746862617264"))
    #expect(second == hex("95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f1448088435361e70b2ed446e6c9ec387d1d6b3b840f194e373979d241b203c4acafccf5"))
    var (payload, client) = try initiator.finish(second)
    #expect(payload == hex("4d757272617920526f746862617264"))

    let third = try client.encryptRaw(hex("462e20412e20486179656b"))
    #expect(third == hex("050e9f3c8fac16b68dbce8f8c4bfbf6617c897f9ada4aa29aa19c8"))
    #expect(try agent.decryptRaw(third) == hex("462e20412e20486179656b"))
    let fourth = try agent.encryptRaw(hex("4361726c204d656e676572"))
    #expect(fourth == hex("344233a6cabb7141d80f3da2fedc311d9646bbb0f505afe403a667"))
    payload = try client.decryptRaw(fourth)
    #expect(payload == hex("4361726c204d656e676572"))
}

func channels() throws -> (client: SecureChannel, agent: SecureChannel) {
    let agentKey = IdentityKey()
    var initiator = NoiseInitiator(identity: IdentityKey(), remote: agentKey.publicKey)
    var responder = NoiseResponder(identity: agentKey)
    let greeting = try initiator.start()
    #expect(greeting.count == Wire.greetingLength)
    _ = try responder.receive(greeting)
    let (answer, agent) = try responder.answer()
    #expect(answer.count == Wire.answerLength)
    return (try initiator.finish(answer).channel, agent)
}

@Test func handshakeFailsForAnotherAgentsKey() throws {
    var initiator = NoiseInitiator(identity: IdentityKey(), remote: IdentityKey().publicKey)
    var responder = NoiseResponder(identity: IdentityKey())
    let greeting = try initiator.start()
    #expect(throws: WireError.cryptography) { try responder.receive(greeting) }
}

@Test func channelCarriesLargeMessagesInAnyPieces() throws {
    var (client, agent) = try channels()
    let large = (0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
    let bytes = try agent.seal(large) + agent.seal([]) + agent.seal([7])
    var received: [[UInt8]] = []
    var offset = 0
    while offset < bytes.count {
        let end = min(bytes.count, offset + 1 + offset % 7_001)
        client.receive(bytes[offset..<end])
        while let message = try client.next(limit: 1 << 20) { received.append(message) }
        offset = end
    }
    #expect(received == [large, [], [7]])
}

@Test func channelRejectsTamperingReplayAndOversize() throws {
    var (client, agent) = try channels()
    let sealed = try agent.seal([1, 2, 3])
    var tampered = client
    tampered.receive(sealed.dropLast() + [sealed.last! ^ 1])
    #expect(throws: WireError.cryptography) { try tampered.next(limit: 100) }
    client.receive(sealed + sealed)
    #expect(try client.next(limit: 100) == [1, 2, 3])
    #expect(throws: WireError.cryptography) { try client.next(limit: 100) }

    var (small, sender) = try channels()
    small.receive(try sender.seal([UInt8](repeating: 0, count: 101)))
    #expect(throws: WireError.tooLarge) { try small.next(limit: 100) }
}
