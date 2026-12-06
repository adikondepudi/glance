import Foundation

enum SyncFrameError: Error, Equatable {
    case emptyFrame
    case frameTooLarge(Int)
}

/// Frames on the wire: a 4-byte big-endian length, then that many bytes of
/// UTF-8 JSON (one `SyncEnvelope`).
enum SyncFrameCodec {
    /// Real messages are a few hundred bytes; anything near this is hostile or
    /// broken, and the connection is dropped.
    static let maxFrameLength = 64 * 1024

    static func encode(_ envelope: SyncEnvelope) throws -> Data {
        try frame(makeEncoder().encode(envelope))
    }

    static func decodeEnvelope(_ body: Data) throws -> SyncEnvelope {
        try JSONDecoder().decode(SyncEnvelope.self, from: body)
    }

    static func frame(_ body: Data) throws -> Data {
        guard !body.isEmpty else { throw SyncFrameError.emptyFrame }
        guard body.count <= maxFrameLength else { throw SyncFrameError.frameTooLarge(body.count) }
        var length = UInt32(body.count).bigEndian
        var framed = Data(bytes: &length, count: 4)
        framed.append(body)
        return framed
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

/// Reassembles frames from a byte stream that may arrive in arbitrary pieces:
/// half a length prefix, several frames at once, a frame split across reads.
struct SyncFrameDecoder {
    private var buffer = Data()

    /// Appends newly received bytes and returns every frame body completed by
    /// them. Throws as soon as a length prefix is invalid, without waiting for
    /// (or buffering) the body; the stream is unusable after that.
    mutating func append(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var frames: [Data] = []
        while buffer.count >= 4 {
            let length = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard length > 0 else { throw SyncFrameError.emptyFrame }
            guard length <= SyncFrameCodec.maxFrameLength else { throw SyncFrameError.frameTooLarge(length) }
            guard buffer.count >= 4 + length else { break }
            frames.append(Data(buffer.dropFirst(4).prefix(length)))
            buffer = Data(buffer.dropFirst(4 + length))
        }
        return frames
    }
}
