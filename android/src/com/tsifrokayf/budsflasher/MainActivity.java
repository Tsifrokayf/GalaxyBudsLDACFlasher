package com.tsifrokayf.budsflasher;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.database.Cursor;
import android.graphics.Color;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.OpenableColumns;
import android.provider.Settings;
import android.view.View;
import android.view.Window;
import android.view.WindowInsetsController;
import android.webkit.JavascriptInterface;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.InputStream;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;

public final class MainActivity extends Activity {

    private static final int REQ_BT_PERMS = 1001;
    private static final int REQ_PICK_FLASH = 1002;
    private static final int REQ_PICK_IMPORT = 1003;

    private WebView webView;
    private volatile boolean uiReady = false;

    private BudsBluetoothManager bt;
    private final BudsModels.SppStreamParser spp = new BudsModels.SppStreamParser();
    private FotaEngine fota;
    private BudsStorageAndUpdater storage;

    private final ExecutorService bg = Executors.newCachedThreadPool();
    private final ScheduledExecutorService poller = Executors.newSingleThreadScheduledExecutor();
    private ScheduledFuture<?> pollFuture;

    // Live device state synchronized via lock
    private final Object stateLock = new Object();
    private boolean devConnected = false;
    private boolean devConnecting = false;
    private String devAddress = "";
    private String devName = "";
    private BudsModels.Model devModel = BudsModels.Model.UNKNOWN;
    private String devSwVersion = "";
    private String devBuildInfo = "";
    private String devHwVersion = "";
    private String devSerialL = "";
    private String devSerialR = "";
    private int devBattL = -1, devBattR = -1, devBattC = -1;
    private boolean devChgL = false, devChgR = false, devChgC = false;
    private boolean devCoupled = false;

    @SuppressLint("SetJavaScriptEnabled")
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        storage = new BudsStorageAndUpdater(this);
        fota = new FotaEngine(new FotaEngine.Listener() {
            @Override public boolean sendFrame(BudsModels.SppFrame frame) {
                return sendTrackedFrame(frame);
            }
            @Override public void onProgress(JSONObject snap) {
                emit("fotaProgress", snap);
            }
            @Override public void onLog(String level, String msg) {
                emitLog(level, msg);
            }
            @Override public void onFinished(String targetFwVersion) {
                bt.releaseWakeLock();
                JSONObject p = new JSONObject();
                try { p.put("targetFwVersion", targetFwVersion); } catch (Exception ignored) {}
                emit("fotaFinished", p);
            }
            @Override public void onError(String errMsg) {
                bt.releaseWakeLock();
                JSONObject p = new JSONObject();
                try { p.put("message", errMsg); } catch (Exception ignored) {}
                emit("fotaError", p);
            }
        });

        bt = new BudsBluetoothManager(this, new BudsBluetoothManager.Callback() {
            @Override public void onLog(String level, String msg) { emitLog(level, msg); }

            @Override public void onConnected(BudsModels.Model detectedModel) {
                synchronized (stateLock) {
                    devConnecting = false;
                    devConnected = true;
                    if (detectedModel != BudsModels.Model.UNKNOWN) devModel = detectedModel;
                }
                emitDeviceState();
                emitLog("bt", "SPP-сессия установлена, запрашиваем версию ПО и телеметрию...");
                bg.execute(() -> {
                    try { Thread.sleep(180); } catch (InterruptedException ignored) {}
                    performInitialQueries();
                    startPolling();
                });
            }

            @Override public void onConnectFailed(String error) {
                synchronized (stateLock) {
                    devConnecting = false;
                    devConnected = false;
                }
                emitDeviceState();
                emitLog("error", error);
                emitToast("error", error);
            }

            @Override public void onData(byte[] buf, int len) {
                handleIncomingData(buf, len);
            }

            @Override public void onDisconnected(String reason) {
                stopPolling();
                fota.handleDisconnected();
                synchronized (stateLock) {
                    devConnected = false;
                    devConnecting = false;
                }
                emitDeviceState();
                emitLog("bt", "Отключено: " + reason);
            }
        });

        webView = new WebView(this);
        WebSettings ws = webView.getSettings();
        ws.setJavaScriptEnabled(true);
        ws.setDomStorageEnabled(true);
        ws.setAllowFileAccess(true);
        ws.setAllowFileAccessFromFileURLs(true);
        ws.setAllowUniversalAccessFromFileURLs(false);
        ws.setBuiltInZoomControls(false);
        ws.setDisplayZoomControls(false);
        ws.setTextZoom(100);
        webView.setOverScrollMode(View.OVER_SCROLL_NEVER);
        webView.addJavascriptInterface(new JsBridge(), "AndroidBridge");
        webView.setWebViewClient(new WebViewClient() {
            @Override public void onPageFinished(WebView view, String url) {
                uiReady = true;
                sendInitialSnapshot();
            }
        });

