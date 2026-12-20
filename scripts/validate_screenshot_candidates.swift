import Foundation
import ImageIO
import UniformTypeIdentifiers
import zlib

private struct Manifest: Decodable {
    let files: [String]
    let expectedSizes: [String: [Int]]?
}

private struct InvalidCapture: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// ImageIO intentionally tolerates truncated streams. Check the PNG chunk
// framing and checksums as well before treating a decoded candidate as complete.
private func hasCompleteChunks(at url: URL) throws -> Bool {
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
        let bytes = raw.bindMemory(to: UInt8.self)
        guard let start = bytes.baseAddress,
              bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        else { return false }

        func word(_ index: Int) -> UInt32 {
            (0 ..< 4).reduce(UInt32.zero) { ($0 << 8) | UInt32(bytes[index + $1]) }
        }

        var offset = 8
        var sawImageData = false
        while offset <= bytes.count - 12 {
            let count = Int(word(offset))
            guard count <= 0x7FFF_FFFF, count <= bytes.count - offset - 12 else { return false }
            let kind = word(offset + 4)
            let end = offset + 8 + count
            let checksum = crc32(0, start.advanced(by: offset + 4), uInt(count + 4))
            guard UInt32(truncatingIfNeeded: checksum) == word(end) else { return false }
            if offset == 8, kind != 0x4948_4452 || count != 13 { return false } // IHDR
            if kind == 0x4944_4154 { sawImageData = true } // IDAT
            if kind == 0x4945_4E44 { return sawImageData && count == 0 && end + 4 == bytes.count } // IEND
            offset = end + 4
        }
        return false
    }
}

private func pngSize(at url: URL, decode: Bool) throws -> [Int] {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          CGImageSourceGetType(source) == UTType.png.identifier as CFString,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
          let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
    else { throw InvalidCapture("Not a readable PNG: \(url.lastPathComponent)") }
    if decode {
        guard try hasCompleteChunks(at: url)
        else { throw InvalidCapture("Incomplete or corrupt PNG: \(url.lastPathComponent)") }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard CGImageSourceCreateImageAtIndex(source, 0, options) != nil,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { throw InvalidCapture("Incomplete PNG: \(url.lastPathComponent)") }
    }
    return [width, height]
}

private func validate(candidates: URL, references: URL, manifestURL: URL) throws {
    let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
    let filenames = Set(manifest.files)
    let overrides = manifest.expectedSizes ?? [:]
    guard !filenames.isEmpty, filenames.count == manifest.files.count,
          Set(overrides.keys).isSubset(of: filenames)
    else { throw InvalidCapture("Invalid screenshot manifest.") }

    for name in manifest.files {
        try autoreleasepool {
            guard name == (name as NSString).lastPathComponent, name.hasSuffix(".png")
            else { throw InvalidCapture("Invalid screenshot filename: \(name)") }
            let actual = try pngSize(at: candidates.appendingPathComponent(name), decode: true)
            let expected: [Int] = if let declared = overrides[name] {
                declared
            } else {
                try pngSize(at: references.appendingPathComponent(name), decode: false)
            }
            guard actual == expected else {
                throw InvalidCapture("\(name): expected \(expected), got \(actual)")
            }
        }
    }
}

do {
    guard CommandLine.arguments.count == 4 else {
        throw InvalidCapture("Usage: validate_screenshot_candidates.swift <candidates> <references> <manifest>")
    }
    let urls = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
    try validate(candidates: urls[0], references: urls[1], manifestURL: urls[2])
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
