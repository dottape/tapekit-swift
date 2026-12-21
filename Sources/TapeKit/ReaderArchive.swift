import Foundation
import CryptoKit
import zlib

public enum ReaderError: Error {
    case invalidArchive, invalidManifest, invalidMedia, invalidProof, localPlayDenied, unsupported
}

extension Data {
    // All reads are relative to bounded, zero-based header buffers.
    func u16(_ i: Int) -> Int { Int(self[i]) | Int(self[i + 1]) << 8 }
    func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
    func big32(_ i: Int) -> Int { Int(UInt32(u32(i)).byteSwapped) }
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// The DotTape ZIP STORE subset. Names are lookup keys only.
/// Each entry is consumed once. The caller must reject any unconsumed entry.
final class TapeArchive {
    private struct Entry {
        let start: Int
        let size: Int
        let crc: Int
    }

    private let file: FileHandle
    private var entries: [String: Entry] = [:]
    var remaining: Set<String> { Set(entries.keys) }

    init(_ url: URL) throws {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw ReaderError.invalidArchive }
        file = try FileHandle(forReadingFrom: url)
        let size = try file.seekToEnd()
        guard (22...256 * 1024 * 1024).contains(size) else { throw ReaderError.invalidArchive }
        let end = Int(size) - 22
        let footer = try read(end, 22)
        let count = footer.u16(10)
        let directory = footer.u32(16)
        guard footer.u32(0) == 0x06054b50, footer.u32(4) == 0, footer.u16(20) == 0,
              (1...256).contains(count), footer.u16(8) == count,
              directory + footer.u32(12) == end else { throw ReaderError.invalidArchive }

        var cursor = directory
        var paths = Set<String>()
        var folders = Set<String>()
        var spans = [Range<Int>]()
        for _ in 0..<count {
            let header = try read(cursor, 46)
            let length = header.u16(28)
            let attributes = header.u32(38)
            let size = header.u32(24)
            let offset = header.u32(42)
            let start = offset + 30 + length
            guard header.u32(0) == 0x02014b50, [0, 0x800].contains(header.u16(8)),
                  header.u16(10) == 0, header.u32(20) == size,
                  header.u32(30) == 0, header.u16(34) == 0,
                  [0, 8].contains(attributes >> 28), attributes & 0x18 == 0,
                  (1...200).contains(length), cursor + 46 + length <= end,
                  start + size <= directory else { throw ReaderError.invalidArchive }
            let name = try read(cursor + 46, length)
            guard let path = String(data: name, encoding: .ascii),
                  path.wholeMatch(of: #/[a-zA-Z0-9._/-]+/#) != nil else { throw ReaderError.invalidArchive }
            var prefix = ""
            for part in path.lowercased().split(separator: "/", omittingEmptySubsequences: false) {
                guard !part.isEmpty, part != ".", part != ".." else { throw ReaderError.invalidArchive }
                if !prefix.isEmpty {
                    folders.insert(prefix)
                    prefix += "/"
                }
                prefix += part
                guard !paths.contains(prefix) else { throw ReaderError.invalidArchive }
            }
            guard !folders.contains(prefix) else { throw ReaderError.invalidArchive }
            paths.insert(prefix)
            let local = try read(offset, 30 + length)
            guard local.u32(0) == 0x04034b50, local[4..<28] == header[6..<30],
                  local.u16(28) == 0, local.suffix(length) == name else { throw ReaderError.invalidArchive }
            spans.append(offset..<(start + size))
            entries[path] = Entry(start: start, size: size, crc: header.u32(16))
            cursor += 46 + length
        }
        guard cursor == end else { throw ReaderError.invalidArchive }
        cursor = 0
        for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard span.lowerBound == cursor else { throw ReaderError.invalidArchive }
            cursor = span.upperBound
        }
        guard cursor == directory else { throw ReaderError.invalidArchive }
    }

    func sha256() throws -> String {
        let size = try file.seekToEnd()
        guard size <= 256 * 1024 * 1024 else { throw ReaderError.invalidArchive }
        var digest = SHA256()
        for start in stride(from: 0, to: Int(size), by: 65536) {
            digest.update(data: try read(start, min(65536, Int(size) - start)))
        }
        return Data(digest.finalize()).hex
    }

    private func read(_ offset: Int, _ count: Int) throws -> Data {
        try file.seek(toOffset: UInt64(offset))
        guard let data = try file.read(upToCount: count), data.count == count else { throw ReaderError.invalidArchive }
        return data
    }

    private func consume(_ path: String, limit: Int, handle: (Data) throws -> Void) throws {
        guard let entry = entries.removeValue(forKey: path), (1...limit).contains(entry.size)
        else { throw ReaderError.invalidArchive }
        var crc: uLong = 0
        let block = 1024 * 1024
        for index in stride(from: 0, to: entry.size, by: block) {
            try Task.checkCancellation()
            let chunk = try read(entry.start + index, min(block, entry.size - index))
            crc = chunk.withUnsafeBytes { crc32(crc, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
            try handle(chunk)
        }
        guard crc == entry.crc else { throw ReaderError.invalidArchive }
    }

    func data(_ path: String, limit: Int = 1024 * 1024) throws -> Data {
        var result = Data()
        try consume(path, limit: limit) { result.append($0) }
        return result
    }

    func audio(_ path: String, digest: String, to destination: URL) throws -> Data {
        try Data().write(to: destination, options: .withoutOverwriting)
        let writer = try FileHandle(forWritingTo: destination)
        var hash = SHA256()
        try consume(path, limit: 256 * 1024 * 1024) { chunk in
            hash.update(data: chunk)
            try writer.write(contentsOf: chunk)
        }
        try writer.close()
        guard Data(hash.finalize()).hex == digest else { throw ReaderError.invalidMedia }
        // Only map a private staged copy. The external document may change mid-import.
        return try Data(contentsOf: destination, options: .alwaysMapped)
    }
}
