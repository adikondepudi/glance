import CryptoKit
import XCTest
@testable import glance

/// Pairing derivations, session keys and the sealed channel. Pure value
/// tests: no network, no Keychain, no UserDefaults.
///
/// The expected values were computed independently (Python's hashlib/hmac
/// HKDF over the RFC 7748 §6.1 shared secret), so they pin the wire format:
/// if one changes, two Macs on different builds can no longer pair.
final class SyncCryptoTests: XCTestCase {
    private let idA = DeviceID("00000000-0000-0000-0000-00000000000a")!
    private let idB = DeviceID("00000000-0000-0000-0000-00000000000b")!

    // RFC 7748 §6.1 test keys.
    private let alicePrivate = Data(hex: "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
    private let alicePublic = Data(hex: "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
    private let bobPrivate = Data(hex: "5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
    private let bobPublic = Data(hex: "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")
    private let rfcSharedSecret = Data(hex: "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")

    private let initiatorNonce = Data(repeating: 0x11, count: 32)
    private let responderNonce = Data(repeating: 0x22, count: 32)

    private func privateKey(_ raw: Data) throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
    }

    /// Alice (A) initiates, Bob (B) responds, with fixed keys and nonces.
    private func fixedSessions() throws -> (SyncPairingSession, SyncPairingSession) {
        let alice = SyncPairingSession(role: .initiator, localID: idA, peerID: idB,
                                       privateKey: try privateKey(alicePrivate), nonce: initiatorNonce)
        let bob = SyncPairingSession(role: .responder, localID: idB, peerID: idA, peerCommitment: alice.commitment,
                                     privateKey: try privateKey(bobPrivate), nonce: responderNonce)
        return (alice, bob)
    }

    private var vectorTranscript: SyncPairingTranscript {
        SyncPairingTranscript(initiator: idA, responder: idB,
                              initiatorPublicKey: alicePublic, responderPublicKey: bobPublic,
                              initiatorNonce: initiatorNonce, responderNonce: responderNonce)
    }

    // MARK: - Vectors

    func testKeyAgreementMatchesRFC7748() throws {
        let secret = try privateKey(alicePrivate)
            .sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: bobPublic))
        XCTAssertEqual(secret.withUnsafeBytes { Data($0) }, rfcSharedSecret)
        XCTAssertEqual(try privateKey(alicePrivate).publicKey.rawRepresentation, alicePublic)
    }

    func testCodeAndPairingKeyVectors() throws {
        let secret = SymmetricKey(data: rfcSharedSecret)
        XCTAssertEqual(SyncPairingCrypto.code(sharedSecret: secret, transcript: vectorTranscript), "955511")
        XCTAssertEqual(SyncPairingCrypto.pairingKey(sharedSecret: secret, transcript: vectorTranscript).bytes,
                       Data(hex: "3508fba39de19ba6a55d78a1627e8196a6bd408a4c457720ea8d910dd05a2732"))
        XCTAssertEqual(SyncPairingCrypto.confirmationMAC(sharedSecret: secret, transcript: vectorTranscript, from: .initiator),
                       Data(hex: "69fc2be16ccbc5195c41b49f14e4cff32af3ccb43d9fb6913609d84b97c1bb46"))
        XCTAssertEqual(SyncPairingCrypto.confirmationMAC(sharedSecret: secret, transcript: vectorTranscript, from: .responder),
                       Data(hex: "178afacc4f7c81fbf626cbd5513e53d9fa982a810dcf524b4b5aef7855c8d5df"))
        XCTAssertEqual(SyncPairingCrypto.commitment(publicKey: alicePublic, nonce: initiatorNonce),
                       Data(hex: "6b2a68e74788889361f5a3bc20875ca2574911a70e33be11e8a621ba680f95a9"))
    }

    func testSessionKeyVectors() {
        let pairingKey = SymmetricKey(data: Data(0..<32))
        let nonceA = Data(repeating: 0xAA, count: 32)
        let nonceB = Data(repeating: 0xBB, count: 32)
        let aToB = Data(hex: "6d0c61fff660e7f6963e0dc9e3f1bc8240499fffbdc5845ebf3d22c61eb82ab5")
        let bToA = Data(hex: "10b982be0d63c39eb9686f4d3d8baa0cc8af1c073fb09c5ee1142bb05b0d5a66")

        let a = SyncCrypto.sessionKeys(pairingKey: pairingKey, local: idA, remote: idB, localNonce: nonceA, remoteNonce: nonceB)
        let b = SyncCrypto.sessionKeys(pairingKey: pairingKey, local: idB, remote: idA, localNonce: nonceB, remoteNonce: nonceA)
        XCTAssertEqual(a.sending.bytes, aToB)
        XCTAssertEqual(a.receiving.bytes, bToA)
        XCTAssertEqual(b.sending.bytes, bToA, "salt is ordered by DeviceID, not by who's local")
        XCTAssertEqual(b.receiving.bytes, aToB)
        XCTAssertEqual(SyncCrypto.keyID(for: pairingKey), "f6dcc1962149fb9d")
    }

