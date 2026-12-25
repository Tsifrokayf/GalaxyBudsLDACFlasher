import Foundation
import CryptoKit

/// Parsed Samsung FOTA 0xCAFECAFE binary (matches GalaxyBudsClient FirmwareBinary.cs)
public struct FotaSegment {
    public let id: UInt32
    public let crc32: UInt32
    public let position: UInt32
    public let size: UInt32
    public let rawData: Data
    public var isIntact: Bool {
        rawData.count == Int(size) && BudsCrc32.compute(rawData) == crc32
    }
}

public enum FotaParseError: LocalizedError {
    case invalidMagic(UInt32)
    case sizeMismatch(expected: Int, actual: Int)
    case noSegments
    case segmentCorrupted(UInt32)
    case truncated

    public var errorDescription: String? {
        switch self {
        case .invalidMagic(let m): return String(format: "Неверная сигнатура FOTA: 0x%08X (ожидается 0xCAFECAFE)", m)
        case .sizeMismatch(let e, let a): return "Размер файла не совпадает с заголовком FOTA (\(a) != \(e))"
        case .noSegments: return "В образе FOTA отсутствуют сегменты"
        case .segmentCorrupted(let id): return "Повреждена контрольная сумма CRC32 сегмента \(id)"
        case .truncated: return "Файл прошивки обрезан"
        }
    }
}

public struct FotaBinary {
    public static let magic: UInt32 = 0xCAFECAFE

    public let fileName: String
    public let totalSize: Int
    public let segments: [FotaSegment]
    public let trailerCrc32: UInt32
    public let sha256Hex: String
    public let detectedModel: BudsModelCode
    public let fwVersion: String
    public let bootMagic: UInt32
    public let bootFlag: UInt16
    public let detectedCodecs: [String]
    public let isLdacPatched: Bool

