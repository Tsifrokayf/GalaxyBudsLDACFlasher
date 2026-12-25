package com.tsifrokayf.budsflasher;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Pure-Java offline .bdsp (Buds Delta Safe Patch) applier + live hardware DAC volume boost engine.
 * Zero compiler / zero root / zero external deps: produces 100% SHA-256 bit-exact identical
 * FOTA binaries to GalaxyBudsLDAC/buds_ldac_patcher.py across all 6 unsigned BES models.
 */
public final class BudsPatchEngine {
    public static final double MAX_SAFE_DAC_DB = 6.0;
    private static final String[] CODEC_ORDER = { "ldac", "aptx_hd", "aptx" };

    private final JSONObject meta;
    private final byte[] blobPool;

    public BudsPatchEngine(byte[] bdspBytes) throws Exception {
        if (bdspBytes == null || bdspBytes.length < 16) {
            throw new IllegalArgumentException("Повреждён пакет патчей buds_patches.bdsp");
        }
        if (bdspBytes[0] != 'B' || bdspBytes[1] != 'D' || bdspBytes[2] != 'S' || bdspBytes[3] != 'P') {
            throw new IllegalArgumentException("Неверная сигнатура BDSP");
        }
        long ver = BudsModels.readU32LE(bdspBytes, 4);
        if (ver != 1L) throw new IllegalArgumentException("Неподдерживаемая версия BDSP: " + ver);
        int metaLen = (int) BudsModels.readU32LE(bdspBytes, 8);
        int poolLen = (int) BudsModels.readU32LE(bdspBytes, 12);
        if (16 + metaLen + poolLen > bdspBytes.length) {
            throw new IllegalArgumentException("Пакет BDSP обрезан");
        }
        String metaJson = new String(bdspBytes, 16, metaLen, StandardCharsets.UTF_8);
        this.meta = new JSONObject(metaJson);
        this.blobPool = Arrays.copyOfRange(bdspBytes, 16 + metaLen, 16 + metaLen + poolLen);
    }

    public String requiredStockVersion(String modelCode) {
        JSONObject models = meta.optJSONObject("models");
        if (models == null) return "";
        JSONObject m = models.optJSONObject(modelCode);
        return m != null ? m.optString("fw_version", "") : "";
    }

    public String requiredStockSha256(String modelCode) {
        JSONObject models = meta.optJSONObject("models");
        if (models == null) return "";
        JSONObject m = models.optJSONObject(modelCode);
        return m != null ? m.optString("stock_sha256", "") : "";
    }

    public static final class PatchOutput {
        public final byte[] fotaBytes;
        public final String modelCode;
        public final String fwVersion;
        public final List<String> codecs;
        public final double boostDb;
        public final double stockMaxDb;
        public final double patchedMaxDb;
        public final String crc32Hex;
        public final JSONObject reportJson;

        public PatchOutput(byte[] fotaBytes, String modelCode, String fwVersion, List<String> codecs,
                           double boostDb, double stockMaxDb, double patchedMaxDb, String crc32Hex, JSONObject reportJson) {
            this.fotaBytes = fotaBytes;
            this.modelCode = modelCode;
            this.fwVersion = fwVersion;
            this.codecs = codecs;
            this.boostDb = boostDb;
            this.stockMaxDb = stockMaxDb;
            this.patchedMaxDb = patchedMaxDb;
            this.crc32Hex = crc32Hex;
            this.reportJson = reportJson;
        }
    }

