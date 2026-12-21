# TapeKit for Swift

[Unstream](https://unstream.app/) developed and maintains this library for [DotTape](https://dottape.dev/). It works independently of the Unstream player.

Read a local [DotTape](https://dottape.dev/) archive, inspect its two sides and extract audio and artwork into a folder your app controls. TapeKit supplies the model and validates the supported archive profiles. Your app handles playback, storage and UI.

## Install

Use Swift 6 with the macOS 14 or iOS 17 SDK or newer. The package uses Foundation, CryptoKit and system zlib. It has no third-party package dependencies.

Add this dependency to your Swift package and the product to the target that imports TapeKit.

```swift
.package(url: "https://github.com/dottape/tapekit-swift.git", from: "0.1.0")
```

```swift
.product(name: "TapeKit", package: "tapekit-swift")
```

## Read a local file

Run extraction away from the UI thread. Supply a local file URL and keep access to the source file for the duration of the call. Create a fresh private directory for each import. Discard it on failure and keep it for as long as you need the returned file references.

```swift
import Foundation
import TapeKit

func load(_ source: URL, under root: URL) throws -> (tape: Tape, folder: URL) {
    let files = FileManager.default
    let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    do {
        let tape = try TapeReader.extract(source, into: folder)
        return (tape, folder)
    } catch {
        try? files.removeItem(at: folder)
        throw error
    }
}

func inspect(_ source: URL) throws {
    let (tape, folder) = try load(source, under: FileManager.default.temporaryDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    print(tape.title, tape.publisher, tape.capacityMS)
    for segment in tape.sides[0] {
        print(segment.title, segment.durationMS)
        if let file = segment.file { print(folder.appendingPathComponent(file)) }
    }
    if let cover = tape.artwork?.cover { print(cover.alt, cover.url(in: folder)) }
}
```

## API

- `TapeReader.extract(_:into:)` reads a ZIP STORE archive synchronously. It can throw `ReaderError`, cancellation or file I/O errors. Partial results may remain if it throws.
- `Tape.id` identifies the edition. `Tape.sides[0]` and `Tape.sides[1]` contain the ordered segments for A and B. `capacityMS` is the capacity of **one** side. A missing `Segment.file` means intentional silence. The programme may end before the side does.
- `Tape.segment(at:)` looks up a segment by side and milliseconds. `Position.flipped(on:)` maps the same physical position to the opposite side.
- `Tape.artwork` can include a cover, spine, back, cassette faces, spindle coordinates and booklet pages. Resolve an image with `TapeImage.url(in:)` using the directory from that import.
- Treat decoded model values from other sources as untrusted. Decoding a saved `Tape` with `Codable` skips archive validation.

## Compatibility and limits

- [v0.1](https://dottape.dev/spec/v0.1/) self-contained and illustrated profiles with canonical PCM16 WAV headers, mono or stereo, 8–48 kHz.
- [v0.2 working draft](https://dottape.dev/spec/v0.2/) portable-alpha1 and portable-alpha2 with FLAC or Opus at 48 kHz. The reader checks the edition and representation proofs, verifies supplied authorship proofs and requires local playback permission from every declared contribution. Authorship proofs can be incomplete.
- Supported side capacities are 15, 30 and 45 minutes. The archive limit is 256 MiB with at most 256 entries. The reader accepts PNG artwork up to 8 MiB per image and 32 MiB in total, with at most 4096 pixels per axis and 8 million pixels per image.
- These are implementation limits. Check codec availability and decoding in your playback environment. Successful import does not establish ownership, grant redistribution rights or authorize public performance.

## Test

Run `swift test` from the package root. The tests generate a tiny archive in a temporary directory, exercise the public reader and check rejection of invalid input. They require no downloads or media files.

## License

Apache-2.0. See [LICENSE](LICENSE).