    // MARK: - Pairing exchange

    func testBothSidesDeriveTheSameCodeKeyAndConfirmations() throws {
        var (alice, bob) = try fixedSessions()
        try alice.receiveResponse(publicKey: bob.publicKey, nonce: bob.nonce)
        try bob.receiveReveal(publicKey: alice.publicKey, nonce: alice.nonce)

        XCTAssertEqual(alice.transcript, vectorTranscript)
        XCTAssertEqual(bob.transcript, vectorTranscript)
        XCTAssertEqual(alice.code, "955511")
        XCTAssertEqual(bob.code, "955511")
        XCTAssertEqual(alice.pairingKey?.bytes, bob.pairingKey?.bytes)
        XCTAssertTrue(bob.isValidPeerConfirmation(try XCTUnwrap(alice.confirmationMAC)))
        XCTAssertTrue(alice.isValidPeerConfirmation(try XCTUnwrap(bob.confirmationMAC)))
        XCTAssertFalse(alice.isValidPeerConfirmation(try XCTUnwrap(alice.confirmationMAC)), "no reflection")
    }

    func testRandomSessionsAgreeToo() throws {
        var alice = SyncPairingSession(role: .initiator, localID: idA, peerID: idB)
        var bob = SyncPairingSession(role: .responder, localID: idB, peerID: idA, peerCommitment: alice.commitment)
        try alice.receiveResponse(publicKey: bob.publicKey, nonce: bob.nonce)
        try bob.receiveReveal(publicKey: alice.publicKey, nonce: alice.nonce)
        XCTAssertEqual(alice.code?.count, 6)
        XCTAssertEqual(alice.code, bob.code)
        XCTAssertEqual(alice.pairingKey?.bytes, bob.pairingKey?.bytes)
    }

    func testCommitmentMismatchAborts() throws {
        var (alice, bob) = try fixedSessions()
        try alice.receiveResponse(publicKey: bob.publicKey, nonce: bob.nonce)

        // Same key, different nonce than committed to.
        XCTAssertThrowsError(try bob.receiveReveal(publicKey: alice.publicKey, nonce: Data(repeating: 0x33, count: 32))) {
            XCTAssertEqual($0 as? SyncPairingError, .commitmentMismatch)
        }
        // A different key with the committed nonce.
        let other = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        XCTAssertThrowsError(try bob.receiveReveal(publicKey: other, nonce: alice.nonce)) {
            XCTAssertEqual($0 as? SyncPairingError, .commitmentMismatch)
        }
        XCTAssertNil(bob.code)
        XCTAssertNil(bob.pairingKey)
        XCTAssertNil(bob.confirmationMAC)
    }

    func testLowOrderAndMalformedKeysAreRefused() throws {
        var (alice, _) = try fixedSessions()
        XCTAssertThrowsError(try alice.receiveResponse(publicKey: Data(count: 32), nonce: responderNonce)) {
            XCTAssertEqual($0 as? SyncPairingError, .invalidKey)
        }
        XCTAssertThrowsError(try alice.receiveResponse(publicKey: Data(count: 5), nonce: responderNonce))
        XCTAssertThrowsError(try alice.receiveResponse(publicKey: bobPublic, nonce: Data(count: 8)))
        XCTAssertNil(alice.code)
    }

