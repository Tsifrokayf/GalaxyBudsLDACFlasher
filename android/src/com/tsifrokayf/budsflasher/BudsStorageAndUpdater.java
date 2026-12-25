package com.tsifrokayf.budsflasher;

import android.content.Context;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.TimeZone;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Stock backup vault, galaxy-buds-firmware-archive HTTPS client, offline .bdsp patch builder,
 * and GitHub updates.json / Releases update checker + APK downloader for Android.
 */
public final class BudsStorageAndUpdater {
    public static final String APP_VERSION = "1.1.0";
    public static final int APP_VERSION_CODE = 110;
    public static final String AUTHOR = "Tsifrokayf";
    public static final String REPO_URL = "https://github.com/Tsifrokayf/GalaxyBudsLDACFlasher";
    public static final String DONATE_URL = "https://pay.cloudtips.ru/p/d783fec6";

    public final File backupsDir;
    public final File buildsDir;
    public final File updatesDir;
    private final BudsPatchEngine patchEngine;

    public interface LogSink {
        void log(String level, String msg);
        void step(String phase, String msg, int percent);
    }

    public BudsStorageAndUpdater(Context ctx) {
        backupsDir = new File(ctx.getFilesDir(), "backups");
        buildsDir = new File(ctx.getFilesDir(), "builds");
        updatesDir = new File(ctx.getFilesDir(), "updates");
        backupsDir.mkdirs();
        buildsDir.mkdirs();
        updatesDir.mkdirs();

        BudsPatchEngine eng = null;
        try (InputStream is = ctx.getAssets().open("buds_patches.bdsp")) {
            eng = new BudsPatchEngine(readAll(is));
        } catch (Exception ignored) {}
        patchEngine = eng;
    }

    public boolean isPatcherReady() {
        return patchEngine != null;
    }

    public JSONArray listBackups() {
        List<JSONObject> list = new ArrayList<>();
        File[] files = backupsDir.listFiles();
        if (files != null) {
            for (File f : files) {
                if (!f.getName().endsWith(".json")) continue;
                try {
                    JSONObject o = new JSONObject(new String(readFile(f), StandardCharsets.UTF_8));
                    if (new File(o.optString("filePath")).exists()) list.add(o);
                } catch (Exception ignored) {}
            }
        }
        Collections.sort(list, (a, b) -> b.optString("createdAt").compareTo(a.optString("createdAt")));
        JSONArray arr = new JSONArray();
        for (JSONObject o : list) arr.put(o);
        return arr;
    }

    public JSONObject findBackup(String modelCode, String fwVersion) {
        JSONArray all = listBackups();
        for (int i = 0; i < all.length(); i++) {
            JSONObject b = all.optJSONObject(i);
            if (b != null && modelCode.equalsIgnoreCase(b.optString("modelCode"))
                && !fwVersion.isEmpty() && fwVersion.equalsIgnoreCase(b.optString("fwVersion"))) {
                return b;
            }
        }
        return null;
    }

    public boolean deleteBackup(String id) {
        JSONArray all = listBackups();
        for (int i = 0; i < all.length(); i++) {
            JSONObject b = all.optJSONObject(i);
            if (b != null && id.equals(b.optString("id"))) {
                File bin = new File(b.optString("filePath"));
                bin.delete();
                new File(bin.getPath().replaceAll("\\.bin$", ".json")).delete();
                return true;
            }
        }
        return false;
    }

