import Foundation
import CryptoKit

typealias TapeRecord = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func fields(_ names: String) throws {
        guard Set(keys) == Set(names.split(separator: " ").map(String.init)) else { throw ReaderError.invalidManifest }
    }

    func object(_ key: String) throws -> TapeRecord {
        guard let value = self[key] as? TapeRecord else { throw ReaderError.invalidManifest }
        return value
    }

    func list(_ key: String, _ bounds: ClosedRange<Int> = 1...4096) throws -> [TapeRecord] {
        guard let array = self[key] as? [TapeRecord], bounds.contains(array.count) else { throw ReaderError.invalidManifest }
        return array
    }

    func text(_ key: String) throws -> String {
        guard let value = self[key] as? String, value.unicodeScalars.count <= 512,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ReaderError.invalidManifest }
        return value
    }

    func identifier(_ key: String) throws -> String {
        let value = try text(key)
        guard value.wholeMatch(of: #/[a-z][a-z0-9-]{0,47}/#) != nil else { throw ReaderError.invalidManifest }
        return value
    }

    func number(_ key: String) throws -> Int {
        guard let value = self[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.intValue > 0 else { throw ReaderError.invalidManifest }
        return value.intValue
    }

    func digest() throws -> Data { Data(SHA256.hash(data: try canonicalJSON(self))) }
}

// Sort keys by UTF-16 code units, including integer-like asset IDs.
func canonicalJSON(_ value: Any) throws -> Data {
    func encode(_ value: Any) throws -> String {
        if let object = value as? TapeRecord {
            let keys = object.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
            return try "{" + keys.map { try encode($0) + ":" + encode(object[$0]!) }.joined(separator: ",") + "}"
        }
        if let list = value as? [Any] {
            return try "[" + list.map(encode).joined(separator: ",") + "]"
        }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
    return try Data(encode(value).utf8)
}

func tapeJSON(_ data: Data) throws -> TapeRecord {
    guard data.first != 0xef, String(data: data, encoding: .utf8) != nil, !data.contains(0),
          let object = try JSONSerialization.jsonObject(with: data) as? TapeRecord
    else { throw ReaderError.invalidManifest }

    // Foundation accepts duplicate keys, rounded numbers and deeply nested records.
    // Validate tokens against the raw bytes before using the decoded dictionary.
    var stack = [Set<String>]()
    var i = 0
    while i < data.count {
        let start = i
        let byte = data[i]
        i += 1
        switch byte {
        case 123, 91:
            guard stack.count < 16 else { throw ReaderError.invalidManifest }
            stack.append([])
        case 125, 93:
            guard stack.popLast() != nil else { throw ReaderError.invalidManifest }
        case 34:
            while i < data.count && data[i] != 34 { i += data[i] == 92 ? 2 : 1 }
            guard i < data.count else { throw ReaderError.invalidManifest }
            i += 1
            let end = i
            while i < data.count && [9, 10, 13, 32].contains(data[i]) { i += 1 }
            if i < data.count && data[i] == 58 {
                let key = try JSONDecoder().decode(String.self, from: data[start..<end])
                guard !stack.isEmpty, stack[stack.count - 1].insert(key).inserted else { throw ReaderError.invalidManifest }
            }
        case 45, 48...57:
            while i < data.count && (48...57).contains(data[i]) { i += 1 }
            guard let integer = Int(String(decoding: data[start..<i], as: UTF8.self)),
                  integer.magnitude <= 9_007_199_254_740_991,
                  i == data.count || ![46, 69, 101].contains(data[i]) else { throw ReaderError.invalidManifest }
        default: break
        }
    }
    return object
}

func verifyProof(key: String, signature: String, purpose: String, digest: Data, legacy: Bool = false) throws {
    func decode(_ text: String, size: Int) throws -> Data {
        var encoded = text
        if legacy {
            guard text.wholeMatch(of: #/[a-zA-Z0-9_-]+/#) != nil else { throw ReaderError.invalidProof }
            encoded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        }
        guard let data = Data(base64Encoded: encoded), data.count == size, data.base64EncodedString() == encoded
        else { throw ReaderError.invalidProof }
        return data
    }
    let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: decode(key, size: 32))
    let prefix = Data("DotTape/\(purpose)/v\(legacy ? "0.1" : "0.2")\n".utf8)
    guard try publicKey.isValidSignature(decode(signature, size: 64), for: prefix + digest)
    else { throw ReaderError.invalidProof }
}
