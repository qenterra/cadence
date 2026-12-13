import Darwin
import Foundation

enum BoundedFileReader {
    enum ReadError: Error, LocalizedError {
        case invalidFile
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .invalidFile: String(localized: "Choose a regular file.")
            case .tooLarge: String(localized: "This file is too large to import.")
            }
        }
    }

    static func read(_ url: URL, maximumBytes: Int) throws -> Data {
        guard url.isFileURL else { throw ReadError.invalidFile }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_CLOEXEC | O_NONBLOCK) } ?? -1
        }
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }

        var properties = stat()
        guard fstat(descriptor, &properties) == 0, properties.st_mode & S_IFMT == S_IFREG else {
            throw ReadError.invalidFile
        }
        guard properties.st_size <= maximumBytes else { throw ReadError.tooLarge }

        var data = Data()
        while let chunk = try handle.read(upToCount: min(64 * 1024, maximumBytes - data.count + 1)), !chunk.isEmpty {
            guard chunk.count <= maximumBytes - data.count else { throw ReadError.tooLarge }
            data.append(chunk)
        }
        return data
    }
}
