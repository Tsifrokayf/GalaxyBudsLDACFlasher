import Foundation
import IOBluetooth

/// Native macOS IOBluetooth RFCOMM transport faithfully porting GalaxyBudsClient.Platform.OSX/Native/src/Bluetooth.mm
public final class BluetoothBridge: NSObject, IOBluetoothRFCOMMChannelDelegate {
    // Uuids.SppNew = {2e73a4ad-332d-41fc-90e2-16bef06523f2} in RFC 4122 big-endian byte order
    private static let sppNewUuidBytes: [UInt8] = [
        0x2e, 0x73, 0xa4, 0xad, 0x33, 0x2d, 0x41, 0xfc,
        0x90, 0xe2, 0x16, 0xbe, 0xf0, 0x65, 0x23, 0xf2
    ]
    private static let deviceIdPrefixBytes: [UInt8] = [
        0xd9, 0x08, 0xaa, 0xb5, 0x7a, 0x90, 0x4c, 0xbe,
        0x86, 0x41, 0x86, 0xa5, 0x53, 0xdb
    ]

    public var onData: ((Data) -> Void)?
    public var onDisconnected: ((String) -> Void)?
    public var onLog: ((String, String) -> Void)?

    private let ioQueue = DispatchQueue(label: "com.galaxybuds.ldac.bt.io", qos: .userInitiated)
    private let sendLock = NSLock()
    private let stateLock = NSLock()

    private var activeDevice: IOBluetoothDevice?
    private var rfcommChannel: IOBluetoothRFCOMMChannel?
    private var channelClosedSignalled = false
    private var sdpDone = false
    private var sdpStatus: IOReturn = kIOReturnSuccess
    private var sdpSem: DispatchSemaphore?

