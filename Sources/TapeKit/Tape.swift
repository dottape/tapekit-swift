import Foundation

public struct Segment: Codable, Equatable, Sendable {
    public let title: String
    /// Generated basename inside this edition's directory. A missing file denotes silence.
    public let file: String?
    public let durationMS: Int

    public init(title: String, file: String?, durationMS: Int) {
        self.title = title
        self.file = file
        self.durationMS = durationMS
    }
}

public struct Tape: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let publisher: String
    public let capacityMS: Int
    public let sides: [[Segment]]
    public let artwork: TapeArtwork?

    public init(id: String, title: String, publisher: String, capacityMS: Int, sides: [[Segment]], artwork: TapeArtwork? = nil) {
        self.id = id
        self.title = title
        self.publisher = publisher
        self.capacityMS = capacityMS
        self.sides = sides
        self.artwork = artwork
    }

    public func segment(at position: Position) -> Segment? {
        guard sides.indices.contains(position.side), position.milliseconds >= 0 else { return nil }
        var offset = position.milliseconds
        for segment in sides[position.side] {
            if offset < segment.durationMS { return segment }
            offset -= segment.durationMS
        }
        return nil
    }
}

public struct Position: Codable, Equatable, Sendable {
    public let side: Int
    public let milliseconds: Int

    public init(side: Int = 0, milliseconds: Int = 0) {
        self.side = side
        self.milliseconds = milliseconds
    }

    public func clamped(to tape: Tape) -> Self {
        Self(side: side == 1 ? 1 : 0, milliseconds: min(max(0, milliseconds), tape.capacityMS))
    }

    public func flipped(on tape: Tape) -> Self {
        let start = clamped(to: tape)
        return Self(side: 1 - start.side, milliseconds: tape.capacityMS - start.milliseconds)
    }
}

public struct TapeImage: Codable, Equatable, Sendable {
    let index: Int
    public let alt: String
    public let width: Int
    public let height: Int

    public func url(in directory: URL) -> URL {
        directory.appendingPathComponent("art-\(index).png")
    }
}

public struct TapeSpindles: Codable, Equatable, Sendable {
    public let leftX, rightX, y, radius: Int
}

public struct TapeFace: Codable, Equatable, Sendable {
    public let image: TapeImage
    public let full: Bool
    public let spindles: TapeSpindles?
}

public struct TapePage: Codable, Equatable, Sendable {
    public let title, text: String
    public let image: TapeImage?
    public let track: PositionReference?

    public struct PositionReference: Codable, Equatable, Sendable {
        public let side, index: Int
    }
}

public struct TapeArtwork: Codable, Equatable, Sendable {
    public let cover: TapeImage
    public let spine, back: TapeImage?
    let faces: [TapeFace]
    public let pages: [TapePage]

    public func face(_ side: Int) -> TapeFace? {
        faces.indices.contains(side) ? faces[side] : nil
    }
}
