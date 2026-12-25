import Foundation

public enum BudsModelCode: String, Codable, CaseIterable {
    case r510 = "R510"
    case r420 = "R420"
    case r530 = "R530"
    case r540 = "R540"
    case r630 = "R630"
    case r640 = "R640"
    // Unsupported / signed / legacy models (detected to show clear safety refusals)
    case r170 = "R170"
    case r175 = "R175"
    case r177 = "R177"
    case r180 = "R180"
    case r190 = "R190"
    case r400n = "R400N"
    case r410 = "R410"
    case u600 = "U600"
    case unknown = "UNKNOWN"

    public var displayName: String {
        switch self {
        case .r510:  return "Galaxy Buds2 Pro"
        case .r420:  return "Galaxy Buds3 FE"
        case .r530:  return "Galaxy Buds3"
        case .r540:  return "Galaxy Buds4"
        case .r630:  return "Galaxy Buds3 Pro"
        case .r640:  return "Galaxy Buds4 Pro"
        case .r170:  return "Galaxy Buds (2019)"
        case .r175:  return "Galaxy Buds+"
        case .r177:  return "Galaxy Buds2"
        case .r180:  return "Galaxy Buds Live"
        case .r190:  return "Galaxy Buds Pro"
        case .r400n: return "Galaxy Buds FE"
        case .r410:  return "Galaxy Buds Core"
        case .u600:  return "Galaxy Buds On"
        case .unknown: return "Неизвестная модель"
        }
    }

    public var smCode: String {
        switch self {
        case .unknown: return ""
        case .r170: return "R170"
        default: return "SM-\(rawValue)"
        }
    }

    public var archiveFolder: String { rawValue }

    public var fwApiModelName: String {
        switch self {
        case .r510: return "Buds2Pro"
        case .r420: return "Buds3Fe"
        case .r530: return "Buds3"
        case .r540: return "Buds4"
        case .r630: return "Buds3Pro"
        case .r640: return "Buds4Pro"
        default: return rawValue
        }
    }

    public var chipName: String {
        switch self {
        case .r510: return "BES1600 (BTH Cortex-M33)"
        case .r420, .r530, .r540: return "BES1603 (BTH Cortex-M33)"
        case .r630: return "BES1700 (BTH Cortex-M33)"
        case .r640: return "BES1702 (BTH Cortex-M55)"
        case .r177, .r400n: return "BES2500 (не поддерживается)"
        case .r410: return "Контейнер 0xABCDABCD (не поддерживается)"
        case .u600: return "Подписанный образ (заблокировано)"
        case .r170, .r175, .r180, .r190: return "Broadcom (не BES)"
        case .unknown: return "Неизвестный чип"
        }
    }

    public var isLdacSupported: Bool {
        switch self {
        case .r510, .r420, .r530, .r540, .r630, .r640: return true
        default: return false
        }
    }

    public var isHardwareTested: Bool {
        self == .r510
    }

    /// Stock 128-step A2DP DAC max volume (index 127) verified from BES firmware .rodata
    public var stockMaxVolumeDb: Double {
        switch self {
        case .r510: return -2.0
        case .r420: return -8.0
        case .r530: return -7.0
        case .r540: return -6.0
        case .r630: return -5.0
        case .r640: return -5.0
        default: return 0.0
        }
    }

    public var usesFullAsciiSwVersion: Bool {
        switch self {
        case .r420, .r530, .r540, .r630, .r640, .u600: return true
        default: return false
        }
    }

    public static var supportedLdacModels: [BudsModelCode] {
        [.r510, .r420, .r530, .r540, .r630, .r640]
    }

    /// Match Samsung SDP Device ID (last 2 bytes of d908aab5-7a90-4cbe-8641-86a553dbXXXX)
    public static func fromDeviceId(_ id: UInt16) -> BudsModelCode? {
        switch id {
        case 325...328: return .r510  // Buds2 Pro
        case 330:       return .r400n // Buds FE
        case 333...334: return .r530  // Buds3
        case 340...341: return .r630  // Buds3 Pro
        case 347...348: return .r420  // Buds3 FE
        case 355...356: return .r540  // Buds4
        case 359...361: return .r640  // Buds4 Pro
        case 363:       return .u600  // Buds On
        default: return nil
        }
    }