    public init(data: Data, fileName: String) throws {
        guard data.count >= 32 else { throw FotaParseError.truncated }
        let readU32: (Int) -> UInt32 = { off in
            data.withUnsafeBytes { raw in
                raw.loadUnaligned(fromByteOffset: off, as: UInt32.self).littleEndian
            }
        }

        let m = readU32(0)
        guard m == Self.magic else { throw FotaParseError.invalidMagic(m) }
        let declaredTotal = Int(readU32(4))
        guard declaredTotal == data.count else {
            throw FotaParseError.sizeMismatch(expected: declaredTotal, actual: data.count)
        }
        let segCount = Int(readU32(8))
        guard segCount > 0 && segCount <= 32 else { throw FotaParseError.noSegments }
        guard data.count >= 12 + segCount * 16 + 4 else { throw FotaParseError.truncated }

        var parsed = [FotaSegment]()
        for i in 0..<segCount {
            let base = 12 + i * 16
            let id = readU32(base)
            let crc = readU32(base + 4)
            let pos = readU32(base + 8)
            let sz = readU32(base + 12)
            let start = Int(pos)
            let end = start + Int(sz)
            guard start >= 0 && end <= data.count else { throw FotaParseError.truncated }
            let segData = data.subdata(in: start..<end)
            let seg = FotaSegment(id: id, crc32: crc, position: pos, size: sz, rawData: segData)
            guard seg.isIntact else { throw FotaParseError.segmentCorrupted(id) }
            parsed.append(seg)
        }

        self.fileName = fileName
        self.totalSize = declaredTotal
        self.segments = parsed
        self.trailerCrc32 = readU32(data.count - 4)

        let digest = SHA256.hash(data: data)
        self.sha256Hex = digest.map { String(format: "%02x", $0) }.joined()

        if let p0 = parsed.first, p0.rawData.count >= 16 {
            self.bootMagic = p0.rawData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
            self.bootFlag = p0.rawData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt16.self).littleEndian }
        } else {
            self.bootMagic = 0
            self.bootFlag = 0xFFFF
        }

        // Extract exact version string like R630XXU0AZL1 from binary first (works even on renamed .bin!), then filename
        var ver = ""
        let searchRegex = try? NSRegularExpression(pattern: "(R640|R630|R540|R530|R420|R510|R410|R400N|R177|R190|R180|R175|R170|U600)XX[EU][0-9][A-Z0-9]{4}")
        if let rx = searchRegex {
            // Check binary first (version strings live in .rodata; scan full segment 0 in Latin1)
            if let seg0 = parsed.first, let latin = String(data: seg0.rawData, encoding: .isoLatin1) {
                let lr = NSRange(latin.startIndex..., in: latin)
                if let hit = rx.firstMatch(in: latin, range: lr), let r = Range(hit.range, in: latin) {
                    ver = String(latin[r])
                }
            }
            if ver.isEmpty {
                let fnRange = NSRange(fileName.startIndex..., in: fileName)
                if let hit = rx.firstMatch(in: fileName, range: fnRange), let r = Range(hit.range, in: fileName) {
                    ver = String(fileName[r])
                }
            }
        }
        self.fwVersion = ver

        // Detect model: 1) unambiguous FW version prefix, 2) Pro-first SM-Rxxx scan (matching GalaxyBudsClient Reverse()), 3) filename
        var detModel: BudsModelCode = BudsModelCode.fromFirmwareOrSku(ver) ?? .unknown
        if detModel == .unknown {
            let priorityOrder: [BudsModelCode] = [.u600, .r640, .r540, .r630, .r420, .r530, .r410, .r400n, .r510, .r177, .r190, .r180, .r175, .r170]
            for code in priorityOrder {
                if data.range(of: Data(code.smCode.utf8)) != nil {
                    detModel = code
                    break
                }
            }
        }
        if detModel == .unknown {
            detModel = BudsModelCode.fromFirmwareOrSku(fileName) ?? .unknown
        }
        self.detectedModel = detModel

        // Detect custom codec markers in tail of segment 0 (LDAC, aptX HD, aptX Classic)
        let ldacSig1 = Data([0x2D, 0x01, 0x00, 0x00, 0xAA, 0x00, 0x3C, 0x07])
        let ldacSig2 = Data([0x2D, 0x01, 0x00, 0x00, 0xAA, 0x00, 0x34, 0x07])
        let aptxHdSig = Data([0xD7, 0x00, 0x00, 0x00, 0x24, 0x00, 0x32, 0x00])
        let aptxSig = Data([0x4F, 0x00, 0x00, 0x00, 0x01, 0x00, 0x32])
        let tailCheck = parsed.first.map { $0.rawData.suffix(min($0.rawData.count, 65536)) } ?? Data()
        var foundCodecs = [String]()
        if (tailCheck.range(of: ldacSig1) != nil) || (tailCheck.range(of: ldacSig2) != nil) {
            foundCodecs.append("LDAC")
        }
        if tailCheck.range(of: aptxHdSig) != nil {
            foundCodecs.append("aptX HD")
        }
        if tailCheck.range(of: aptxSig) != nil {
            foundCodecs.append("aptX")
        }
        self.detectedCodecs = foundCodecs
        self.isLdacPatched = !foundCodecs.isEmpty
    }

    /// Exact port of GalaxyBudsClient FirmwareBinary.SerializeTable()
    public func serializeTable() -> [UInt8] {
        var out = [UInt8]()
        var crc = trailerCrc32.littleEndian
        withUnsafeBytes(of: &crc) { out.append(contentsOf: $0) }
        out.append(UInt8(segments.count & 0xFF))
        for seg in segments {
            out.append(UInt8(seg.id & 0xFF))
            var sz = seg.size.littleEndian
            var sc = seg.crc32.littleEndian
            withUnsafeBytes(of: &sz) { out.append(contentsOf: $0) }
            withUnsafeBytes(of: &sc) { out.append(contentsOf: $0) }
        }
        return out
    }

    public func segment(byId id: Int) -> FotaSegment? {
        segments.first { Int($0.id) == id }
    }
}

