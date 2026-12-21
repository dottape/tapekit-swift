import CryptoKit
import Foundation
import Testing
import zlib
@testable import TapeKit

// Generate a minimal two-entry STORE archive at runtime. No external files or network.
private func little<T: FixedWidthInteger>(_ n: T) -> Data {
    withUnsafeBytes(of: n.littleEndian) { Data($0) }
}

private func archive(_ entries: [(String, Data)]) -> Data {
    var payload = Data(), directory = Data()
    for (name, bytes) in entries {
        let path = Data(name.utf8)
        let crc = bytes.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(bytes.count)) }
        let length = little(UInt32(bytes.count))
        let fields = Data([20, 0]) + Data(repeating: 0, count: 8) + little(UInt32(crc))
            + length + length + little(UInt16(path.count))
        directory += Data([80, 75, 1, 2, 20, 0]) + fields
        directory += Data(repeating: 0, count: 12) + little(UInt32(payload.count)) + path
        payload += Data([80, 75, 3, 4]) + fields + Data([0, 0]) + path + bytes
    }
    let count = little(UInt16(entries.count))
    let end = Data([80, 75, 5, 6, 0, 0, 0, 0]) + count + count
    return payload + directory + end + little(UInt32(directory.count)) + little(UInt32(payload.count)) + Data([0, 0])
}

private func withFolder(_ body: (URL, URL) throws -> Void) throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let stage = root.appendingPathComponent("media")
    try files.createDirectory(at: stage, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    try body(root.appendingPathComponent("fixture.tape"), stage)
}

@Test func importsTwoSidesAndOneSharedRecording() throws {
    // One millisecond of generated mono PCM at 8 kHz.
    var wave = Data("RIFF".utf8) + little(UInt32(52)) + Data("WAVEfmt ".utf8)
    wave += Data([16, 0, 0, 0, 1, 0, 1, 0]) + little(UInt32(8000)) + little(UInt32(16000))
    wave += Data([2, 0, 16, 0]) + Data("data".utf8) + little(UInt32(16)) + Data(repeating: 0, count: 16)
    let digest = SHA256.hash(data: wave).map { String(format: "%02x", $0) }.joined()
    let item: [String: Any] = ["kind": "track", "durationMs": 1, "asset": "one", "title": "Short"]
    let manifest: [String: Any] = [
        "version": "0.1", "profile": "self-contained", "editionId": "fixture",
        "title": "Example", "publisher": "Artist", "sideCapacityMs": 900000,
        "assets": ["one": ["path": "audio/test.wav", "mediaType": "audio/wav",
                            "sha256": digest, "byteLength": wave.count]],
        "sides": ["A", "B"].map { ["label": $0, "items": [item]] as [String: Any] }
    ]
    let json = try JSONSerialization.data(withJSONObject: manifest)
    try withFolder { source, stage in
        try archive([("manifest.json", json), ("audio/test.wav", wave)]).write(to: source)
        let tape = try TapeReader.extract(source, into: stage)
        #expect(tape.title == "Example")
        #expect(tape.sides.map(\.count) == [1, 1])
        let first = try #require(tape.segment(at: Position()))
        #expect(first.durationMS == 1)
        #expect(tape.sides[1].first == first)
        let file = try #require(first.file)
        #expect(file == "0.wav")
        #expect(try Data(contentsOf: stage.appendingPathComponent(file)) == wave)
        #expect(tape.segment(at: Position(milliseconds: 1)) == nil)
        #expect(Position(milliseconds: 1).flipped(on: tape) == Position(side: 1, milliseconds: 899999))
    }
}

@Test func rejectsUnsafeArchiveNamesBeforeExtraction() throws {
    try withFolder { source, stage in
        try archive([("../outside", Data([1]))]).write(to: source)
        #expect(throws: ReaderError.invalidArchive) { try TapeReader.extract(source, into: stage) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: stage.path).isEmpty)
    }
}

@Test func readerRejectsAmbiguousJSON() {
    for input in [#"{"a":1,"\u0061":2}"#, #"{"a":1e2}"#, #"{"a":1.0}"#, #"{"a":9007199254740992}"#] {
        #expect(throws: (any Error).self) { try tapeJSON(Data(input.utf8)) }
    }
}

@Test func readerRequiresLocalPermissionFromEveryContributor() throws {
    let signer = Curve25519.Signing.PrivateKey()
    let party = ["partyId": "owner", "name": "Artist", "publicKey": signer.publicKey.rawRepresentation.base64EncodedString()]
    var rights = try TapeReader.Rights(["parties": [party]])
    let allowed: TapeRecord = ["contributionId": "a", "partyId": "owner", "role": "composer",
                               "workId": "song", "uses": ["local-play"]]
    let denied: TapeRecord = ["contributionId": "b", "partyId": "owner", "role": "producer",
                              "workId": "song", "uses": ["stream", "download"]]
    #expect(throws: ReaderError.localPlayDenied) { try rights.add(["credits": [allowed, denied]]) }
}

@Test func readerBindsPublisherProofToPurposeAndDigest() throws {
    let signer = Curve25519.Signing.PrivateKey()
    let key = signer.publicKey.rawRepresentation.base64EncodedString()
    let digest = Data(repeating: 1, count: 32)
    let signature = try signer.signature(for: Data("DotTape/edition/v0.2\n".utf8) + digest).base64EncodedString()
    try verifyProof(key: key, signature: signature, purpose: "edition", digest: digest)
    #expect(throws: ReaderError.invalidProof) {
        try verifyProof(key: key, signature: signature, purpose: "representation", digest: digest)
    }
    #expect(throws: ReaderError.invalidProof) {
        try verifyProof(key: key, signature: signature, purpose: "edition", digest: Data(repeating: 0, count: 32))
    }
}
