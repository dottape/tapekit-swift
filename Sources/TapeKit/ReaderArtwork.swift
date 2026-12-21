import Foundation
import CryptoKit
import zlib

extension TapeReader {
    static func pilotArtwork(_ editorial: TapeRecord, _ archive: TapeArchive, _ directory: URL) throws -> TapeArtwork? {
        var images = [String: TapeImage]()
        var total = 0
        for image in try editorial.list("design", 0...5) {
            try image.fields("role digest alt")
            let role = try image.text("role")
            guard ["cover", "spine", "label-A", "label-B", "booklet"].contains(role), images[role] == nil
            else { throw ReaderError.invalidManifest }
            images[role] = try imageFile(archive, "art/\(role).png", image.text("digest"), &total,
                                         directory, images.count, image.text("alt"))
        }
        guard let cover = images["cover"] else { return nil }
        var faces = [TapeFace]()
        if let a = images["label-A"], let b = images["label-B"] {
            faces = [a, b].map { TapeFace(image: $0, full: false, spindles: nil) }
        }
        let pages = try images["booklet"].map {
            [TapePage(title: try editorial.text("title"), text: $0.alt, image: $0, track: nil)]
        } ?? []
        return TapeArtwork(cover: cover, spine: images["spine"], back: nil, faces: faces, pages: pages)
    }