/// Exact port of GalaxyBudsClient FirmwareTransferManager state machine
public final class FotaEngine {
    public enum State: String {
        case ready
        case initializing
        case uploading
        case verifying
        case rebooting
        case done
        case error
    }

    public var sendFrame: ((SppFrame) -> Bool)?
    public var onProgress: ((FotaProgressSnapshot) -> Void)?
    public var onLog: ((String, String) -> Void)? // (level, message)
    public var onFinished: ((String) -> Void)?
    public var onError: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.galaxybuds.ldac.fota", qos: .userInitiated)
    private var state: State = .ready
    private var binary: FotaBinary?
    private var mtuSize: Int = 0
    private var currentSegmentId: Int = 0
    private var currentPercent: Int = 0
    private var currentOffset: Int = 0
    private var bytesSentTotal: Int = 0
    private var transferStartTime = Date()
    private var sessionTimer: DispatchWorkItem?
    private var controlTimer: DispatchWorkItem?

    public var isInProgress: Bool {
        queue.sync { state == .initializing || state == .uploading || state == .verifying }
    }

    public func start(binary: FotaBinary) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.state == .ready || self.state == .done || self.state == .error else {
                self.emitError("Прошивка уже выполняется")
                return
            }
            self.binary = binary
            self.mtuSize = 0
            self.currentSegmentId = 0
            self.currentPercent = 0
            self.currentOffset = 0
            self.bytesSentTotal = 0
            self.transferStartTime = Date()
            self.state = .initializing

            self.onLog?("fota", "FOTA_OPEN: \(binary.fileName) (\(binary.totalSize) B, CRC32=0x\(String(format: "%08x", binary.trailerCrc32)))")
            self.emitProgress("Открытие FOTA-сессии с наушниками...")

