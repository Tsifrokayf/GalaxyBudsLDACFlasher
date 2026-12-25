import Foundation

public final class FlasherController {
    public let bt = BluetoothBridge()
    public let spp = SppStreamParser()
    public let fota = FotaEngine()
    public let storage = BackupAndPatchService()

    public var onEmitEvent: ((String, Any) -> Void)?

    private let stateQueue = DispatchQueue(label: "com.galaxybuds.ldac.ctrl")
    private var deviceState = LiveDeviceState()
    private var currentModel: BudsModelCode = .unknown
    private var pollTimer: DispatchSourceTimer?

    public init() {
        bt.onLog = { [weak self] lvl, msg in self?.emitLog(lvl, msg) }
        fota.onLog = { [weak self] lvl, msg in self?.emitLog(lvl, msg) }
        storage.onLog = { [weak self] lvl, msg in self?.emitLog(lvl, msg) }

        storage.onPipelineStep = { [weak self] phase, msg, pct in
            self?.emit("pipelineStep", ["phase": phase, "message": msg, "percent": pct])
        }

        fota.sendFrame = { [weak self] frame in
            guard let self = self else { return false }
            return self.sendTrackedFrame(frame)
        }

        fota.onProgress = { [weak self] snap in
            self?.emitEncodable("fotaProgress", snap)
        }

        fota.onFinished = { [weak self] targetVer in
            self?.emit("fotaFinished", ["targetFwVersion": targetVer])
        }

        fota.onError = { [weak self] errMsg in
            self?.emit("fotaError", ["message": errMsg])
        }

        bt.onData = { [weak self] chunk in
            self?.handleIncomingData(chunk)
        }

        bt.onDisconnected = { [weak self] reason in
            self?.handleDisconnected(reason: reason)
        }
    }

    public var isFlashing: Bool {
        fota.isInProgress
    }

    // MARK: - Initial Snapshot & Device List

    public static let appVersion = "1.1.0"
    public static let appVersionCode = 110
    public static let authorName = "Tsifrokayf"
    public static let repoUrl = "https://github.com/Tsifrokayf/GalaxyBudsLDACFlasher"
    public static let donateUrl = "https://pay.cloudtips.ru/p/d783fec6"

    public func emitEnvironment() {
        emit("environment", [
            "platform": "macos",
            "appVersion": Self.appVersion,
            "appVersionCode": Self.appVersionCode,
            "author": Self.authorName,
            "repoUrl": Self.repoUrl,
            "donateUrl": Self.donateUrl,
            "patcherAvailable": storage.patcherScriptURL != nil,
            "patcherModeLabel": storage.patcherScriptURL != nil ? "Патчер: GalaxyBudsLDAC (живая сборка Thumb-2)" : "Патчер: не найден (только готовые .bin)",
            "patcherPath": storage.patcherScriptURL?.path ?? "",
            "backupsDir": storage.backupsDir.path,
            "buildsDir": storage.buildsDir.path,
            "budsManagerRunning": BluetoothBridge.isGalaxyBudsManagerRunning()
        ])
    }

    public func sendInitialSnapshot() {
        let paired = bt.listPairedDevices()
        let backups = storage.listBackups()
        let prebuilt = storage.listPrebuiltLdacImages()
        emitEncodable("pairedDevices", paired)
        emitEncodable("deviceState", getDeviceState())
        emitEncodable("backups", backups)
        emitEncodable("prebuiltImages", prebuilt)
        emitEnvironment()
        checkForUpdates(manual: false)
    }

