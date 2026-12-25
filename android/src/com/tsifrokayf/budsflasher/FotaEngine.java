package com.tsifrokayf.budsflasher;

import org.json.JSONObject;

import java.util.Locale;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;

/**
 * Exact port of Samsung FOTA transfer state machine matching GalaxyBudsClient & macOS FotaEngine.swift.
 */
public final class FotaEngine {

    public interface Listener {
        boolean sendFrame(BudsModels.SppFrame frame);
        void onProgress(JSONObject snapshot);
        void onLog(String level, String msg);
        void onFinished(String targetFwVersion);
        void onError(String errMsg);
    }

    private final Listener listener;
    private final ScheduledExecutorService exec = Executors.newSingleThreadScheduledExecutor();

    private String state = "ready";
    private BudsModels.FotaBinary binary = null;
    private int mtuSize = 0;
    private int currentSegmentId = 0;
    private int currentPercent = 0;
    private int currentOffset = 0;
    private int bytesSentTotal = 0;
    private long transferStartMs = 0L;
    private ScheduledFuture<?> sessionTimer;
    private ScheduledFuture<?> controlTimer;

    public FotaEngine(Listener listener) {
        this.listener = listener;
    }

    public boolean isInProgress() {
        String s = state;
        return "initializing".equals(s) || "uploading".equals(s) || "verifying".equals(s);
    }

    public void start(BudsModels.FotaBinary bin) {
        exec.execute(() -> {
            if (isInProgress()) {
                emitError("Прошивка уже выполняется");
                return;
            }
            binary = bin;
            mtuSize = 0;
            currentSegmentId = 0;
            currentPercent = 0;
            currentOffset = 0;
            bytesSentTotal = 0;
            transferStartMs = System.currentTimeMillis();
            state = "initializing";

            listener.onLog("fota", String.format(Locale.ROOT, "FOTA_OPEN: %s (%d B, CRC32=0x%08x)",
                bin.fileName, bin.totalSize, bin.trailerCrc32));
            emitProgress("Открытие FOTA-сессии с наушниками...");

            BudsModels.SppFrame openFrame = new BudsModels.SppFrame(
                BudsModels.MSG_FOTA_OPEN, false, bin.serializeTable(), false);
            if (!listener.sendFrame(openFrame)) {
                emitError("Не удалось отправить FOTA_OPEN по Bluetooth");
                return;
            }
            armSessionTimeout();
        });
    }

    public void cancel() {
        exec.execute(() -> {
            cancelTimers();
            binary = null;
            state = "ready";
            listener.onLog("warn", "Передача прошивки отменена пользователем");
            emitProgress("Отменено");
        });
    }

    public void handleDisconnected() {
        exec.execute(() -> {
            if (isInProgress()) {
                emitError("Соединение Bluetooth прервано во время передачи прошивки");
            } else if ("rebooting".equals(state)) {
                listener.onLog("fota", "Наушники отключились для перезагрузки и установки прошивки");
            }
        });
    }

