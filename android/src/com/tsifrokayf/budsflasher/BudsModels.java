package com.tsifrokayf.budsflasher;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.zip.CRC32;

public final class BudsModels {

    public enum Model {
        R510("R510", "Galaxy Buds2 Pro", "SM-R510", "BES1600 (BTH Cortex-M33)", true, true, false, -2.0),
        R420("R420", "Galaxy Buds3 FE", "SM-R420", "BES1603 (BTH Cortex-M33)", true, false, true, -8.0),
        R530("R530", "Galaxy Buds3", "SM-R530", "BES1603 (BTH Cortex-M33)", true, false, true, -7.0),
        R540("R540", "Galaxy Buds4", "SM-R540", "BES1603 (BTH Cortex-M33)", true, false, true, -6.0),
        R630("R630", "Galaxy Buds3 Pro", "SM-R630", "BES1700 (BTH Cortex-M33)", true, false, true, -5.0),
        R640("R640", "Galaxy Buds4 Pro", "SM-R640", "BES1702 (BTH Cortex-M55)", true, false, true, -5.0),
        R170("R170", "Galaxy Buds (2019)", "R170", "Broadcom (не BES)", false, false, false, 0.0),
        R175("R175", "Galaxy Buds+", "SM-R175", "Broadcom (не BES)", false, false, false, 0.0),
        R177("R177", "Galaxy Buds2", "SM-R177", "BES2500 (не поддерживается)", false, false, false, 0.0),
        R180("R180", "Galaxy Buds Live", "SM-R180", "Broadcom (не BES)", false, false, false, 0.0),
        R190("R190", "Galaxy Buds Pro", "SM-R190", "Broadcom (не BES)", false, false, false, 0.0),
        R400N("R400N", "Galaxy Buds FE", "SM-R400N", "BES2500 (не поддерживается)", false, false, false, 0.0),
        R410("R410", "Galaxy Buds Core", "SM-R410", "Контейнер 0xABCDABCD (не поддерживается)", false, false, false, 0.0),
        U600("U600", "Galaxy Buds On", "SM-U600", "Подписанный образ (заблокировано)", false, false, true, 0.0),
        UNKNOWN("UNKNOWN", "Неизвестная модель", "", "Неизвестный чип", false, false, false, 0.0);

        public final String code;
        public final String displayName;
        public final String smCode;
        public final String chipName;
        public final boolean supported;
        public final boolean hardwareTested;
        public final boolean fullAsciiSw;
        public final double stockMaxDb;

        Model(String code, String displayName, String smCode, String chipName,
              boolean supported, boolean hardwareTested, boolean fullAsciiSw, double stockMaxDb) {
            this.code = code;
            this.displayName = displayName;
            this.smCode = smCode;
            this.chipName = chipName;
            this.supported = supported;
            this.hardwareTested = hardwareTested;
            this.fullAsciiSw = fullAsciiSw;
            this.stockMaxDb = stockMaxDb;
        }

        public static Model fromCode(String code) {
            if (code == null) return UNKNOWN;
            for (Model m : values()) {
                if (m.code.equalsIgnoreCase(code.trim())) return m;
            }
            return UNKNOWN;
        }

        public static Model fromFirmwareOrSku(String text) {
            if (text == null || text.isEmpty()) return null;
            String up = text.toUpperCase(Locale.ROOT);
            for (Model m : values()) {
                if (m != UNKNOWN && up.contains(m.code)) return m;
            }
            return null;
        }

        private static final String[] OTHER_BRANDS = {
            "oneplus", "redmi", "xiaomi", "pixel", "huawei", "realme",
            "nothing", "cmf", "oppo", "vivo", "honor", "soundcore",
            "anker", "jbl", "sony", "airpods", "bose", "sennheiser",
            "beats", "qcy", "edifier", "moondrop", "1more", "jabra",
            "marshall", "technics", "baseus", "ugreen", "haylou", "freebuds", "earbuds"
        };

