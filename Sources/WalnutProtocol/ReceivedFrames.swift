// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
// Includes MIT-derived material: Copyright (c) 2026 Yang Li; see Licenses/ApexKit-MIT.txt.
import Foundation

// Framing/CRC adapted from JetFoxy/apexkit 80fc0171 (MIT, © 2026 Yang Li).
// Incoming framing. Outgoing read commands live in WalnutReadProtocol.swift.
public enum FrameError: Error, Equatable, LocalizedError {
    case bufferLimit
    case invalidLength
    case crcMismatch
    case invalidObject
    case unsupportedVersion
    public var errorDescription: String? {
        switch self {
        case .bufferLimit: return WalnutLocalized("Ответ помпы превышает допустимый размер.")
        case .invalidLength: return WalnutLocalized("Помпа передала ответ некорректной длины.")
        case .crcMismatch: return WalnutLocalized("Ответ помпы повреждён при передаче. Повтори подключение.")
        case .invalidObject: return WalnutLocalized("Не удалось распознать ответ помпы.")
        case .unsupportedVersion: return WalnutLocalized("Формат этой версии помпы ещё не проверен.")
        }
    }
}

public struct ReceivedFrame: Equatable, Sendable {
    public let type: UInt8
    public let commandID: UInt8
    public let payload: [UInt8]
    public let recordCount: UInt8

    public init(type: UInt8, commandID: UInt8, payload: [UInt8], recordCount: UInt8 = 0) {
        self.type = type
        self.commandID = commandID
        self.payload = payload
        self.recordCount = recordCount
    }
}

public enum ModbusCRC {
    public static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in bytes {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = crc & 1 == 1 ? (crc >> 1) ^ 0xA001 : crc >> 1
            }
        }
        return crc
    }
}

/// Stream decoder for received data. A malformed stream is discarded, never guessed through.
public struct ReceivedFrameDecoder: Sendable {
    private var buffer: [UInt8] = []
    public init() {}
    public var hasPendingBytes: Bool { !buffer.isEmpty }

    public mutating func append(_ bytes: [UInt8]) throws -> [ReceivedFrame] {
        guard buffer.count + bytes.count <= 4096 else {
            buffer.removeAll()
            throw FrameError.bufferLimit
        }
        buffer.append(contentsOf: bytes)
        var frames: [ReceivedFrame] = []
        while buffer.count >= 4 {
            let command = buffer[3]
            let length = Int(buffer[1]) + (command == 0xA5 ? 2 : 0)
            guard length >= 6 else {
                buffer.removeAll()
                throw FrameError.invalidLength
            }
            guard buffer.count >= length else { break }
            let packet = Array(buffer.prefix(length))
            let expected = UInt16(packet[length - 2]) | UInt16(packet[length - 1]) << 8
            guard ModbusCRC.checksum(Array(packet.dropLast(2))) == expected else {
                buffer.removeAll()
                throw FrameError.crcMismatch
            }
            frames.append(ReceivedFrame(type: packet[0], commandID: command,
                                        payload: Array(packet[4..<(length - 2)]), recordCount: packet[2]))
            buffer.removeFirst(length)
        }
        return frames
    }
}

public struct ObservedVersion: Equatable, Sendable {
    public let firmwareMajor: UInt8
    public let firmwareMinor: UInt8
    public let exchangeMajor: UInt8
    public let exchangeMinor: UInt8

    /// Recognized layout only; not a declaration of compatibility with a physical device.
    public static func decode(_ bytes: [UInt8]) throws -> Self {
        guard bytes.count >= 10, bytes[0] == 0x31 else { throw FrameError.invalidObject }
        guard bytes[8] == 4, [10, 11, 12].contains(bytes[9]) else {
            throw FrameError.unsupportedVersion
        }
        return Self(firmwareMajor: bytes[6], firmwareMinor: bytes[7],
                    exchangeMajor: bytes[8], exchangeMinor: bytes[9])
    }
}
