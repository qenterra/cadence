import Foundation

struct ManagedAudioMetadataEdit: Equatable, Sendable {
    let title: String
    let artist: String
    let album: String
    let year: Int?

    var normalized: Self {
        Self(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            artist: artist.trimmingCharacters(in: .whitespacesAndNewlines),
            album: album.trimmingCharacters(in: .whitespacesAndNewlines),
            year: year
        )
    }
}

enum ManagedAudioMetadataEditError: Error, LocalizedError, Sendable {
    case invalidField(String)
    case malformedContainer(String)
    case unsupportedContainer(String)
    case verificationFailed(String)

    var errorDescription: String? {
        switch self {
        case let .invalidField(field):
            "The \(field) field cannot be empty."
        case let .malformedContainer(format):
            "The \(format) metadata container is malformed. The original file was not changed."
        case let .unsupportedContainer(format):
            "Cadence cannot safely edit tags in this \(format) file."
        case let .verificationFailed(filename):
            "Cadence could not verify the new tags in \(filename). The original file was not changed."
        }
    }
}

struct ManagedAudioMetadataEditor {
    private let fileManager: FileManager

    init(
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
    }

    func write(
        _ requestedEdit: ManagedAudioMetadataEdit,
        to url: URL
    ) async throws {
        let edit = requestedEdit.normalized
        guard !edit.title.isEmpty else {
            throw ManagedAudioMetadataEditError.invalidField("title")
        }
        guard !edit.artist.isEmpty else {
            throw ManagedAudioMetadataEditError.invalidField("artist")
        }
        guard !edit.album.isEmpty else {
            throw ManagedAudioMetadataEditError.invalidField("album")
        }
        if let year = edit.year, !(0 ... 9999).contains(year) {
            throw ManagedAudioMetadataEditError.invalidField("year")
        }

        let temporaryBasename = url.deletingPathExtension().lastPathComponent
        let temporaryFilename = ".\(temporaryBasename).cadence-tags-\(UUID().uuidString).\(url.pathExtension)"
        let temporaryURL = url.deletingLastPathComponent().appending(
            path: temporaryFilename,
            directoryHint: .notDirectory
        )
        defer { try? fileManager.removeItem(at: temporaryURL) }

        let fields = [edit.title, edit.artist, edit.album]
        if url.pathExtension.lowercased() == "flac",
           fields.allSatisfy({ !$0.utf8.contains(0) }) {
            try writeFLAC(edit, from: url, to: temporaryURL)
        } else {
            let original = try Data(contentsOf: url, options: .mappedIfSafe)
            let rewritten = try AudioMetadataContainerEditor.rewrite(
                original,
                fileExtension: url.pathExtension,
                edit: edit
            )
            try rewritten.write(to: temporaryURL, options: .atomic)
            let onDisk = try Data(contentsOf: temporaryURL, options: .mappedIfSafe)
            let verified = try AudioMetadataContainerEditor.rewrite(
                onDisk,
                fileExtension: url.pathExtension,
                edit: edit
            )
            guard onDisk == rewritten, verified == rewritten else {
                throw ManagedAudioMetadataEditError.verificationFailed(
                    url.lastPathComponent
                )
            }
        }

        _ = try fileManager.replaceItemAt(
            url,
            withItemAt: temporaryURL,
            backupItemName: nil,
            options: []
        )
    }

    private func writeFLAC(
        _ edit: ManagedAudioMetadataEdit,
        from source: URL,
        to destination: URL
    ) throws {
        let result = source.withUnsafeFileSystemRepresentation { sourcePath -> UInt8 in
            destination.withUnsafeFileSystemRepresentation { destinationPath in
                guard let sourcePath, let destinationPath else { return 2 }
                return cadence_rewrite_flac(
                    sourcePath,
                    destinationPath,
                    edit.title,
                    edit.artist,
                    edit.album,
                    Int32(edit.year ?? -1)
                )
            }
        }
        switch result {
        case 0: return
        case 1: throw ManagedAudioMetadataEditError.malformedContainer("FLAC")
        case 3: throw ManagedAudioMetadataEditError.verificationFailed(source.lastPathComponent)
        default: throw CocoaError(.fileWriteUnknown)
        }
    }
}