    public PatchOutput apply(byte[] stockRaw, String modelCode, List<String> requestedCodecs, double volumeBoostDb) throws Exception {
        JSONObject models = meta.getJSONObject("models");
        if (!models.has(modelCode)) {
            throw new IllegalArgumentException("Модель " + modelCode + " отсутствует в офлайн-пакете патчей");
        }
        JSONObject m = models.getJSONObject(modelCode);
        String expectedSha = m.getString("stock_sha256");
        String gotSha = BudsModels.sha256Hex(stockRaw);
        if (!expectedSha.equalsIgnoreCase(gotSha)) {
            throw new IllegalArgumentException("Офлайн-патч предназначен для официального стока "
                + m.getString("fw_version") + " (SHA256 не совпадает).");
        }

        List<String> active = new ArrayList<>();
        if (requestedCodecs != null) {
            for (String c : CODEC_ORDER) {
                for (String req : requestedCodecs) {
                    if (c.equalsIgnoreCase(req.trim())) {
                        active.add(c);
                        break;
                    }
                }
            }
        }
        double clampedBoost = Math.max(0.0, Math.min(9.0, Math.round(volumeBoostDb * 2.0) / 2.0));
        if (active.isEmpty() && clampedBoost < 0.05) {
            throw new IllegalArgumentException("Выберите хотя бы один кодек или укажите усиление громкости DAC > 0 дБ.");
        }

        String codecsKey = active.isEmpty() ? "none" : String.join(",", active);
        JSONObject var = m.getJSONObject("variants").getJSONObject(codecsKey);

        long fotaMagic = BudsModels.readU32LE(stockRaw, 0);
        int declSize = (int) BudsModels.readU32LE(stockRaw, 4);
        int segCount = (int) BudsModels.readU32LE(stockRaw, 8);
        if (fotaMagic != BudsModels.FotaBinary.MAGIC || declSize != stockRaw.length || segCount != 1) {
            throw new IllegalArgumentException("Некорректный FOTA-контейнер стока");
        }
        int sid = (int) BudsModels.readU32LE(stockRaw, 12);
        int segOff = (int) BudsModels.readU32LE(stockRaw, 20);
        int segSz = (int) BudsModels.readU32LE(stockRaw, 24);
        byte[] pay = Arrays.copyOfRange(stockRaw, segOff, segOff + segSz);

        long bm = BudsModels.readU32LE(pay, 0);
        int bflag = BudsModels.readU16LE(pay, 4);
        if (bm != 0xFFFFFFFFL || bflag != 0) {
            throw new IllegalArgumentException(String.format(Locale.ROOT, "ЗАБЛОКИРОВАНО: подписанный сток (flag=0x%04X)", bflag));
        }

        int origTr = var.getInt("orig_tr");
        int insPad = var.getInt("insert_pad");
        byte[] head = Arrays.copyOfRange(pay, 0, origTr);
        byte[] tail = Arrays.copyOfRange(pay, origTr, pay.length);

        // Apply verified branch & local_feature sites
        JSONArray sites = var.getJSONArray("sites");
        for (int i = 0; i < sites.length(); i++) {
            JSONArray s = sites.getJSONArray(i);
            int off = s.getInt(0);
            byte[] oldB = hexToBytes(s.getString(1));
            byte[] newB = hexToBytes(s.getString(2));
            for (int k = 0; k < oldB.length; k++) {
                if (head[off + k] != oldB[k]) {
                    throw new IllegalStateException(String.format(Locale.ROOT,
                        "Конфликт сигнатуры @0x%x (ожидалось 0x%02x, найдено 0x%02x)",
                        off + k, oldB[k] & 0xFF, head[off + k] & 0xFF));
                }
            }
            System.arraycopy(newB, 0, head, off, newB.length);
        }

        // Apply hardware DAC volume boost (exact match to buds_ldac_patcher.py)
        double stockMaxDb = m.getDouble("stock_max_db");
        double patchedMaxDb = stockMaxDb;
        int volEntriesModified = 0;
        if (clampedBoost >= 0.05) {
            JSONArray v128 = m.getJSONArray("vol128");
            int o128 = v128.getInt(0), s128 = v128.getInt(1), vo128 = v128.getInt(2);
            for (int i = 1; i < 128; i++) {
                int pos = o128 + i * s128 + vo128;
                float cur = readFloatLE(head, pos);
                double nxt = Math.min(MAX_SAFE_DAC_DB, Math.round((cur + clampedBoost) * 1000.0) / 1000.0);
                if (Math.abs(nxt - cur) > 1e-4) {
                    writeFloatLE(head, pos, (float) nxt);
                    volEntriesModified++;
                }
                if (i == 127) patchedMaxDb = Math.round(nxt * 100.0) / 100.0;
            }
            JSONArray v16 = m.getJSONArray("vol16");
            int o16 = v16.getInt(0), s16 = v16.getInt(1), vo16 = v16.getInt(2);
            for (int i = 0; i < 16; i++) {
                int pos = o16 + i * s16 + vo16;
                float cur = readFloatLE(head, pos);
                double nxt = Math.min(MAX_SAFE_DAC_DB, Math.round((cur + clampedBoost) * 1000.0) / 1000.0);
                if (Math.abs(nxt - cur) > 1e-4) {
                    writeFloatLE(head, pos, (float) nxt);
                    volEntriesModified++;
                }
            }
        }

        int blobRawLen = var.getInt("blob_raw_len");
        ByteArrayOutputStream newPayStream = new ByteArrayOutputStream(pay.length + insPad + blobRawLen);
        newPayStream.write(head);
        if (blobRawLen > 0) {
            for (int i = 0; i < insPad; i++) newPayStream.write('\n');
            int blobOff = var.getInt("blob_off");
            int blobCompLen = var.getInt("blob_comp_len");
            byte[] blob = lz4DecompressBlock(blobPool, blobOff, blobCompLen, blobRawLen);
            newPayStream.write(blob);
        }
        newPayStream.write(tail);
        byte[] newPay = newPayStream.toByteArray();

        // Update live CRC32_OF_IMAGE=0xXXXXXXXX tags in BES trailer
        String payLatin = new String(newPay, StandardCharsets.ISO_8859_1);
        Matcher crcMat = Pattern.compile("CRC32_OF_IMAGE=0x([0-9a-fA-F]{8})").matcher(payLatin);
        int liveCrcs = 0;
        while (crcMat.find()) {
            long stored = Long.parseLong(crcMat.group(1), 16);
            if (stored != 0L) {
                int tagStart = crcMat.start();
                long calc = BudsModels.crc32(newPay, 0, tagStart + 17);
                byte[] asciiHex = String.format(Locale.ROOT, "%08x", calc).getBytes(StandardCharsets.US_ASCII);
                System.arraycopy(asciiHex, 0, newPay, tagStart + 17, 8);
                liveCrcs++;
            }
        }
        if (liveCrcs == 0) throw new IllegalStateException("Не найден активный тег CRC32_OF_IMAGE");

        long newSegCrc = BudsModels.crc32(newPay, 0, newPay.length);
        String newCrcHex = String.format(Locale.ROOT, "0x%08x", newSegCrc);
        if (clampedBoost < 0.05) {
            String expCrc = var.getString("expected_crc32");
            if (!expCrc.equalsIgnoreCase(newCrcHex)) {
                throw new IllegalStateException("CRC32 mismatch: got " + newCrcHex + " != expected " + expCrc);
            }
        }

        int newTotalSz = segOff + newPay.length + 4;
        byte[] out = new byte[newTotalSz];
        System.arraycopy(stockRaw, 0, out, 0, segOff);
        BudsModels.writeU32LE(out, 0, BudsModels.FotaBinary.MAGIC);
        BudsModels.writeU32LE(out, 4, newTotalSz);
        BudsModels.writeU32LE(out, 8, 1L);
        BudsModels.writeU32LE(out, 12, sid);
        BudsModels.writeU32LE(out, 16, newSegCrc);
        BudsModels.writeU32LE(out, 20, segOff);
        BudsModels.writeU32LE(out, 24, newPay.length);
        System.arraycopy(newPay, 0, out, segOff, newPay.length);
        BudsModels.writeU32LE(out, segOff + newPay.length, newSegCrc);

        JSONObject rep = new JSONObject();
        rep.put("fw_version", m.getString("fw_version"));
        rep.put("chip", m.getString("chip"));
        JSONArray ca = new JSONArray();
        for (String c : active) ca.put(c);
        rep.put("codecs", ca);
        JSONObject vb = new JSONObject();
        vb.put("boost_db", clampedBoost);
        vb.put("stock_max_db", stockMaxDb);
        vb.put("patched_max_db", patchedMaxDb);
        vb.put("entries_modified", volEntriesModified);
        rep.put("volume_boost", vb);
        rep.put("fota_crc32", newCrcHex);

        return new PatchOutput(out, modelCode, m.getString("fw_version"), active,
            clampedBoost, stockMaxDb, patchedMaxDb, newCrcHex, rep);
    }