            let openFrame = SppFrame(msgId: .fotaOpen, type: .request, payload: binary.serializeTable())
            guard self.sendFrame?(openFrame) == true else {
                self.emitError("Не удалось отправить FOTA_OPEN по Bluetooth")
                return
            }
            self.armSessionTimeout()
        }
    }

    public func cancel() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelTimers()
            self.binary = nil
            self.state = .ready
            self.onLog?("warn", "Передача прошивки отменена пользователем")
            self.emitProgress("Отменено")
        }
    }

    public func handleDisconnected() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.state == .initializing || self.state == .uploading || self.state == .verifying {
                self.emitError("Соединение Bluetooth прервано во время передачи прошивки")
            } else if self.state == .rebooting {
                self.onLog?("fota", "Наушники отключились для перезагрузки и установки прошивки")
            }
        }
    }

    public func handleIncomingFrame(_ frame: SppFrame) {
        queue.async { [weak self] in
            guard let self = self, let bin = self.binary else { return }
            guard let msgId = SppMsgId(rawValue: frame.id) else { return }

            switch msgId {
            case .fotaOpen:
                self.cancelSessionTimeout()
                let code = frame.payload.first ?? 0xFF
                self.onLog?("fota", String(format: "FOTA_OPEN ответ: result=0x%02X", code))
                if code != 0 {
                    self.emitError("Отклонено наушниками (FOTA_OPEN): \(BudsMessageDecoders.describeFotaErrorCode(code))")
                    return
                }
                self.armControlTimeout()
                self.emitProgress("Сессия открыта, согласование MTU...")

            case .fotaControl:
                guard frame.payload.count >= 3 else { return }
                let cid = frame.payload[0]
                let param = Int(frame.payload[1]) | (Int(frame.payload[2]) << 8)
                if cid == 0 { // SendMtu
                    self.cancelControlTimeout()
                    let capped = min(param, 650)
                    self.mtuSize = capped
                    self.onLog?("fota", "FOTA_CONTROL SendMtu: device=\(param), capped=\(capped)")
                    let respPayload: [UInt8] = [0, UInt8(capped & 0xFF), UInt8((capped >> 8) & 0xFF)]
                    _ = self.sendFrame?(SppFrame(msgId: .fotaControl, type: .response, payload: respPayload))
                    self.emitProgress("Согласован MTU \(capped) Б, ожидание сегмента...")
                } else if cid == 1 { // ReadyToDownload
                    self.currentSegmentId = param
                    self.onLog?("fota", "FOTA_CONTROL ReadyToDownload: segment=\(param)")
                    let respPayload: [UInt8] = [1, UInt8(param & 0xFF), UInt8((param >> 8) & 0xFF)]
                    _ = self.sendFrame?(SppFrame(msgId: .fotaControl, type: .response, payload: respPayload))
                    self.emitProgress("Подготовка передачи сегмента #\(param)...")
                }

            case .fotaDownloadData:
                guard frame.payload.count >= 5, self.mtuSize > 0 else { return }
                self.state = .uploading
                let nak = (frame.payload[3] & 0x80) != 0
                let offset = Int(frame.payload[0])
                    | (Int(frame.payload[1]) << 8)
                    | (Int(frame.payload[2]) << 16)
                    | (Int(frame.payload[3] & 0x7F) << 24)
                let reqCount = Int(frame.payload[4])
                self.currentOffset = offset

                if nak {
                    self.onLog?("warn", "FOTA_DOWNLOAD_DATA NAK @ offset \(offset), повтор \(reqCount) пак.")
                }

                guard let seg = bin.segment(byId: self.currentSegmentId) else {
                    self.emitError("Сегмент #\(self.currentSegmentId) не найден в .bin")
                    return
                }

                for i in 0..<reqCount {
                    let pktOffset = offset + self.mtuSize * i
                    let isLast = (pktOffset + self.mtuSize) >= Int(seg.size)
                    let chunkSize = isLast ? (Int(seg.size) - pktOffset) : self.mtuSize

                    var payload = [UInt8]()
                    if chunkSize >= 0 && pktOffset <= seg.rawData.count {
                        let safeChunk = min(chunkSize, seg.rawData.count - pktOffset)
                        var fragHdr = UInt32(pktOffset & 0x7FFFFFFF)
                        if !isLast {
                            fragHdr |= 0x80000000
                        }
                        var hdrLE = fragHdr.littleEndian
                        payload.reserveCapacity(4 + safeChunk)
                        withUnsafeBytes(of: &hdrLE) { payload.append(contentsOf: $0) }
                        if safeChunk > 0 {
                            payload.append(contentsOf: seg.rawData[pktOffset..<(pktOffset + safeChunk)])
                        }
                        self.bytesSentTotal = max(self.bytesSentTotal, pktOffset + safeChunk)
                    }

                    let dataFrame = SppFrame(
                        msgId: .fotaDownloadData,
                        type: .response,
                        payload: payload,
                        isFragment: true
                    )
                    if self.sendFrame?(dataFrame) != true {
                        self.emitError("Ошибка отправки пакета FOTA @ offset \(pktOffset)")
                        return
                    }
                    if isLast {
                        break
                    }
                }
                self.emitProgress("Передача прошивки (\(self.currentPercent)%)...")

            case .fotaUpdate:
                guard frame.payload.count >= 3 else { return }
                let uid = frame.payload[0]
                if uid == 0 { // Percent
                    let pct = Int(frame.payload[1])
                    self.currentPercent = pct
                    if pct >= 100 {
                        self.state = .verifying
                    }
                    self.emitProgress(pct >= 100 ? "Проверка CRC на наушниках..." : "Передача прошивки: \(pct)%")
                } else if uid == 1 { // StateChange
                    let st = frame.payload[1]
                    let resCode = frame.payload[2]
                    _ = self.sendFrame?(SppFrame(msgId: .fotaUpdate, type: .response, payload: [1]))
                    self.onLog?("fota", "FOTA_UPDATE StateChange: state=\(st), result=\(resCode)")
                    if st == 0 {
                        // CRITICAL: Do NOT disconnect here; earbuds install and reboot autonomously!
                        self.completeTransfer()
                    } else {
                        self.emitError("Ошибка копирования на наушниках: \(BudsMessageDecoders.describeFotaErrorCode(resCode))")
                    }
                }

            case .fotaResult:
                guard frame.payload.count >= 2 else { return }
                let res = frame.payload[0]
                let err = frame.payload[1]
                _ = self.sendFrame?(SppFrame(msgId: .fotaResult, type: .response, payload: [1]))
                self.onLog?("fota", "FOTA_RESULT: result=\(res), error=\(err)")
                if res == 0 {
                    self.completeTransfer()
                } else {
                    self.emitError("Проверка прошивки не пройдена: \(BudsMessageDecoders.describeFotaErrorCode(err))")
                }

            default:
                break
            }
        }
    }

    private func completeTransfer() {
        cancelTimers()
        currentPercent = 100
        let targetVer = binary?.fwVersion ?? ""
        state = .rebooting
        onLog?("fota", "Передача 100% завершена! Наушники устанавливают прошивку и перезагружаются самостоятельно (не закрывайте кейс).")
        emitProgress("Передача завершена! Наушники устанавливают прошивку и перезагружаются...")
        binary = nil
        onFinished?(targetVer)
    }

    private func emitError(_ msg: String) {
        cancelTimers()
        state = .error
        binary = nil
        onLog?("error", msg)
        emitProgress(msg)
        onError?(msg)
    }

    private func emitProgress(_ message: String) {
        let bin = binary
        let total = bin?.totalSize ?? 0
        let segSize = Int(bin?.segment(byId: currentSegmentId)?.size ?? 0)
        let sent = max(bytesSentTotal, Int(Double(total) * (Double(currentPercent) / 100.0)))
        let elapsed = max(0.2, Date().timeIntervalSince(transferStartTime))
        let speedKB = (Double(sent) / 1024.0) / elapsed
        let remaining = max(0, total - sent)
        let eta = speedKB > 0.5 ? Int((Double(remaining) / 1024.0) / speedKB) : 0

        let snap = FotaProgressSnapshot(
            state: state.rawValue,
            percent: currentPercent,
            bytesSent: sent,
            totalBytes: total,
            speedKBps: (speedKB * 10).rounded() / 10,
            etaSeconds: eta,
            mtu: mtuSize,
            segmentId: currentSegmentId,
            segmentOffset: currentOffset,
            segmentSize: segSize,
            targetFileName: bin?.fileName ?? "",
            targetFwVersion: bin?.fwVersion ?? "",
            message: message
        )
        onProgress?(snap)
    }

    private func armSessionTimeout() {
        cancelSessionTimeout()
        let item = DispatchWorkItem { [weak self] in
            self?.emitError("Таймаут открытия FOTA-сессии (20 с). Проверьте, что оба наушника подключены и не в закрытом кейсе.")
        }
        sessionTimer = item
        queue.asyncAfter(deadline: .now() + 20, execute: item)
    }

    private func armControlTimeout() {
        cancelControlTimeout()
        let item = DispatchWorkItem { [weak self] in
            self?.emitError("Таймаут согласования FOTA_CONTROL (20 с).")
        }
        controlTimer = item
        queue.asyncAfter(deadline: .now() + 20, execute: item)
    }

    private func cancelSessionTimeout() {
        sessionTimer?.cancel()
        sessionTimer = nil
    }

    private func cancelControlTimeout() {
        controlTimer?.cancel()
        controlTimer = nil
    }

    private func cancelTimers() {
        cancelSessionTimeout()
        cancelControlTimeout()
    }
}
