import Foundation
import CryptoKit

extension TapeReader {
    static func portable(_ manifest: TapeRecord, _ archive: TapeArchive, _ directory: URL, additionalUses: Set<String>) throws -> Tape {
        try manifest.fields("version profile editorial representation")
        let editorial = try manifest.object("editorial")
        let representation = try manifest.object("representation")
        try editorial.fields("title sideCapacitySeconds publisherKey parties sides design terms")
        try representation.fields("editionDigest codec tracks")
        let capacity = try editorial.number("sideCapacitySeconds")
        let codec = try representation.text("codec")
        let edition = try editorial.digest()
        _ = try editorial.text("terms")
        guard try representation.text("editionDigest") == edition.hex,
              [900, 1800, 2700].contains(capacity), ["flac", "opus"].contains(codec)
        else { throw ReaderError.unsupported }

        let bytes = try archive.data("proofs.json")
        let proof = try tapeJSON(bytes)
        guard try canonicalJSON(proof) == bytes else { throw ReaderError.invalidProof }
        try proof.fields("edition representation authorship")
        let key = try editorial.text("publisherKey")
        try verifyProof(key: key, signature: proof.text("edition"), purpose: "edition", digest: edition)
        try verifyProof(key: key, signature: proof.text("representation"), purpose: "representation",
                        digest: representation.digest())

        var rights = try Rights(editorial)
        let mappings = try representation.list("tracks", 1...8192)
        var occurrence = 0
        var recordings: [String: (pair: Data, file: String)] = [:]
        let sides = try editorial.list("sides", 2...2).enumerated().map { index, side -> [Segment] in
            try side.fields("side tracks")
            guard try side.text("side") == ["A", "B"][index] else { throw ReaderError.invalidManifest }
            var frames = 0
            return try side.list("tracks").map { track in
                guard occurrence < mappings.count else { throw ReaderError.invalidManifest }
                let mapping = mappings[occurrence]
                occurrence += 1
                try track.fields("recordingId frames sampleRate title masterDigest credits")
                try mapping.fields("recordingId frames sampleRate audioDigest")
                let id = try track.identifier("recordingId")
                let count = try track.number("frames")
                guard try mapping.text("recordingId") == id, try mapping.number("frames") == count,
                      try mapping.number("sampleRate") == 48000, try track.number("sampleRate") == 48000,
                      try track.text("masterDigest").wholeMatch(of: #/[a-f0-9]{64}/#) != nil,
                      frames + count <= capacity * 48000 else { throw ReaderError.invalidManifest }

                // Round cumulative positions so sub-millisecond offsets do not drift.
                let start = (frames + 24) / 48
                frames += count
                let duration = (frames + 24) / 48 - start
                guard duration > 0 else { throw ReaderError.unsupported }
                let pair = try canonicalJSON([track, mapping])
                let file: String
                if let previous = recordings[id] {
                    guard previous.pair == pair else { throw ReaderError.invalidManifest }
                    file = previous.file
                } else {
                    try rights.add(track, additionalUses: additionalUses)
                    file = "\(recordings.count).\(codec)"
                    let data = try archive.audio("audio/\(id).\(codec)", digest: mapping.text("audioDigest"),
                                                 to: directory.appendingPathComponent(file))
                    try checkStream(data, codec: codec, frames: count)
                    recordings[id] = (pair, file)
                }
                return try Segment(title: track.text("title"), file: file, durationMS: duration)
            }
        }
        guard occurrence == mappings.count else { throw ReaderError.invalidManifest }
        try rights.verify(proof, edition.hex)
        let art: TapeArtwork?
        switch try manifest.text("profile") {
        case "portable-alpha1": art = try pilotArtwork(editorial, archive, directory)
        case "portable-alpha2": art = try artwork(editorial.object("design"), archive, directory, sides)
        default: throw ReaderError.unsupported
        }
        return try Tape(id: edition.hex, title: editorial.text("title"), publisher: rights.publisher,
                        capacityMS: capacity * 1000, sides: sides, artwork: art)
    }

    struct Rights {
        var parties: [String: (name: String, key: String)] = [:]
        var publishers = [String]()
        var publisher: String { publishers.isEmpty ? "—" : publishers.joined(separator: ", ") }
        var contributions = Set<String>()
        var byParty: [String: [String]] = [:]

        init(_ editorial: TapeRecord) throws {
            for party in try editorial.list("parties", 1...256) {
                try party.fields("partyId name publicKey")
                let id = try party.identifier("partyId")
                let key = try party.text("publicKey")
                guard parties[id] == nil, let raw = Data(base64Encoded: key), raw.count == 32,
                      raw.base64EncodedString() == key else { throw ReaderError.invalidManifest }
                parties[id] = try (party.text("name"), key)
            }
        }

        mutating func add(_ track: TapeRecord, additionalUses: Set<String> = []) throws {
            for credit in try track.list("credits", 1...256) {
                try credit.fields("contributionId partyId role workId uses")
                let id = try credit.identifier("contributionId")
                let party = try credit.identifier("partyId")
                _ = try credit.identifier("workId")
                guard let member = parties[party], contributions.insert(id).inserted,
                      let uses = credit["uses"] as? [String], Set(uses).count == uses.count,
                      Set(uses).isSubset(of: ["local-play", "stream", "download"]) else { throw ReaderError.invalidManifest }
                guard uses.contains("local-play"), additionalUses.isSubset(of: uses)
                else { throw ReaderError.localPlayDenied }
                byParty[party, default: []].append(id)
                if try credit.text("role") == "publisher", !publishers.contains(member.name) { publishers.append(member.name) }
            }
        }

        func verify(_ proof: TapeRecord, _ edition: String) throws {
            guard parties.count == byParty.count else { throw ReaderError.invalidManifest }
            var signed = Set<String>()
            for author in try proof.list("authorship", 0...256) {
                try author.fields("partyId signature")
                let party = try author.identifier("partyId")
                guard signed.insert(party).inserted, let member = parties[party], let ids = byParty[party]
                else { throw ReaderError.invalidProof }
                let statement: TapeRecord = ["editionDigest": edition, "partyId": party, "contributionIds": ids.sorted()]
                try verifyProof(key: member.key, signature: author.text("signature"), purpose: "authorship",
                                digest: statement.digest())
            }
        }
    }

    private static func checkStream(_ data: Data, codec: String, frames: Int) throws {
        if codec == "flac" {
            guard data.count > 42, data.starts(with: "fLaC".utf8), data.big32(4) & 0x7fffffff == 34
            else { throw ReaderError.invalidMedia }
            let info = data.big32(18)
            let count = (info & 15) << 32 | data.big32(22)
            guard info >> 12 == 48000, (info >> 9) & 7 == 1, (info >> 4) & 31 == 15,
                  count == 0 || count == frames else { throw ReaderError.invalidMedia }
            return
        }
        guard data.count >= 47, data[5] == 2, data[26] == 1, data[27] >= 19,
              data[28..<36].elementsEqual("OpusHead".utf8), data[37] == 2 else { throw ReaderError.invalidMedia }
        let serial = data.u32(14)
        let preSkip = data.u16(38)
        var offset = 0
        var page = 0
        var ended = false
        while offset < data.count {
            guard !ended, offset + 27 <= data.count, data.big32(offset) == 0x4f676753,
                  data[offset + 4] == 0, data.u32(offset + 14) == serial, data.u32(offset + 18) == page
            else { throw ReaderError.invalidMedia }
            ended = data[offset + 5] & 4 != 0
            if ended {
                guard data.u32(offset + 6) == frames + preSkip, data.u32(offset + 10) == 0
                else { throw ReaderError.invalidMedia }
            }
            let start = offset + 27
            let body = start + Int(data[offset + 26])
            guard body <= data.count else { throw ReaderError.invalidMedia }
            offset = data[start..<body].reduce(body) { $0 + Int($1) }
            guard offset <= data.count else { throw ReaderError.invalidMedia }
            if page == 1 {
                guard body + 8 <= offset, data[body..<(body + 8)].elementsEqual("OpusTags".utf8)
                else { throw ReaderError.invalidMedia }
            }
            page += 1
        }
        guard ended, page >= 3 else { throw ReaderError.invalidMedia }
    }
}