        private static boolean hasToken(String low, String token) {
            int idx = 0;
            while ((idx = low.indexOf(token, idx)) >= 0) {
                boolean leftOk = (idx == 0) || !Character.isLetterOrDigit(low.charAt(idx - 1));
                int end = idx + token.length();
                boolean rightOk = (end == low.length()) || !Character.isLetterOrDigit(low.charAt(end));
                if (leftOk && rightOk) return true;
                idx = end;
            }
            return false;
        }

        public static Model fromBluetoothName(String name) {
            if (name == null) return null;
            String low = name.toLowerCase(Locale.ROOT);
            for (String b : OTHER_BRANDS) {
                if (low.contains(b)) return null;
            }
            if (hasToken(low, "sm-r640") || hasToken(low, "buds4 pro")) return R640;
            if (hasToken(low, "sm-r540") || hasToken(low, "buds4")) return R540;
            if (hasToken(low, "sm-r630") || hasToken(low, "buds3 pro")) return R630;
            if (hasToken(low, "sm-r420") || hasToken(low, "buds3 fe")) return R420;
            if (hasToken(low, "sm-r530") || hasToken(low, "buds3")) return R530;
            if (hasToken(low, "sm-r510") || hasToken(low, "buds2 pro")) return R510;
            if (hasToken(low, "sm-r177") || hasToken(low, "buds2")) return R177;
            if (hasToken(low, "sm-r400n") || hasToken(low, "buds fe")) return R400N;
            if (hasToken(low, "sm-r410") || hasToken(low, "buds core")) return R410;
            if (hasToken(low, "sm-r190") || hasToken(low, "galaxy buds pro") || low.equals("buds pro")) return R190;
            if (hasToken(low, "sm-r180") || hasToken(low, "buds live")) return R180;
            if (hasToken(low, "sm-r175") || low.contains("buds+") || hasToken(low, "buds plus")) return R175;
            if (hasToken(low, "sm-u600") || hasToken(low, "galaxy able") || hasToken(low, "buds on")) return U600;
            if (hasToken(low, "sm-r170") || hasToken(low, "galaxy buds")) return R170;
            return null;
        }
    }

    // ---------- Samsung SPP Framing & CRC16-CCITT ----------
    public static final int MSG_DEBUG_SKU = 0x22;
    public static final int MSG_DEBUG_GET_VERSION = 0x24;
    public static final int MSG_DEBUG_GET_ALL_DATA = 0x26;
    public static final int MSG_DEBUG_BUILD_INFO = 0x28;
    public static final int MSG_DEBUG_SERIAL_NUMBER = 0x29;
    public static final int MSG_STATUS_UPDATED = 0x60;
    public static final int MSG_EXTENDED_STATUS_UPDATED = 0x61;
    public static final int MSG_VERSION_INFO = 0x63;
    public static final int MSG_MANAGER_INFO = 0x88;
    public static final int MSG_FOTA_DEVICE_INFO_SW_VERSION = 0xB4;
    public static final int MSG_FOTA_RESULT = 0xB9;        // 185 (exact GalaxyBudsClient)
    public static final int MSG_FOTA_OPEN = 0xBB;          // 187 (exact GalaxyBudsClient)
    public static final int MSG_FOTA_CONTROL = 0xBC;       // 188 (exact GalaxyBudsClient)
    public static final int MSG_FOTA_DOWNLOAD_DATA = 0xBD; // 189 (exact GalaxyBudsClient)
    public static final int MSG_FOTA_UPDATE = 0xBE;        // 190 (exact GalaxyBudsClient)

    private static final int[] CRC16_TABLE = new int[256];
    static {
        for (int i = 0; i < 256; i++) {
            int crc = i << 8;
            for (int j = 0; j < 8; j++) {
                if ((crc & 0x8000) != 0) crc = ((crc << 1) ^ 0x1021) & 0xFFFF;
                else crc = (crc << 1) & 0xFFFF;
            }
            CRC16_TABLE[i] = crc;
        }
    }