    public static func isGalaxyBudsManagerRunning() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", "Galaxy Buds Manager.app/Contents/MacOS/"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            return false
        }
    }

    @discardableResult
    public static func terminateGalaxyBudsManager() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-f", "Galaxy Buds Manager.app/Contents/MacOS/"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            return false
        }
    }

    public var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return rfcommChannel?.isOpen() ?? false
    }

    public func listPairedDevices() -> [PairedBluetoothDevice] {
        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            return []
        }
        var seen = Set<String>()
        var result = [PairedBluetoothDevice]()

        for dev in paired {
            guard let rawAddr = dev.addressString, !rawAddr.isEmpty else { continue }
            let addr = rawAddr.replacingOccurrences(of: "-", with: ":").uppercased()
            if seen.contains(addr) { continue }
            seen.insert(addr)

            let name = (dev.name?.isEmpty == false ? dev.name! : addr)
            let sdpModel = detectModelFromCachedSDP(dev)
            let nameModel = BudsModelCode.fromBluetoothName(name)
            let hasSppNew = deviceHasCachedSppNew(dev)

            // Only show supported unsigned BES Galaxy Buds models in the picker
            let model: BudsModelCode
            if let sdp = sdpModel {
                guard sdp.isLdacSupported else { continue }
                model = sdp
            } else if let named = nameModel {
                guard named.isLdacSupported else { continue }
                model = named
            } else if hasSppNew {
                // Renamed Samsung SPP-new buds without cached SDP Device ID; exact model will resolve on connect
                model = .r510
            } else {
                continue
            }

            result.append(PairedBluetoothDevice(
                name: name,
                address: addr,
                isConnected: dev.isConnected(),
                isPaired: dev.isPaired(),
                detectedModel: model.rawValue,
                modelDisplayName: model.displayName,
                isGalaxyBuds: true,
                isLdacSupported: model.isLdacSupported,
                isHardwareTested: model.isHardwareTested
            ))
        }

        // Put connected supported devices first, then hardware-tested, then alphabetical
        return result.sorted { a, b in
            if a.isConnected != b.isConnected { return a.isConnected }
            if a.isHardwareTested != b.isHardwareTested { return a.isHardwareTested }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    public func connect(address: String, completion: @escaping (Result<BudsModelCode, Error>) -> Void) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.disconnectSync(silent: true)

            let normalized = address.replacingOccurrences(of: ":", with: "-")
            guard let device = IOBluetoothDevice(addressString: normalized) else {
                completion(.failure(Self.btError("Устройство \(address) не найдено в списке сопряжённых macOS.")))
                return
            }

            self.onLog?("bt", "Подключение к \(device.name ?? address) (\(address))...")

            // Step 1: Ensure baseband connection is open before SDP query (macOS requirement)
            if !device.isConnected() {
                let st = device.openConnection()
                if st == kIOReturnTimeout {
                    completion(.failure(Self.btError("Наушники не отвечают. Откройте кейс или достаньте наушники и проверьте Bluetooth.")))
                    return
                }
                if st != kIOReturnSuccess {
                    completion(.failure(Self.btError("Не удалось установить базовое соединение Bluetooth (код 0x\(String(format: "%X", st))).")))
                    return
                }
            }

            // Step 2: SDP query with no UUID filter (run on main RunLoop so IOBluetooth delivers sdpQueryComplete promptly)
            self.sdpDone = false
            self.sdpStatus = kIOReturnSuccess
            let sem = DispatchSemaphore(value: 0)
            self.sdpSem = sem
            var sdpStart: IOReturn = kIOReturnSuccess
            if Thread.isMainThread {
                sdpStart = device.performSDPQuery(self)
            } else {
                DispatchQueue.main.sync {
                    sdpStart = device.performSDPQuery(self)
                }
            }
            if sdpStart == kIOReturnSuccess {
                let waitRes = sem.wait(timeout: .now() + 2.5)
                if waitRes == .timedOut && !self.sdpDone {
                    self.onLog?("warn", "SDP-запрос превысил ожидание, используем кэш сервисов")
                }
            } else {
                self.onLog?("warn", "performSDPQuery вернул 0x\(String(format: "%X", sdpStart)), пробуем кэш сервисов")
            }
            self.sdpSem = nil

            // Step 3: Locate SppNew service record & RFCOMM channel ID
            let uuidData = Self.sppNewUuidBytes
            let sdpUuid = uuidData.withUnsafeBytes { ptr in
                IOBluetoothSDPUUID(bytes: ptr.baseAddress, length: 16)
            }
            guard let record = device.getServiceRecord(for: sdpUuid) else {
                completion(.failure(Self.btError("Не найден Samsung SPP сервис (2e73a4ad-...) на устройстве. Возможно, это не современные Galaxy Buds или наушники заняты другим приложением (закройте Galaxy Buds Manager).")))
                return
            }

            var channelID: BluetoothRFCOMMChannelID = 0
            let cidStatus = record.getRFCOMMChannelID(&channelID)
            guard cidStatus == kIOReturnSuccess else {
                completion(.failure(Self.btError("Не удалось получить RFCOMM Channel ID (0x\(String(format: "%X", cidStatus))).")))
                return
            }
            self.onLog?("bt", "Найден Samsung SPP сервис, RFCOMM Channel ID = \(channelID)")

            // Step 4: Open RFCOMM channel (macOS workaround: ignore kIOReturnError if channel becomes open within 1.5s)
            var tempChannel: IOBluetoothRFCOMMChannel?
            let openStatus = device.openRFCOMMChannelSync(&tempChannel, withChannelID: channelID, delegate: self)

            guard let channel = tempChannel else {
                let mgrHint = Self.isGalaxyBudsManagerRunning()
                    ? "RFCOMM-канал занят приложением Galaxy Buds Manager. Закройте его и повторите подключение."
                    : "Не удалось открыть RFCOMM-канал (0x\(String(format: "%X", openStatus))). Убедитесь, что наушники подключены к Mac."
                completion(.failure(Self.btError(mgrHint)))
                return
            }

            var waitTries = 0
            while !channel.isOpen() && waitTries < 20 {
                Thread.sleep(forTimeInterval: 0.1)
                waitTries += 1
            }

            guard channel.isOpen() else {
                channel.setDelegate(nil)
                channel.close()
                let mgrHint = Self.isGalaxyBudsManagerRunning()
                    ? "RFCOMM-канал занят приложением Galaxy Buds Manager (0x\(String(format: "%X", openStatus))). Закройте его и повторите подключение."
                    : "RFCOMM-канал не открылся в течение 2 секунд (0x\(String(format: "%X", openStatus))). Проверьте, не держит ли канал другое приложение."
                completion(.failure(Self.btError(mgrHint)))
                return
            }

            self.stateLock.lock()
            self.activeDevice = device
            self.rfcommChannel = channel
            self.channelClosedSignalled = false
            self.stateLock.unlock()

            let model = self.detectModelFromCachedSDP(device)
                ?? BudsModelCode.fromBluetoothName(device.name ?? "")
                ?? .unknown
            self.onLog?("bt", "RFCOMM открыт (MTU=\(channel.getMTU())), модель по SDP/имени: \(model.displayName)")
            completion(.success(model))
        }
    }

    public func disconnect(silent: Bool = false) {
        ioQueue.async { [weak self] in
            self?.disconnectSync(silent: silent)
        }
    }

    private func disconnectSync(silent: Bool) {
        stateLock.lock()
        let ch = rfcommChannel
        rfcommChannel = nil
        activeDevice = nil
        if silent {
            channelClosedSignalled = true
        }
        stateLock.unlock()

        if let ch = ch {
            ch.setDelegate(nil)
            ch.close()
        }
    }

    /// Serialized MTU-chunked synchronous RFCOMM write (exact port of Bluetooth.mm sendData)
    @discardableResult
    public func sendData(_ data: Data) -> Bool {
        sendLock.lock()
        defer { sendLock.unlock() }

        stateLock.lock()
        let channel = rfcommChannel
        stateLock.unlock()

        guard let ch = channel else { return false }
        if !ch.isOpen() {
            signalClosedOnce(reason: "RFCOMM-канал закрыт")
            return false
        }

        let mtu = max(1, Int(ch.getMTU()))
        var remaining = data.count
        var offset = 0
        var status: IOReturn = kIOReturnSuccess

        data.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress else { return }
            while status == kIOReturnSuccess && remaining > 0 {
                if !ch.isOpen() {
                    status = kIOReturnNotOpen
                    break
                }
                let toSend = min(remaining, mtu)
                let ptr = UnsafeMutableRawPointer(mutating: basePtr.advanced(by: offset))
                status = ch.writeSync(ptr, length: UInt16(toSend))
                offset += toSend
                remaining -= toSend
            }
        }

        if status != kIOReturnSuccess || remaining != 0 {
            onLog?("error", String(format: "Ошибка записи RFCOMM: status=0x%X, осталось=%d Б", status, remaining))
            disconnectSync(silent: false)
            signalClosedOnce(reason: "Ошибка передачи данных по RFCOMM")
            return false
        }
        return true
    }

    // MARK: - SDP Completion Selector (called by IOBluetoothDevice.performSDPQuery)
    @objc public func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        sdpStatus = status
        sdpDone = true
        sdpSem?.signal()
    }

    // MARK: - IOBluetoothRFCOMMChannelDelegate
    public func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard dataPointer != nil, dataLength > 0 else { return }
        let chunk = Data(bytes: dataPointer, count: dataLength)
        onData?(chunk)
    }

    public func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        disconnectSync(silent: false)
        signalClosedOnce(reason: "Устройство разорвало RFCOMM-соединение")
    }

    private func signalClosedOnce(reason: String) {
        stateLock.lock()
        if channelClosedSignalled {
            stateLock.unlock()
            return
        }
        channelClosedSignalled = true
        stateLock.unlock()
        onDisconnected?(reason)
    }

    // MARK: - SDP Model Identification Helpers
    private func deviceHasCachedSppNew(_ device: IOBluetoothDevice) -> Bool {
        let sdpUuid = Self.sppNewUuidBytes.withUnsafeBytes { IOBluetoothSDPUUID(bytes: $0.baseAddress, length: 16) }
        return device.getServiceRecord(for: sdpUuid) != nil
    }

    private func detectModelFromCachedSDP(_ device: IOBluetoothDevice) -> BudsModelCode? {
        guard let services = device.services as? [IOBluetoothSDPServiceRecord] else { return nil }
        for rec in services {
            guard let attrs = rec.attributes as? [NSNumber: IOBluetoothSDPDataElement] else { continue }
            // ServiceClassIDList = 0x0001
            guard let classList = attrs[NSNumber(value: 0x0001)],
                  let elements = classList.getArrayValue() as? [IOBluetoothSDPDataElement] else { continue }
            for el in elements {
                guard let uuid = el.getUUIDValue(), uuid.length == 16 else { continue }
                let bytesPtr = uuid.bytes
                let bytes = Array(UnsafeBufferPointer(start: bytesPtr.assumingMemoryBound(to: UInt8.self), count: 16))
                if Array(bytes[0..<14]) == Self.deviceIdPrefixBytes {
                    let devId = (UInt16(bytes[14]) << 8) | UInt16(bytes[15])
                    if let m = BudsModelCode.fromDeviceId(devId) {
                        return m
                    }
                }
            }
        }
        return nil
    }

    private static func btError(_ msg: String) -> NSError {
        NSError(domain: "BudsBluetooth", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}