    static func artwork(_ design: TapeRecord, _ archive: TapeArchive, _ directory: URL,
                        _ sides: [[Segment]]) throws -> TapeArtwork {
        let records = try design.object("images")
        guard (1...32).contains(records.count),
              Set(design.keys).isSubset(of: ["images", "cover", "back", "spine", "labels", "faceTypes", "spindles", "pages"])
        else { throw ReaderError.invalidManifest }
        var total = 0
        var images = [String: TapeImage]()
        for (id, value) in records.sorted(by: { $0.key < $1.key }) {
            guard id.wholeMatch(of: #/[a-zA-Z0-9_-]{1,64}/#) != nil, let image = value as? TapeRecord
            else { throw ReaderError.invalidManifest }
            try image.fields("path mediaType sha256 byteLength alt")
            let path = try image.text("path")
            guard try image.text("mediaType") == "image/png", path.wholeMatch(of: #/artwork/[A-Za-z0-9._-]+\.png/#) != nil
            else { throw ReaderError.invalidManifest }
            images[id] = try imageFile(archive, path, image.text("sha256"), &total, directory,
                                       images.count, image.text("alt"), size: image.number("byteLength"))
        }
        var used = Set<String>()
        func reference(_ record: TapeRecord, _ field: String) throws -> TapeImage {
            let id = try record.text(field)
            guard let image = images[id] else { throw ReaderError.invalidManifest }
            used.insert(id)
            return image
        }
        let cover = try reference(design, "cover")
        let back = try design["back"] == nil ? nil : reference(design, "back")
        let spine = try design["spine"] == nil ? nil : reference(design, "spine")
        let types = try design["faceTypes"] == nil ? nil : design.object("faceTypes")
        try types?.fields("A B")
        let holes = try design["spindles"] == nil ? [:] : design.object("spindles")
        guard (types == nil || design["labels"] != nil),
              design["spindles"] == nil || (!holes.isEmpty && types != nil && Set(holes.keys).isSubset(of: ["A", "B"]))
        else { throw ReaderError.invalidManifest }
        var faces = [TapeFace]()
        if design["labels"] != nil {
            let labels = try design.object("labels")
            try labels.fields("A B")
            for side in ["A", "B"] {
                let image = try reference(labels, side)
                let type = try types?.text(side) ?? "label"
                guard type == "label" || type == "full" else { throw ReaderError.invalidManifest }
                var spindles: TapeSpindles?
                if holes[side] != nil {
                    let spec = try holes.object(side)
                    try spec.fields("leftX rightX y radius")
                    let left = try spec.number("leftX"), right = try spec.number("rightX")
                    let y = try spec.number("y"), radius = try spec.number("radius")
                    guard type == "full", left >= radius, right <= image.width - radius, y >= radius,
                          y <= image.height - radius, right - left > 2 * radius else { throw ReaderError.invalidManifest }
                    spindles = TapeSpindles(leftX: left, rightX: right, y: y, radius: radius)
                }
                faces.append(TapeFace(image: image, full: type == "full", spindles: spindles))
            }
        }
        let entries = try design["pages"] == nil ? [] : design.list("pages", 1...32)
        let pages = try entries.map { page -> TapePage in
            guard try ["notes", "lyrics", "credits", "thanks", "artwork"].contains(page.text("kind")),
                  Set(page.keys).isSubset(of: ["kind", "title", "text", "image", "track"]),
                  let text = page["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw ReaderError.invalidManifest }
            let image = try page["image"] == nil ? nil : reference(page, "image")
            var link: TapePage.PositionReference?
            if page["track"] != nil {
                let track = try page.object("track")
                try track.fields("side index")
                guard let side = try ["A", "B"].firstIndex(of: track.text("side")),
                      let n = track["index"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      sides[side].indices.contains(n.intValue), sides[side][n.intValue].file != nil
                else { throw ReaderError.invalidManifest }
                link = .init(side: side, index: n.intValue)
            }
            return try TapePage(title: page.text("title"), text: text, image: image, track: link)
        }
        guard used.count == images.count else { throw ReaderError.invalidManifest }
        return TapeArtwork(cover: cover, spine: spine, back: back, faces: faces, pages: pages)
    }

    private static func imageFile(_ archive: TapeArchive, _ path: String, _ hash: String, _ total: inout Int,
                                  _ directory: URL, _ index: Int, _ alt: String, size: Int? = nil) throws -> TapeImage {
        let data = try archive.data(path, limit: 8 * 1024 * 1024)
        total += data.count
        guard size == nil || size == data.count, total <= 32 * 1024 * 1024,
              Data(SHA256.hash(data: data)).hex == hash else { throw ReaderError.invalidMedia }
        let (width, height) = try pngSize(data)
        let image = TapeImage(index: index, alt: alt, width: width, height: height)
        try data.write(to: image.url(in: directory), options: .withoutOverwriting)
        return image
    }

    // Bound decoded dimensions before handing bytes to the image decoder.
    static func pngSize(_ data: Data) throws -> (Int, Int) {
        guard data.count >= 33, data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { throw ReaderError.invalidMedia }
        let width = data.big32(16), height = data.big32(20)
        guard (1...4096).contains(width), (1...4096).contains(height), width * height <= 8_000_000,
              data[24] == 8, [2, 6].contains(data[25]), data[26...28].allSatisfy({ $0 == 0 })
        else { throw ReaderError.invalidMedia }
        var offset = 8, payload = 0
        var seenPalette = false, seenData = false, pastData = false
        while offset + 12 <= data.count {
            let length = data.big32(offset)
            let end = offset + length + 8
            guard end + 4 <= data.count else { throw ReaderError.invalidMedia }
            let crc = data.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress! + offset + 4, uInt(length + 4)) }
            let type = String(decoding: data[offset + 4 ..< offset + 8], as: UTF8.self)
            guard crc == data.big32(end), type.wholeMatch(of: #/[A-Za-z]{2}[A-Z][A-Za-z]/#) != nil
            else { throw ReaderError.invalidMedia }
            if offset == 8 {
                guard type == "IHDR", length == 13 else { throw ReaderError.invalidMedia }
            } else if type == "IDAT" {
                guard !pastData else { throw ReaderError.invalidMedia }
                seenData = true
                payload += length
            } else if type == "IEND" {
                guard length == 0, payload > 0, end + 4 == data.count else { throw ReaderError.invalidMedia }
                return (width, height)
            } else if type == "PLTE" {
                guard !seenPalette, !seenData, (1...768).contains(length), length % 3 == 0 else { throw ReaderError.invalidMedia }
                seenPalette = true
            } else {
                guard type.first?.isLowercase == true, !["acTL", "fcTL", "fdAT"].contains(type) else { throw ReaderError.invalidMedia }
                pastData = seenData
            }
            offset = end + 4
        }
        throw ReaderError.invalidMedia
    }
}