    public static int crc16Ccitt(byte[] buf, int off, int len) {
        int crc = 0;
        for (int i = off; i < off + len; i++) {
            int b = buf[i] & 0xFF;
            crc = ((crc << 8) ^ CRC16_TABLE[((crc >>> 8) ^ b) & 0xFF]) & 0xFFFF;
        }
        return crc;
    }

    public static final class SppFrame {
        public final int id;
        public final boolean isResponse;
        public final boolean isFragment;
        public final byte[] payload;

        public SppFrame(int id, boolean isResponse, byte[] payload, boolean isFragment) {
            this.id = id & 0xFF;
            this.isResponse = isResponse;
            this.payload = payload != null ? payload : new byte[0];
            this.isFragment = isFragment;
        }

        public byte[] encode() {
            int crcDataLen = 1 + payload.length;
            byte[] crcBuf = new byte[crcDataLen];
            crcBuf[0] = (byte) id;
            System.arraycopy(payload, 0, crcBuf, 1, payload.length);
            int crc = crc16Ccitt(crcBuf, 0, crcDataLen);

            int sizeField = 1 + payload.length + 2;
            int header = sizeField & 0x03FF;
            if (isResponse) header |= 0x1000;
            if (isFragment) header |= 0x2000;

            byte[] out = new byte[1 + 2 + 1 + payload.length + 2 + 1];
            int p = 0;
            out[p++] = (byte) 0xFD;
            out[p++] = (byte) (header & 0xFF);
            out[p++] = (byte) ((header >>> 8) & 0xFF);
            out[p++] = (byte) id;
            System.arraycopy(payload, 0, out, p, payload.length);
            p += payload.length;
            out[p++] = (byte) (crc & 0xFF);
            out[p++] = (byte) ((crc >>> 8) & 0xFF);
            out[p] = (byte) 0xDD;
            return out;
        }
    }

    public static final class SppStreamParser {
        private final ByteArrayOutputStream buf = new ByteArrayOutputStream();

        public synchronized void reset() {
            buf.reset();
        }

        public synchronized List<SppFrame> feed(byte[] chunk, int len) {
            buf.write(chunk, 0, len);
            byte[] data = buf.toByteArray();
            List<SppFrame> out = new ArrayList<>();
            int pos = 0;
            int n = data.length;

            while (pos < n) {
                while (pos < n && (data[pos] & 0xFF) != 0xFD) pos++;
                if (pos >= n) break;
                if (n - pos < 7) break;

                int hdr = (data[pos + 1] & 0xFF) | ((data[pos + 2] & 0xFF) << 8);
                int sizeField = hdr & 0x03FF;
                boolean isResp = (hdr & 0x1000) != 0;
                boolean isFrag = (hdr & 0x2000) != 0;
                if (sizeField < 3 || sizeField > 1020) {
                    pos++;
                    continue;
                }
                int totalLen = 1 + 2 + sizeField + 1;
                if (n - pos < totalLen) break;

                if ((data[pos + totalLen - 1] & 0xFF) != 0xDD) {
                    pos++;
                    continue;
                }
                int id = data[pos + 3] & 0xFF;
                int payloadLen = sizeField - 3;
                byte[] check = new byte[1 + payloadLen + 2];
                System.arraycopy(data, pos + 3, check, 0, 1 + payloadLen);
                // Samsung stores CRC16 byte-swapped (lo then hi); swapped order gives residue 0
                check[1 + payloadLen] = data[pos + 3 + 1 + payloadLen + 1];
                check[1 + payloadLen + 1] = data[pos + 3 + 1 + payloadLen];
                if (crc16Ccitt(check, 0, check.length) != 0) {
                    pos++;
                    continue;
                }

                byte[] payload = Arrays.copyOfRange(data, pos + 4, pos + 4 + payloadLen);
                out.add(new SppFrame(id, isResp, payload, isFrag));
                pos += totalLen;
            }

            buf.reset();
            if (pos < n) buf.write(data, pos, n - pos);
            return out;
        }
    }