    /// Someone in the middle runs a separate exchange with each Mac. Each side
    /// completes "successfully", but the codes on the two screens differ, so
    /// the users cancel, and neither confirmation verifies on the other side.
    func testSubstitutedPublicKeyYieldsDifferentCodes() throws {
        var (alice, bob) = try fixedSessions()
        let towardAlice = Data(repeating: 0x5A, count: 32)
        let towardBob = Data(repeating: 0xC3, count: 32)
        // To Bob it poses as Alice: its own commitment, its own key.
        var mitmToBob = SyncPairingSession(role: .initiator, localID: idA, peerID: idB,
                                           privateKey: try privateKey(towardBob), nonce: Data(repeating: 0x44, count: 32))
        bob = SyncPairingSession(role: .responder, localID: idB, peerID: idA, peerCommitment: mitmToBob.commitment,
                                 privateKey: try privateKey(bobPrivate), nonce: responderNonce)
        // To Alice it poses as Bob, answering her (unopenable) commitment.
        var mitmToAlice = SyncPairingSession(role: .responder, localID: idB, peerID: idA, peerCommitment: alice.commitment,
                                             privateKey: try privateKey(towardAlice), nonce: Data(repeating: 0x55, count: 32))

        try alice.receiveResponse(publicKey: mitmToAlice.publicKey, nonce: mitmToAlice.nonce)
        try mitmToAlice.receiveReveal(publicKey: alice.publicKey, nonce: alice.nonce)
        try mitmToBob.receiveResponse(publicKey: bob.publicKey, nonce: bob.nonce)
        try bob.receiveReveal(publicKey: mitmToBob.publicKey, nonce: mitmToBob.nonce)

        XCTAssertNotEqual(alice.code, bob.code)
        XCTAssertNotEqual(alice.pairingKey?.bytes, bob.pairingKey?.bytes)
        XCTAssertFalse(alice.isValidPeerConfirmation(try XCTUnwrap(bob.confirmationMAC)))
        XCTAssertFalse(bob.isValidPeerConfirmation(try XCTUnwrap(alice.confirmationMAC)))

        // Even with the real secret, swapping one key in the transcript moves the code.
        var swapped = vectorTranscript
        swapped.responderPublicKey = alicePublic
        XCTAssertEqual(SyncPairingCrypto.code(sharedSecret: SymmetricKey(data: rfcSharedSecret), transcript: swapped), "459722")
    }

    // MARK: - Sealed channel

    private func channels(key: SymmetricKey = SymmetricKey(data: Data(0..<32))) -> (SyncSecureChannel, SyncSecureChannel) {
        let nonceA = Data(repeating: 0xAA, count: 32)
        let nonceB = Data(repeating: 0xBB, count: 32)
        return (SyncSecureChannel(pairingKey: key, localID: idA, remoteID: idB, localNonce: nonceA, remoteNonce: nonceB),
                SyncSecureChannel(pairingKey: key, localID: idB, remoteID: idA, localNonce: nonceB, remoteNonce: nonceA))
    }

    private let heartbeat = SyncMessage.heartbeat(SyncHeartbeat(countdown: SyncCountdown(phase: .working, secondsRemaining: 42)))

    func testSealedRoundTripInBothDirections() throws {
        var (a, b) = channels()
        let first = try a.seal(heartbeat)
        let second = try a.seal(.goodbye)
        XCTAssertEqual([first.counter, second.counter], [1, 2])
        XCTAssertEqual(try b.open(first, v: 1), heartbeat)
        XCTAssertEqual(try b.open(second, v: 1), .goodbye)

        let reply = try b.seal(.unpair)
        XCTAssertEqual(reply.counter, 1, "each direction counts on its own")
        XCTAssertEqual(try a.open(reply, v: 1), .unpair)

        let plain = try JSONEncoder().encode(heartbeat)
        XCTAssertNil(Data(base64Encoded: first.box)?.range(of: plain.prefix(12)), "the countdown isn't readable on the wire")
    }

    func testTamperingIsRejected() throws {
        var (a, b) = channels()
        let box = try a.seal(heartbeat)

        var flipped = Data(base64Encoded: box.box)!
        flipped[3] ^= 0x01
        XCTAssertThrowsError(try b.open(SyncSealedBox(counter: box.counter, box: flipped.base64EncodedString()), v: 1)) {
            XCTAssertEqual($0 as? SyncCryptoError, .authenticationFailed)
        }
        XCTAssertThrowsError(try b.open(SyncSealedBox(counter: box.counter + 1, box: box.box), v: 1), "counter is the nonce")
        XCTAssertThrowsError(try b.open(box, v: 2), "the envelope version is authenticated")
        XCTAssertThrowsError(try b.open(SyncSealedBox(counter: box.counter, box: "not base64!"), v: 1)) {
            XCTAssertEqual($0 as? SyncCryptoError, .malformed)
        }
        XCTAssertEqual(b.lastReceivedCounter, 0, "failures don't advance the window")
        XCTAssertEqual(try b.open(box, v: 1), heartbeat, "the untouched frame still opens")
    }

    func testWrongKeyAndWrongDirectionAreRejected() throws {
        var (a, _) = channels()
        var (_, stranger) = channels(key: SymmetricKey(data: Data(repeating: 7, count: 32)))
        let box = try a.seal(heartbeat)
        XCTAssertThrowsError(try stranger.open(box, v: 1)) {
            XCTAssertEqual($0 as? SyncCryptoError, .authenticationFailed)
        }
        XCTAssertThrowsError(try a.open(box, v: 1), "a frame can't be reflected back to its sender")
    }

