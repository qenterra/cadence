import AVFoundation
import Foundation
import ImageIO
import QenTerraFoundation

enum ArtworkImageLimits {
    struct Properties {
        let source: CGImageSource
        let width: Int
        let height: Int
        let values: [CFString: Any]
    }

    static let maximumBytes = 32 * 1024 * 1024
    private static let maximumPixels = 48_000_000

    static func properties(of data: Data) -> Properties? {
        guard !data.isEmpty, data.count <= maximumBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let values = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = values[kCGImagePropertyPixelWidth] as? Int,
              let height = values[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maximumPixels / height else { return nil }
        return Properties(source: source, width: width, height: height, values: values)
    }

    static func decode(from data: Data, maximumPixelDimension: Int?) -> CGImage? {
        guard properties(of: data) != nil else { return nil }
        return ImageDataDecoder.image(from: data, maximumPixelDimension: maximumPixelDimension)
    }
}

private enum FLACArtworkReadError: LocalizedError {
    case invalidSignature
    case truncatedBlockHeader
    case truncatedBlock
    case malformedPictureBlock

    var errorDescription: String? {
        switch self {
        case .invalidSignature:
            "The file does not contain a valid FLAC signature."
        case .truncatedBlockHeader:
            "The FLAC metadata block header is truncated."
        case .truncatedBlock:
            "A FLAC metadata block is truncated."
        case .malformedPictureBlock:
            "The FLAC picture block is malformed."
        }
    }
}

extension MetadataReader {
    func embeddedArtwork(
        metadataItems: [AVMetadataItem],
        url: URL
    ) async throws -> EmbeddedArtworkPayload? {
        let data: Data? = if url.pathExtension.lowercased() == "flac" {
            try flacPictureData(url: url)
        } else {
            try await MetadataValueResolver(items: metadataItems).data(
                commonIdentifier: .commonIdentifierArtwork,
                rawKeys: ["APIC", "COVR", "PICTURE"]
            )
        }
        guard let data, !data.isEmpty else {
            return nil
        }
        return artworkPayload(data: data)
    }

    func artworkPayload(
        data: Data
    ) -> EmbeddedArtworkPayload? {
        guard let image = ArtworkImageLimits.properties(of: data) else { return nil }
        let format = artworkFormat(
            typeIdentifier: CGImageSourceGetType(image.source)
        )
        return EmbeddedArtworkPayload(
            metadata: EmbeddedArtworkMetadata(
                contentHash: ContentHasher().sha256(of: data),
                format: format,
                pixelWidth: image.width,
                pixelHeight: image.height
            ),
            data: data
        )
    }

    func artworkFormat(
        typeIdentifier: CFString?
    ) -> String {
        let identifier = typeIdentifier as String? ?? ""
        if identifier.localizedCaseInsensitiveContains("png") {
            return "png"
        }
        if identifier.localizedCaseInsensitiveContains("heic")
            || identifier.localizedCaseInsensitiveContains("heif") {
            return "heic"
        }
        return "jpg"
    }

    func flacPictureData(
        url: URL
    ) throws -> Data? {
        var count = 0
        var error: UInt8 = 0
        let result = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return nil as UnsafeMutablePointer<UInt8>? }
            return cadence_flac_picture(path, &count, &error)
        }
        if let result {
            return Data(
                bytesNoCopy: UnsafeMutableRawPointer(result),
                count: count,
                deallocator: .custom { pointer, count in
                    cadence_free_bytes(pointer.assumingMemoryBound(to: UInt8.self), count)
                }
            )
        }
        switch error {
        case 0: return nil
        case 1: throw FLACArtworkReadError.invalidSignature
        case 2: throw FLACArtworkReadError.truncatedBlockHeader
        case 3: throw FLACArtworkReadError.truncatedBlock
        case 4: throw FLACArtworkReadError.malformedPictureBlock
        default: throw CocoaError(.fileReadUnknown)
        }
    }
}