    public void handleIncomingFrame(BudsModels.SppFrame frame) {
        exec.execute(() -> {
            BudsModels.FotaBinary bin = binary;
            if (bin == null) return;
            byte[] p = frame.payload;

            switch (frame.id) {
                case BudsModels.MSG_FOTA_OPEN: {
                    cancelSessionTimeout();
                    int code = p.length > 0 ? (p[0] & 0xFF) : 0xFF;
                    listener.onLog("fota", String.format(Locale.ROOT, "FOTA_OPEN ответ: result=0x%02X", code));
                    if (code != 0) {
                        emitError("Отклонено наушниками (FOTA_OPEN): " + BudsModels.describeFotaError(code));
                        return;
                    }
                    armControlTimeout();
                    emitProgress("Сессия открыта, согласование MTU...");
                    break;
                }
                case BudsModels.MSG_FOTA_CONTROL: {
                    if (p.length < 3) return;
                    int cid = p[0] & 0xFF;
                    int param = (p[1] & 0xFF) | ((p[2] & 0xFF) << 8);
                    if (cid == 0) {
                        cancelControlTimeout();
                        int capped = Math.min(param, 650);
                        mtuSize = capped;
                        listener.onLog("fota", "FOTA_CONTROL SendMtu: device=" + param + ", capped=" + capped);
                        byte[] resp = { 0, (byte) (capped & 0xFF), (byte) ((capped >>> 8) & 0xFF) };
                        listener.sendFrame(new BudsModels.SppFrame(BudsModels.MSG_FOTA_CONTROL, true, resp, false));
                        emitProgress("Согласован MTU " + capped + " Б, ожидание сегмента...");
                    } else if (cid == 1) {
                        currentSegmentId = param;
                        listener.onLog("fota", "FOTA_CONTROL ReadyToDownload: segment=" + param);
                        byte[] resp = { 1, (byte) (param & 0xFF), (byte) ((param >>> 8) & 0xFF) };
                        listener.sendFrame(new BudsModels.SppFrame(BudsModels.MSG_FOTA_CONTROL, true, resp, false));
                        emitProgress("Подготовка передачи сегмента #" + param + "...");
                    }
                    break;
                }
                case BudsModels.MSG_FOTA_DOWNLOAD_DATA: {
                    if (p.length < 5 || mtuSize <= 0) return;
                    state = "uploading";
                    boolean nak = (p[3] & 0x80) != 0;
                    int offset = (p[0] & 0xFF)
                        | ((p[1] & 0xFF) << 8)
                        | ((p[2] & 0xFF) << 16)
                        | ((p[3] & 0x7F) << 24);
                    int reqCount = p[4] & 0xFF;
                    currentOffset = offset;
                    if (nak) {
                        listener.onLog("warn", "FOTA_DOWNLOAD_DATA NAK @ offset " + offset + ", повтор " + reqCount + " пак.");
                    }
                    BudsModels.FotaSegment seg = bin.segmentById(currentSegmentId);
                    if (seg == null) {
                        emitError("Сегмент #" + currentSegmentId + " не найден в .bin");
                        return;
                    }
                    for (int i = 0; i < reqCount; i++) {
                        int pktOff = offset + mtuSize * i;
                        boolean isLast = (pktOff + mtuSize) >= seg.size;
                        int chunkSize = isLast ? (seg.size - pktOff) : mtuSize;
                        int safeChunk = (chunkSize > 0 && pktOff <= seg.rawData.length)
                            ? Math.min(chunkSize, seg.rawData.length - pktOff)
                            : 0;
                        byte[] payload = new byte[4 + safeChunk];
                        long fragHdr = (pktOff & 0x7FFFFFFFL) | (isLast ? 0L : 0x80000000L);
                        BudsModels.writeU32LE(payload, 0, fragHdr);
                        if (safeChunk > 0) {
                            System.arraycopy(seg.rawData, pktOff, payload, 4, safeChunk);
                            bytesSentTotal = Math.max(bytesSentTotal, pktOff + safeChunk);
                        }
                        if (!listener.sendFrame(new BudsModels.SppFrame(BudsModels.MSG_FOTA_DOWNLOAD_DATA, true, payload, true))) {
                            emitError("Ошибка отправки пакета FOTA @ offset " + pktOff);
                            return;
                        }
                        if (isLast) break;
                    }
                    emitProgress("Передача прошивки (" + currentPercent + "%)...");
                    break;
                }
                case BudsModels.MSG_FOTA_UPDATE: {
                    if (p.length < 3) return;
                    int uid = p[0] & 0xFF;
                    if (uid == 0) {
                        int pct = p[1] & 0xFF;
                        currentPercent = pct;
                        if (pct >= 100) state = "verifying";
                        emitProgress(pct >= 100 ? "Проверка CRC на наушниках..." : "Передача прошивки: " + pct + "%");
                    } else if (uid == 1) {
                        int st = p[1] & 0xFF;
                        int resCode = p[2] & 0xFF;
                        listener.sendFrame(new BudsModels.SppFrame(BudsModels.MSG_FOTA_UPDATE, true, new byte[]{ 1 }, false));
                        listener.onLog("fota", "FOTA_UPDATE StateChange: state=" + st + ", result=" + resCode);
                        if (st == 0) {
                            completeTransfer();
                        } else {
                            emitError("Ошибка копирования на наушниках: " + BudsModels.describeFotaError(resCode));
                        }
                    }
                    break;
                }
                case BudsModels.MSG_FOTA_RESULT: {
                    if (p.length < 2) return;
                    int res = p[0] & 0xFF;
                    int err = p[1] & 0xFF;
                    listener.sendFrame(new BudsModels.SppFrame(BudsModels.MSG_FOTA_RESULT, true, new byte[]{ 1 }, false));
                    listener.onLog("fota", "FOTA_RESULT: result=" + res + ", error=" + err);
                    if (res == 0) completeTransfer();
                    else emitError("Проверка прошивки не пройдена: " + BudsModels.describeFotaError(err));
                    break;
                }
            }
        });
    }