    func testReplaysAreRejected() throws {
        var (a, b) = channels()
        let first = try a.seal(heartbeat)
        let second = try a.seal(heartbeat)
        XCTAssertNoThrow(try b.open(first, v: 1))
        XCTAssertThrowsError(try b.open(first, v: 1)) { XCTAssertEqual($0 as? SyncCryptoError, .replay) }
        XCTAssertNoThrow(try b.open(second, v: 1))
        XCTAssertThrowsError(try b.open(first, v: 1), "older than the last accepted") {
            XCTAssertEqual($0 as? SyncCryptoError, .replay)
        }

        // A new connection has new nonces, so old frames don't open there either.
        var fresh = SyncSecureChannel(pairingKey: SymmetricKey(data: Data(0..<32)), localID: idB, remoteID: idA,
                                      localNonce: Data(repeating: 0xCC, count: 32),
                                      remoteNonce: Data(repeating: 0xAA, count: 32))
        XCTAssertThrowsError(try fresh.open(first, v: 1)) {
            XCTAssertEqual($0 as? SyncCryptoError, .authenticationFailed)
        }
    }

    // MARK: - Wire

    func testNewMessagesRoundTrip() throws {
        var (a, _) = channels()
        let messages: [SyncMessage] = [
            .pairing(.request(commitment: Data(repeating: 1, count: 32))),
            .pairing(.response(publicKey: bobPublic, nonce: responderNonce)),
            .pairing(.reveal(publicKey: alicePublic, nonce: initiatorNonce)),
            .pairing(.confirm(mac: Data(repeating: 2, count: 32))),
            .pairing(.cancel),
            .sealed(try a.seal(heartbeat)),
            .unpair,
            .hello(SyncHello(name: "Mac", appVersion: "1.2.0", protocolVersion: 1, minProtocolVersion: 1,
                             capabilities: ["presence", "pairing"], nonce: "AAAA", keyID: "f6dcc1962149fb9d")),
        ]
        for message in messages {
            let envelope = SyncEnvelope(sender: idA, payload: message)
            let decoded = try SyncFrameCodec.decodeEnvelope(Data(SyncFrameCodec.encode(envelope).dropFirst(4)))
            XCTAssertEqual(decoded, envelope)
        }
    }

    func testSealedAndPairingJSONShape() throws {
        func payload(_ message: SyncMessage) throws -> [String: Any] {
            let body = try SyncFrameCodec.encode(SyncEnvelope(sender: idA, payload: message)).dropFirst(4)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body)) as? [String: Any])
            XCTAssertNil(object["auth"])
            return try XCTUnwrap(object["payload"] as? [String: Any])
        }
        var (a, _) = channels()
        let sealed = try payload(.sealed(try a.seal(heartbeat)))
        XCTAssertEqual(sealed["type"] as? String, "sealed")
        let box = try XCTUnwrap(sealed["sealed"] as? [String: Any])
        XCTAssertEqual(Set(box.keys), ["counter", "box"])
        XCTAssertEqual(box["counter"] as? Int, 1)

        let request = try payload(.pairing(.request(commitment: Data(repeating: 1, count: 32))))
        XCTAssertEqual(request["type"] as? String, "pairing")
        let step = try XCTUnwrap(request["pairing"] as? [String: Any])
        XCTAssertEqual(step["step"] as? String, "request")
        XCTAssertEqual(step["commitment"] as? String, Data(repeating: 1, count: 32).base64EncodedString())
    }

    func testHelloFromAnM1BuildStillDecodes() throws {
        let json = #"{"v":1,"sender":"\#(idA.rawValue)","payload":{"type":"hello","hello":{"name":"Old Mac","appVersion":"1.1.0","protocolVersion":1,"minProtocolVersion":1,"capabilities":["presence"]}}}"#
        let envelope = try SyncFrameCodec.decodeEnvelope(Data(json.utf8))
        guard case .hello(let hello) = envelope.payload else { return XCTFail("not a hello") }
        XCTAssertNil(hello.nonce)
        XCTAssertNil(hello.keyID)

        let unknownStep = #"{"v":1,"sender":"\#(idA.rawValue)","payload":{"type":"pairing","pairing":{"step":"later"}}}"#
        XCTAssertEqual(try SyncFrameCodec.decodeEnvelope(Data(unknownStep.utf8)).payload, .pairing(.unknown(step: "later")))
    }
}

extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
