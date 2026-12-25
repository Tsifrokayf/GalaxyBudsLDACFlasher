import Cocoa
import WebKit
import UniformTypeIdentifiers

private struct RemoteArchivePayload: Encodable {
    let modelCode: String
    let entries: [RemoteArchiveEntry]
}

public final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private var window: NSWindow!
    private var webView: WKWebView!
    private let controller = FlasherController()
    private var uiReady = false

    public func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        setupWindow()

        controller.onEmitEvent = { [weak self] event, payload in
            self?.pushToWeb(event: event, payload: payload)
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        if controller.isFlashing {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Идёт передача прошивки на наушники"
            alert.informativeText = "Закрытие окна сейчас прервёт FOTA-сессию. Дождитесь завершения передачи или нажмите «Отменить прошивку»."
            alert.addButton(withTitle: "Остаться")
            alert.addButton(withTitle: "Прервать и закрыть")
            let resp = alert.runModal()
            if resp == .alertFirstButtonReturn {
                return false
            }
            controller.cancelFlash()
        }
        return true
    }

    private func setupWindow() {
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w: CGFloat = 1120
        let h: CGFloat = 740
        let rect = NSRect(
            x: screenFrame.midX - w / 2,
            y: screenFrame.midY - h / 2,
            width: w,
            height: h
        )

        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Galaxy Buds LDAC Flasher"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 900, height: 620)
        window.delegate = self

        let contentController = WKUserContentController()
        contentController.add(self, name: "bridge")

        let cfg = WKWebViewConfiguration()
        cfg.userContentController = contentController
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")

        webView = WKWebView(frame: window.contentView!.bounds, configuration: cfg)
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")

        window.contentView?.addSubview(webView)
        loadUI()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func loadUI() {
        var uiDir: URL? = nil
        if let res = Bundle.main.resourceURL {
            let cand = res.appendingPathComponent("ui", isDirectory: true)
            if FileManager.default.fileExists(atPath: cand.appendingPathComponent("index.html").path) {
                uiDir = cand
            }
        }
        if uiDir == nil {
            let devCand = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Resources/ui", isDirectory: true)
            if FileManager.default.fileExists(atPath: devCand.appendingPathComponent("index.html").path) {
                uiDir = devCand
            }
        }
        if let dir = uiDir {
            let idx = dir.appendingPathComponent("index.html")
            webView.loadFileURL(idx, allowingReadAccessTo: dir)
        } else {
            webView.loadHTMLString("<html><body><h1>UI resources not found</h1></body></html>", baseURL: nil)
        }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        uiReady = true
        controller.sendInitialSnapshot()
    }

    // MARK: - JS -> Swift Bridge
    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "bridge", let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }

        switch action {
        case "ready":
            uiReady = true
            controller.sendInitialSnapshot()

        case "refreshDevices":
            controller.refreshPairedDevices()

        case "connect":
            if let addr = body["address"] as? String {
                let name = (body["name"] as? String) ?? addr
                controller.connect(address: addr, name: name)
            }

        case "disconnect":
            controller.disconnect()

        case "quitBudsManager":
            controller.quitGalaxyBudsManager()

        case "backupCurrentStock":
            controller.backupCurrentStock()

        case "prepareAutoLdac":
            let opt = (body["opt"] as? String) ?? "auto"
            let codecs = (body["codecs"] as? [String]) ?? ["ldac", "aptx_hd", "aptx"]
            let vol = (body["volumeBoostDb"] as? Double) ?? ((body["volumeBoostDb"] as? NSNumber)?.doubleValue ?? 0.0)
            controller.prepareAutoLdacBuild(optLevel: opt, codecs: codecs, volumeBoostDb: vol)

        case "startFlash":
            if let path = body["path"] as? String {
                let reqBackup = (body["requireBackup"] as? Bool) ?? true
                let isRestore = (body["isStockRestore"] as? Bool) ?? false
                controller.startFlash(binPath: path, requireBackupFirst: reqBackup, isStockRestore: isRestore)
            }

        case "cancelFlash":
            controller.cancelFlash()

        case "pickBinFile":
            let purpose = (body["purpose"] as? String) ?? "flash"
            openBinPicker(purpose: purpose)

        case "inspectFile":
            if let path = body["path"] as? String {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self = self else { return }
                    do {
                        let info = try self.controller.storage.inspectFirmwareFast(at: URL(fileURLWithPath: path))
                        self.pushEncodable(event: "inspectedFile", value: info)
                    } catch {
                        self.pushToWeb(event: "toast", payload: ["kind": "error", "message": error.localizedDescription])
                    }
                }
            }

        case "patchLocalStock":
            if let path = body["path"] as? String {
                let opt = (body["opt"] as? String) ?? "auto"
                let codecs = (body["codecs"] as? [String]) ?? ["ldac", "aptx_hd", "aptx"]
                let vol = (body["volumeBoostDb"] as? Double) ?? ((body["volumeBoostDb"] as? NSNumber)?.doubleValue ?? 0.0)
                controller.storage.buildLdacFirmware(
                    stockURL: URL(fileURLWithPath: path),
                    optLevel: opt,
                    codecs: codecs,
                    volumeBoostDb: vol
                ) { [weak self] res in
                    guard let self = self else { return }
                    switch res {
                    case .success(let built):
                        self.pushEncodable(event: "prebuiltImages", value: self.controller.storage.listPrebuiltLdacImages())
                        self.pushEncodable(event: "inspectedFile", value: built)
                        self.pushToWeb(event: "toast", payload: ["kind": "success", "message": "Собран образ: \(built.fileName)"])
                    case .failure(let err):
                        self.pushToWeb(event: "toast", payload: ["kind": "error", "message": err.localizedDescription])
                    }
                }
            }

        case "listRemoteArchive":
            if let code = body["modelCode"] as? String, let m = BudsModelCode(rawValue: code) {
                controller.storage.listRemoteArchive(model: m) { [weak self] res in
                    guard let self = self else { return }
                    switch res {
                    case .success(let entries):
                        self.pushEncodable(event: "remoteArchive", value: RemoteArchivePayload(modelCode: code, entries: entries))
                    case .failure(let err):
                        self.pushToWeb(event: "remoteArchiveError", payload: ["modelCode": code, "message": err.localizedDescription])
                    }
                }
            }

        case "downloadArchiveEntry":
            if let json = body["entry"] as? [String: Any],
               let data = try? JSONSerialization.data(withJSONObject: json),
               let entry = try? JSONDecoder().decode(RemoteArchiveEntry.self, from: data) {
                controller.storage.downloadSpecificArchiveEntry(entry: entry, device: controller.getDeviceState()) { [weak self] res in
                    guard let self = self else { return }
                    switch res {
                    case .success(let meta):
                        self.pushEncodable(event: "backups", value: self.controller.storage.listBackups())
                        self.pushToWeb(event: "toast", payload: ["kind": "success", "message": "Сохранён бэкап стока: \(meta.fileName)"])
                    case .failure(let err):
                        self.pushToWeb(event: "toast", payload: ["kind": "error", "message": err.localizedDescription])
                    }
                }
            }

        case "deleteBackup":
            if let id = body["id"] as? String {
                _ = controller.storage.deleteBackup(id: id)
                pushEncodable(event: "backups", value: controller.storage.listBackups())
            }

        case "revealInFinder":
            if let path = body["path"] as? String {
                let u = URL(fileURLWithPath: path)
                if FileManager.default.fileExists(atPath: path) {
                    NSWorkspace.shared.activateFileViewerSelecting([u])
                } else {
                    NSWorkspace.shared.open(controller.storage.backupsDir)
                }
            } else {
                NSWorkspace.shared.open(controller.storage.backupsDir)
            }

        case "copyText":
            if let text = body["text"] as? String {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }

        case "requestDebugSnapshot":
            controller.requestDebugSnapshot()

        case "exportDiagnostics":
            if let content = body["content"] as? String {
                let rawName = (body["fileName"] as? String) ?? "buds_diag.json"
                var safeName = rawName.replacingOccurrences(of: "[^a-zA-Z0-9._-]", with: "_", options: .regularExpression)
                if !safeName.hasSuffix(".json") { safeName += ".json" }
                let outURL = controller.storage.diagnosticsDir.appendingPathComponent(safeName)
                do {
                    try content.write(to: outURL, atomically: true, encoding: .utf8)
                    if content.utf8.count <= 512_000 {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(content, forType: .string)
                    }
                    NSWorkspace.shared.activateFileViewerSelecting([outURL])
                    pushToWeb(event: "diagExported", payload: [
                        "ok": true,
                        "fileName": safeName,
                        "path": outURL.path,
                        "message": "Диагностика сохранена в Finder и скопирована: \(safeName)"
                    ])
                } catch {
                    pushToWeb(event: "diagExported", payload: [
                        "ok": false,
                        "message": "Ошибка сохранения диагностики: \(error.localizedDescription)"
                    ])
                }
            }

        case "openExternalUrl":
            if let raw = body["url"] as? String,
               let url = URL(string: raw),
               let scheme = url.scheme?.lowercased(),
               (scheme == "https" || scheme == "http") {
                NSWorkspace.shared.open(url)
            }

        case "checkUpdates":
            let manual = (body["manual"] as? Bool) ?? true
            controller.checkForUpdates(manual: manual)

        case "setTheme":
            if let mode = body["mode"] as? String {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    switch mode {
                    case "light":
                        self.window.appearance = NSAppearance(named: .aqua)
                    case "dark":
                        self.window.appearance = NSAppearance(named: .darkAqua)
                    default:
                        self.window.appearance = nil
                    }
                }
            }

        default:
            break
        }
    }

    private func openBinPicker(purpose: String) {
        let panel = NSOpenPanel()
        panel.title = purpose == "importBackup" ? "Выберите оригинальный стоковый .bin" : "Выберите файл прошивки FOTA (.bin)"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.init(filenameExtension: "bin") ?? .data]

        if purpose == "flash", let pre = controller.storage.prebuiltOutDir {
            panel.directoryURL = pre
        }

        panel.beginSheetModal(for: window) { [weak self] resp in
            guard let self = self, resp == .OK, let url = panel.url else { return }
            if purpose == "importBackup" {
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let meta = try self.controller.storage.importStockBackup(from: url, device: self.controller.getDeviceState())
                        self.pushEncodable(event: "backups", value: self.controller.storage.listBackups())
                        self.pushToWeb(event: "toast", payload: ["kind": "success", "message": "Импортирован бэкап стока: \(meta.fileName)"])
                    } catch {
                        self.pushToWeb(event: "toast", payload: ["kind": "error", "message": error.localizedDescription])
                    }
                }
            } else {
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let info = try self.controller.storage.inspectFirmwareFast(at: url)
                        self.pushEncodable(event: "inspectedFile", value: info)
                    } catch {
                        self.pushToWeb(event: "toast", payload: ["kind": "error", "message": error.localizedDescription])
                    }
                }
            }
        }
    }

    private func pushEncodable<T: Encodable>(event: String, value: T) {
        guard let data = try? JSONEncoder().encode(value),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return }
        pushToWeb(event: event, payload: obj)
    }

    private func pushToWeb(event: String, payload: Any) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.uiReady else { return }
            let envelope: [String: Any] = ["event": event, "payload": payload]
            guard let data = try? JSONSerialization.data(withJSONObject: envelope),
                  let json = String(data: data, encoding: .utf8) else { return }
            self.webView.evaluateJavaScript("window.__onNativeEvent && window.__onNativeEvent(\(json));", completionHandler: nil)
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "О Galaxy Buds LDAC Flasher", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Скрыть", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Завершить", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Правка")
        editMenu.addItem(withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Выбрать всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }
}
