import AVFoundation
import Foundation
import ImageIO
import QenTerraFoundation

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
        guard
            let source = CGImageSourceCreateWithData(
                data as CFData,
                nil
            ),
            let properties = CGImageSourceCopyPropertiesAtIndex(
                source,
                0,
                nil
            ) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0,
            height > 0
        else {
            return nil
        }
        let format = artworkFormat(
            typeIdentifier: CGImageSourceGetType(source)
        )
        return EmbeddedArtworkPayload(
            metadata: EmbeddedArtworkMetadata(
                contentHash: ContentHasher().sha256(of: data),
                format: format,
                pixelWidth: width,
                pixelHeight: height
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
