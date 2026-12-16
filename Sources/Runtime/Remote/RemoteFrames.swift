import Base
import CryptoKit
import Foundation

/// What may cross the remote wire, and the WebSocket framing it crosses in.
enum RemoteFrames {
    static let inbound: Set<String> = [
        "userText", "paste", "islandAction", "openBoard", "listBoards", "newBoard",
        "speechStarted", "speechEnded", "transcript", "transcriptConnected", "voiceActivity", "voiceToggle",
    ]
    /// Frames that change no board, allowed even from a device that does not hold its open board.
    static let navigation: Set<String> = ["openBoard", "listBoards", "newBoard"]
    static let outbound: Set<String> = [
        "board", "whiteboard", "caption", "turnState", "boards", "boardOpened", "boardSync",
        "generationStatus", "agentProgress", "speak", "cancelSpeech", "listen",
    ]

    static func acceptKey(_ clientKey: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((clientKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        return Data(digest).base64EncodedString()
    }

    enum Opcode: UInt8 { case continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10 }

    struct Frame {
        var fin: Bool
        var opcode: UInt8
        var payload: Data
    }

    enum Read {
        case frame(Frame, consumed: Int)
        case incomplete
        /// Unmasked or oversized: the socket closes.
        case invalid
    }

    static func read(_ buffer: Data) -> Read {
        let bytes = [UInt8](buffer.prefix(14))
        guard bytes.count >= 2 else { return .incomplete }
        guard bytes[1] & 0x80 != 0 else { return .invalid }
        var length = UInt64(bytes[1] & 0x7F)
        var offset = 2
        if length == 126 {
            guard bytes.count >= 4 else { return .incomplete }
            length = UInt64(bytes[2]) << 8 | UInt64(bytes[3])
            offset = 4
        } else if length == 127 {
            guard bytes.count >= 10 else { return .incomplete }
            length = bytes[2..<10].reduce(0) { $0 << 8 | UInt64($1) }
            offset = 10
        }
        guard length <= UInt64(LoopbackHTTP.maxBody) else { return .invalid }
        guard bytes.count >= offset + 4 else { return .incomplete }
        let mask = Array(bytes[offset..<(offset + 4)])
        let start = offset + 4
        let total = start + Int(length)
        guard buffer.count >= total else { return .incomplete }
        var payload = [UInt8](buffer.dropFirst(start).prefix(Int(length)))
        for index in payload.indices { payload[index] ^= mask[index % 4] }
        return .frame(Frame(fin: bytes[0] & 0x80 != 0, opcode: bytes[0] & 0x0F, payload: Data(payload)), consumed: total)
    }

    static func encode(_ opcode: Opcode, _ payload: Data) -> Data {
        var head: [UInt8] = [0x80 | opcode.rawValue]
        switch payload.count {
        case ..<126: head.append(UInt8(payload.count))
        case ...0xFFFF: head += [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
        default: head.append(127); head += (0..<8).reversed().map { UInt8((UInt64(payload.count) >> ($0 * 8)) & 0xFF) }
        }
        return Data(head) + payload
    }

    static func close(_ code: UInt16, _ reason: String) -> Data {
        encode(.close, Data([UInt8(code >> 8), UInt8(code & 0xFF)]) + Data(reason.utf8))
    }
}