    public JSONObject saveStockBytes(byte[] data, String fileName, String sourceLabel,
                                     String devAddr, String serL, String serR, LogSink sink) throws Exception {
        BudsModels.FotaBinary parsed = new BudsModels.FotaBinary(data, fileName);
        if (parsed.isCustomCodecs) {
            throw new IllegalArgumentException("Файл уже содержит кастомные кодеки (" + String.join(", ", parsed.detectedCodecs) + "). Для бэкапа нужен сток.");
        }
        if (parsed.detectedModel == BudsModels.Model.UNKNOWN) {
            throw new IllegalArgumentException("Не удалось определить модель Galaxy Buds по файлу " + fileName);
        }
        String ver = parsed.fwVersion.isEmpty() ? "UNKNOWN" : parsed.fwVersion;
        String safeName = parsed.detectedModel.code + "_" + ver + "_stock.bin";
        File dstBin = new File(backupsDir, safeName);
        File dstJson = new File(backupsDir, parsed.detectedModel.code + "_" + ver + "_stock.json");
        writeFile(dstBin, data);

        SimpleDateFormat iso = new SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US);
        iso.setTimeZone(TimeZone.getTimeZone("UTC"));
        JSONObject meta = new JSONObject();
        meta.put("id", parsed.detectedModel.code + "_" + ver);
        meta.put("modelCode", parsed.detectedModel.code);
        meta.put("modelDisplayName", parsed.detectedModel.displayName);
        meta.put("fwVersion", ver);
        meta.put("fileName", safeName);
        meta.put("filePath", dstBin.getAbsolutePath());
        meta.put("fileSize", data.length);
        meta.put("sha256", parsed.sha256);
        meta.put("fotaCrc32", String.format(Locale.ROOT, "0x%08x", parsed.trailerCrc32));
        meta.put("createdAt", iso.format(new Date()));
        meta.put("source", sourceLabel);
        meta.put("deviceAddress", devAddr != null ? devAddr : "");
        meta.put("serialLeft", serL != null ? serL : "");
        meta.put("serialRight", serR != null ? serR : "");
        meta.put("isVerified", true);
        writeFile(dstJson, meta.toString(2).getBytes(StandardCharsets.UTF_8));
        if (sink != null) sink.log("backup", "Сохранён бэкап стока: " + safeName + " (CRC32 " + meta.getString("fotaCrc32") + ")");
        return meta;
    }

    public JSONArray listRemoteArchive(String modelCode) throws Exception {
        String api = "https://api.github.com/repos/timschneeb/galaxy-buds-firmware-archive/contents/" + modelCode;
        byte[] raw = httpGet(api, 20000);
        JSONArray items = new JSONArray(new String(raw, StandardCharsets.UTF_8));
        Pattern rx = Pattern.compile("(R510|R420|R530|R540|R630|R640)XX[EU][0-9][A-Z0-9]{4}");
        List<JSONObject> entries = new ArrayList<>();
        for (int i = 0; i < items.length(); i++) {
            JSONObject it = items.getJSONObject(i);
            String name = it.optString("name");
            String dl = it.optString("download_url");
            if (!name.toLowerCase(Locale.ROOT).endsWith(".bin") || dl.isEmpty()) continue;
            Matcher m = rx.matcher(name);
            String ver = m.find() ? m.group(0) : name.replace("FOTA_", "").replace(".bin", "");
            JSONObject e = new JSONObject();
            e.put("modelCode", modelCode);
            e.put("fwVersion", ver);
            e.put("fileName", name);
            e.put("size", it.optInt("size", 0));
            e.put("downloadUrl", dl);
            entries.add(e);
        }
        Collections.sort(entries, (a, b) -> b.optString("fwVersion").compareTo(a.optString("fwVersion")));
        JSONArray out = new JSONArray();
        for (JSONObject e : entries) out.put(e);
        return out;
    }

    public JSONObject downloadStockBackup(String modelCode, String requestedVer,
                                          String devAddr, String serL, String serR, LogSink sink) throws Exception {
        if (requestedVer != null && !requestedVer.isEmpty()) {
            JSONObject ex = findBackup(modelCode, requestedVer);
            if (ex != null) {
                byte[] d = readFile(new File(ex.getString("filePath")));
                if (BudsModels.sha256Hex(d).equalsIgnoreCase(ex.optString("sha256"))) {
                    if (sink != null) {
                        sink.log("backup", "Верифицированный бэкап " + ex.getString("fileName") + " уже в хранилище (SHA256 OK)");
                        sink.step("backup", "Бэкап стока " + ex.getString("fwVersion") + " проверен локально", 100);
                    }
                    return ex;
                }
            }
        }

        if (sink != null) sink.step("backup", "Поиск официального стока " + modelCode + " в архиве...", 20);
        String dlUrl = null;
        String fileName = "FOTA_" + (requestedVer != null && !requestedVer.isEmpty() ? requestedVer : modelCode) + ".bin";
        try {
            JSONArray entries = listRemoteArchive(modelCode);
            if (entries.length() > 0) {
                JSONObject chosen = entries.getJSONObject(0);
                if (requestedVer != null && !requestedVer.isEmpty()) {
                    for (int i = 0; i < entries.length(); i++) {
                        JSONObject cand = entries.getJSONObject(i);
                        if (requestedVer.equalsIgnoreCase(cand.optString("fwVersion"))) {
                            chosen = cand;
                            break;
                        }
                    }
                }
                dlUrl = chosen.getString("downloadUrl");
                fileName = chosen.getString("fileName");
            }
        } catch (Exception e) {
            if (requestedVer != null && !requestedVer.isEmpty()) {
                dlUrl = "https://fw.timschneeberger.me/v3/firmware/download/" + requestedVer;
            } else {
                throw e;
            }
        }
        if (dlUrl == null) throw new IllegalStateException("В архиве не найдено прошивок для " + modelCode);

        if (sink != null) {
            sink.log("backup", "Скачивание стока: " + fileName + "...");
            sink.step("backup", "Скачивание " + fileName + "...", 50);
        }
        byte[] bin = httpGet(dlUrl, 90000);
        if (sink != null) sink.step("backup", "Проверка контейнера FOTA и CRC32...", 85);
        JSONObject saved = saveStockBytes(bin, fileName, "galaxy-buds-firmware-archive (" + fileName + ")", devAddr, serL, serR, sink);
        if (sink != null) sink.step("backup", "Бэкап стока " + saved.getString("fwVersion") + " сохранён", 100);
        return saved;
    }

    public JSONObject inspectFile(File file) throws Exception {
        byte[] data = readFile(file);
        try {
            BudsModels.FotaBinary parsed = new BudsModels.FotaBinary(data, file.getName());
            String volSummary = "";
            File sibJson = new File(file.getPath().replaceAll("\\.bin$", ".json"));
            if (sibJson.exists()) {
                try {
                    JSONObject rep = new JSONObject(new String(readFile(sibJson), StandardCharsets.UTF_8));
                    JSONObject vb = rep.optJSONObject("volume_boost");
                    if (vb != null && vb.optDouble("boost_db", 0.0) > 0.01) {
                        volSummary = String.format(Locale.ROOT, "+%.1f дБ (%+.1f -> %+.1f дБ)",
                            vb.optDouble("boost_db"), vb.optDouble("stock_max_db"), vb.optDouble("patched_max_db"));
                    }
                } catch (Exception ignored) {}
            }
            return parsed.toInspectJson(file.getAbsolutePath(), volSummary);
        } catch (Exception e) {
            JSONObject err = new JSONObject();
            err.put("path", file.getAbsolutePath());
            err.put("fileName", file.getName());
            err.put("fileSize", data.length);
            err.put("validFota", false);
            err.put("magicHex", data.length >= 4 ? String.format(Locale.ROOT, "0x%08X", BudsModels.readU32LE(data, 0)) : "0x00000000");
            err.put("segmentsCount", 0);
            err.put("fotaCrc32", "-");
            err.put("sha256", "-");
            err.put("detectedModel", "UNKNOWN");
            err.put("modelDisplayName", "Некорректный FOTA-файл");
            err.put("fwVersion", "");
            err.put("chip", "-");
            err.put("isUnsigned", false);
            err.put("bootFlagHex", "-");
            err.put("isLdacPatched", false);
            err.put("detectedCodecs", new JSONArray());
            err.put("volumeBoostSummary", "");
            err.put("freeHeadroomKB", 0.0);
            err.put("patcherCompatible", false);
            err.put("statusMessage", e.getMessage());
            return err;
        }
    }

    public JSONArray listBuiltImages() {
        JSONArray arr = new JSONArray();
        File[] files = buildsDir.listFiles();
        if (files == null) return arr;
        Arrays.sort(files, (a, b) -> Long.compare(b.lastModified(), a.lastModified()));
        for (File f : files) {
            if (!f.getName().endsWith(".bin")) continue;
            try { arr.put(inspectFile(f)); } catch (Exception ignored) {}
        }
        return arr;
    }

    public JSONObject buildCustomFromStock(File stockFile, String modelHint, List<String> codecs, double volBoostDb,
                                           String devAddr, String serL, String serR, LogSink sink) throws Exception {
        if (patchEngine == null) throw new IllegalStateException("Офлайн-пакет патчей buds_patches.bdsp не загружен.");
        byte[] stockBytes = readFile(stockFile);
        BudsModels.FotaBinary parsed = new BudsModels.FotaBinary(stockBytes, stockFile.getName());
        String modelCode = parsed.detectedModel != BudsModels.Model.UNKNOWN ? parsed.detectedModel.code : modelHint;

        // If user's current stock is an older build than our verified base stock, transparently fetch the verified base stock for patching
        String reqVer = patchEngine.requiredStockVersion(modelCode);
        String reqSha = patchEngine.requiredStockSha256(modelCode);
        if (!reqSha.isEmpty() && !reqSha.equalsIgnoreCase(parsed.sha256)) {
            if (sink != null) {
                sink.log("patcher", "Текущий сток " + parsed.fwVersion + " отличается от верифицированной базы " + reqVer + ": скачиваем официальную базу " + reqVer + "...");
            }
            JSONObject baseMeta = downloadStockBackup(modelCode, reqVer, devAddr, serL, serR, sink);
            stockFile = new File(baseMeta.getString("filePath"));
            stockBytes = readFile(stockFile);
        }

        if (sink != null) sink.step("patch", "Применение офлайн-патча и пересчёт CRC32...", 45);
        BudsPatchEngine.PatchOutput out = patchEngine.apply(stockBytes, modelCode, codecs, volBoostDb);

        String codecSlug;
        if (out.codecs.size() == 3) codecSlug = "multicodec";
        else if (out.codecs.isEmpty()) codecSlug = "stock";
        else codecSlug = String.join("_", out.codecs);
        String volSlug = out.boostDb >= 0.05 ? String.format(Locale.ROOT, "_vol+%.1fdB", out.boostDb) : "";
        String stem = modelCode + "_" + out.fwVersion + "_" + codecSlug + volSlug;
        File outBin = new File(buildsDir, stem + ".bin");
        File outJson = new File(buildsDir, stem + ".json");
        writeFile(outBin, out.fotaBytes);
        writeFile(outJson, out.reportJson.toString(2).getBytes(StandardCharsets.UTF_8));

        if (sink != null) {
            sink.log("patcher", "Готов образ " + outBin.getName() + " (CRC32 " + out.crc32Hex + ", DAC "
                + String.format(Locale.ROOT, "+%.1f дБ -> %+.1f дБ", out.boostDb, out.patchedMaxDb) + ")");
            sink.step("patch", "Образ готов (" + outBin.getName() + ")", 100);
        }
        return inspectFile(outBin);
    }

    public JSONObject checkForUpdates(boolean manual) {
        JSONObject out = new JSONObject();
        try {
            out.put("manual", manual);
            out.put("localVersion", APP_VERSION);
            String manifestUrl = "https://raw.githubusercontent.com/Tsifrokayf/GalaxyBudsLDACFlasher/main/updates.json?t=" + (System.currentTimeMillis() / 60000L);
            try {
                byte[] raw = httpGet(manifestUrl, 10000);
                JSONObject obj = new JSONObject(new String(raw, StandardCharsets.UTF_8));
                String remVer = obj.optString("version", APP_VERSION);
                int remCode = obj.optInt("versionCode", 0);
                String relUrl = obj.optString("release_url", REPO_URL + "/releases/latest");
                JSONObject plat = obj.optJSONObject("platforms");
                JSONObject andObj = plat != null ? plat.optJSONObject("android") : null;
                String dlUrl = andObj != null ? andObj.optString("url", relUrl) : relUrl;
                String fileName = andObj != null ? andObj.optString("file", "GalaxyBudsFlasher.apk") : "GalaxyBudsFlasher.apk";

                out.put("ok", true);
                out.put("hasUpdate", isRemoteNewer(APP_VERSION, APP_VERSION_CODE, remVer, remCode));
                out.put("remoteVersion", remVer);
                out.put("updatedAt", obj.optString("updated_at", ""));
                out.put("changelog", obj.optJSONArray("changelog") != null ? obj.optJSONArray("changelog") : new JSONArray());
                out.put("downloadUrl", dlUrl);
                out.put("releaseUrl", relUrl);
                out.put("fileName", fileName);
                return out;
            } catch (Exception ignored) {}

            // Fallback: GitHub Releases API
            byte[] raw2 = httpGet("https://api.github.com/repos/Tsifrokayf/GalaxyBudsLDACFlasher/releases/latest", 10000);
            JSONObject rel = new JSONObject(new String(raw2, StandardCharsets.UTF_8));
            String tag = rel.optString("tag_name", APP_VERSION).replaceFirst("^[vV]+", "").trim();
            String htmlUrl = rel.optString("html_url", REPO_URL + "/releases/latest");
            String dlUrl = htmlUrl;
            String fileName = "GalaxyBudsFlasher.apk";
            JSONArray assets = rel.optJSONArray("assets");
            if (assets != null) {
                for (int i = 0; i < assets.length(); i++) {
                    JSONObject a = assets.getJSONObject(i);
                    if (a.optString("name").toLowerCase(Locale.ROOT).endsWith(".apk")) {
                        dlUrl = a.optString("browser_download_url", htmlUrl);
                        fileName = a.optString("name", fileName);
                        break;
                    }
                }
            }
            JSONArray cl = new JSONArray();
            for (String line : rel.optString("body", "").split("\n")) {
                String clean = line.replaceAll("^[\\s\\-*•]+", "").trim();
                if (!clean.isEmpty() && cl.length() < 6) cl.put(clean);
            }
            out.put("ok", true);
            out.put("hasUpdate", isRemoteNewer(APP_VERSION, APP_VERSION_CODE, tag, 0));
            out.put("remoteVersion", tag);
            out.put("updatedAt", rel.optString("published_at", "").length() >= 10 ? rel.optString("published_at").substring(0, 10) : "");
            out.put("changelog", cl);
            out.put("downloadUrl", dlUrl);
            out.put("releaseUrl", htmlUrl);
            out.put("fileName", fileName);
            return out;
        } catch (Exception e) {
            try {
                out.put("ok", false);
                out.put("hasUpdate", false);
                String m = e.getMessage() != null ? e.getMessage() : "нет сети";
                out.put("error", m.contains("404")
                    ? "Релиз ещё не опубликован на GitHub (установлена локальная сборка v" + APP_VERSION + ")."
                    : "Не удалось проверить обновления (" + m + ").");
            } catch (Exception ignored) {}
            return out;
        }
    }

    public File downloadUpdateApk(String urlStr, String fileName) throws Exception {
        String safe = fileName.replaceAll("[^a-zA-Z0-9._-]", "_");
        if (!safe.endsWith(".apk")) safe += ".apk";
        File dst = new File(updatesDir, safe);
        byte[] data = httpGet(urlStr, 120000);
        if (data.length < 50_000) throw new IllegalStateException("Скачанный APK слишком мал");
        writeFile(dst, data);
        return dst;
    }

    private static boolean isRemoteNewer(String localVer, int localCode, String remVer, int remCode) {
        if (remCode > 0 && localCode > 0) return remCode > localCode;
        String[] lp = localVer.split("\\.");
        String[] rp = remVer.split("\\.");
        int n = Math.max(lp.length, rp.length);
        for (int i = 0; i < n; i++) {
            int a = i < lp.length ? parseIntSafe(lp[i]) : 0;
            int b = i < rp.length ? parseIntSafe(rp[i]) : 0;
            if (b != a) return b > a;
        }
        return false;
    }

    private static int parseIntSafe(String s) {
        try { return Integer.parseInt(s.replaceAll("[^0-9]", "")); } catch (Exception e) { return 0; }
    }

    public static byte[] httpGet(String urlStr, int readTimeoutMs) throws Exception {
        HttpURLConnection conn = (HttpURLConnection) new URL(urlStr).openConnection();
        conn.setConnectTimeout(12000);
        conn.setReadTimeout(readTimeoutMs);
        conn.setInstanceFollowRedirects(true);
        conn.setRequestProperty("User-Agent", "GalaxyBudsLDACFlasher/" + APP_VERSION + " (Android)");
        int code = conn.getResponseCode();
        if (code < 200 || code >= 300) throw new IllegalStateException("HTTP " + code);
        try (InputStream is = conn.getInputStream()) {
            return readAll(is);
        }
    }

    public static byte[] readFile(File f) throws Exception {
        try (FileInputStream fis = new FileInputStream(f)) {
            return readAll(fis);
        }
    }

    public static void writeFile(File f, byte[] data) throws Exception {
        try (FileOutputStream fos = new FileOutputStream(f)) {
            fos.write(data);
        }
    }

    public static byte[] readAll(InputStream is) throws Exception {
        ByteArrayOutputStream bos = new ByteArrayOutputStream();
        byte[] buf = new byte[16384];
        int n;
        while ((n = is.read(buf)) >= 0) bos.write(buf, 0, n);
        return bos.toByteArray();
    }
}