    public static byte[] lz4DecompressBlock(byte[] src, int srcOff, int srcLen, int rawLen) {
        if (rawLen == 0) return new byte[0];
        byte[] out = new byte[rawLen];
        int i = srcOff;
        int end = srcOff + srcLen;
        int op = 0;
        while (i < end) {
            int token = src[i++] & 0xFF;
            int litLen = token >>> 4;
            if (litLen == 15) {
                int b;
                do {
                    b = src[i++] & 0xFF;
                    litLen += b;
                } while (b == 255);
            }
            System.arraycopy(src, i, out, op, litLen);
            i += litLen;
            op += litLen;
            if (i >= end) break;
            int offset = (src[i] & 0xFF) | ((src[i + 1] & 0xFF) << 8);
            i += 2;
            if (offset <= 0 || offset > op) throw new IllegalStateException("Bad LZ4 offset " + offset);
            int matchLen = (token & 0x0F) + 4;
            if (matchLen == 19) {
                int b;
                do {
                    b = src[i++] & 0xFF;
                    matchLen += b;
                } while (b == 255);
            }
            int ref = op - offset;
            for (int k = 0; k < matchLen; k++) {
                out[op++] = out[ref + k];
            }
        }
        if (op != rawLen) throw new IllegalStateException("LZ4 decoded " + op + " != " + rawLen);
        return out;
    }

    private static float readFloatLE(byte[] buf, int off) {
        int bits = (buf[off] & 0xFF)
            | ((buf[off + 1] & 0xFF) << 8)
            | ((buf[off + 2] & 0xFF) << 16)
            | ((buf[off + 3] & 0xFF) << 24);
        return Float.intBitsToFloat(bits);
    }

    private static void writeFloatLE(byte[] buf, int off, float v) {
        int bits = Float.floatToRawIntBits(v);
        buf[off] = (byte) (bits & 0xFF);
        buf[off + 1] = (byte) ((bits >>> 8) & 0xFF);
        buf[off + 2] = (byte) ((bits >>> 16) & 0xFF);
        buf[off + 3] = (byte) ((bits >>> 24) & 0xFF);
    }

    private static byte[] hexToBytes(String hex) {
        int len = hex.length();
        byte[] out = new byte[len / 2];
        for (int i = 0; i < len; i += 2) {
            out[i / 2] = (byte) ((Character.digit(hex.charAt(i), 16) << 4)
                + Character.digit(hex.charAt(i + 1), 16));
        }
        return out;
    }
}