    // ---------- Message Decoders ----------
    public static SppFrame makeManagerInfoRequest() {
        return new SppFrame(MSG_MANAGER_INFO, false, new byte[]{ 1, 1, 34 }, false);
    }

    public static final class StatusFields {
        public int battL, battR, battCase;
        public boolean coupled, chgL, chgR, chgCase;
    }

    public static StatusFields decodeStatus(byte[] p, boolean extended, Model model) {
        if (extended) {
            if (p.length < 8) return null;
            int rev = p[0] & 0xFF;
            StatusFields s = new StatusFields();
            s.battL = p[2] & 0xFF;
            s.battR = p[3] & 0xFF;
            s.coupled = p[4] != 0;
            s.battCase = p[7] & 0xFF;
            if (p.length > 43 && (model != Model.R510 || rev >= 11)) {
                int cs = p[43] & 0xFF;
                s.chgL = (cs & 0x10) != 0;
                s.chgR = (cs & 0x04) != 0;
                s.chgCase = (cs & 0x01) != 0;
            }
            return s;
        } else {
            if (p.length < 7) return null;
            StatusFields s = new StatusFields();
            s.battL = p[1] & 0xFF;
            s.battR = p[2] & 0xFF;
            s.coupled = p[3] != 0;
            s.battCase = p[6] & 0xFF;
            if (p.length >= 8) {
                int cs = p[7] & 0xFF;
                s.chgL = (cs & 0x10) != 0;
                s.chgR = (cs & 0x04) != 0;
                s.chgCase = (cs & 0x01) != 0;
            }
            return s;
        }
    }

    public static String decodeAscii(byte[] p) {
        StringBuilder sb = new StringBuilder();
        for (byte b : p) {
            int v = b & 0xFF;
            if (v >= 0x20 && v <= 0x7E) sb.append((char) v);
        }
        return sb.toString().trim();
    }

    private static final String[] SW_MONTH = {"A","B","C","D","E","F","G","H","I","J","K","L"};
    private static final String[] SW_YEAR  = {"O","P","Q","R","S","T","U","V","W","X","Y","Z"};
    private static final String[] SW_REL = {"0","1","2","3","4","5","6","7","8","9","A","B","C","D","E","F","G","H","I","J","K","L","M","N","O","P","Q","R","S","T","U","V","W","X","Y","Z"};

    public static String[] decodeDebugGetAllData(byte[] p, Model model) {
        if (p.length < 6) return null;
        String hw = String.format(Locale.ROOT, "rev%X.%X", (p[1] & 0xF0) >> 4, p[1] & 0x0F);

        if (p.length >= 22) {
            String ascii = decodeAscii(Arrays.copyOfRange(p, 2, 22));
            if (ascii.length() >= 10 && Model.fromFirmwareOrSku(ascii) != null) {
                return new String[]{ hw, ascii };
            }
        }

        String sw = "";
        if (!model.fullAsciiSw) {
            String swVar = (p[2] & 1) == 0 ? "E" : "U";
            int yrIdx = (p[3] & 0xF0) >> 4;
            int moIdx = p[3] & 0x0F;
            int relIdx = p[4] & 0xFF;
            String yr = (yrIdx >= 0 && yrIdx < SW_YEAR.length) ? SW_YEAR[yrIdx] : "?";
            String mo = (moIdx >= 0 && moIdx < SW_MONTH.length) ? SW_MONTH[moIdx] : "?";
            String rel = (relIdx >= 0 && relIdx < SW_REL.length) ? SW_REL[relIdx] : "?";
            String prefix = (model != Model.UNKNOWN) ? model.code : "R510";
            sw = prefix + "XX" + swVar + "0A" + yr + mo + rel;
        }
        return new String[]{ hw, sw };
    }