    private void completeTransfer() {
        cancelTimers();
        currentPercent = 100;
        String targetVer = binary != null ? binary.fwVersion : "";
        state = "rebooting";
        listener.onLog("fota", "Передача 100% завершена! Наушники устанавливают прошивку и перезагружаются самостоятельно (не закрывайте кейс).");
        emitProgress("Передача завершена! Наушники устанавливают прошивку и перезагружаются...");
        binary = null;
        listener.onFinished(targetVer);
    }

    private void emitError(String msg) {
        cancelTimers();
        state = "error";
        binary = null;
        listener.onLog("error", msg);
        emitProgress(msg);
        listener.onError(msg);
    }

    private void emitProgress(String message) {
        BudsModels.FotaBinary bin = binary;
        int total = bin != null ? bin.totalSize : 0;
        BudsModels.FotaSegment seg = bin != null ? bin.segmentById(currentSegmentId) : null;
        int segSize = seg != null ? seg.size : 0;
        int sent = Math.max(bytesSentTotal, (int) (total * (currentPercent / 100.0)));
        double elapsed = Math.max(0.2, (System.currentTimeMillis() - transferStartMs) / 1000.0);
        double speedKB = (sent / 1024.0) / elapsed;
        int remaining = Math.max(0, total - sent);
        int eta = speedKB > 0.5 ? (int) ((remaining / 1024.0) / speedKB) : 0;

        JSONObject o = new JSONObject();
        try {
            o.put("state", state);
            o.put("percent", currentPercent);
            o.put("bytesSent", sent);
            o.put("totalBytes", total);
            o.put("speedKBps", Math.round(speedKB * 10.0) / 10.0);
            o.put("etaSeconds", eta);
            o.put("mtu", mtuSize);
            o.put("segmentId", currentSegmentId);
            o.put("segmentOffset", currentOffset);
            o.put("segmentSize", segSize);
            o.put("targetFileName", bin != null ? bin.fileName : "");
            o.put("targetFwVersion", bin != null ? bin.fwVersion : "");
            o.put("message", message);
        } catch (Exception ignored) {}
        listener.onProgress(o);
    }

    private void armSessionTimeout() {
        cancelSessionTimeout();
        sessionTimer = exec.schedule(() ->
            emitError("Таймаут открытия FOTA-сессии (20 с). Проверьте, что оба наушника подключены и кейс открыт."),
            20, TimeUnit.SECONDS);
    }

    private void armControlTimeout() {
        cancelControlTimeout();
        controlTimer = exec.schedule(() ->
            emitError("Таймаут согласования FOTA_CONTROL (20 с)."),
            20, TimeUnit.SECONDS);
    }

    private void cancelSessionTimeout() {
        if (sessionTimer != null) { sessionTimer.cancel(false); sessionTimer = null; }
    }

    private void cancelControlTimeout() {
        if (controlTimer != null) { controlTimer.cancel(false); controlTimer = null; }
    }

    private void cancelTimers() {
        cancelSessionTimeout();
        cancelControlTimeout();
    }
}
