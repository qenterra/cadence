import Foundation

enum ID3Editor {
    static func rewrite(
        _ data: Data,
        edit: ManagedAudioMetadataEdit
    ) throws -> Data {
        var version = 4
        var audioOffset = 0
        var preservedFrames: [Data] = []

        if data.count >= 10, data.prefix(3) == Data("ID3".utf8) {
            version = Int(data[3])
            guard [2, 3, 4].contains(version), data[5] & 0x80 == 0 else {
                throw ManagedAudioMetadataEditError.unsupportedContainer("ID3")
            }
            let tagSize = try synchsafe(data, at: 6)
            audioOffset = 10 + tagSize + (data[5] & 0x10 == 0 ? 0 : 10)
            guard audioOffset <= data.count else {
                throw ManagedAudioMetadataEditError.malformedContainer("ID3")
            }
            preservedFrames = try frames(
                in: data.subdata(in: 10 ..< 10 + tagSize),
                version: version
            ).filter { frame in
                !targetFrameIDs(version: version).contains(frame.id)
            }.map(\.raw)
        }

        let yearFrameID = switch version {
        case 2: "TYE"
        case 3: "TYER"
        default: "TDRC"
        }
        let values: [(String, String)] = [
            (version == 2 ? "TT2" : "TIT2", edit.title),
            (version == 2 ? "TP1" : "TPE1", edit.artist),
            (version == 2 ? "TAL" : "TALB", edit.album),
            (yearFrameID, edit.year.map(String.init) ?? ""),
        ]
        let payload = preservedFrames.reduce(into: Data()) { $0.append($1) }
            + values.filter { !$0.1.isEmpty }.reduce(into: Data()) {
                $0.append(textFrame(id: $1.0, value: $1.1, version: version))
            }
        var header = Data("ID3".utf8)
        header.append(UInt8(version))
        header.append(0)
        header.append(0)
        header.append(contentsOf: synchsafeBytes(payload.count))
        return header + payload + data.suffix(from: audioOffset)
    }

    private struct Frame {
        let id: String
        let raw: Data
    }

    private static func frames(in data: Data, version: Int) throws -> [Frame] {
        var result: [Frame] = []
        var offset = 0
        let headerSize = version == 2 ? 6 : 10
        while offset + headerSize <= data.count {
            let idLength = version == 2 ? 3 : 4
            let idData = data.subdata(in: offset ..< offset + idLength)
            if idData.allSatisfy({ $0 == 0 }) {
                break
            }
            guard let id = String(data: idData, encoding: .isoLatin1),
                  id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
            else {
                throw ManagedAudioMetadataEditError.malformedContainer("ID3")
            }
            let size: Int = if version == 2 {
                Int(data[offset + 3]) << 16
                    | Int(data[offset + 4]) << 8
                    | Int(data[offset + 5])
            } else if version == 4 {
                try synchsafe(data, at: offset + 4)
            } else {
                try data.uint32BE(at: offset + 4).boundedInt
            }
            let end = offset + headerSize + size
            guard size >= 0, end <= data.count else {
                throw ManagedAudioMetadataEditError.malformedContainer("ID3")
            }
            result.append(Frame(id: id, raw: data.subdata(in: offset ..< end)))
            offset = end
        }
        return result
    }

    private static func textFrame(
        id: String,
        value: String,
        version: Int
    ) -> Data {
        let encoded: Data
        let encodingByte: UInt8
        if version == 4 {
            encoded = Data(value.utf8)
            encodingByte = 3
        } else {
            encoded = value.data(using: .utf16) ?? Data(value.utf8)
            encodingByte = 1
        }
        let payload = Data([encodingByte]) + encoded
        var frame = Data(id.utf8)
        if version == 2 {
            frame.append(UInt8((payload.count >> 16) & 0xFF))
            frame.append(UInt8((payload.count >> 8) & 0xFF))
            frame.append(UInt8(payload.count & 0xFF))
        } else if version == 4 {
            frame.append(contentsOf: synchsafeBytes(payload.count))
            frame.append(contentsOf: [0, 0])
        } else {
            frame.appendUInt32BE(UInt32(payload.count))
            frame.append(contentsOf: [0, 0])
        }
        frame.append(payload)
        return frame
    }

    private static func targetFrameIDs(version: Int) -> Set<String> {
        version == 2
            ? ["TT2", "TP1", "TAL", "TYE"]
            : ["TIT2", "TPE1", "TALB", "TDRC", "TYER"]
    }

    private static func synchsafe(_ data: Data, at offset: Int) throws -> Int {
        guard offset + 4 <= data.count else {
            throw ManagedAudioMetadataEditError.malformedContainer("ID3")
        }
        let bytes = data[offset ..< offset + 4]
        guard bytes.allSatisfy({ $0 & 0x80 == 0 }) else {
            throw ManagedAudioMetadataEditError.malformedContainer("ID3")
        }
        return bytes.reduce(0) { ($0 << 7) | Int($1) }
    }

    private static func synchsafeBytes(_ value: Int) -> [UInt8] {
        [21, 14, 7, 0].map { UInt8((value >> $0) & 0x7F) }
    }
}