    public static String[] decodeSerialNumbers(byte[] p) {
        if (p.length < 22) return null;
        String l = decodeAscii(Arrays.copyOfRange(p, 0, 11));
        String r = decodeAscii(Arrays.copyOfRange(p, 11, 22));
        return new String[]{ l, r };
    }

    public static String describeFotaError(int code) {
        switch (code) {
            case 0x00: return "Успешно";
            case 0x90: return "Наушники не связаны друг с другом (0x90). Откройте кейс с обоими наушниками.";
            case 12:   return "Размер файла превышает лимит Flash (12)";
            case 13:   return "Ошибка драйвера Flash памяти (13)";
            case 18:   return "Ошибка стирания Flash (18)";
            case 19:   return "Ошибка записи Flash (19)";
            case 20:   return "Совпадающий CRC (20)";
            case 21:   return "Неверное смещение данных (21)";
            case 22:   return "Второй наушник прервал обновление (22)";
            case 154:  return "Ошибка контрольной суммы CRC (154)";
            case 155:  return "Слишком низкий заряд батареи наушников (155)";
            case 156:  return "Таймаут операции (156)";
            case 162:  return "Кейс закрыт, откройте кейс (162)";
            case 181:  return "Несоответствие образа (181)";
            case 183:  return "Не совпал расчётный CRC прошивки (183)";
            default:   return String.format(Locale.ROOT, "Код ошибки наушников: %d (0x%02X)", code, code);
        }
    }

    // ---------- FOTA 0xCAFECAFE Binary Parser ----------
    public static long readU32LE(byte[] b, int off) {
        return ((long) (b[off] & 0xFF))
            | (((long) (b[off + 1] & 0xFF)) << 8)
            | (((long) (b[off + 2] & 0xFF)) << 16)
            | (((long) (b[off + 3] & 0xFF)) << 24);
    }

    public static int readU16LE(byte[] b, int off) {
        return (b[off] & 0xFF) | ((b[off + 1] & 0xFF) << 8);
    }

    public static void writeU32LE(byte[] b, int off, long v) {
        b[off] = (byte) (v & 0xFF);
        b[off + 1] = (byte) ((v >>> 8) & 0xFF);
        b[off + 2] = (byte) ((v >>> 16) & 0xFF);
        b[off + 3] = (byte) ((v >>> 24) & 0xFF);
    }

    public static long crc32(byte[] data, int off, int len) {
        CRC32 c = new CRC32();
        c.update(data, off, len);
        return c.getValue() & 0xFFFFFFFFL;
    }