    public func checkForUpdates(manual: Bool) {
        let manifestURL = URL(string: "https://raw.githubusercontent.com/Tsifrokayf/GalaxyBudsLDACFlasher/main/updates.json?t=\(Int(Date().timeIntervalSince1970 / 60))")!
        let releaseAPI = URL(string: "https://api.github.com/repos/Tsifrokayf/GalaxyBudsLDACFlasher/releases/latest")!
        var req = URLRequest(url: manifestURL, timeoutInterval: 10)
        req.setValue("GalaxyBudsLDACFlasher/\(Self.appVersion) (macOS)", forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalCacheData

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            guard let self = self else { return }
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let remVer = (obj["version"] as? String) ?? Self.appVersion
                let remCode = (obj["versionCode"] as? Int) ?? 0
                let updatedAt = (obj["updated_at"] as? String) ?? ""
                let changelog = (obj["changelog"] as? [String]) ?? []
                let releaseUrl = (obj["release_url"] as? String) ?? "\(Self.repoUrl)/releases/latest"
                let platforms = obj["platforms"] as? [String: Any]
                let macObj = platforms?["macos"] as? [String: Any]
                let dlUrl = (macObj?["url"] as? String) ?? releaseUrl
                let fileName = (macObj?["file"] as? String) ?? ""
                let hasUpd = Self.isRemoteNewer(localVer: Self.appVersion, localCode: Self.appVersionCode, remVer: remVer, remCode: remCode)
                self.emit("updateStatus", [
                    "ok": true,
                    "manual": manual,
                    "hasUpdate": hasUpd,
                    "localVersion": Self.appVersion,
                    "remoteVersion": remVer,
                    "updatedAt": updatedAt,
                    "changelog": changelog,
                    "downloadUrl": dlUrl,
                    "releaseUrl": releaseUrl,
                    "fileName": fileName
                ])
                return
            }

            // Fallback: GitHub Releases API
            var req2 = URLRequest(url: releaseAPI, timeoutInterval: 10)
            req2.setValue("GalaxyBudsLDACFlasher/\(Self.appVersion) (macOS)", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: req2) { [weak self] data2, resp2, err2 in
                guard let self = self else { return }
                if let http2 = resp2 as? HTTPURLResponse, (200...299).contains(http2.statusCode),
                   let data2 = data2,
                   let rel = try? JSONSerialization.jsonObject(with: data2) as? [String: Any] {
                    let tag = ((rel["tag_name"] as? String) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
                    let remVer = tag.isEmpty ? Self.appVersion : tag
                    let htmlUrl = (rel["html_url"] as? String) ?? "\(Self.repoUrl)/releases/latest"
                    let pub = String(((rel["published_at"] as? String) ?? "").prefix(10))
                    let bodyLines = ((rel["body"] as? String) ?? "")
                        .components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " -*•\t")) }
                        .filter { !$0.isEmpty }
                    var dlUrl = htmlUrl
                    if let assets = rel["assets"] as? [[String: Any]] {
                        if let macAsset = assets.first(where: { (($0["name"] as? String) ?? "").lowercased().contains("macos") }),
                           let u = macAsset["browser_download_url"] as? String {
                            dlUrl = u
                        }
                    }
                    let hasUpd = Self.isRemoteNewer(localVer: Self.appVersion, localCode: Self.appVersionCode, remVer: remVer, remCode: 0)
                    self.emit("updateStatus", [
                        "ok": true,
                        "manual": manual,
                        "hasUpdate": hasUpd,
                        "localVersion": Self.appVersion,
                        "remoteVersion": remVer,
                        "updatedAt": pub,
                        "changelog": Array(bodyLines.prefix(6)),
                        "downloadUrl": dlUrl,
                        "releaseUrl": htmlUrl,
                        "fileName": ""
                    ])
                    return
                }
                let code = (resp2 as? HTTPURLResponse)?.statusCode ?? 0
                let msg = code == 404
                    ? "Релиз ещё не опубликован на GitHub (установлена локальная сборка v\(Self.appVersion))."
                    : "Не удалось проверить обновления (\(err2?.localizedDescription ?? "HTTP \(code)"))."
                self.emit("updateStatus", [
                    "ok": false,
                    "manual": manual,
                    "hasUpdate": false,
                    "localVersion": Self.appVersion,
                    "error": msg
                ])
            }.resume()
        }.resume()
    }

    private static func isRemoteNewer(localVer: String, localCode: Int, remVer: String, remCode: Int) -> Bool {
        if remCode > 0 && localCode > 0 { return remCode > localCode }
        let lp = localVer.split(separator: ".").compactMap { Int($0) }
        let rp = remVer.split(separator: ".").compactMap { Int($0) }
        for i in 0..<max(lp.count, rp.count) {
            let a = i < lp.count ? lp[i] : 0
            let b = i < rp.count ? rp[i] : 0
            if b != a { return b > a }
        }
        return false
    }

    public func refreshPairedDevices() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let paired = self.bt.listPairedDevices()
            self.emitEncodable("pairedDevices", paired)
            self.emitEnvironment()
        }
    }

    public func quitGalaxyBudsManager() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            _ = BluetoothBridge.terminateGalaxyBudsManager()
            Thread.sleep(forTimeInterval: 0.5)
            self.emitEnvironment()
            if BluetoothBridge.isGalaxyBudsManagerRunning() {
                self.emit("toast", ["kind": "error", "message": "Не удалось закрыть Galaxy Buds Manager автоматически. Закройте его вручную."])
            } else {
                self.emitLog("bt", "Galaxy Buds Manager закрыт, RFCOMM-канал свободен")
                self.emit("toast", ["kind": "success", "message": "Galaxy Buds Manager закрыт, можно подключаться"])
            }
        }
    }

    // MARK: - Bluetooth Connection & SPP Handshake

    public func connect(address: String, name: String) {
        guard !fota.isInProgress else {
            emit("toast", ["kind": "error", "message": "Невозможно переподключиться во время прошивки"])
            return
        }
        stopStatusPolling()
        spp.reset()

        stateQueue.sync {
            deviceState = LiveDeviceState()
            deviceState.connecting = true
            deviceState.address = address
            deviceState.name = name
            currentModel = BudsModelCode.fromBluetoothName(name) ?? .unknown
            applyModelFieldsLocked(currentModel)
        }
        emitEncodable("deviceState", getDeviceState())

        bt.connect(address: address) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let err):
                self.stateQueue.sync {
                    self.deviceState.connecting = false
                    self.deviceState.connected = false
                }
                self.emitEncodable("deviceState", self.getDeviceState())
                self.emitEnvironment()
                self.emitLog("error", err.localizedDescription)
                self.emit("toast", ["kind": "error", "message": err.localizedDescription])

            case .success(let detectedModel):
                self.stateQueue.sync {
                    self.deviceState.connecting = false
                    self.deviceState.connected = true
                    if detectedModel != .unknown {
                        self.currentModel = detectedModel
                        self.applyModelFieldsLocked(detectedModel)
                    }
                }
                self.emitEncodable("deviceState", self.getDeviceState())
                self.emitLog("bt", "SPP-сессия установлена, запрашиваем версию прошивки и телеметрию...")

                // Wait 150ms matching GalaxyBudsClient BluetoothImpl.OnRfcommConnected before querying
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    self?.performInitialQueries()
                    self?.startStatusPolling()
                }
            }
        }
    }

    public func disconnect() {
        if fota.isInProgress {
            fota.cancel()
        }
        stopStatusPolling()
        bt.disconnect(silent: false)
        stateQueue.sync {
            deviceState.connected = false
            deviceState.connecting = false
        }
        emitEncodable("deviceState", getDeviceState())
        emitLog("bt", "Отключено от наушников")
    }

    @discardableResult
    private func sendTrackedFrame(_ frame: SppFrame) -> Bool {
        emitSppTrace(dir: "tx", frame: frame)
        return bt.sendData(frame.encode())
    }

    private func emitSppTrace(dir: String, frame: SppFrame) {
        if frame.id == SppMsgId.fotaDownloadData.rawValue {
            if dir == "tx" { return }
            let isNak = frame.payload.count >= 4 && (frame.payload[3] & 0x80) != 0
            let off = frame.payload.count >= 4
                ? (Int(frame.payload[0]) | (Int(frame.payload[1]) << 8) | (Int(frame.payload[2]) << 16) | (Int(frame.payload[3] & 0x7F) << 24))
                : -1
            if !isNak && off != 0 { return }
        }
        let maxBytes = frame.id == SppMsgId.fotaDownloadData.rawValue ? 16 : 128
        let shown = frame.payload.prefix(maxBytes)
        var hex = shown.map { String(format: "%02X", $0) }.joined(separator: " ")
        if frame.payload.count > maxBytes {
            hex += " ... (+\(frame.payload.count - maxBytes) B)"
        }
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        emit("sppTrace", [
            "time": df.string(from: Date()),
            "dir": dir,
            "id": Int(frame.id),
            "idHex": String(format: "0x%02X", frame.id),
            "isResponse": frame.type == .response,
            "len": frame.payload.count,
            "hex": hex
        ])
    }

    public func requestDebugSnapshot() {
        guard bt.isConnected, !fota.isInProgress else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self, self.bt.isConnected, !self.fota.isInProgress else { return }
            self.emitLog("spp", "Запрос расширенной диагностики наушников (SKU / Версия / Все данные / S/N)...")
            let ids: [SppMsgId] = [
                .debugSku, .debugGetVersion, .debugGetAllData,
                .debugBuildInfo, .debugSerialNumber, .versionInfo,
                .fotaDeviceInfoSwVersion
            ]
            for mid in ids {
                if !self.bt.isConnected || self.fota.isInProgress { break }
                _ = self.sendTrackedFrame(SppFrame(msgId: mid, type: .request))
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    private func performInitialQueries() {
        guard bt.isConnected else { return }
        _ = sendTrackedFrame(BudsMessageDecoders.makeManagerInfoRequest())
        Thread.sleep(forTimeInterval: 0.08)
        _ = sendTrackedFrame(SppFrame(msgId: .debugSku, type: .request))
        Thread.sleep(forTimeInterval: 0.06)
        _ = sendTrackedFrame(SppFrame(msgId: .debugGetAllData, type: .request))
        Thread.sleep(forTimeInterval: 0.06)
        _ = sendTrackedFrame(SppFrame(msgId: .debugBuildInfo, type: .request))
        Thread.sleep(forTimeInterval: 0.06)
        _ = sendTrackedFrame(SppFrame(msgId: .debugSerialNumber, type: .request))
        Thread.sleep(forTimeInterval: 0.06)
        _ = sendTrackedFrame(SppFrame(msgId: .versionInfo, type: .request))
        Thread.sleep(forTimeInterval: 0.06)
        _ = sendTrackedFrame(SppFrame(msgId: .fotaDeviceInfoSwVersion, type: .request))
    }

    private func startStatusPolling() {
        stopStatusPolling()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 8, repeating: 8)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.bt.isConnected, !self.fota.isInProgress else { return }
            _ = self.bt.sendData(SppFrame(msgId: .debugGetAllData, type: .request).encode())
        }
        timer.resume()
        pollTimer = timer
    }

    private func stopStatusPolling() {
        pollTimer?.cancel()
        pollTimer = nil
    }

    private func handleDisconnected(reason: String) {
        stopStatusPolling()
        fota.handleDisconnected()
        stateQueue.sync {
            deviceState.connected = false
            deviceState.connecting = false
        }
        emitEncodable("deviceState", getDeviceState())
        emitLog("bt", "Отключено: \(reason)")
    }

    private func handleIncomingData(_ chunk: Data) {
        let frames = spp.feed(chunk)
        for frame in frames {
            emitSppTrace(dir: "rx", frame: frame)
            guard let msgId = SppMsgId(rawValue: frame.id) else { continue }
            switch msgId {
            case .fotaOpen, .fotaControl, .fotaDownloadData, .fotaUpdate, .fotaResult:
                fota.handleIncomingFrame(frame)

            case .statusUpdated:
                if let st = BudsMessageDecoders.decodeStatusUpdate(frame.payload) {
                    applyStatusUpdate(st)
                }

            case .extendedStatusUpdated:
                let m = stateQueue.sync { currentModel }
                if let st = BudsMessageDecoders.decodeExtendedStatusUpdate(frame.payload, model: m) {
                    applyStatusUpdate(st)
                }

            case .debugSku:
                let (l, r, m) = BudsMessageDecoders.decodeSku(frame.payload)
                if let m = m {
                    stateQueue.sync {
                        self.currentModel = m
                        self.applyModelFieldsLocked(m)
                    }
                    emitEncodable("deviceState", getDeviceState())
                }
                if !l.isEmpty || !r.isEmpty {
                    emitLog("spp", "SKU: L=\(l) R=\(r)")
                }

            case .debugGetAllData:
                let m = stateQueue.sync { currentModel }
                if let dbg = BudsMessageDecoders.decodeDebugGetAllData(frame.payload, model: m) {
                    var changed = false
                    stateQueue.sync {
                        if !dbg.hwVersion.isEmpty && deviceState.hwVersion != dbg.hwVersion {
                            deviceState.hwVersion = dbg.hwVersion
                            changed = true
                        }
                        if !dbg.swVersion.isEmpty && deviceState.swVersion != dbg.swVersion {
                            deviceState.swVersion = dbg.swVersion
                            changed = true
                        }
                        if let dm = dbg.detectedModel, dm != .unknown && currentModel != dm {
                            currentModel = dm
                            applyModelFieldsLocked(dm)
                            changed = true
                        }
                    }
                    if changed {
                        emitLog("spp", "Устройство: \(dbg.swVersion) (\(dbg.hwVersion))")
                        emitEncodable("deviceState", getDeviceState())
                    }
                }

            case .debugBuildInfo:
                let s = BudsMessageDecoders.decodeAsciiPayload(frame.payload)
                if !s.isEmpty {
                    stateQueue.sync {
                        deviceState.buildInfo = s
                        if let m = BudsModelCode.fromFirmwareOrSku(s), currentModel == .unknown {
                            currentModel = m
                            applyModelFieldsLocked(m)
                        }
                    }
                    emitEncodable("deviceState", getDeviceState())
                }

            case .debugSerialNumber:
                if let (l, r) = BudsMessageDecoders.decodeSerialNumbers(frame.payload) {
                    stateQueue.sync {
                        deviceState.serialLeft = l
                        deviceState.serialRight = r
                    }
                    emitEncodable("deviceState", getDeviceState())
                }

            case .fotaDeviceInfoSwVersion:
                let ver = BudsMessageDecoders.decodeAsciiPayload(frame.payload)
                if !ver.isEmpty {
                    stateQueue.sync {
                        deviceState.swVersion = ver
                        if let m = BudsModelCode.fromFirmwareOrSku(ver) {
                            currentModel = m
                            applyModelFieldsLocked(m)
                        }
                    }
                    emitLog("spp", "FOTA SW Version: \(ver)")
                    emitEncodable("deviceState", getDeviceState())
                }

            default:
                break
            }
        }
    }

    private func applyStatusUpdate(_ st: BudsMessageDecoders.StatusFields) {
        stateQueue.sync {
            deviceState.batteryLeft = st.batteryL
            deviceState.batteryRight = st.batteryR
            deviceState.batteryCase = st.batteryCase
            deviceState.isCoupled = st.isCoupled
            deviceState.placementLeft = st.placementL
            deviceState.placementRight = st.placementR
            deviceState.chargingLeft = st.chargingL
            deviceState.chargingRight = st.chargingR
            deviceState.chargingCase = st.chargingCase
        }
        emitEncodable("deviceState", getDeviceState())
    }

    private func applyModelFieldsLocked(_ m: BudsModelCode) {
        deviceState.modelCode = m.rawValue
        deviceState.modelDisplayName = m.displayName
        deviceState.chipName = m.chipName
        deviceState.isLdacSupported = m.isLdacSupported
        deviceState.isHardwareTested = m.isHardwareTested
        deviceState.stockMaxVolumeDb = m.stockMaxVolumeDb
    }

    public func getDeviceState() -> LiveDeviceState {
        stateQueue.sync { deviceState }
    }

    // MARK: - High-Level Workflows

    /// Step A: Backup connected device's exact stock firmware
    public func backupCurrentStock(completion: ((Result<BackupMetadata, Error>) -> Void)? = nil) {
        let st = getDeviceState()
        guard let model = BudsModelCode(rawValue: st.modelCode), model.isLdacSupported else {
            let msg = "Подключите поддерживаемые Galaxy Buds (R510 / R420 / R530 / R540 / R630 / R640) для автобекапа стока."
            emit("toast", ["kind": "error", "message": msg])
            completion?(.failure(NSError(domain: "BudsCtrl", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])))
            return
        }
        storage.downloadStockBackup(model: model, requestedFwVersion: st.swVersion, device: st) { [weak self] res in
            guard let self = self else { return }
            switch res {
            case .success(let meta):
                self.emitEncodable("backups", self.storage.listBackups())
                self.emit("backupReady", [
                    "id": meta.id,
                    "fileName": meta.fileName,
                    "fwVersion": meta.fwVersion,
                    "filePath": meta.filePath,
                    "sha256": meta.sha256
                ])
                completion?(.success(meta))
            case .failure(let err):
                self.emitLog("error", err.localizedDescription)
                self.emit("toast", ["kind": "error", "message": err.localizedDescription])
                completion?(.failure(err))
            }
        }
    }

    /// Step B: Auto pipeline -> Backup Stock -> Compile Custom (Codecs + DAC Volume) -> Ready/Flash
    public func prepareAutoLdacBuild(
        optLevel: String = "auto",
        codecs: [String] = ["ldac", "aptx_hd", "aptx"],
        volumeBoostDb: Double = 0.0
    ) {
        let st = getDeviceState()
        guard let model = BudsModelCode(rawValue: st.modelCode), model.isLdacSupported else {
            emit("pipelineError", ["message": "Подключите поддерживаемые Galaxy Buds для автоматической сборки прошивки."])
            return
        }
        emit("pipelineStep", ["phase": "backup", "message": "Подготовка бэкапа стоковой прошивки \(st.swVersion)...", "percent": 10])
        storage.downloadStockBackup(model: model, requestedFwVersion: st.swVersion, device: st) { [weak self] res in
            guard let self = self else { return }
            switch res {
            case .failure(let err):
                self.emit("pipelineError", ["message": err.localizedDescription])
            case .success(let backup):
                self.emitEncodable("backups", self.storage.listBackups())
                self.storage.buildLdacFirmware(
                    stockURL: URL(fileURLWithPath: backup.filePath),
                    optLevel: optLevel,
                    codecs: codecs,
                    volumeBoostDb: volumeBoostDb
                ) { [weak self] patchRes in
                    guard let self = self else { return }
                    switch patchRes {
                    case .failure(let err):
                        self.emit("pipelineError", ["message": err.localizedDescription])
                    case .success(let built):
                        self.emitEncodable("prebuiltImages", self.storage.listPrebuiltLdacImages())
                        self.emitEncodable("autoBuildReady", [
                            "backupPath": backup.filePath,
                            "backupVersion": backup.fwVersion,
                            "backupSha256": backup.sha256,
                            "builtPath": built.path,
                            "builtFileName": built.fileName,
                            "builtFwVersion": built.fwVersion,
                            "builtCrc32": built.fotaCrc32,
                            "builtSize": "\(built.fileSize)",
                            "freeHeadroomKB": "\(built.freeHeadroomKB)",
                            "chip": built.chip,
                            "detectedCodecs": built.detectedCodecs.joined(separator: ", "),
                            "volumeBoostSummary": built.volumeBoostSummary
                        ])
                    }
                }
            }
        }
    }

    /// Step C: Pre-flight validated FOTA Flash (for both LDAC custom and Stock Restore!)
    public func startFlash(binPath: String, requireBackupFirst: Bool, isStockRestore: Bool) {
        let st = getDeviceState()
        guard st.connected && bt.isConnected else {
            emit("fotaError", ["message": "Наушники не подключены по Bluetooth."])
            return
        }
        guard !fota.isInProgress else {
            emit("fotaError", ["message": "Прошивка уже выполняется."])
            return
        }

        // Parse & verify target binary strictly before touching Bluetooth
        let binURL = URL(fileURLWithPath: binPath)
        let fotaBin: FotaBinary
        do {
            let data = try Data(contentsOf: binURL)
            fotaBin = try FotaBinary(data: data, fileName: binURL.lastPathComponent)
        } catch {
            emit("fotaError", ["message": "Файл прошивки повреждён: \(error.localizedDescription)"])
            return
        }

        // Safety Guard 1: Model match check (prevents cross-model bricking!)
        if let connModel = BudsModelCode(rawValue: st.modelCode), connModel != .unknown {
            if fotaBin.detectedModel != .unknown && fotaBin.detectedModel != connModel {
                emit("fotaError", [
                    "message": "ОСТАНОВЛЕНО: прошивка предназначена для \(fotaBin.detectedModel.displayName) (\(fotaBin.detectedModel.rawValue)), а подключены \(connModel.displayName) (\(connModel.rawValue))."
                ])
                return
            }
        }

        // Safety Guard 2: Refuse signed BES firmware for custom builds
        if (fotaBin.isLdacPatched || !isStockRestore) && fotaBin.bootFlag != 0 {
            emit("fotaError", [
                "message": String(format: "ОСТАНОВЛЕНО: у кастомного образа ненулевой флаг Secure Boot (0x%04X).", fotaBin.bootFlag)
            ])
            return
        }

        // Safety Guard 3: Coupled check (if telemetry already arrived)
        if st.batteryLeft >= 0 && st.batteryRight >= 0 && !st.isCoupled {
            emit("fotaError", [
                "message": "Наушники не связаны друг с другом (L+R). Достаньте оба наушника из кейса или держите кейс открытым с обоими наушниками."
            ])
            return
        }

        // Safety Guard 4: Critical battery threshold (< 15%)
        if (st.batteryLeft >= 0 && st.batteryLeft < 15) || (st.batteryRight >= 0 && st.batteryRight < 15) {
            emit("fotaError", [
                "message": "Заряд одного из наушников ниже 15% (L: \(st.batteryLeft)%, R: \(st.batteryRight)%). Зарядите наушники перед прошивкой."
            ])
            return
        }

        // Safety Guard 5: Auto-backup current stock before flashing custom LDAC!
        if requireBackupFirst && !isStockRestore,
           let model = BudsModelCode(rawValue: st.modelCode), model.isLdacSupported {
            if storage.findExistingBackup(model: model, fwVersion: st.swVersion) == nil {
                emitLog("backup", "Перед прошивкой кастома автоматически сохраняем сток \(st.swVersion)...")
                storage.downloadStockBackup(model: model, requestedFwVersion: st.swVersion, device: st) { [weak self] res in
                    guard let self = self else { return }
                    switch res {
                    case .success:
                        self.emitEncodable("backups", self.storage.listBackups())
                        self.fota.start(binary: fotaBin)
                    case .failure(let err):
                        self.emit("fotaError", [
                            "message": "Автобекап стока не удался (\(err.localizedDescription)). Скачайте или импортируйте сток в разделе «Бэкапы» перед прошивкой."
                        ])
                    }
                }
                return
            }
        }

        fota.start(binary: fotaBin)
    }

    public func cancelFlash() {
        fota.cancel()
        // Reconnect cleanly matching GalaxyBudsClient FirmwareTransferManager.Cancel()
        let st = getDeviceState()
        bt.disconnect(silent: true)
        if !st.address.isEmpty {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.connect(address: st.address, name: st.name)
            }
        }
    }

    // MARK: - Helpers

    private func emitLog(_ level: String, _ message: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        emit("log", ["time": df.string(from: Date()), "level": level, "message": message])
    }

    private func emit(_ event: String, _ payload: Any) {
        onEmitEvent?(event, payload)
    }

    private func emitEncodable<T: Encodable>(_ event: String, _ value: T) {
        guard let data = try? JSONEncoder().encode(value),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return }
        onEmitEvent?(event, obj)
    }
}
