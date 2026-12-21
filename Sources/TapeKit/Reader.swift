import Foundation
import CryptoKit

/// Local playback subset. The caller owns an empty staging directory and must
/// discard it on failure. Only verified audio and artwork files survive a successful import.
public enum TapeReader {
    public static func extract(_ source: URL, into directory: URL) throws -> Tape {
        try extract(TapeArchive(source), into: directory, additionalUses: [])
    }

    static func extract(_ archive: TapeArchive, into directory: URL, additionalUses: Set<String>) throws -> Tape {
        let bytes = try archive.data("manifest.json")
        let manifest = try tapeJSON(bytes)
        let tape: Tape
        switch try manifest.text("version") {
        case "0.1":
            tape = try legacy(manifest, archive, directory)
        case "0.2":
            guard try canonicalJSON(manifest) == bytes else { throw ReaderError.invalidManifest }
            tape = try portable(manifest, archive, directory, additionalUses: additionalUses)
        default: throw ReaderError.unsupported
        }
        guard archive.remaining.isEmpty else { throw ReaderError.invalidArchive }
        return tape
    }

    private static func legacy(_ manifest: TapeRecord, _ archive: TapeArchive, _ directory: URL) throws -> Tape {
        let profile = try manifest.text("profile")
        let capacity = try manifest.number("sideCapacityMs")
        _ = try manifest.text("editionId")
        guard ["self-contained", "illustrated"].contains(profile),
              (profile == "illustrated") == (manifest["design"] != nil),
              [900000, 1800000, 2700000].contains(capacity),
              Set(manifest.keys).isSubset(of: ["version", "profile", "editionId", "title", "publisher",
                 "sideCapacityMs", "sides", "assets", "credits", "design", "policy", "certification"])
        else { throw ReaderError.invalidManifest }

        let digest = try manifest.digest()
        try verifyLegacyCredits(manifest, archive, digest)

        var assets: [String: (name: String, duration: Int)] = [:]
        for (id, value) in try manifest.object("assets").sorted(by: { $0.key < $1.key }) {
            guard id.wholeMatch(of: #/[a-zA-Z0-9_-]{1,64}/#) != nil,
                  let asset = value as? TapeRecord else { throw ReaderError.invalidManifest }
            try asset.fields("path mediaType sha256 byteLength")
            let path = try asset.text("path")
            guard try asset.text("mediaType") == "audio/wav", path.wholeMatch(of: #/audio/[A-Za-z0-9._-]+\.wav/#) != nil
            else { throw ReaderError.invalidManifest }
            let name = "\(assets.count).wav"
            let bytes = try archive.audio(path, digest: asset.text("sha256"), to: directory.appendingPathComponent(name))
            guard try asset.number("byteLength") == bytes.count else { throw ReaderError.invalidMedia }
            assets[id] = (name, try wavDuration(bytes))
        }
        var used = Set<String>()
        let sides = try manifest.list("sides", 2...2).enumerated().map { index, side -> [Segment] in
            try side.fields("label items")
            guard try side.text("label") == ["A", "B"][index] else { throw ReaderError.invalidManifest }
            var total = 0
            return try side.list("items").map { item in
                let duration = try item.number("durationMs")
                total += duration
                guard total <= capacity else { throw ReaderError.invalidManifest }
                switch try item.text("kind") {
                case "silence":
                    try item.fields("kind durationMs")
                    return Segment(title: "", file: nil, durationMS: duration)
                case "intro", "track":
                    try item.fields("kind durationMs title asset")
                    let id = try item.text("asset")
                    guard let asset = assets[id], asset.duration == duration else { throw ReaderError.invalidMedia }
                    used.insert(id)
                    return try Segment(title: item.text("title"), file: asset.name, durationMS: duration)
                default: throw ReaderError.invalidManifest
                }
            }
        }
        guard used.count == assets.count else { throw ReaderError.invalidManifest }
        let art = try profile == "illustrated" ? artwork(manifest.object("design"), archive, directory, sides) : nil
        return try Tape(id: digest.hex, title: manifest.text("title"), publisher: manifest.text("publisher"),
                        capacityMS: capacity, sides: sides, artwork: art)
    }

    private static func verifyLegacyCredits(_ manifest: TapeRecord, _ archive: TapeArchive, _ digest: Data) throws {
        let credits = try manifest["credits"] == nil ? [] : manifest.list("credits", 0...256)
        var ids = Set<String>()
        var keys = Set<String>()
        var signatures: [TapeRecord] = []
        if archive.remaining.contains("proofs/authors.json") {
            let proof = try tapeJSON(archive.data("proofs/authors.json"))
            guard try proof.text("editionDigest") == digest.hex, !credits.isEmpty else { throw ReaderError.invalidProof }
            signatures = try proof.list("signatures", credits.count...credits.count)
        }
        for (i, credit) in credits.enumerated() {
            let id = try credit.text("id")
            _ = try credit.text("role")
            _ = try credit.text("scope")
            guard ids.insert(id).inserted else { throw ReaderError.invalidProof }
            if signatures.isEmpty {
                try credit.fields("id role scope")
            } else {
                let key = try credit.text("publicKey")
                guard try signatures[i].text("author") == id, keys.insert(key).inserted else { throw ReaderError.invalidProof }
                try verifyProof(key: key, signature: signatures[i].text("signature"), purpose: "edition",
                                digest: digest, legacy: true)
            }
        }
    }

    private static func wavDuration(_ data: Data) throws -> Int {
        guard data.count > 44 else { throw ReaderError.invalidMedia }
        let frame = data.u16(22) * 2
        let rate = data.u32(24)
        let length = data.count - 44
        guard data.starts(with: "RIFF".utf8), data.u32(4) == data.count - 8,
              data[8..<16].elementsEqual("WAVEfmt ".utf8), data.u32(16) == 16, data.u16(20) == 1,
              [2, 4].contains(frame), (8000...48000).contains(rate), data.u32(28) == rate * frame,
              data.u16(32) == frame, data.u16(34) == 16, data[36..<40].elementsEqual("data".utf8),
              data.u32(40) == length, length % frame == 0 else { throw ReaderError.invalidMedia }
        return (length / frame * 1000 + rate / 2) / rate
    }
}