enum AudioMetadataContainerEditor {
    static func rewrite(
        _ data: Data,
        fileExtension: String,
        edit: ManagedAudioMetadataEdit
    ) throws -> Data {
        switch fileExtension.lowercased() {
        case "aac", "mp3":
            try ID3Editor.rewrite(data, edit: edit)
        case "flac":
            try FLACCommentEditor.rewrite(data, edit: edit)
        case "wav", "wave":
            try RIFFInfoEditor.rewrite(data, edit: edit)
        case "aif", "aiff", "aifc":
            try AIFFMetadataEditor.rewrite(data, edit: edit)
        case "m4a", "mp4":
            try MP4MetadataEditor.rewrite(data, edit: edit)
        default:
            throw ManagedAudioMetadataEditError.unsupportedContainer(
                fileExtension.uppercased()
            )
        }
    }
}

private enum FLACCommentEditor {
    private struct Block {
        let type: UInt8
        let payload: Data
    }

    static func rewrite(
        _ data: Data,
        edit: ManagedAudioMetadataEdit
    ) throws -> Data {
        guard data.count >= 4, data.prefix(4) == Data("fLaC".utf8) else {
            throw ManagedAudioMetadataEditError.malformedContainer("FLAC")
        }
        var blocks: [Block] = []
        var offset = 4
        var foundLast = false
        while !foundLast {
            guard offset + 4 <= data.count else {
                throw ManagedAudioMetadataEditError.malformedContainer("FLAC")
            }
            let header = data[offset]
            foundLast = header & 0x80 != 0
            let length = Int(data[offset + 1]) << 16
                | Int(data[offset + 2]) << 8
                | Int(data[offset + 3])
            let end = offset + 4 + length
            guard end <= data.count else {
                throw ManagedAudioMetadataEditError.malformedContainer("FLAC")
            }
            blocks.append(
                Block(type: header & 0x7F, payload: data.subdata(in: offset + 4 ..< end))
            )
            offset = end
        }

        let commentIndex = blocks.firstIndex { $0.type == 4 }
        let existing = try commentIndex.map { try comments(from: blocks[$0].payload) }
        let replacement = Block(
            type: 4,
            payload: makeComments(existing: existing, edit: edit)
        )
        if let commentIndex {
            blocks[commentIndex] = replacement
        } else {
            blocks.insert(replacement, at: min(1, blocks.count))
        }

        var result = Data("fLaC".utf8)
        for (index, block) in blocks.enumerated() {
            guard block.payload.count <= 0x00FF_FFFF else {
                throw ManagedAudioMetadataEditError.malformedContainer("FLAC")
            }
            result.append(block.type | (index == blocks.count - 1 ? 0x80 : 0))
            result.appendUInt24BE(block.payload.count)
            result.append(block.payload)
        }
        result.append(data.suffix(from: offset))
        return result
    }

    private struct Comments {
        let vendor: Data
        let values: [String]
    }

    private static func comments(from data: Data) throws -> Comments {
        var cursor = 0
        let vendorLength = try data.uint32LE(at: cursor).boundedInt
        cursor += 4
        guard cursor + vendorLength <= data.count else {
            throw ManagedAudioMetadataEditError.malformedContainer("FLAC")
        }
        let vendor = data.subdata(in: cursor ..< cursor + vendorLength)
        cursor += vendorLength
        let count = try data.uint32LE(at: cursor).boundedInt
        cursor += 4
        var values: [String] = []
        for _ in 0 ..< count {
            let length = try data.uint32LE(at: cursor).boundedInt
            cursor += 4
            guard cursor + length <= data.count,
                  let value = String(
                      data: data.subdata(in: cursor ..< cursor + length),
                      encoding: .utf8
                  )
            else {
                throw ManagedAudioMetadataEditError.malformedContainer("FLAC")
            }
            values.append(value)
            cursor += length
        }
        return Comments(vendor: vendor, values: values)
    }

    private static func makeComments(
        existing: Comments?,
        edit: ManagedAudioMetadataEdit
    ) -> Data {
        let targets = Set(["TITLE", "ARTIST", "ALBUM", "DATE", "YEAR"])
        var values = existing?.values.filter { value in
            guard let separator = value.firstIndex(of: "=") else { return true }
            return !targets.contains(value[..<separator].uppercased())
        } ?? []
        values.append("TITLE=\(edit.title)")
        values.append("ARTIST=\(edit.artist)")
        values.append("ALBUM=\(edit.album)")
        if let year = edit.year {
            values.append("DATE=\(year)")
        }
        let vendor = existing?.vendor ?? Data("Cadence".utf8)
        var result = Data()
        result.appendUInt32LE(UInt32(vendor.count))
        result.append(vendor)
        result.appendUInt32LE(UInt32(values.count))
        for value in values {
            let bytes = Data(value.utf8)
            result.appendUInt32LE(UInt32(bytes.count))
            result.append(bytes)
        }
        return result
    }
}
