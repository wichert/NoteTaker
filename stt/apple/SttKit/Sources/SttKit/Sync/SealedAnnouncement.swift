import CryptoKit
import Foundation
import Network

/// An announcement as others nearby can see it: sealed, in the TXT record of a Bonjour service.
/// Only this person's devices have the key.
extension Announcement {
    /// A TXT entry holds 255 bytes, its key and "=" included.
    private static let entryLength = 250
    /// Bytes of UTF-8. Keeps the whole record under 400 bytes, so that it fits in one packet.
    private static let longestName = 200
    /// Flags, device id, start and time of renewal; the name is the rest.
    private static let fixedLength = 1 + 16 + 8 + 8

    /// The key for announcements only, made from the one the devices share. The "1" is the
    /// version of the content: another version can't be opened, and so is passed over.
    static func sealingKey(from shared: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: shared), info: Data("notulist recorder presence 1".utf8),
            outputByteCount: 32
        )
    }

    func sealed(with key: SymmetricKey) throws -> NWTXTRecord {
        let text = try ChaChaPoly.seal(content, using: key).combined
            .base64EncodedString(options: [.base64URLAlphabet, .omitPaddingCharacter])
        var record = NWTXTRecord()
        var rest = Substring(text)
        var entry = 0
        while !rest.isEmpty {
            record[String(entry)] = String(rest.prefix(Self.entryLength))
            rest = rest.dropFirst(Self.entryLength)
            entry += 1
        }
        return record
    }

    /// Nil for what isn't ours: someone else's, or no announcement at all.
    init?(_ record: NWTXTRecord, key: SymmetricKey) {
        var text = ""
        var entry = 0
        while let part = record[String(entry)] {
            text += part
            entry += 1
        }
        text = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: text), let box = try? ChaChaPoly.SealedBox(combined: data),
              let content = try? ChaChaPoly.open(box, using: key) else { return nil }
        self.init(content: content)
    }

    private var content: Data {
        var data = Data([recorder.isSettled ? 1 : 0])
        withUnsafeBytes(of: recorder.device.id.uuid) { data.append(contentsOf: $0) }
        for date in [recorder.startedAt, renewedAt] {
            withUnsafeBytes(of: date.timeIntervalSince1970.bitPattern.bigEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Self.shortened(recorder.device.name).utf8)
        return data
    }

    private init?(content: Data) {
        let bytes = [UInt8](content)
        guard bytes.count >= Self.fixedLength,
              let name = String(bytes: bytes[Self.fixedLength...], encoding: .utf8) else { return nil }
        func date(at place: Int) -> Date {
            let bits = bytes[place..<place + 8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return Date(timeIntervalSince1970: Double(bitPattern: bits))
        }
        let id = bytes[1..<17].withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        self.init(
            recorder: NearbyRecorder(
                device: RecordingDevice(id: id, name: name), startedAt: date(at: 17), isSettled: bytes[0] & 1 == 1
            ),
            renewedAt: date(at: 25)
        )
    }

    /// As many whole characters of the name as fit.
    static func shortened(_ name: String) -> String {
        var length = 0
        return String(name.prefix { character in
            length += character.utf8.count
            return length <= longestName
        })
    }
}
