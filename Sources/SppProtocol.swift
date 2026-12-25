import Foundation

/// Exact port of GalaxyBudsClient's Crc16.cs (CRC-16/XMODEM, init 0x0000, poly 0x1021)
public enum BudsCrc16 {
    private static let table: [UInt16] = [
        0, 4129, 8258, 12387, 16516, 20645, 24774, 28903, 33032, 37161, 41290,
        45419, 49548, 53677, 57806, 61935, 4657, 528, 12915, 8786, 21173, 17044, 29431, 25302,
        37689, 33560, 45947, 41818, 54205, 50076, 62463, 58334, 9314, 13379, 1056, 5121, 25830,
        29895, 17572, 21637, 42346, 46411, 34088, 38153, 58862, 62927, 50604, 54669, 13907,
        9842, 5649, 1584, 30423, 26358, 22165, 18100, 46939, 42874, 38681, 34616, 63455, 59390,
        55197, 51132, 18628, 22757, 26758, 30887, 2112, 6241, 10242, 14371, 51660, 55789,
        59790, 63919, 35144, 39273, 43274, 47403, 23285, 19156, 31415, 27286, 6769, 2640,
        14899, 10770, 56317, 52188, 64447, 60318, 39801, 35672, 47931, 43802, 27814, 31879,
        19684, 23749, 11298, 15363, 3168, 7233, 60846, 64911, 52716, 56781, 44330, 48395,
        36200, 40265, 32407, 28342, 24277, 20212, 15891, 11826, 7761, 3696, 65439, 61374,
        57309, 53244, 48923, 44858, 40793, 36728, 37256, 33193, 45514, 41451, 53516, 49453,
        61774, 57711, 4224, 161, 12482, 8419, 20484, 16421, 28742, 24679, 33721, 37784, 41979,
        46042, 49981, 54044, 58239, 62302, 689, 4752, 8947, 13010, 16949, 21012, 25207, 29270,
        46570, 42443, 38312, 34185, 62830, 58703, 54572, 50445, 13538, 9411, 5280, 1153, 29798,
        25671, 21540, 17413, 42971, 47098, 34713, 38840, 59231, 63358, 50973, 55100, 9939,
        14066, 1681, 5808, 26199, 30326, 17941, 22068, 55628, 51565, 63758, 59695, 39368,
        35305, 47498, 43435, 22596, 18533, 30726, 26663, 6336, 2273, 14466, 10403, 52093,
        56156, 60223, 64286, 35833, 39896, 43963, 48026, 19061, 23124, 27191, 31254, 2801,
        6864, 10931, 14994, 64814, 60687, 56684, 52557, 48554, 44427, 40424, 36297, 31782,
        27655, 23652, 19525, 15522, 11395, 7392, 3265, 61215, 65342, 53085, 57212, 44955,
        49082, 36825, 40952, 28183, 32310, 20053, 24180, 11923, 16050, 3793, 7920
    ]

    public static func ccitt(_ data: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0
        for b in data {
            let idx = Int(((crc >> 8) ^ UInt16(b)) & 0xFF)
            crc = table[idx] ^ (crc &<< 8)
        }
        return crc
    }

    public static func ccitt(msgId: UInt8, payload: [UInt8]) -> [UInt8] {
        var buf = [UInt8]()
        buf.reserveCapacity(1 + payload.count)
        buf.append(msgId)
        buf.append(contentsOf: payload)
        let crc = ccitt(buf)
        return [UInt8(crc & 0xFF), UInt8((crc >> 8) & 0xFF)]
    }
}

