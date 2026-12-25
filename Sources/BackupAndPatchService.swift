import Foundation
import CryptoKit

public final class BackupAndPatchService {
    public let appSupportDir: URL
    public let backupsDir: URL
    public let buildsDir: URL
    public let diagnosticsDir: URL
    public let patcherScriptURL: URL?
    public let prebuiltOutDir: URL?

    public var onLog: ((String, String) -> Void)?
    public var onPipelineStep: ((String, String, Int) -> Void)? // (phase, message, percent)

    private let fm = FileManager.default
    private let session: URLSession

    public init() {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("GalaxyBudsLDACFlasher", isDirectory: true)
        self.appSupportDir = base
        self.backupsDir = base.appendingPathComponent("backups", isDirectory: true)
        self.buildsDir = base.appendingPathComponent("builds", isDirectory: true)
        self.diagnosticsDir = base.appendingPathComponent("diagnostics", isDirectory: true)
        try? fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: buildsDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: diagnosticsDir, withIntermediateDirectories: true)

        // Locate buds_ldac_patcher.py (inside app bundle Resources first, then local repo/sibling)
        var foundScript: URL? = nil
        var foundOut: URL? = nil
        var candidates = [URL]()
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("GalaxyBudsLDAC/buds_ldac_patcher.py"))
        }
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        candidates.append(execDir.appendingPathComponent("../Resources/GalaxyBudsLDAC/buds_ldac_patcher.py").standardized)
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("patcher/buds_ldac_patcher.py").standardized)
        candidates.append(cwd.appendingPathComponent("../GalaxyBudsLDAC/buds_ldac_patcher.py").standardized)

        for c in candidates {
            if fm.fileExists(atPath: c.path) {
                foundScript = c
                let outCand = c.deletingLastPathComponent().appendingPathComponent("out", isDirectory: true)
                if fm.fileExists(atPath: outCand.path) {
                    foundOut = outCand
                }
                break
            }
        }
        self.patcherScriptURL = foundScript
        self.prebuiltOutDir = foundOut

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 120
        cfg.httpAdditionalHeaders = ["User-Agent": "GalaxyBudsLDACFlasher/1.0"]
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - Backup Vault Management

    public func listBackups() -> [BackupMetadata] {
        guard let items = try? fm.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil) else {
            return []
        }
        var results = [BackupMetadata]()
        let decoder = JSONDecoder()
        for url in items where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let meta = try? decoder.decode(BackupMetadata.self, from: data) else { continue }
            if fm.fileExists(atPath: meta.filePath) {
                results.append(meta)
            }
        }
        return results.sorted { $0.createdAt > $1.createdAt }
    }

    public func findExistingBackup(model: BudsModelCode, fwVersion: String) -> BackupMetadata? {
        let all = listBackups()
        if !fwVersion.isEmpty {
            if let exact = all.first(where: { $0.modelCode == model.rawValue && $0.fwVersion.caseInsensitiveCompare(fwVersion) == .orderedSame }) {
                return exact
            }
        }
        return nil
    }

    public func deleteBackup(id: String) -> Bool {
        let all = listBackups()
        guard let target = all.first(where: { $0.id == id }) else { return false }
        try? fm.removeItem(atPath: target.filePath)
        let jsonPath = URL(fileURLWithPath: target.filePath).deletingPathExtension().appendingPathExtension("json")
        try? fm.removeItem(at: jsonPath)
        onLog?("backup", "Удалён бэкап \(target.fileName)")
        return true
    }

    public func importStockBackup(from sourceURL: URL, device: LiveDeviceState?) throws -> BackupMetadata {
        let data = try Data(contentsOf: sourceURL)
        let parsed = try FotaBinary(data: data, fileName: sourceURL.lastPathComponent)
        if parsed.isLdacPatched {
            throw Self.err("Выбранный файл уже содержит кастомные кодеки (\(parsed.detectedCodecs.joined(separator: ", "))). Для резервной копии нужен оригинальный стоковый .bin.")
        }
        guard parsed.detectedModel != .unknown else {
            throw Self.err("Не удалось определить модель Galaxy Buds по файлу \(sourceURL.lastPathComponent).")
        }
        return try saveStockDataToVault(
            data: data,
            parsed: parsed,
            sourceLabel: "Локальный импорт (\(sourceURL.lastPathComponent))",
            device: device
        )
    }

    private func saveStockDataToVault(
        data: Data,
        parsed: FotaBinary,
        sourceLabel: String,
        device: LiveDeviceState?
    ) throws -> BackupMetadata {
        let model = parsed.detectedModel
        let ver = parsed.fwVersion.isEmpty ? "UNKNOWN" : parsed.fwVersion
        let safeName = "\(model.rawValue)_\(ver)_stock.bin"
        let dstBin = backupsDir.appendingPathComponent(safeName)
        let dstJson = backupsDir.appendingPathComponent("\(model.rawValue)_\(ver)_stock.json")

        try data.write(to: dstBin, options: .atomic)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let meta = BackupMetadata(
            id: "\(model.rawValue)_\(ver)",
            modelCode: model.rawValue,
            modelDisplayName: model.displayName,
            fwVersion: ver,
            fileName: safeName,
            filePath: dstBin.path,
            fileSize: data.count,
            sha256: parsed.sha256Hex,
            fotaCrc32: String(format: "0x%08x", parsed.trailerCrc32),
            createdAt: iso.string(from: Date()),
            source: sourceLabel,
            deviceAddress: device?.address ?? "",
            serialLeft: device?.serialLeft ?? "",
            serialRight: device?.serialRight ?? "",
            isVerified: true
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(meta).write(to: dstJson, options: .atomic)
        onLog?("backup", "Сохранён верифицированный бэкап стока: \(safeName) (SHA256 \(meta.sha256.prefix(12))..., CRC32 \(meta.fotaCrc32))")
        return meta
    }

    // MARK: - Remote Stock Firmware Archive (GitHub + fw.timschneeberger.me fallback)

    public func listRemoteArchive(model: BudsModelCode, completion: @escaping (Result<[RemoteArchiveEntry], Error>) -> Void) {
        let apiURL = URL(string: "https://api.github.com/repos/timschneeb/galaxy-buds-firmware-archive/contents/\(model.archiveFolder)")!
        onLog?("backup", "Запрос списка стоковых прошивок \(model.displayName) (\(model.rawValue))...")

        session.dataTask(with: apiURL) { [weak self] data, resp, error in
            if let error = error {
                completion(.failure(Self.err("Ошибка сети при запросе архива прошивок: \(error.localizedDescription)")))
                return
            }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200, let data = data else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                completion(.failure(Self.err("Архив прошивок вернул HTTP \(code) для \(model.rawValue)")))
                return
            }
            struct GhItem: Decodable {
                let name: String
                let size: Int
                let download_url: String?
            }
            do {
                let items = try JSONDecoder().decode([GhItem].self, from: data)
                let rx = try NSRegularExpression(pattern: "(R510|R420|R530|R540|R630|R640)XX[EU][0-9][A-Z0-9]{4}")
                let entries: [RemoteArchiveEntry] = items
                    .filter { $0.name.lowercased().hasSuffix(".bin") }
                    .compactMap { it in
                        guard let dl = it.download_url else { return nil }
                        let ns = NSRange(it.name.startIndex..., in: it.name)
                        var ver = it.name.replacingOccurrences(of: "FOTA_", with: "").replacingOccurrences(of: ".bin", with: "")
                        if let m = rx.firstMatch(in: it.name, range: ns), let r = Range(m.range, in: it.name) {
                            ver = String(it.name[r])
                        }
                        return RemoteArchiveEntry(
                            modelCode: model.rawValue,
                            fwVersion: ver,
                            fileName: it.name,
                            size: it.size,
                            downloadUrl: dl
                        )
                    }
                    .sorted { $0.fwVersion > $1.fwVersion }
                self?.onLog?("backup", "Найдено \(entries.count) официальных сборок для \(model.rawValue)")
                completion(.success(entries))
            } catch {
                completion(.failure(Self.err("Не удалось разобрать ответ архива: \(error.localizedDescription)")))
            }
        }.resume()
    }

    public func downloadStockBackup(
        model: BudsModelCode,
        requestedFwVersion: String,
        device: LiveDeviceState?,
        completion: @escaping (Result<BackupMetadata, Error>) -> Void
    ) {
        // 1. Instant hit if exact stock backup already exists in vault
        if let existing = findExistingBackup(model: model, fwVersion: requestedFwVersion),
           let data = try? Data(contentsOf: URL(fileURLWithPath: existing.filePath)),
           let parsed = try? FotaBinary(data: data, fileName: existing.fileName),
           parsed.sha256Hex == existing.sha256 {
            onLog?("backup", "Верифицированный бэкап \(existing.fileName) уже есть в хранилище (SHA256 OK)")
            onPipelineStep?("backup", "Бэкап стока \(existing.fwVersion) проверен в локальном хранилище", 100)
            completion(.success(existing))
            return
        }

        // 2. Check optional local stock cache directory if exact file exists locally
        var localSearchDirs = [URL]()
        if let envDir = ProcessInfo.processInfo.environment["BUDS_STOCK_CACHE_DIR"], !envDir.isEmpty {
            localSearchDirs.append(URL(fileURLWithPath: envDir))
        }
        if let patcherDir = patcherScriptURL?.deletingLastPathComponent() {
            localSearchDirs.append(patcherDir.appendingPathComponent("stock", isDirectory: true))
        }
        if !requestedFwVersion.isEmpty {
            for dir in localSearchDirs {
                let cand = dir.appendingPathComponent("FOTA_\(requestedFwVersion).bin")
                if fm.fileExists(atPath: cand.path),
                   let data = try? Data(contentsOf: cand),
                   let parsed = try? FotaBinary(data: data, fileName: cand.lastPathComponent),
                   !parsed.isLdacPatched {
                    do {
                        onPipelineStep?("backup", "Копирование и проверка локального стока \(requestedFwVersion)...", 60)
                        let saved = try saveStockDataToVault(data: data, parsed: parsed, sourceLabel: "Локальный кэш", device: device)
                        onPipelineStep?("backup", "Бэкап стока \(saved.fwVersion) сохранён и проверен", 100)
                        completion(.success(saved))
                        return
                    } catch {
                        // Fall through to remote
                    }
                }
            }
        }

        // 3. Query GitHub official archive and download exact version (or latest if current version is unlisted)
        onPipelineStep?("backup", "Поиск официального стока \(requestedFwVersion.isEmpty ? model.rawValue : requestedFwVersion) в архиве...", 15)
        listRemoteArchive(model: model) { [weak self] res in
            guard let self = self else { return }
            switch res {
            case .failure(let err):
                // Fallback direct URL to fw.timschneeberger.me if exact version known
                if !requestedFwVersion.isEmpty,
                   let fallbackUrl = URL(string: "https://fw.timschneeberger.me/v3/firmware/download/\(requestedFwVersion)") {
                    self.downloadBinary(from: fallbackUrl, model: model, sourceLabel: "fw.timschneeberger.me", device: device, completion: completion)
                } else {
                    completion(.failure(err))
                }
            case .success(let entries):
                guard !entries.isEmpty else {
                    completion(.failure(Self.err("В архиве не найдено ни одной прошивки для \(model.rawValue)")))
                    return
                }
                let chosen: RemoteArchiveEntry
                if !requestedFwVersion.isEmpty,
                   let exact = entries.first(where: { $0.fwVersion.caseInsensitiveCompare(requestedFwVersion) == .orderedSame }) {
                    chosen = exact
                } else {
                    chosen = entries[0]
                    if !requestedFwVersion.isEmpty {
                        self.onLog?("warn", "Точная сборка \(requestedFwVersion) отсутствует в архиве - скачиваем последний официальный сток \(chosen.fwVersion)")
                    }
                }
                guard let url = URL(string: chosen.downloadUrl) else {
                    completion(.failure(Self.err("Некорректный URL загрузки прошивки")))
                    return
                }
                self.downloadBinary(
                    from: url,
                    model: model,
                    sourceLabel: "galaxy-buds-firmware-archive (\(chosen.fileName))",
                    device: device,
                    completion: completion
                )
            }
        }
    }

    public func downloadSpecificArchiveEntry(
        entry: RemoteArchiveEntry,
        device: LiveDeviceState?,
        completion: @escaping (Result<BackupMetadata, Error>) -> Void
    ) {
        guard let url = URL(string: entry.downloadUrl),
              let model = BudsModelCode(rawValue: entry.modelCode) else {
            completion(.failure(Self.err("Некорректная запись архива")))
            return
        }
        downloadBinary(
            from: url,
            model: model,
            sourceLabel: "galaxy-buds-firmware-archive (\(entry.fileName))",
            device: device,
            completion: completion
        )
    }

    private func downloadBinary(
        from url: URL,
        model: BudsModelCode,
        sourceLabel: String,
        device: LiveDeviceState?,
        completion: @escaping (Result<BackupMetadata, Error>) -> Void
    ) {
        onLog?("backup", "Скачивание стока: \(url.lastPathComponent)...")
        onPipelineStep?("backup", "Скачивание официального стока \(url.lastPathComponent)...", 40)

        session.dataTask(with: url) { [weak self] data, resp, error in
            guard let self = self else { return }
            if let error = error {
                completion(.failure(Self.err("Не удалось скачать сток: \(error.localizedDescription)")))
                return
            }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200, let data = data, data.count > 100_000 else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                completion(.failure(Self.err("Сервер вернул HTTP \(code) при скачивании стока")))
                return
            }
            do {
                self.onPipelineStep?("backup", "Проверка контейнера FOTA и CRC32...", 85)
                let parsed = try FotaBinary(data: data, fileName: url.lastPathComponent)
                let saved = try self.saveStockDataToVault(data: data, parsed: parsed, sourceLabel: sourceLabel, device: device)
                self.onPipelineStep?("backup", "Бэкап стока \(saved.fwVersion) сохранён и верифицирован", 100)
                completion(.success(saved))
            } catch {
                completion(.failure(Self.err("Скачанный сток не прошёл проверку целостности: \(error.localizedDescription)")))
            }
        }.resume()
    }

    // MARK: - Firmware Inspection & LDAC Patching (invokes GalaxyBudsLDAC/buds_ldac_patcher.py)

    public func listPrebuiltLdacImages() -> [FirmwareInspectResult] {
        var urls = [URL]()
        for dir in [buildsDir, prebuiltOutDir].compactMap({ $0 }) {
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                urls.append(contentsOf: items.filter { $0.pathExtension == "bin" })
            }
        }
        var seen = Set<String>()
        var res = [FirmwareInspectResult]()
        for u in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if seen.contains(u.path) { continue }
            seen.insert(u.path)
            if let info = try? inspectFirmwareFast(at: u) {
                res.append(info)
            }
        }
        return res
    }

    public func inspectFirmwareFast(at url: URL) throws -> FirmwareInspectResult {
        let data = try Data(contentsOf: url)
        do {
            let parsed = try FotaBinary(data: data, fileName: url.lastPathComponent)
            let isBes = parsed.segments.count == 1 && parsed.bootMagic == 0xFFFFFFFF
            let isUnsigned = isBes && parsed.bootFlag == 0
            let model = parsed.detectedModel

            // Extract chip, subsystem & free Flash headroom from BES ASCII trailer if present
            var chip = model.chipName
            var chipSubsys = ""
            var trailerParts = [String]()
            var freeKB = 0.0
            if let seg0 = parsed.segments.first {
                let tailData = seg0.rawData.suffix(min(seg0.rawData.count, 4096))
                if let tr = String(data: tailData, encoding: .isoLatin1) {
                    if let cm = Self.regexFirst("CHIP=([^\\r\\n\\x00]+)", in: tr) {
                        chip = cm.trimmingCharacters(in: .whitespaces)
                        trailerParts.append("CHIP=\(chip)")
                    }
                    if let cs = Self.regexFirst("CHIP_SUBSYS=([^\\r\\n\\x00]+)", in: tr) {
                        chipSubsys = cs.trimmingCharacters(in: .whitespaces)
                        trailerParts.append("CHIP_SUBSYS=\(chipSubsys)")
                        if !chipSubsys.isEmpty {
                            chip = "\(chip) (\(chipSubsys))"
                        }
                    }
                    for key in ["KERNEL", "OTA_CODE_OFFSET", "OTA_REMAP_OFFSET", "ACTUAL_FLASH_REMAP_SIZE", "REV_INFO", "BUILD_DATE"] {
                        if let v = Self.regexFirst("\(key)=([^\\r\\n\\x00]+)", in: tr) {
                            trailerParts.append("\(key)=\(v.trimmingCharacters(in: .whitespaces))")
                        }
                    }
                    let co = Self.parseHexTag("OTA_CODE_OFFSET", in: tr) ?? 0x20000
                    let ro = Self.parseHexTag("OTA_REMAP_OFFSET", in: tr) ?? 0x700000
                    var limit = ro - co
                    if let rsz = Self.regexFirst("ACTUAL_FLASH_REMAP_SIZE=([^\\r\\n\\x00]+)", in: tr) {
                        let s = rsz.trimmingCharacters(in: .whitespaces)
                        if s.contains("-") {
                            let parts = s.split(separator: "-")
                            if parts.count == 2,
                               let a = Int(parts[0].replacingOccurrences(of: "0x", with: ""), radix: 16),
                               let b = Int(parts[1].replacingOccurrences(of: "0x", with: ""), radix: 16) {
                                limit = a - b
                            }
                        } else if s.hasPrefix("0x"), let v = Int(s.dropFirst(2), radix: 16) {
                            limit = v
                        }
                    }
                    freeKB = (Double(limit - seg0.rawData.count) / 1024.0 * 10).rounded() / 10
                }
            }
            let trailerSummary = trailerParts.joined(separator: " | ")

            // Read optional sibling JSON build report (for DAC volume boost metadata)
            var volSummary = ""
            var isVolumePatched = false
            let siblingJson = url.deletingPathExtension().appendingPathExtension("json")
            if let jData = try? Data(contentsOf: siblingJson),
               let obj = try? JSONSerialization.jsonObject(with: jData) as? [String: Any],
               let vb = obj["volume_boost"] as? [String: Any],
               let boostDb = (vb["boost_db"] as? Double) ?? (vb["boost_db"] as? NSNumber)?.doubleValue,
               boostDb > 0.01 {
                isVolumePatched = true
                let sMax = (vb["stock_max_db"] as? Double) ?? (vb["stock_max_db"] as? NSNumber)?.doubleValue ?? model.stockMaxVolumeDb
                let pMax = (vb["patched_max_db"] as? Double) ?? (vb["patched_max_db"] as? NSNumber)?.doubleValue ?? min(6.0, sMax + boostDb)
                volSummary = String(format: "+%.1f дБ (%+.1f -> %+.1f дБ)", boostDb, sMax, pMax)
            }

            let isCustom = parsed.isLdacPatched || isVolumePatched
            let codecsLabel = parsed.detectedCodecs.joined(separator: " + ")
            let compat = isUnsigned && model.isLdacSupported
            let statusMsg: String
            if isCustom {
                if !isUnsigned {
                    statusMsg = "Образ имеет ненулевой флаг подписи"
                } else if !parsed.detectedCodecs.isEmpty && isVolumePatched {
                    statusMsg = "Кастомный образ: \(codecsLabel), DAC \(volSummary)"
                } else if !parsed.detectedCodecs.isEmpty {
                    statusMsg = "Верифицированный образ: \(codecsLabel)"
                } else {
                    statusMsg = "Сток с усилением громкости DAC \(volSummary)"
                }
            } else if !isBes {
                statusMsg = "Неподдерживаемый формат прошивки (не BES)"
            } else if !isUnsigned {
                statusMsg = String(format: "ЗАБЛОКИРОВАНО: прошивка подписана (boot_struct.flag = 0x%04X)", parsed.bootFlag)
            } else if !model.isLdacSupported {
                statusMsg = "Модель \(model.displayName) не поддерживается патчером"
            } else {
                statusMsg = "Неподписанный сток BES, готов к патчингу или откату"
            }

            return FirmwareInspectResult(
                path: url.path,
                fileName: url.lastPathComponent,
                fileSize: data.count,
                validFota: true,
                magicHex: "0xCAFECAFE",
                segmentsCount: parsed.segments.count,
                fotaCrc32: String(format: "0x%08x", parsed.trailerCrc32),
                sha256: parsed.sha256Hex,
                detectedModel: model.rawValue,
                modelDisplayName: model.displayName,
                fwVersion: parsed.fwVersion,
                chip: chip,
                chipSubsys: chipSubsys,
                bootMagicHex: String(format: "0x%08X", parsed.bootMagic),
                isUnsigned: isUnsigned,
                bootFlagHex: String(format: "0x%04X", parsed.bootFlag),
                isLdacPatched: isCustom,
                detectedCodecs: parsed.detectedCodecs,
                volumeBoostSummary: volSummary,
                freeHeadroomKB: freeKB,
                trailerSummary: trailerSummary,
                patcherCompatible: compat,
                statusMessage: statusMsg
            )
        } catch {
            let magic = data.count >= 4 ? data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian } : 0
            return FirmwareInspectResult(
                path: url.path,
                fileName: url.lastPathComponent,
                fileSize: data.count,
                validFota: false,
                magicHex: String(format: "0x%08X", magic),
                segmentsCount: 0,
                fotaCrc32: "-",
                sha256: "-",
                detectedModel: "UNKNOWN",
                modelDisplayName: "Некорректный FOTA-файл",
                fwVersion: "",
                chip: "-",
                chipSubsys: "",
                bootMagicHex: "-",
                isUnsigned: false,
                bootFlagHex: "-",
                isLdacPatched: false,
                detectedCodecs: [],
                volumeBoostSummary: "",
                freeHeadroomKB: 0,
                trailerSummary: "",
                patcherCompatible: false,
                statusMessage: error.localizedDescription
            )
        }
    }

    public func buildLdacFirmware(
        stockURL: URL,
        optLevel: String = "auto",
        codecs: [String] = ["ldac", "aptx_hd", "aptx"],
        volumeBoostDb: Double = 0.0,
        completion: @escaping (Result<FirmwareInspectResult, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            guard let script = self.patcherScriptURL else {
                completion(.failure(Self.err("Не найден скрипт buds_ldac_patcher.py (проверьте каталог GalaxyBudsLDAC).")))
                return
            }

            let allowedOrder = ["ldac", "aptx_hd", "aptx"]
            let normalizedSet = Set(codecs.map { $0.lowercased().trimmingCharacters(in: .whitespaces) })
            let activeCodecs = allowedOrder.filter { normalizedSet.contains($0) }
            let clampedBoost = max(0.0, min(9.0, (volumeBoostDb * 2.0).rounded() / 2.0))

            if activeCodecs.isEmpty && clampedBoost < 0.05 {
                completion(.failure(Self.err("Выберите хотя бы один кодек или задайте усиление громкости DAC выше 0 дБ.")))
                return
            }

            let python = self.findPython3()
            let baseName = stockURL.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: "_stock", with: "")

            let codecSlug: String
            if activeCodecs == allowedOrder {
                codecSlug = "multicodec"
            } else if activeCodecs.isEmpty {
                codecSlug = "stock"
            } else {
                codecSlug = activeCodecs.joined(separator: "_")
            }
            let volSlug = clampedBoost >= 0.05 ? String(format: "_vol+%.1fdB", clampedBoost) : ""
            let outStem = "\(baseName)_\(codecSlug)\(volSlug)"
            let outBin = self.buildsDir.appendingPathComponent("\(outStem).bin")
            let outReport = self.buildsDir.appendingPathComponent("\(outStem).json")

            let codecsArg = activeCodecs.isEmpty ? "none" : activeCodecs.joined(separator: ",")
            let volArg = String(format: "%.1f", clampedBoost)

            self.onLog?("patcher", "Запуск патчера: \(stockURL.lastPathComponent) [codecs=\(codecsArg), vol=+\(volArg) dB] -> \(outBin.lastPathComponent)")
            let stepDesc = activeCodecs.isEmpty
                ? "Патчинг аппаратных таблиц громкости DAC (+\(volArg) дБ)..."
                : "Поиск сигнатур и компиляция Thumb-2 (\(activeCodecs.map { $0.uppercased() }.joined(separator: " + ")))..."
            self.onPipelineStep?("patch", stepDesc, 30)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: python)
            proc.arguments = [
                script.path, "patch", stockURL.path,
                "-o", outBin.path,
                "--opt", optLevel,
                "--codecs", codecsArg,
                "--volume-boost", volArg,
                "--report", outReport.path
            ]
            var env = ProcessInfo.processInfo.environment
            let existingPath = env["PATH"] ?? "/usr/bin:/bin"
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(existingPath)"
            proc.environment = env

            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe

            var outputLines = [String]()
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let d = handle.availableData
                guard !d.isEmpty, let txt = String(data: d, encoding: .utf8) else { return }
                for line in txt.components(separatedBy: .newlines) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    outputLines.append(line)
                    self?.onLog?("patcher", line)
                }
            }

            do {
                try proc.run()
                proc.waitUntilExit()
                pipe.fileHandleForReading.readabilityHandler = nil

                guard proc.terminationStatus == 0 else {
                    let tail = outputLines.suffix(4).joined(separator: " | ")
                    completion(.failure(Self.err("Патчер завершился с ошибкой (код \(proc.terminationStatus)): \(tail)")))
                    return
                }

                self.onPipelineStep?("patch", "Проверка собранного образа (CRC32 + строгий diff)...", 90)
                let info = try self.inspectFirmwareFast(at: outBin)
                guard info.validFota && info.isLdacPatched else {
                    completion(.failure(Self.err("Собранный образ не прошёл финальную валидацию.")))
                    return
                }
                self.onPipelineStep?("patch", "Образ готов (\(info.fileName))", 100)
                completion(.success(info))
            } catch {
                completion(.failure(Self.err("Не удалось запустить python3/buds_ldac_patcher.py: \(error.localizedDescription)")))
            }
        }
    }

    private func findPython3() -> String {
        for cand in ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"] {
            if fm.isExecutableFile(atPath: cand) { return cand }
        }
        return "/usr/bin/env"
    }

    private static func regexFirst(_ pattern: String, in text: String) -> String? {
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return nil }
        let r = NSRange(text.startIndex..., in: text)
        guard let m = rx.firstMatch(in: text, range: r), m.numberOfRanges >= 2,
              let g = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[g])
    }

    private static func parseHexTag(_ key: String, in text: String) -> Int? {
        guard let raw = regexFirst("\(key)=0x([0-9a-fA-F]+)", in: text) else { return nil }
        return Int(raw, radix: 16)
    }

    private static func err(_ msg: String) -> NSError {
        NSError(domain: "BudsBackupPatch", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}