    /// Match from Bluetooth name (order matters: reject non-Samsung brands, require word boundary before "buds", check Pro/FE before base name)
    public static func fromBluetoothName(_ name: String) -> BudsModelCode? {
        let low = name.lowercased()
        let otherBrands = [
            "oneplus", "redmi", "xiaomi", "pixel", "huawei", "realme",
            "nothing", "cmf", "oppo", "vivo", "honor", "soundcore",
            "anker", "jbl", "sony", "airpods", "bose", "sennheiser",
            "beats", "qcy", "edifier", "moondrop", "1more", "jabra",
            "marshall", "technics", "baseus", "ugreen", "haylou", "freebuds", "earbuds"
        ]
        if otherBrands.contains(where: { low.contains($0) }) {
            return nil
        }

        func hasToken(_ token: String) -> Bool {
            var searchStart = low.startIndex
            while let range = low.range(of: token, range: searchStart..<low.endIndex) {
                let leftOk: Bool
                if range.lowerBound == low.startIndex {
                    leftOk = true
                } else {
                    let prev = low[low.index(before: range.lowerBound)]
                    leftOk = !prev.isLetter && !prev.isNumber
                }
                let rightOk: Bool
                if range.upperBound == low.endIndex {
                    rightOk = true
                } else {
                    let next = low[range.upperBound]
                    rightOk = !next.isLetter && !next.isNumber
                }
                if leftOk && rightOk { return true }
                searchStart = range.upperBound
            }
            return false
        }

        if hasToken("sm-r640") || hasToken("buds4 pro") { return .r640 }
        if hasToken("sm-r540") || hasToken("buds4") { return .r540 }
        if hasToken("sm-r630") || hasToken("buds3 pro") { return .r630 }
        if hasToken("sm-r420") || hasToken("buds3 fe") { return .r420 }
        if hasToken("sm-r530") || hasToken("buds3") { return .r530 }
        if hasToken("sm-r510") || hasToken("buds2 pro") { return .r510 }
        if hasToken("sm-r177") || hasToken("buds2") { return .r177 }
        if hasToken("sm-r400n") || hasToken("buds fe") { return .r400n }
        if hasToken("sm-r410") || hasToken("buds core") { return .r410 }
        if hasToken("sm-r190") || hasToken("galaxy buds pro") || low == "buds pro" { return .r190 }
        if hasToken("sm-r180") || hasToken("buds live") { return .r180 }
        if hasToken("sm-r175") || low.contains("buds+") || hasToken("buds plus") { return .r175 }
        if hasToken("sm-u600") || hasToken("galaxy able") || hasToken("buds on") { return .u600 }
        if hasToken("sm-r170") || hasToken("galaxy buds") { return .r170 }
        return nil
    }

    /// Match from firmware version string or SKU (e.g. "R510XXU0AZK1" or "SM-R630NZAAXAR")
    public static func fromFirmwareOrSku(_ text: String) -> BudsModelCode? {
        let up = text.uppercased()
        for code in BudsModelCode.allCases where code != .unknown {
            if up.contains(code.rawValue) {
                return code
            }
        }
        return nil
    }
}

public struct PairedBluetoothDevice: Codable {
    public let name: String
    public let address: String
    public let isConnected: Bool
    public let isPaired: Bool
    public let detectedModel: String
    public let modelDisplayName: String
    public let isGalaxyBuds: Bool
    public let isLdacSupported: Bool
    public let isHardwareTested: Bool
}

public struct LiveDeviceState: Codable {
    public var connected: Bool = false
    public var connecting: Bool = false
    public var address: String = ""
    public var name: String = ""
    public var modelCode: String = "UNKNOWN"
    public var modelDisplayName: String = ""
    public var chipName: String = ""
    public var isLdacSupported: Bool = false
    public var isHardwareTested: Bool = false
    public var stockMaxVolumeDb: Double = -2.0
    public var swVersion: String = ""
    public var buildInfo: String = ""
    public var hwVersion: String = ""
    public var serialLeft: String = ""
    public var serialRight: String = ""
    public var batteryLeft: Int = -1
    public var batteryRight: Int = -1
    public var batteryCase: Int = -1
    public var chargingLeft: Bool = false
    public var chargingRight: Bool = false
    public var chargingCase: Bool = false
    public var isCoupled: Bool = false
    public var placementLeft: Int = 0
    public var placementRight: Int = 0
}

public struct BackupMetadata: Codable {
    public let id: String
    public let modelCode: String
    public let modelDisplayName: String
    public let fwVersion: String
    public let fileName: String
    public let filePath: String
    public let fileSize: Int
    public let sha256: String
    public let fotaCrc32: String
    public let createdAt: String
    public let source: String
    public let deviceAddress: String
    public let serialLeft: String
    public let serialRight: String
    public let isVerified: Bool
}

public struct FirmwareInspectResult: Codable {
    public let path: String
    public let fileName: String
    public let fileSize: Int
    public let validFota: Bool
    public let magicHex: String
    public let segmentsCount: Int
    public let fotaCrc32: String
    public let sha256: String
    public let detectedModel: String
    public let modelDisplayName: String
    public let fwVersion: String
    public let chip: String
    public let chipSubsys: String
    public let bootMagicHex: String
    public let isUnsigned: Bool
    public let bootFlagHex: String
    public let isLdacPatched: Bool
    public let detectedCodecs: [String]
    public let volumeBoostSummary: String
    public let freeHeadroomKB: Double
    public let trailerSummary: String
    public let patcherCompatible: Bool
    public let statusMessage: String
}

public struct RemoteArchiveEntry: Codable {
    public let modelCode: String
    public let fwVersion: String
    public let fileName: String
    public let size: Int
    public let downloadUrl: String
}

public struct FotaProgressSnapshot: Codable {
    public let state: String // ready | initializing | uploading | verifying | rebooting | done | error
    public let percent: Int
    public let bytesSent: Int
    public let totalBytes: Int
    public let speedKBps: Double
    public let etaSeconds: Int
    public let mtu: Int
    public let segmentId: Int
    public let segmentOffset: Int
    public let segmentSize: Int
    public let targetFileName: String
    public let targetFwVersion: String
    public let message: String
}