public enum BudsCrc32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    public static func compute(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { raw in
            for b in raw.bindMemory(to: UInt8.self) {
                crc = table[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }
}

public enum SppMsgId: UInt8 {
    case debugSku = 34
    case debugGetVersion = 36
    case debugGetAllData = 38
    case debugBuildInfo = 40
    case debugSerialNumber = 41
    case reset = 80
    case reboot = 82
    case statusUpdated = 96
    case extendedStatusUpdated = 97
    case versionInfo = 99
    case versionInfoLong = 104
    case managerInfo = 136
    case fotaDeviceInfoSwVersion = 180
    case fotaResult = 185
    case fotaEmergency = 186
    case fotaOpen = 187
    case fotaControl = 188
    case fotaDownloadData = 189
    case fotaUpdate = 190
}

public enum SppMsgType: UInt8 {
    case request = 0
    case response = 1
}

/// Modern Galaxy Buds SPP frame (SOM=0xFD, EOM=0xDD, Extended 16-bit header)
public struct SppFrame {
    public static let som: UInt8 = 0xFD
    public static let eom: UInt8 = 0xDD

    public var id: UInt8
    public var type: SppMsgType
    public var payload: [UInt8]
    public var isFragment: Bool

    public init(id: UInt8, type: SppMsgType = .request, payload: [UInt8] = [], isFragment: Bool = false) {
        self.id = id
        self.type = type
        self.payload = payload
        self.isFragment = isFragment
    }

    public init(msgId: SppMsgId, type: SppMsgType = .request, payload: [UInt8] = [], isFragment: Bool = false) {
        self.init(id: msgId.rawValue, type: type, payload: payload, isFragment: isFragment)
    }

    public var sizeField: Int { 1 + payload.count + 2 } // id + payload + crc16
    public var totalPacketSize: Int { 1 + 2 + sizeField + 1 }

    public func encode() -> Data {
        var out = [UInt8]()
        out.reserveCapacity(totalPacketSize)
        out.append(Self.som)

        var header = UInt16(sizeField & 0x3FF)
        if isFragment {
            header |= 0x2000
        }
        if type == .response {
            header |= 0x1000
        }
        out.append(UInt8(header & 0xFF))
        out.append(UInt8((header >> 8) & 0xFF))

        out.append(id)
        out.append(contentsOf: payload)
        out.append(contentsOf: BudsCrc16.ccitt(msgId: id, payload: payload))
        out.append(Self.eom)
        return Data(out)
    }

    public enum DecodeError: Error {
        case incomplete
        case invalidSom
        case invalidEom
        case invalidSize
        case invalidChecksum
    }

    public static func decodeSingle(_ raw: [UInt8]) throws -> (SppFrame, Int) {
        guard !raw.isEmpty else { throw DecodeError.incomplete }
        guard raw[0] == Self.som else { throw DecodeError.invalidSom }
        guard raw.count >= 3 else { throw DecodeError.incomplete }

        let header = UInt16(raw[1]) | (UInt16(raw[2]) << 8)
        let isFrag = (header & 0x2000) != 0
        // Matches GalaxyBudsClient SppMessage.Decode: (header & 0x1000) != 0 ? Request : Response
        let msgType: SppMsgType = (header & 0x1000) != 0 ? .request : .response
        let declaredSize = Int(header & 0x3FF)
        let effectiveSize = max(declaredSize, 3)
        let totalLen = 1 + 2 + effectiveSize + 1
        guard raw.count >= totalLen else { throw DecodeError.incomplete }

        let msgId = raw[3]
        let payloadLen = max(0, declaredSize - 3)
        let payloadEnd = 4 + payloadLen
        guard payloadEnd + 2 < raw.count else { throw DecodeError.invalidSize }

        let payload = Array(raw[4..<payloadEnd])
        let crc1 = raw[payloadEnd]
        let crc2 = raw[payloadEnd + 1]
        let eom = raw[payloadEnd + 2]

        guard eom == Self.eom else { throw DecodeError.invalidEom }

        var crcData = [UInt8]()
        crcData.reserveCapacity(1 + payload.count + 2)
        crcData.append(msgId)
        crcData.append(contentsOf: payload)
        // GalaxyBudsClient swaps CRC bytes before running residue check
        crcData.append(crc2)
        crcData.append(crc1)

        guard BudsCrc16.ccitt(crcData) == 0 else {
            throw DecodeError.invalidChecksum
        }
        return (SppFrame(id: msgId, type: msgType, payload: payload, isFragment: isFrag), totalLen)
    }
}

/// Stateful stream deframer matching GalaxyBudsClient's DecodeRawChunk + incomplete timeout
public final class SppStreamParser {
    private var buffer = [UInt8]()
    private var lastAppendTime = Date()
    private let incompleteTimeout: TimeInterval = 1.0

    public func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    public func feed(_ chunk: Data) -> [SppFrame] {
        let now = Date()
        if !buffer.isEmpty && now.timeIntervalSince(lastAppendTime) > incompleteTimeout {
            buffer.removeAll(keepingCapacity: true)
        }
        lastAppendTime = now
        buffer.append(contentsOf: chunk)

        var frames = [SppFrame]()
        var failCount = 0

        while !buffer.isEmpty {
            if buffer[0] != SppFrame.som {
                if let nextSom = buffer.firstIndex(of: SppFrame.som) {
                    buffer.removeFirst(nextSom)
                } else {
                    buffer.removeAll(keepingCapacity: true)
                    break
                }
            }

            do {
                let (frame, consumed) = try SppFrame.decodeSingle(buffer)
                buffer.removeFirst(consumed)
                frames.append(frame)
                failCount = 0
            } catch SppFrame.DecodeError.incomplete {
                break
            } catch {
                failCount += 1
                if buffer.count >= 3 {
                    let header = UInt16(buffer[1]) | (UInt16(buffer[2]) << 8)
                    let declared = 1 + 2 + max(Int(header & 0x3FF), 3) + 1
                    if buffer.count > declared && buffer[declared] == SppFrame.som {
                        buffer.removeFirst(declared)
                    } else if let nextSom = buffer.dropFirst().firstIndex(of: SppFrame.som) {
                        buffer.removeFirst(nextSom)
                    } else {
                        buffer.removeAll(keepingCapacity: true)
                        break
                    }
                } else {
                    buffer.removeAll(keepingCapacity: true)
                    break
                }
                if failCount > 6 {
                    buffer.removeAll(keepingCapacity: true)
                    break
                }
            }
        }
        return frames
    }
}

/// Decoders for Galaxy Buds status & firmware identity messages
public enum BudsMessageDecoders {
    private static let swMonths = ["A","B","C","D","E","F","G","H","I","J","K","L"]
    private static let swYears  = ["O","P","Q","R","S","T","U","V","W","X","Y","Z"]
    private static let swRelVer = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ").map(String.init)

    public static func makeManagerInfoRequest() -> SppFrame {
        // ManagerInfoEncoder: [1, Samsung(1), AndroidSdk(34)]
        SppFrame(msgId: .managerInfo, type: .request, payload: [1, 1, 34])
    }

    public struct StatusFields {
        public let batteryL: Int
        public let batteryR: Int
        public let batteryCase: Int
        public let isCoupled: Bool
        public let placementL: Int
        public let placementR: Int
        public let chargingL: Bool
        public let chargingR: Bool
        public let chargingCase: Bool
    }

    public static func decodeStatusUpdate(_ payload: [UInt8]) -> StatusFields? {
        guard payload.count >= 7 else { return nil }
        let battL = Int(payload[1])
        let battR = Int(payload[2])
        let coupled = payload[3] != 0
        let placeL = Int((payload[5] & 0xF0) >> 4)
        let placeR = Int(payload[5] & 0x0F)
        let battC = Int(payload[6])
        var chL = false, chR = false, chC = false
        if payload.count >= 8 {
            let cs = payload[7]
            chL = (cs & 0x10) != 0
            chR = (cs & 0x04) != 0
            chC = (cs & 0x01) != 0
        }
        return StatusFields(
            batteryL: battL, batteryR: battR, batteryCase: battC,
            isCoupled: coupled, placementL: placeL, placementR: placeR,
            chargingL: chL, chargingR: chR, chargingCase: chC
        )
    }

    public static func decodeExtendedStatusUpdate(_ payload: [UInt8], model: BudsModelCode) -> StatusFields? {
        guard payload.count >= 8 else { return nil }
        let rev = Int(payload[0])
        let battL = Int(payload[2])
        let battR = Int(payload[3])
        let coupled = payload[4] != 0
        let placeL = Int((payload[6] & 0xF0) >> 4)
        let placeR = Int(payload[6] & 0x0F)
        let battC = Int(payload[7])

        var chL = false, chR = false, chC = false
        // Charging status byte offset verified from ExtendedStatusUpdateDecoder.cs:
        // Buds2Pro: rev>=11 -> payload[43]; Buds3/3Fe/3Pro/4/4Pro/U600 -> payload[43]
        if payload.count > 43 && (model != .r510 || rev >= 11) {
            let cs = payload[43]
            chL = (cs & 0x10) != 0
            chR = (cs & 0x04) != 0
            chC = (cs & 0x01) != 0
        }
        return StatusFields(
            batteryL: battL, batteryR: battR, batteryCase: battC,
            isCoupled: coupled, placementL: placeL, placementR: placeR,
            chargingL: chL, chargingR: chR, chargingCase: chC
        )
    }

    public struct DebugAllData {
        public let hwVersion: String
        public let swVersion: String
        public let detectedModel: BudsModelCode?
    }

    public static func decodeDebugGetAllData(_ payload: [UInt8], model: BudsModelCode) -> DebugAllData? {
        guard payload.count >= 6 else { return nil }
        let hw1 = (payload[1] & 0xF0) >> 4
        let hw2 = payload[1] & 0x0F
        let hw = String(format: "rev%X.%X", hw1, hw2)

        // Check if payload[2..22] holds a direct ASCII version string (Buds3/3Fe/3Pro/4/4Pro)
        if payload.count >= 22 {
            let slice = payload[2..<22].filter { $0 != 0 }
            if slice.count >= 10,
               let ascii = String(bytes: slice, encoding: .ascii),
               ascii.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }),
               let m = BudsModelCode.fromFirmwareOrSku(ascii) {
                return DebugAllData(hwVersion: hw, swVersion: ascii, detectedModel: m)
            }
        }

        // Compact 3-byte encoded version (Buds2 Pro R510 and older)
        if !model.usesFullAsciiSwVersion {
            let swVar = (payload[2] & 1) == 0 ? "E" : "U"
            let yrIdx = Int((payload[3] & 0xF0) >> 4)
            let moIdx = Int(payload[3] & 0x0F)
            let relIdx = Int(payload[4])
            let yr = yrIdx < swYears.count ? swYears[yrIdx] : "?"
            let mo = moIdx < swMonths.count ? swMonths[moIdx] : "?"
            let rel = relIdx < swRelVer.count ? swRelVer[relIdx] : "?"
            let prefix = model == .unknown ? "R510" : model.rawValue
            let sw = "\(prefix)XX\(swVar)0A\(yr)\(mo)\(rel)"
            return DebugAllData(hwVersion: hw, swVersion: sw, detectedModel: model == .unknown ? nil : model)
        }
        return DebugAllData(hwVersion: hw, swVersion: "", detectedModel: nil)
    }

    public static func decodeSerialNumbers(_ payload: [UInt8]) -> (String, String)? {
        guard payload.count >= 22 else { return nil }
        let left = String(bytes: payload[0..<11], encoding: .ascii)?.trimmingCharacters(in: .controlCharacters) ?? ""
        let right = String(bytes: payload[11..<22], encoding: .ascii)?.trimmingCharacters(in: .controlCharacters) ?? ""
        return (left, right)
    }

    public static func decodeSku(_ payload: [UInt8]) -> (String, String, BudsModelCode?) {
        let left = payload.count >= 14 ? (String(bytes: payload[0..<14], encoding: .utf8)?.trimmingCharacters(in: .controlCharacters) ?? "") : ""
        let right = payload.count >= 28 ? (String(bytes: payload[14..<28], encoding: .utf8)?.trimmingCharacters(in: .controlCharacters) ?? "") : ""
        let m = BudsModelCode.fromFirmwareOrSku(left) ?? BudsModelCode.fromFirmwareOrSku(right)
        return (left, right, m)
    }

    public static func decodeAsciiPayload(_ payload: [UInt8]) -> String {
        let clean = payload.filter { $0 != 0 }
        return String(bytes: clean, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    public static func describeFotaErrorCode(_ code: UInt8) -> String {
        switch code {
        case 0x00: return "Успешно"
        case 0x90: return "Наушники не связаны друг с другом (0x90). Достаньте оба наушника из кейса или откройте кейс с обоими наушниками."
        case 12:   return "Размер файла превышает лимит Flash (12)"
        case 13:   return "Ошибка драйвера Flash памяти (13)"
        case 18:   return "Ошибка стирания Flash (18)"
        case 19:   return "Ошибка записи Flash (19)"
        case 20:   return "Совпадающий CRC (20)"
        case 21:   return "Неверное смещение данных (21)"
        case 22:   return "Второй наушник прервал обновление (22)"
        case 154:  return "Ошибка контрольной суммы CRC (154)"
        case 155:  return "Слишком низкий заряд батареи наушников (155)"
        case 156:  return "Таймаут операции (156)"
        case 162:  return "Кейс закрыт - откройте кейс (162)"
        case 181:  return "Несоответствие образа (181)"
        case 183:  return "Не совпал расчётный CRC прошивки (183)"
        default:   return String(format: "Код ошибки наушников: %u (0x%02X)", code, code)
        }
    }
}