    public static String sha256Hex(byte[] data) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] dig = md.digest(data);
            StringBuilder sb = new StringBuilder(64);
            for (byte x : dig) sb.append(String.format(Locale.ROOT, "%02x", x & 0xFF));
            return sb.toString();
        } catch (Exception e) {
            return "";
        }
    }

    public static int indexOfBytes(byte[] hay, int start, int end, byte[] needle) {
        outer:
        for (int i = start; i <= end - needle.length; i++) {
            for (int j = 0; j < needle.length; j++) {
                if (hay[i + j] != needle[j]) continue outer;
            }
            return i;
        }
        return -1;
    }

    public static final class FotaSegment {
        public final int id;
        public final long crc32;
        public final int position;
        public final int size;
        public final byte[] rawData;

        public FotaSegment(int id, long crc32, int position, int size, byte[] rawData) {
            this.id = id;
            this.crc32 = crc32;
            this.position = position;
            this.size = size;
            this.rawData = rawData;
        }
    }

    public static final class FotaBinary {
        public static final long MAGIC = 0xCAFECAFEL;
        private static final Pattern VER_PATTERN = Pattern.compile("(R640|R630|R540|R530|R420|R510|R410|R400N|R177|R190|R180|R175|R170|U600)XX[EU][0-9][A-Z0-9]{4}");

        public final String fileName;
        public final int totalSize;
        public final List<FotaSegment> segments;
        public final long trailerCrc32;
        public final String sha256;
        public final Model detectedModel;
        public final String fwVersion;
        public final long bootMagic;
        public final int bootFlag;
        public final String chip;
        public final String chipSubsys;
        public final String trailerSummary;
        public final double freeHeadroomKB;
        public final List<String> detectedCodecs;
        public final boolean isCustomCodecs;

        public FotaBinary(byte[] data, String fileName) throws Exception {
            if (data.length < 32) throw new IllegalArgumentException("Файл прошивки обрезан");
            long m = readU32LE(data, 0);
            if (m != MAGIC) throw new IllegalArgumentException(String.format(Locale.ROOT, "Неверная сигнатура FOTA: 0x%08X", m));
            int decl = (int) readU32LE(data, 4);
            if (decl != data.length) throw new IllegalArgumentException("Размер файла не совпадает с заголовком FOTA");
            int segCnt = (int) readU32LE(data, 8);
            if (segCnt <= 0 || segCnt > 32) throw new IllegalArgumentException("Нет сегментов FOTA");
            if (data.length < 12 + segCnt * 16 + 4) throw new IllegalArgumentException("Файл обрезан");

            List<FotaSegment> segs = new ArrayList<>();
            for (int i = 0; i < segCnt; i++) {
                int base = 12 + i * 16;
                int id = (int) readU32LE(data, base);
                long scrc = readU32LE(data, base + 4);
                int pos = (int) readU32LE(data, base + 8);
                int sz = (int) readU32LE(data, base + 12);
                if (pos < 0 || sz < 0 || pos + sz > data.length) throw new IllegalArgumentException("Сегмент выходит за пределы файла");
                long calc = crc32(data, pos, sz);
                if (calc != scrc) throw new IllegalArgumentException("Повреждена CRC32 сегмента #" + id);
                segs.add(new FotaSegment(id, scrc, pos, sz, Arrays.copyOfRange(data, pos, pos + sz)));
            }

            this.fileName = fileName;
            this.totalSize = decl;
            this.segments = segs;
            this.trailerCrc32 = readU32LE(data, data.length - 4);
            this.sha256 = sha256Hex(data);

            FotaSegment s0 = segs.get(0);
            if (s0.rawData.length >= 16) {
                this.bootMagic = readU32LE(s0.rawData, 0);
                this.bootFlag = readU16LE(s0.rawData, 4);
            } else {
                this.bootMagic = 0;
                this.bootFlag = 0xFFFF;
            }

            String ver = "";
            String latin = new String(s0.rawData, StandardCharsets.ISO_8859_1);
            Matcher mat = VER_PATTERN.matcher(latin);
            if (mat.find()) ver = mat.group(0);
            if (ver.isEmpty()) {
                Matcher mf = VER_PATTERN.matcher(fileName);
                if (mf.find()) ver = mf.group(0);
            }
            this.fwVersion = ver;

            Model det = Model.fromFirmwareOrSku(ver);
            if (det == null) {
                Model[] order = { Model.U600, Model.R640, Model.R540, Model.R630, Model.R420, Model.R530, Model.R410, Model.R400N, Model.R510, Model.R177, Model.R190, Model.R180, Model.R175, Model.R170 };
                for (Model cand : order) {
                    byte[] needle = cand.smCode.getBytes(StandardCharsets.UTF_8);
                    if (needle.length > 0 && indexOfBytes(data, 0, data.length, needle) >= 0) {
                        det = cand;
                        break;
                    }
                }
            }
            if (det == null) det = Model.fromFirmwareOrSku(fileName);
            this.detectedModel = (det != null) ? det : Model.UNKNOWN;

            String chipVal = this.detectedModel.chipName;
            String chipSubsysVal = "";
            List<String> trailerParts = new ArrayList<>();
            double freeKb = 0.0;
            int tailStart = Math.max(0, s0.rawData.length - 4096);
            String tr = new String(s0.rawData, tailStart, s0.rawData.length - tailStart, StandardCharsets.ISO_8859_1);
            Matcher cm = Pattern.compile("CHIP=([^\\r\\n\\x00]+)").matcher(tr);
            if (cm.find()) {
                chipVal = cm.group(1).trim();
                trailerParts.add("CHIP=" + chipVal);
            }
            Matcher csm = Pattern.compile("CHIP_SUBSYS=([^\\r\\n\\x00]+)").matcher(tr);
            if (csm.find()) {
                chipSubsysVal = csm.group(1).trim();
                trailerParts.add("CHIP_SUBSYS=" + chipSubsysVal);
                if (!chipSubsysVal.isEmpty()) chipVal = chipVal + " (" + chipSubsysVal + ")";
            }
            String[] extraKeys = { "KERNEL", "OTA_CODE_OFFSET", "OTA_REMAP_OFFSET", "ACTUAL_FLASH_REMAP_SIZE", "REV_INFO", "BUILD_DATE" };
            for (String k : extraKeys) {
                Matcher km = Pattern.compile(k + "=([^\\r\\n\\x00]+)").matcher(tr);
                if (km.find()) trailerParts.add(k + "=" + km.group(1).trim());
            }
            long co = parseHexTag("OTA_CODE_OFFSET", tr, 0x20000L);
            long ro = parseHexTag("OTA_REMAP_OFFSET", tr, 0x700000L);
            long limit = ro - co;
            Matcher rsz = Pattern.compile("ACTUAL_FLASH_REMAP_SIZE=([^\\r\\n\\x00]+)").matcher(tr);
            if (rsz.find()) {
                String val = rsz.group(1).trim();
                try {
                    if (val.contains("-")) {
                        String[] ps = val.split("-");
                        limit = Long.parseLong(ps[0].replace("0x", "").trim(), 16) - Long.parseLong(ps[1].replace("0x", "").trim(), 16);
                    } else if (val.startsWith("0x")) {
                        limit = Long.parseLong(val.substring(2), 16);
                    }
                } catch (Exception ignored) {}
            }
            freeKb = Math.round(((limit - s0.rawData.length) / 1024.0) * 10.0) / 10.0;
            this.chip = chipVal;
            this.chipSubsys = chipSubsysVal;
            this.trailerSummary = String.join(" | ", trailerParts);
            this.freeHeadroomKB = freeKb;

            int checkStart = Math.max(0, s0.rawData.length - 65536);
            List<String> codecs = new ArrayList<>();
            byte[] ldac1 = { 0x2D, 0x01, 0x00, 0x00, (byte) 0xAA, 0x00, 0x3C, 0x07 };
            byte[] ldac2 = { 0x2D, 0x01, 0x00, 0x00, (byte) 0xAA, 0x00, 0x34, 0x07 };
            byte[] aptxHd = { (byte) 0xD7, 0x00, 0x00, 0x00, 0x24, 0x00, 0x32, 0x00 };
            byte[] aptx = { 0x4F, 0x00, 0x00, 0x00, 0x01, 0x00, 0x32 };
            if (indexOfBytes(s0.rawData, checkStart, s0.rawData.length, ldac1) >= 0
                || indexOfBytes(s0.rawData, checkStart, s0.rawData.length, ldac2) >= 0) {
                codecs.add("LDAC");
            }
            if (indexOfBytes(s0.rawData, checkStart, s0.rawData.length, aptxHd) >= 0) {
                codecs.add("aptX HD");
            }
            if (indexOfBytes(s0.rawData, checkStart, s0.rawData.length, aptx) >= 0) {
                codecs.add("aptX");
            }
            this.detectedCodecs = codecs;
            this.isCustomCodecs = !codecs.isEmpty();
        }

        private static long parseHexTag(String key, String tr, long def) {
            Matcher m = Pattern.compile(key + "=0x([0-9a-fA-F]+)").matcher(tr);
            if (m.find()) {
                try { return Long.parseLong(m.group(1), 16); } catch (Exception ignored) {}
            }
            return def;
        }

        public byte[] serializeTable() {
            byte[] out = new byte[5 + segments.size() * 9];
            writeU32LE(out, 0, trailerCrc32);
            out[4] = (byte) (segments.size() & 0xFF);
            int p = 5;
            for (FotaSegment s : segments) {
                out[p++] = (byte) (s.id & 0xFF);
                writeU32LE(out, p, s.size); p += 4;
                writeU32LE(out, p, s.crc32); p += 4;
            }
            return out;
        }

        public FotaSegment segmentById(int id) {
            for (FotaSegment s : segments) if (s.id == id) return s;
            return null;
        }

        public JSONObject toInspectJson(String path, String volSummary) {
            JSONObject o = new JSONObject();
            boolean isBes = segments.size() == 1 && bootMagic == 0xFFFFFFFFL;
            boolean isUnsigned = isBes && bootFlag == 0;
            boolean isVolPatched = volSummary != null && !volSummary.isEmpty();
            boolean isCustom = isCustomCodecs || isVolPatched;
            boolean compat = isUnsigned && detectedModel.supported;

            String msg;
            if (isCustom) {
                if (!isUnsigned) msg = "Образ имеет ненулевой флаг подписи";
                else if (isCustomCodecs && isVolPatched) msg = "Кастомный образ: " + String.join(" + ", detectedCodecs) + ", DAC " + volSummary;
                else if (isCustomCodecs) msg = "Верифицированный образ: " + String.join(" + ", detectedCodecs);
                else msg = "Сток с усилением громкости DAC " + volSummary;
            } else if (!isBes) {
                msg = "Неподдерживаемый формат прошивки (не BES)";
            } else if (!isUnsigned) {
                msg = String.format(Locale.ROOT, "ЗАБЛОКИРОВАНО: прошивка подписана (boot_struct.flag = 0x%04X)", bootFlag);
            } else if (!detectedModel.supported) {
                msg = "Модель " + detectedModel.displayName + " не поддерживается патчером";
            } else {
                msg = "Неподписанный сток BES, готов к патчингу или откату";
            }

            try {
                o.put("path", path);
                o.put("fileName", fileName);
                o.put("fileSize", totalSize);
                o.put("validFota", true);
                o.put("magicHex", "0xCAFECAFE");
                o.put("segmentsCount", segments.size());
                o.put("fotaCrc32", String.format(Locale.ROOT, "0x%08x", trailerCrc32));
                o.put("sha256", sha256);
                o.put("detectedModel", detectedModel.code);
                o.put("modelDisplayName", detectedModel.displayName);
                o.put("fwVersion", fwVersion);
                o.put("chip", chip);
                o.put("chipSubsys", chipSubsys);
                o.put("bootMagicHex", String.format(Locale.ROOT, "0x%08X", bootMagic));
                o.put("isUnsigned", isUnsigned);
                o.put("bootFlagHex", String.format(Locale.ROOT, "0x%04X", bootFlag));
                o.put("isLdacPatched", isCustom);
                JSONArray ca = new JSONArray();
                for (String c : detectedCodecs) ca.put(c);
                o.put("detectedCodecs", ca);
                o.put("volumeBoostSummary", volSummary != null ? volSummary : "");
                o.put("freeHeadroomKB", freeHeadroomKB);
                o.put("trailerSummary", trailerSummary);
                o.put("patcherCompatible", compat);
                o.put("statusMessage", msg);
            } catch (Exception ignored) {}
            return o;
        }
    }
}