        setContentView(webView);
        applySystemBars("system");
        ensureBluetoothPermissions();
        webView.loadUrl("file:///android_asset/ui/index.html");
    }

    @Override
    protected void onDestroy() {
        stopPolling();
        if (bt != null) bt.disconnect(true);
        bg.shutdownNow();
        poller.shutdownNow();
        super.onDestroy();
    }

    @Override
    public void onBackPressed() {
        if (fota != null && fota.isInProgress()) {
            new AlertDialog.Builder(this)
                .setTitle("Идёт передача прошивки")
                .setMessage("Выход сейчас прервёт FOTA-сессию. Дождитесь завершения передачи или нажмите «Отменить».")
                .setPositiveButton("Остаться", null)
                .setNegativeButton("Прервать и выйти", (d, w) -> {
                    cancelFlash();
                    finish();
                })
                .show();
            return;
        }
        super.onBackPressed();
    }

    private void ensureBluetoothPermissions() {
        if (Build.VERSION.SDK_INT >= 31) {
            boolean cOk = checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED;
            boolean sOk = checkSelfPermission(Manifest.permission.BLUETOOTH_SCAN) == PackageManager.PERMISSION_GRANTED;
            if (!cOk || !sOk) {
                requestPermissions(new String[]{
                    Manifest.permission.BLUETOOTH_CONNECT,
                    Manifest.permission.BLUETOOTH_SCAN
                }, REQ_BT_PERMS);
            }
        }
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_BT_PERMS) {
            bg.execute(() -> emit("pairedDevices", bt.listPairedSupportedBuds()));
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (resultCode != RESULT_OK || data == null || data.getData() == null) return;
        Uri uri = data.getData();
        bg.execute(() -> {
            try {
                String name = queryDisplayName(uri);
                byte[] bytes;
                try (InputStream is = getContentResolver().openInputStream(uri)) {
                    if (is == null) throw new IllegalStateException("Не удалось открыть выбранный файл");
                    bytes = BudsStorageAndUpdater.readAll(is);
                }
                if (requestCode == REQ_PICK_IMPORT) {
                    String addr, sL, sR;
                    synchronized (stateLock) { addr = devAddress; sL = devSerialL; sR = devSerialR; }
                    JSONObject meta = storage.saveStockBytes(bytes, name, "Локальный импорт (" + name + ")", addr, sL, sR, makeSink());
                    emit("backups", storage.listBackups());
                    emitToast("success", "Импортирован бэкап стока: " + meta.optString("fileName"));
                } else if (requestCode == REQ_PICK_FLASH) {
                    File tmpDir = new File(getCacheDir(), "picked");
                    tmpDir.mkdirs();
                    String safe = name.replaceAll("[^a-zA-Z0-9._-]", "_");
                    if (!safe.endsWith(".bin")) safe += ".bin";
                    File copy = new File(tmpDir, safe);
                    BudsStorageAndUpdater.writeFile(copy, bytes);
                    JSONObject info = storage.inspectFile(copy);
                    emit("inspectedFile", info);
                }
            } catch (Exception e) {
                emitToast("error", e.getMessage() != null ? e.getMessage() : "Ошибка чтения файла");
            }
        });
    }

    private String queryDisplayName(Uri uri) {
        try (Cursor c = getContentResolver().query(uri, new String[]{ OpenableColumns.DISPLAY_NAME }, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                String n = c.getString(0);
                if (n != null && !n.isEmpty()) return n;
            }
        } catch (Exception ignored) {}
        String seg = uri.getLastPathSegment();
        return seg != null ? seg : "firmware.bin";
    }

    // ---------- Initial Snapshot & Bluetooth Queries ----------
    private void sendInitialSnapshot() {
        bg.execute(() -> {
            emit("pairedDevices", bt.listPairedSupportedBuds());
            emitDeviceState();
            emit("backups", storage.listBackups());
            emit("prebuiltImages", storage.listBuiltImages());
            emitEnvironment();
            JSONObject upd = storage.checkForUpdates(false);
            emit("updateStatus", upd);
        });
    }

    private void emitEnvironment() {
        JSONObject o = new JSONObject();
        try {
            o.put("platform", "android");
            o.put("appVersion", BudsStorageAndUpdater.APP_VERSION);
            o.put("appVersionCode", BudsStorageAndUpdater.APP_VERSION_CODE);
            o.put("author", BudsStorageAndUpdater.AUTHOR);
            o.put("repoUrl", BudsStorageAndUpdater.REPO_URL);
            o.put("donateUrl", BudsStorageAndUpdater.DONATE_URL);
            o.put("patcherAvailable", storage.isPatcherReady());
            o.put("patcherModeLabel", storage.isPatcherReady()
                ? "Патчер: встроенный офлайн-пакет (6 моделей x 8 наборов + DAC)"
                : "Патчер: пакет buds_patches.bdsp не найден");
            o.put("backupsDir", storage.backupsDir.getAbsolutePath());
            o.put("buildsDir", storage.buildsDir.getAbsolutePath());
            o.put("budsManagerRunning", false);
        } catch (Exception ignored) {}
        emit("environment", o);
    }

    private void emitDeviceState() {
        JSONObject o = new JSONObject();
        synchronized (stateLock) {
            try {
                o.put("connected", devConnected);
                o.put("connecting", devConnecting);
                o.put("address", devAddress);
                o.put("name", devName);
                o.put("modelCode", devModel.code);
                o.put("modelDisplayName", devModel.displayName);
                o.put("chipName", devModel.chipName);
                o.put("isLdacSupported", devModel.supported);
                o.put("isHardwareTested", devModel.hardwareTested);
                o.put("stockMaxVolumeDb", devModel.stockMaxDb);
                o.put("swVersion", devSwVersion);
                o.put("buildInfo", devBuildInfo);
                o.put("hwVersion", devHwVersion);
                o.put("serialLeft", devSerialL);
                o.put("serialRight", devSerialR);
                o.put("batteryLeft", devBattL);
                o.put("batteryRight", devBattR);
                o.put("batteryCase", devBattC);
                o.put("chargingLeft", devChgL);
                o.put("chargingRight", devChgR);
                o.put("chargingCase", devChgC);
                o.put("isCoupled", devCoupled);
                o.put("placementLeft", 0);
                o.put("placementRight", 0);
            } catch (Exception ignored) {}
        }
        emit("deviceState", o);
    }

    private boolean sendTrackedFrame(BudsModels.SppFrame frame) {
        emitSppTrace("tx", frame);
        return bt.sendData(frame.encode());
    }

    private void emitSppTrace(String dir, BudsModels.SppFrame frame) {
        if (frame.id == BudsModels.MSG_FOTA_DOWNLOAD_DATA) {
            if ("tx".equals(dir)) return;
            boolean isNak = frame.payload.length >= 4 && (frame.payload[3] & 0x80) != 0;
            int off = frame.payload.length >= 4
                ? ((frame.payload[0] & 0xFF) | ((frame.payload[1] & 0xFF) << 8) | ((frame.payload[2] & 0xFF) << 16) | ((frame.payload[3] & 0x7F) << 24))
                : -1;
            if (!isNak && off != 0) return;
        }
        int maxBytes = frame.id == BudsModels.MSG_FOTA_DOWNLOAD_DATA ? 16 : 128;
        int n = Math.min(frame.payload.length, maxBytes);
        StringBuilder sb = new StringBuilder(n * 3);
        for (int i = 0; i < n; i++) {
            if (i > 0) sb.append(' ');
            sb.append(String.format(Locale.US, "%02X", frame.payload[i] & 0xFF));
        }
        if (frame.payload.length > maxBytes) {
            sb.append(" ... (+").append(frame.payload.length - maxBytes).append(" B)");
        }
        JSONObject o = new JSONObject();
        try {
            o.put("time", new SimpleDateFormat("HH:mm:ss", Locale.US).format(new Date()));
            o.put("dir", dir);
            o.put("id", frame.id);
            o.put("idHex", String.format(Locale.US, "0x%02X", frame.id));
            o.put("isResponse", frame.isResponse);
            o.put("len", frame.payload.length);
            o.put("hex", sb.toString());
        } catch (Exception ignored) {}
        emit("sppTrace", o);
    }

    private void requestDebugSnapshot() {
        if (!bt.isConnected() || fota.isInProgress()) return;
        bg.execute(() -> {
            if (!bt.isConnected() || fota.isInProgress()) return;
            emitLog("spp", "Запрос расширенной диагностики наушников (SKU / Версия / Все данные / S/N)...");
            int[] ids = {
                BudsModels.MSG_DEBUG_SKU,
                BudsModels.MSG_DEBUG_GET_VERSION,
                BudsModels.MSG_DEBUG_GET_ALL_DATA,
                BudsModels.MSG_DEBUG_BUILD_INFO,
                BudsModels.MSG_DEBUG_SERIAL_NUMBER,
                BudsModels.MSG_VERSION_INFO,
                BudsModels.MSG_FOTA_DEVICE_INFO_SW_VERSION
            };
            for (int id : ids) {
                if (!bt.isConnected() || fota.isInProgress()) break;
                sendTrackedFrame(new BudsModels.SppFrame(id, false, null, false));
                try { Thread.sleep(50); } catch (InterruptedException ignored) { break; }
            }
        });
    }

    private void performInitialQueries() {
        if (!bt.isConnected()) return;
        try {
            sendTrackedFrame(BudsModels.makeManagerInfoRequest()); Thread.sleep(80);
            sendTrackedFrame(new BudsModels.SppFrame(BudsModels.MSG_DEBUG_SKU, false, null, false)); Thread.sleep(60);
            sendTrackedFrame(new BudsModels.SppFrame(BudsModels.MSG_DEBUG_GET_ALL_DATA, false, null, false)); Thread.sleep(60);
            sendTrackedFrame(new BudsModels.SppFrame(BudsModels.MSG_DEBUG_BUILD_INFO, false, null, false)); Thread.sleep(60);
            sendTrackedFrame(new BudsModels.SppFrame(BudsModels.MSG_DEBUG_SERIAL_NUMBER, false, null, false)); Thread.sleep(60);
            sendTrackedFrame(new BudsModels.SppFrame(BudsModels.MSG_VERSION_INFO, false, null, false)); Thread.sleep(60);
            sendTrackedFrame(new BudsModels.SppFrame(BudsModels.MSG_FOTA_DEVICE_INFO_SW_VERSION, false, null, false));
        } catch (InterruptedException ignored) {}
    }

    private void startPolling() {
        stopPolling();
        pollFuture = poller.scheduleAtFixedRate(() -> {
            if (bt.isConnected() && !fota.isInProgress()) {
                bt.sendData(new BudsModels.SppFrame(BudsModels.MSG_DEBUG_GET_ALL_DATA, false, null, false).encode());
            }
        }, 8, 8, TimeUnit.SECONDS);
    }

    private void stopPolling() {
        if (pollFuture != null) { pollFuture.cancel(false); pollFuture = null; }
    }

    private void handleIncomingData(byte[] buf, int len) {
        List<BudsModels.SppFrame> frames = spp.feed(buf, len);
        for (BudsModels.SppFrame f : frames) {
            emitSppTrace("rx", f);
            switch (f.id) {
                case BudsModels.MSG_FOTA_OPEN:
                case BudsModels.MSG_FOTA_CONTROL:
                case BudsModels.MSG_FOTA_DOWNLOAD_DATA:
                case BudsModels.MSG_FOTA_UPDATE:
                case BudsModels.MSG_FOTA_RESULT:
                    fota.handleIncomingFrame(f);
                    break;
                case BudsModels.MSG_STATUS_UPDATED:
                case BudsModels.MSG_EXTENDED_STATUS_UPDATED: {
                    BudsModels.Model m;
                    synchronized (stateLock) { m = devModel; }
                    BudsModels.StatusFields st = BudsModels.decodeStatus(
                        f.payload, f.id == BudsModels.MSG_EXTENDED_STATUS_UPDATED, m);
                    if (st != null) {
                        synchronized (stateLock) {
                            devBattL = st.battL; devBattR = st.battR; devBattC = st.battCase;
                            devCoupled = st.coupled;
                            devChgL = st.chgL; devChgR = st.chgR; devChgC = st.chgCase;
                        }
                        emitDeviceState();
                    }
                    break;
                }
                case BudsModels.MSG_DEBUG_SKU: {
                    String txt = BudsModels.decodeAscii(f.payload);
                    BudsModels.Model m = BudsModels.Model.fromFirmwareOrSku(txt);
                    if (m != null) {
                        synchronized (stateLock) { devModel = m; }
                        emitDeviceState();
                    }
                    if (!txt.isEmpty()) emitLog("spp", "SKU: " + txt);
                    break;
                }
                case BudsModels.MSG_DEBUG_GET_ALL_DATA: {
                    BudsModels.Model m;
                    synchronized (stateLock) { m = devModel; }
                    String[] hwSw = BudsModels.decodeDebugGetAllData(f.payload, m);
                    if (hwSw != null) {
                        boolean changed = false;
                        synchronized (stateLock) {
                            if (!hwSw[0].isEmpty() && !hwSw[0].equals(devHwVersion)) { devHwVersion = hwSw[0]; changed = true; }
                            if (!hwSw[1].isEmpty() && !hwSw[1].equals(devSwVersion)) { devSwVersion = hwSw[1]; changed = true; }
                            BudsModels.Model dm = BudsModels.Model.fromFirmwareOrSku(hwSw[1]);
                            if (dm != null && dm != BudsModels.Model.UNKNOWN && dm != devModel) { devModel = dm; changed = true; }
                        }
                        if (changed) {
                            emitLog("spp", "Устройство: " + hwSw[1] + " (" + hwSw[0] + ")");
                            emitDeviceState();
                        }
                    }
                    break;
                }
                case BudsModels.MSG_DEBUG_BUILD_INFO: {
                    String s = BudsModels.decodeAscii(f.payload);
                    if (!s.isEmpty()) {
                        synchronized (stateLock) {
                            devBuildInfo = s;
                            BudsModels.Model dm = BudsModels.Model.fromFirmwareOrSku(s);
                            if (dm != null && devModel == BudsModels.Model.UNKNOWN) devModel = dm;
                        }
                        emitDeviceState();
                    }
                    break;
                }
                case BudsModels.MSG_DEBUG_SERIAL_NUMBER: {
                    String[] ser = BudsModels.decodeSerialNumbers(f.payload);
                    if (ser != null) {
                        synchronized (stateLock) { devSerialL = ser[0]; devSerialR = ser[1]; }
                        emitDeviceState();
                    }
                    break;
                }
                case BudsModels.MSG_FOTA_DEVICE_INFO_SW_VERSION: {
                    String ver = BudsModels.decodeAscii(f.payload);
                    if (!ver.isEmpty()) {
                        synchronized (stateLock) {
                            devSwVersion = ver;
                            BudsModels.Model dm = BudsModels.Model.fromFirmwareOrSku(ver);
                            if (dm != null) devModel = dm;
                        }
                        emitLog("spp", "FOTA SW Version: " + ver);
                        emitDeviceState();
                    }
                    break;
                }
            }
        }
    }

    // ---------- Workflows ----------
    private BudsStorageAndUpdater.LogSink makeSink() {
        return new BudsStorageAndUpdater.LogSink() {
            @Override public void log(String level, String msg) { emitLog(level, msg); }
            @Override public void step(String phase, String msg, int percent) {
                JSONObject o = new JSONObject();
                try { o.put("phase", phase); o.put("message", msg); o.put("percent", percent); } catch (Exception ignored) {}
                emit("pipelineStep", o);
            }
        };
    }

    private void startFlash(String binPath, boolean requireBackup, boolean isStockRestore) {
        bg.execute(() -> {
            boolean connected; BudsModels.Model connModel; String swVer, addr, sL, sR;
            int bL, bR; boolean coupled;
            synchronized (stateLock) {
                connected = devConnected; connModel = devModel; swVer = devSwVersion;
                addr = devAddress; sL = devSerialL; sR = devSerialR;
                bL = devBattL; bR = devBattR; coupled = devCoupled;
            }
            if (!connected || !bt.isConnected()) { emitFotaError("Наушники не подключены по Bluetooth."); return; }
            if (fota.isInProgress()) { emitFotaError("Прошивка уже выполняется."); return; }

            BudsModels.FotaBinary bin;
            try {
                File f = new File(binPath);
                bin = new BudsModels.FotaBinary(BudsStorageAndUpdater.readFile(f), f.getName());
            } catch (Exception e) {
                emitFotaError("Файл прошивки повреждён: " + e.getMessage());
                return;
            }

            if (connModel != BudsModels.Model.UNKNOWN && bin.detectedModel != BudsModels.Model.UNKNOWN
                && bin.detectedModel != connModel) {
                emitFotaError("ОСТАНОВЛЕНО: прошивка для " + bin.detectedModel.displayName + " (" + bin.detectedModel.code
                    + "), а подключены " + connModel.displayName + " (" + connModel.code + ").");
                return;
            }
            if ((bin.isCustomCodecs || !isStockRestore) && bin.bootFlag != 0) {
                emitFotaError(String.format(Locale.ROOT, "ОСТАНОВЛЕНО: ненулевой флаг Secure Boot (0x%04X).", bin.bootFlag));
                return;
            }
            if (bL >= 0 && bR >= 0 && !coupled) {
                emitFotaError("Наушники не связаны друг с другом (L+R). Откройте кейс с обоими наушниками.");
                return;
            }
            if ((bL >= 0 && bL < 15) || (bR >= 0 && bR < 15)) {
                emitFotaError("Заряд ниже 15% (L: " + bL + "%, R: " + bR + "%). Зарядите наушники перед прошивкой.");
                return;
            }
            if (requireBackup && !isStockRestore && connModel.supported) {
                if (storage.findBackup(connModel.code, swVer) == null) {
                    try {
                        emitLog("backup", "Автоматически сохраняем текущий сток " + swVer + " перед прошивкой...");
                        storage.downloadStockBackup(connModel.code, swVer, addr, sL, sR, makeSink());
                        emit("backups", storage.listBackups());
                    } catch (Exception e) {
                        emitFotaError("Автобекап стока не удался (" + e.getMessage() + "). Сохраните сток во вкладке «Бэкапы стока».");
                        return;
                    }
                }
            }

            bt.acquireWakeLock();
            fota.start(bin);
        });
    }

    private void cancelFlash() {
        fota.cancel();
        bt.releaseWakeLock();
        String addr, name;
        synchronized (stateLock) { addr = devAddress; name = devName; }
        bt.disconnect(true);
        if (!addr.isEmpty()) {
            bg.execute(() -> {
                try { Thread.sleep(350); } catch (InterruptedException ignored) {}
                connectDevice(addr, name);
            });
        }
    }

    private void connectDevice(String addr, String name) {
        if (fota.isInProgress()) {
            emitToast("error", "Невозможно переподключиться во время прошивки");
            return;
        }
        stopPolling();
        spp.reset();
        synchronized (stateLock) {
            devConnected = false; devConnecting = true;
            devAddress = addr; devName = name;
            BudsModels.Model m = BudsModels.Model.fromBluetoothName(name);
            devModel = m != null ? m : BudsModels.Model.UNKNOWN;
            devSwVersion = ""; devBuildInfo = ""; devHwVersion = "";
            devSerialL = ""; devSerialR = "";
            devBattL = -1; devBattR = -1; devBattC = -1;
            devCoupled = false;
        }
        emitDeviceState();
        bt.connect(addr);
    }

    // ---------- Native JS Bridge ----------
    private final class JsBridge {
        @JavascriptInterface
        public void postMessage(String rawJson) {
            try {
                JSONObject body = new JSONObject(rawJson);
                String action = body.optString("action");
                switch (action) {
                    case "ready":
                        uiReady = true;
                        sendInitialSnapshot();
                        break;
                    case "refreshDevices":
                        ensureBluetoothPermissions();
                        bg.execute(() -> {
                            emit("pairedDevices", bt.listPairedSupportedBuds());
                            emitEnvironment();
                        });
                        break;
                    case "connect": {
                        String addr = body.optString("address");
                        String name = body.optString("name", addr);
                        if (!addr.isEmpty()) connectDevice(addr, name);
                        break;
                    }
                    case "disconnect":
                        if (fota.isInProgress()) fota.cancel();
                        stopPolling();
                        bt.disconnect(false);
                        break;
                    case "backupCurrentStock":
                        bg.execute(() -> {
                            BudsModels.Model m; String sw, addr, sL, sR;
                            synchronized (stateLock) { m = devModel; sw = devSwVersion; addr = devAddress; sL = devSerialL; sR = devSerialR; }
                            if (!m.supported) {
                                emitToast("error", "Подключите поддерживаемые Galaxy Buds (R510/R420/R530/R540/R630/R640).");
                                return;
                            }
                            try {
                                JSONObject meta = storage.downloadStockBackup(m.code, sw, addr, sL, sR, makeSink());
                                emit("backups", storage.listBackups());
                                emit("backupReady", meta);
                            } catch (Exception e) {
                                emitLog("error", e.getMessage());
                                emitToast("error", e.getMessage());
                            }
                        });
                        break;
                    case "prepareAutoLdac": {
                        List<String> codecs = parseCodecs(body.optJSONArray("codecs"));
                        double vol = body.optDouble("volumeBoostDb", 0.0);
                        bg.execute(() -> {
                            BudsModels.Model m; String sw, addr, sL, sR;
                            synchronized (stateLock) { m = devModel; sw = devSwVersion; addr = devAddress; sL = devSerialL; sR = devSerialR; }
                            if (!m.supported) {
                                emitPipelineError("Подключите поддерживаемые Galaxy Buds для сборки прошивки.");
                                return;
                            }
                            try {
                                JSONObject bk = storage.downloadStockBackup(m.code, sw, addr, sL, sR, makeSink());
                                emit("backups", storage.listBackups());
                                JSONObject built = storage.buildCustomFromStock(
                                    new File(bk.getString("filePath")), m.code, codecs, vol, addr, sL, sR, makeSink());
                                emit("prebuiltImages", storage.listBuiltImages());

                                JSONObject ready = new JSONObject();
                                ready.put("backupPath", bk.getString("filePath"));
                                ready.put("backupVersion", bk.getString("fwVersion"));
                                ready.put("backupSha256", bk.getString("sha256"));
                                ready.put("builtPath", built.getString("path"));
                                ready.put("builtFileName", built.getString("fileName"));
                                ready.put("builtFwVersion", built.getString("fwVersion"));
                                ready.put("builtCrc32", built.getString("fotaCrc32"));
                                ready.put("builtSize", String.valueOf(built.getInt("fileSize")));
                                ready.put("freeHeadroomKB", String.valueOf(built.getDouble("freeHeadroomKB")));
                                ready.put("chip", built.getString("chip"));
                                JSONArray ca = built.optJSONArray("detectedCodecs");
                                List<String> cs = new ArrayList<>();
                                if (ca != null) for (int i = 0; i < ca.length(); i++) cs.add(ca.optString(i));
                                ready.put("detectedCodecs", String.join(", ", cs));
                                ready.put("volumeBoostSummary", built.optString("volumeBoostSummary", ""));
                                emit("autoBuildReady", ready);
                            } catch (Exception e) {
                                emitPipelineError(e.getMessage() != null ? e.getMessage() : "Ошибка сборки");
                            }
                        });
                        break;
                    }
                    case "patchLocalStock": {
                        String path = body.optString("path");
                        List<String> codecs = parseCodecs(body.optJSONArray("codecs"));
                        double vol = body.optDouble("volumeBoostDb", 0.0);
                        if (!path.isEmpty()) {
                            bg.execute(() -> {
                                String addr, sL, sR;
                                synchronized (stateLock) { addr = devAddress; sL = devSerialL; sR = devSerialR; }
                                try {
                                    JSONObject built = storage.buildCustomFromStock(new File(path), "", codecs, vol, addr, sL, sR, makeSink());
                                    emit("prebuiltImages", storage.listBuiltImages());
                                    emit("inspectedFile", built);
                                    emitToast("success", "Собран образ: " + built.optString("fileName"));
                                } catch (Exception e) {
                                    emitToast("error", e.getMessage() != null ? e.getMessage() : "Ошибка патчинга");
                                }
                            });
                        }
                        break;
                    }
                    case "startFlash": {
                        String path = body.optString("path");
                        boolean reqBk = body.optBoolean("requireBackup", true);
                        boolean isRest = body.optBoolean("isStockRestore", false);
                        if (!path.isEmpty()) startFlash(path, reqBk, isRest);
                        break;
                    }
                    case "cancelFlash":
                        cancelFlash();
                        break;
                    case "pickBinFile": {
                        String purpose = body.optString("purpose", "flash");
                        runOnUiThread(() -> {
                            Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
                            intent.addCategory(Intent.CATEGORY_OPENABLE);
                            intent.setType("*/*");
                            startActivityForResult(intent, "importBackup".equals(purpose) ? REQ_PICK_IMPORT : REQ_PICK_FLASH);
                        });
                        break;
                    }
                    case "listRemoteArchive": {
                        String code = body.optString("modelCode");
                        bg.execute(() -> {
                            try {
                                JSONArray entries = storage.listRemoteArchive(code);
                                JSONObject p = new JSONObject();
                                p.put("modelCode", code);
                                p.put("entries", entries);
                                emit("remoteArchive", p);
                            } catch (Exception e) {
                                JSONObject p = new JSONObject();
                                try { p.put("modelCode", code); p.put("message", e.getMessage()); } catch (Exception ignored) {}
                                emit("remoteArchiveError", p);
                            }
                        });
                        break;
                    }
                    case "downloadArchiveEntry": {
                        JSONObject entry = body.optJSONObject("entry");
                        if (entry != null) {
                            bg.execute(() -> {
                                String addr, sL, sR;
                                synchronized (stateLock) { addr = devAddress; sL = devSerialL; sR = devSerialR; }
                                try {
                                    byte[] bin = BudsStorageAndUpdater.httpGet(entry.getString("downloadUrl"), 90000);
                                    JSONObject meta = storage.saveStockBytes(
                                        bin, entry.getString("fileName"),
                                        "galaxy-buds-firmware-archive (" + entry.getString("fileName") + ")",
                                        addr, sL, sR, makeSink());
                                    emit("backups", storage.listBackups());
                                    emitToast("success", "Сохранён бэкап стока: " + meta.optString("fileName"));
                                } catch (Exception e) {
                                    emitToast("error", e.getMessage() != null ? e.getMessage() : "Ошибка загрузки");
                                }
                            });
                        }
                        break;
                    }
                    case "deleteBackup": {
                        String id = body.optString("id");
                        storage.deleteBackup(id);
                        emit("backups", storage.listBackups());
                        break;
                    }
                    case "revealInFinder": {
                        String path = body.optString("path");
                        if (!path.isEmpty()) shareLocalFile(new File(path));
                        break;
                    }
                    case "copyText": {
                        String txt = body.optString("text");
                        runOnUiThread(() -> {
                            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
                            if (cm != null) cm.setPrimaryClip(ClipData.newPlainText("BudsFlasher", txt));
                        });
                        break;
                    }
                    case "requestDebugSnapshot":
                        requestDebugSnapshot();
                        break;
                    case "exportDiagnostics": {
                        String rawName = body.optString("fileName", "buds_diag.json");
                        String content = body.optString("content", "{}");
                        bg.execute(() -> exportDiagnosticsFile(rawName, content));
                        break;
                    }
                    case "openExternalUrl": {
                        String u = body.optString("url");
                        if (u.startsWith("https://") || u.startsWith("http://")) {
                            runOnUiThread(() -> {
                                try {
                                    startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(u)));
                                } catch (Exception ignored) {}
                            });
                        }
                        break;
                    }
                    case "checkUpdates": {
                        boolean manual = body.optBoolean("manual", true);
                        bg.execute(() -> emit("updateStatus", storage.checkForUpdates(manual)));
                        break;
                    }
                    case "downloadAndInstallApk": {
                        String u = body.optString("url");
                        String fn = body.optString("fileName", "GalaxyBudsFlasher.apk");
                        bg.execute(() -> {
                            try {
                                File apk = storage.downloadUpdateApk(u, fn);
                                runOnUiThread(() -> installApkFile(apk));
                                JSONObject st = new JSONObject();
                                st.put("done", true); st.put("ok", true);
                                st.put("message", "APK загружен, открывается установщик Android");
                                emit("apkInstallStatus", st);
                            } catch (Exception e) {
                                JSONObject st = new JSONObject();
                                try {
                                    st.put("done", true); st.put("ok", false);
                                    st.put("message", "Ошибка загрузки APK: " + e.getMessage());
                                } catch (Exception ignored) {}
                                emit("apkInstallStatus", st);
                            }
                        });
                        break;
                    }
                    case "setTheme": {
                        String mode = body.optString("mode", "system");
                        runOnUiThread(() -> applySystemBars(mode));
                        break;
                    }
                }
            } catch (Exception e) {
                emitLog("error", "Bridge error: " + e.getMessage());
            }
        }
    }

    private void exportDiagnosticsFile(String rawName, String content) {
        try {
            File diagDir = new File(getFilesDir(), "diagnostics");
            diagDir.mkdirs();
            String safeName = rawName.replaceAll("[^a-zA-Z0-9._-]", "_");
            if (!safeName.endsWith(".json")) safeName += ".json";
            File outFile = new File(diagDir, safeName);
            BudsStorageAndUpdater.writeFile(outFile, content.getBytes(java.nio.charset.StandardCharsets.UTF_8));

            final String finalName = safeName;
            final Uri uri = BudsFileProvider.uriForFile(this, "diagnostics", safeName);
            runOnUiThread(() -> {
                if (content.length() <= 200_000) {
                    try {
                        ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
                        if (cm != null) cm.setPrimaryClip(ClipData.newPlainText("BudsFlasher Diagnostics", content));
                    } catch (Exception ignored) {}
                }
                Intent share = new Intent(Intent.ACTION_SEND);
                share.setType("application/json");
                share.putExtra(Intent.EXTRA_SUBJECT, "Galaxy Buds Diagnostics: " + finalName);
                share.putExtra(Intent.EXTRA_STREAM, uri);
                share.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
                startActivity(Intent.createChooser(share, "Отправить диагностику"));
            });

            JSONObject res = new JSONObject();
            res.put("ok", true);
            res.put("fileName", safeName);
            res.put("path", outFile.getAbsolutePath());
            res.put("message", "Диагностика сохранена: " + safeName);
            emit("diagExported", res);
        } catch (Exception e) {
            JSONObject res = new JSONObject();
            try {
                res.put("ok", false);
                res.put("message", "Ошибка экспорта диагностики: " + e.getMessage());
            } catch (Exception ignored) {}
            emit("diagExported", res);
        }
    }

    private void shareLocalFile(File file) {
        if (!file.exists()) return;
        String bucket = file.getParentFile() != null ? file.getParentFile().getName() : "backups";
        Uri uri = BudsFileProvider.uriForFile(this, bucket, file.getName());
        runOnUiThread(() -> {
            Intent share = new Intent(Intent.ACTION_SEND);
            share.setType("application/octet-stream");
            share.putExtra(Intent.EXTRA_STREAM, uri);
            share.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            startActivity(Intent.createChooser(share, "Экспорт " + file.getName()));
        });
    }

    private void installApkFile(File apk) {
        if (Build.VERSION.SDK_INT >= 26 && !getPackageManager().canRequestPackageInstalls()) {
            Intent perm = new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:" + getPackageName()));
            startActivity(perm);
            emitToast("info", "Разрешите установку обновлений для Buds Flasher и нажмите снова.");
            return;
        }
        Uri uri = BudsFileProvider.uriForFile(this, "updates", apk.getName());
        Intent install = new Intent(Intent.ACTION_VIEW);
        install.setDataAndType(uri, "application/vnd.android.package-archive");
        install.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
        startActivity(install);
    }

    private void applySystemBars(String mode) {
        boolean isDark;
        if ("dark".equals(mode)) isDark = true;
        else if ("light".equals(mode)) isDark = false;
        else isDark = (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES;

        Window w = getWindow();
        w.setStatusBarColor(Color.parseColor(isDark ? "#161719" : "#F5F6F7"));
        w.setNavigationBarColor(Color.parseColor(isDark ? "#111214" : "#EAECEF"));
        if (Build.VERSION.SDK_INT >= 30) {
            WindowInsetsController ctrl = w.getInsetsController();
            if (ctrl != null) {
                int flags = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
                ctrl.setSystemBarsAppearance(isDark ? 0 : flags, flags);
            }
        }
    }

    private static List<String> parseCodecs(JSONArray arr) {
        List<String> out = new ArrayList<>();
        if (arr == null) { out.add("ldac"); out.add("aptx_hd"); out.add("aptx"); return out; }
        for (int i = 0; i < arr.length(); i++) {
            String s = arr.optString(i, "").trim();
            if (!s.isEmpty()) out.add(s);
        }
        return out;
    }

    private void emitLog(String level, String msg) {
        android.util.Log.i("BudsFlasher", "[" + level + "] " + msg);
        JSONObject o = new JSONObject();
        try {
            o.put("time", new SimpleDateFormat("HH:mm:ss", Locale.US).format(new Date()));
            o.put("level", level);
            o.put("message", msg);
        } catch (Exception ignored) {}
        emit("log", o);
    }

    private void emitToast(String kind, String msg) {
        JSONObject o = new JSONObject();
        try { o.put("kind", kind); o.put("message", msg); } catch (Exception ignored) {}
        emit("toast", o);
    }

    private void emitPipelineError(String msg) {
        JSONObject o = new JSONObject();
        try { o.put("message", msg); } catch (Exception ignored) {}
        emit("pipelineError", o);
    }

    private void emitFotaError(String msg) {
        JSONObject o = new JSONObject();
        try { o.put("message", msg); } catch (Exception ignored) {}
        emit("fotaError", o);
    }

    private void emit(String event, Object payload) {
        if (!uiReady) return;
        JSONObject env = new JSONObject();
        try {
            env.put("event", event);
            env.put("payload", payload);
        } catch (Exception ignored) { return; }
        final String js = "window.__onNativeEvent && window.__onNativeEvent(" + env.toString() + ");";
        runOnUiThread(() -> {
            if (webView != null) webView.evaluateJavascript(js, null);
        });
    }
}
