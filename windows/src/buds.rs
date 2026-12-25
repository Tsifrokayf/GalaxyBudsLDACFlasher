use crate::crypto::{crc16_ccitt, crc32, sha256_hex};
use crate::json::JVal;
use std::time::Instant;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BudsModel {
    R510, R420, R530, R540, R630, R640,
    R170, R175, R177, R180, R190, R400N, R410, U600,
    Unknown,
}

impl BudsModel {
    pub fn code(self) -> &'static str {
        match self {
            Self::R510 => "R510", Self::R420 => "R420", Self::R530 => "R530",
            Self::R540 => "R540", Self::R630 => "R630", Self::R640 => "R640",
            Self::R170 => "R170", Self::R175 => "R175", Self::R177 => "R177",
            Self::R180 => "R180", Self::R190 => "R190", Self::R400N => "R400N",
            Self::R410 => "R410", Self::U600 => "U600", Self::Unknown => "UNKNOWN",
        }
    }

    pub fn display_name(self) -> &'static str {
        match self {
            Self::R510 => "Galaxy Buds2 Pro", Self::R420 => "Galaxy Buds3 FE",
            Self::R530 => "Galaxy Buds3", Self::R540 => "Galaxy Buds4",
            Self::R630 => "Galaxy Buds3 Pro", Self::R640 => "Galaxy Buds4 Pro",
            Self::R170 => "Galaxy Buds (2019)", Self::R175 => "Galaxy Buds+",
            Self::R177 => "Galaxy Buds2", Self::R180 => "Galaxy Buds Live",
            Self::R190 => "Galaxy Buds Pro", Self::R400N => "Galaxy Buds FE",
            Self::R410 => "Galaxy Buds Core", Self::U600 => "Galaxy Buds On",
            Self::Unknown => "Неизвестная модель",
        }
    }

    pub fn sm_code(self) -> &'static str {
        match self {
            Self::R510 => "SM-R510", Self::R420 => "SM-R420", Self::R530 => "SM-R530",
            Self::R540 => "SM-R540", Self::R630 => "SM-R630", Self::R640 => "SM-R640",
            Self::R170 => "R170", Self::R175 => "SM-R175", Self::R177 => "SM-R177",
            Self::R180 => "SM-R180", Self::R190 => "SM-R190", Self::R400N => "SM-R400N",
            Self::R410 => "SM-R410", Self::U600 => "SM-U600", Self::Unknown => "",
        }
    }

    pub fn chip_name(self) -> &'static str {
        match self {
            Self::R510 => "BES1600 (BTH Cortex-M33)",
            Self::R420 | Self::R530 | Self::R540 => "BES1603 (BTH Cortex-M33)",
            Self::R630 => "BES1700 (BTH Cortex-M33)",
            Self::R640 => "BES1702 (BTH Cortex-M55)",
            Self::R177 | Self::R400N => "BES2500 (не поддерживается)",
            Self::R410 => "Контейнер 0xABCDABCD (не поддерживается)",
            Self::U600 => "Подписанный образ (заблокировано)",
            Self::R170 | Self::R175 | Self::R180 | Self::R190 => "Broadcom (не BES)",
            Self::Unknown => "Неизвестный чип",
        }
    }

    pub fn supported(self) -> bool {
        matches!(self, Self::R510 | Self::R420 | Self::R530 | Self::R540 | Self::R630 | Self::R640)
    }

    pub fn hardware_tested(self) -> bool {
        self == Self::R510
    }

    pub fn full_ascii_sw(self) -> bool {
        matches!(self, Self::R420 | Self::R530 | Self::R540 | Self::R630 | Self::R640 | Self::U600)
    }

    pub fn stock_max_db(self) -> f64 {
        match self {
            Self::R510 => -2.0,
            Self::R420 => -8.0,
            Self::R530 => -7.0,
            Self::R540 => -6.0,
            Self::R630 | Self::R640 => -5.0,
            _ => 0.0,
        }
    }

    pub fn from_code(s: &str) -> Self {
        match s.trim().to_ascii_uppercase().as_str() {
            "R510" => Self::R510, "R420" => Self::R420, "R530" => Self::R530,
            "R540" => Self::R540, "R630" => Self::R630, "R640" => Self::R640,
            "R170" => Self::R170, "R175" => Self::R175, "R177" => Self::R177,
            "R180" => Self::R180, "R190" => Self::R190, "R400N" => Self::R400N,
            "R410" => Self::R410, "U600" => Self::U600,
            _ => Self::Unknown,
        }
    }

    pub fn from_fw_or_sku(text: &str) -> Option<Self> {
        let up = text.to_ascii_uppercase();
        let all = [
            Self::U600, Self::R640, Self::R540, Self::R630, Self::R420, Self::R530,
            Self::R410, Self::R400N, Self::R510, Self::R177, Self::R190, Self::R180,
            Self::R175, Self::R170,
        ];
        all.into_iter().find(|m| up.contains(m.code()))
    }

    pub fn from_bt_name(name: &str) -> Option<Self> {
        let low = name.to_lowercase();
        let other_brands = [
            "oneplus", "redmi", "xiaomi", "pixel", "huawei", "realme",
            "nothing", "cmf", "oppo", "vivo", "honor", "soundcore",
            "anker", "jbl", "sony", "airpods", "bose", "sennheiser",
            "beats", "qcy", "edifier", "moondrop", "1more", "jabra",
            "marshall", "technics", "baseus", "ugreen", "haylou", "freebuds", "earbuds",
        ];
        if other_brands.iter().any(|b| low.contains(b)) {
            return None;
        }
        let has_token = |tok: &str| -> bool {
            let mut start = 0;
            while let Some(pos) = low[start..].find(tok) {
                let abs = start + pos;
                let left_ok = abs == 0 || !low[..abs].chars().next_back().unwrap().is_alphanumeric();
                let end = abs + tok.len();
                let right_ok = end == low.len() || !low[end..].chars().next().unwrap().is_alphanumeric();
                if left_ok && right_ok { return true; }
                start = end;
            }
            false
        };
        if has_token("sm-r640") || has_token("buds4 pro") { return Some(Self::R640); }
        if has_token("sm-r540") || has_token("buds4") { return Some(Self::R540); }
        if has_token("sm-r630") || has_token("buds3 pro") { return Some(Self::R630); }
        if has_token("sm-r420") || has_token("buds3 fe") { return Some(Self::R420); }
        if has_token("sm-r530") || has_token("buds3") { return Some(Self::R530); }
        if has_token("sm-r510") || has_token("buds2 pro") { return Some(Self::R510); }
        if has_token("sm-r177") || has_token("buds2") { return Some(Self::R177); }
        if has_token("sm-r400n") || has_token("buds fe") { return Some(Self::R400N); }
        if has_token("sm-r410") || has_token("buds core") { return Some(Self::R410); }
        if has_token("sm-r190") || has_token("galaxy buds pro") || low == "buds pro" { return Some(Self::R190); }
        if has_token("sm-r180") || has_token("buds live") { return Some(Self::R180); }
        if has_token("sm-r175") || low.contains("buds+") || has_token("buds plus") { return Some(Self::R175); }
        if has_token("sm-u600") || has_token("galaxy able") || has_token("buds on") { return Some(Self::U600); }
        if has_token("sm-r170") || has_token("galaxy buds") { return Some(Self::R170); }
        None
    }
}

// ---------- Samsung SPP Protocol ----------
pub const MSG_DEBUG_SKU: u8 = 0x22;
pub const MSG_DEBUG_GET_VERSION: u8 = 0x24;
pub const MSG_DEBUG_GET_ALL_DATA: u8 = 0x26;
pub const MSG_DEBUG_BUILD_INFO: u8 = 0x28;
pub const MSG_DEBUG_SERIAL_NUMBER: u8 = 0x29;
pub const MSG_STATUS_UPDATED: u8 = 0x60;
pub const MSG_EXTENDED_STATUS_UPDATED: u8 = 0x61;
pub const MSG_VERSION_INFO: u8 = 0x63;
pub const MSG_MANAGER_INFO: u8 = 0x88;
pub const MSG_FOTA_DEVICE_INFO_SW_VERSION: u8 = 0xB4;
pub const MSG_FOTA_RESULT: u8 = 0xB9;        // 185 (exact GalaxyBudsClient)
pub const MSG_FOTA_OPEN: u8 = 0xBB;          // 187 (exact GalaxyBudsClient)
pub const MSG_FOTA_CONTROL: u8 = 0xBC;       // 188 (exact GalaxyBudsClient)
pub const MSG_FOTA_DOWNLOAD_DATA: u8 = 0xBD; // 189 (exact GalaxyBudsClient)
pub const MSG_FOTA_UPDATE: u8 = 0xBE;        // 190 (exact GalaxyBudsClient)

#[derive(Debug, Clone)]
pub struct SppFrame {
    pub id: u8,
    pub is_response: bool,
    pub is_fragment: bool,
    pub payload: Vec<u8>,
}

impl SppFrame {
    pub fn new(id: u8, is_response: bool, payload: Vec<u8>, is_fragment: bool) -> Self {
        Self { id, is_response, is_fragment, payload }
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut crc_in = Vec::with_capacity(1 + self.payload.len());
        crc_in.push(self.id);
        crc_in.extend_from_slice(&self.payload);
        let crc = crc16_ccitt(&crc_in);

        let size_field = (1 + self.payload.len() + 2) as u16;
        let mut hdr = size_field & 0x03FF;
        if self.is_response { hdr |= 0x1000; }
        if self.is_fragment { hdr |= 0x2000; }

        let mut out = Vec::with_capacity(7 + self.payload.len());
        out.push(0xFD);
        out.extend_from_slice(&hdr.to_le_bytes());
        out.push(self.id);
        out.extend_from_slice(&self.payload);
        out.push((crc & 0xFF) as u8);
        out.push((crc >> 8) as u8);
        out.push(0xDD);
        out
    }
}

pub struct SppStreamParser {
    buf: Vec<u8>,
}

impl SppStreamParser {
    pub fn new() -> Self { Self { buf: Vec::new() } }
    pub fn reset(&mut self) { self.buf.clear(); }

    pub fn feed(&mut self, chunk: &[u8]) -> Vec<SppFrame> {
        self.buf.extend_from_slice(chunk);
        let mut out = Vec::new();
        let mut pos = 0usize;
        let n = self.buf.len();

        while pos < n {
            while pos < n && self.buf[pos] != 0xFD { pos += 1; }
            if pos >= n || n - pos < 7 { break; }
            let hdr = u16::from_le_bytes([self.buf[pos + 1], self.buf[pos + 2]]);
            let size_field = (hdr & 0x03FF) as usize;
            let is_resp = (hdr & 0x1000) != 0;
            let is_frag = (hdr & 0x2000) != 0;
            if size_field < 3 || size_field > 1020 { pos += 1; continue; }
            let total = 1 + 2 + size_field + 1;
            if n - pos < total { break; }
            if self.buf[pos + total - 1] != 0xDD { pos += 1; continue; }

            let id = self.buf[pos + 3];
            let plen = size_field - 3;
            let mut chk = Vec::with_capacity(1 + plen + 2);
            chk.extend_from_slice(&self.buf[pos + 3..pos + 4 + plen]);
            chk.push(self.buf[pos + 4 + plen + 1]);
            chk.push(self.buf[pos + 4 + plen]);
            if crc16_ccitt(&chk) != 0 { pos += 1; continue; }

            out.push(SppFrame::new(id, is_resp, self.buf[pos + 4..pos + 4 + plen].to_vec(), is_frag));
            pos += total;
        }
        if pos > 0 { self.buf.drain(..pos); }
        out
    }
}

pub fn decode_ascii(p: &[u8]) -> String {
    p.iter().filter(|&&b| (0x20..=0x7E).contains(&b)).map(|&b| b as char).collect::<String>().trim().to_string()
}

pub fn decode_debug_all_data(p: &[u8], model: BudsModel) -> Option<(String, String)> {
    if p.len() < 6 { return None; }
    let hw = format!("rev{:X}.{:X}", (p[1] & 0xF0) >> 4, p[1] & 0x0F);
    if p.len() >= 22 {
        let ascii = decode_ascii(&p[2..22]);
        if ascii.len() >= 10 && BudsModel::from_fw_or_sku(&ascii).is_some() {
            return Some((hw, ascii));
        }
    }
    let sw = if !model.full_ascii_sw() {
        let months = ["A","B","C","D","E","F","G","H","I","J","K","L"];
        let years  = ["O","P","Q","R","S","T","U","V","W","X","Y","Z"];
        let rels = ["0","1","2","3","4","5","6","7","8","9","A","B","C","D","E","F","G","H","I","J","K","L","M","N","O","P","Q","R","S","T","U","V","W","X","Y","Z"];
        let var = if (p[2] & 1) == 0 { "E" } else { "U" };
        let yr = years.get(((p[3] & 0xF0) >> 4) as usize).copied().unwrap_or("?");
        let mo = months.get((p[3] & 0x0F) as usize).copied().unwrap_or("?");
        let rel = rels.get(p[4] as usize).copied().unwrap_or("?");
        let pfx = if model != BudsModel::Unknown { model.code() } else { "R510" };
        format!("{}XX{}0A{}{}{}", pfx, var, yr, mo, rel)
    } else {
        String::new()
    };
    Some((hw, sw))
}

pub fn describe_fota_error(code: u8) -> String {
    match code {
        0x00 => "Успешно".into(),
        0x90 => "Наушники не связаны друг с другом (0x90). Откройте кейс с обоими наушниками.".into(),
        12   => "Размер файла превышает лимит Flash (12)".into(),
        13   => "Ошибка драйвера Flash памяти (13)".into(),
        18   => "Ошибка стирания Flash (18)".into(),
        19   => "Ошибка записи Flash (19)".into(),
        20   => "Совпадающий CRC (20)".into(),
        21   => "Неверное смещение данных (21)".into(),
        22   => "Второй наушник прервал обновление (22)".into(),
        154  => "Ошибка контрольной суммы CRC (154)".into(),
        155  => "Слишком низкий заряд батареи наушников (155)".into(),
        156  => "Таймаут операции (156)".into(),
        162  => "Кейс закрыт, откройте кейс (162)".into(),
        181  => "Несоответствие образа (181)".into(),
        183  => "Не совпал расчётный CRC прошивки (183)".into(),
        _    => format!("Код ошибки наушников: {} (0x{:02X})", code, code),
    }
}

// ---------- FOTA 0xCAFECAFE Binary ----------
#[derive(Clone)]
pub struct FotaSegment {
    pub id: u32,
    pub crc32: u32,
    pub size: u32,
    pub raw_data: Vec<u8>,
}

#[derive(Clone)]
pub struct FotaBinary {
    pub file_name: String,
    pub total_size: usize,
    pub segments: Vec<FotaSegment>,
    pub trailer_crc32: u32,
    pub sha256: String,
    pub detected_model: BudsModel,
    pub fw_version: String,
    pub boot_magic: u32,
    pub boot_flag: u16,
    pub chip: String,
    pub chip_subsys: String,
    pub trailer_summary: String,
    pub free_headroom_kb: f64,
    pub detected_codecs: Vec<String>,
}

pub fn find_bytes(hay: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || needle.len() > hay.len() { return None; }
    hay.windows(needle.len()).position(|w| w == needle)
}

pub fn extract_fw_version(data: &[u8], file_name: &str) -> String {
    let prefixes: &[&[u8]] = &[
        b"R640XX", b"R630XX", b"R540XX", b"R530XX", b"R420XX", b"R510XX",
        b"R410XX", b"R400NXX", b"R177XX", b"R190XX", b"R180XX", b"R175XX", b"R170XX", b"U600XX",
    ];
    let scan_slice = |hay: &[u8]| -> Option<String> {
        for pfx in prefixes {
            let mut pos = 0;
            while let Some(idx) = find_bytes(&hay[pos..], pfx) {
                let abs = pos + idx;
                let need = pfx.len() + 6;
                if abs + need <= hay.len() {
                    let cand = &hay[abs..abs + need];
                    let variant = cand[pfx.len()];
                    let rev = cand[pfx.len() + 1];
                    let tail = &cand[pfx.len() + 2..];
                    if (variant == b'E' || variant == b'U')
                        && rev.is_ascii_digit()
                        && tail.iter().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit())
                    {
                        return String::from_utf8(cand.to_vec()).ok();
                    }
                }
                pos = abs + 1;
            }
        }
        None
    };
    scan_slice(data).or_else(|| scan_slice(file_name.as_bytes())).unwrap_or_default()
}

fn parse_tag_val(tr: &str, key: &str) -> Option<String> {
    let pat = format!("{}=", key);
    let idx = tr.find(&pat)?;
    let rest = &tr[idx + pat.len()..];
    let end = rest.find(|c| c == '\r' || c == '\n' || c == '\0').unwrap_or(rest.len());
    Some(rest[..end].trim().to_string())
}

impl FotaBinary {
    pub const MAGIC: u32 = 0xCAFE_CAFE;

    pub fn parse(data: &[u8], file_name: &str) -> Result<Self, String> {
        if data.len() < 32 { return Err("Файл прошивки обрезан".into()); }
        let rd32 = |o: usize| u32::from_le_bytes([data[o], data[o + 1], data[o + 2], data[o + 3]]);
        let m = rd32(0);
        if m != Self::MAGIC { return Err(format!("Неверная сигнатура FOTA: 0x{:08X}", m)); }
        let decl = rd32(4) as usize;
        if decl != data.len() { return Err(format!("Размер файла не совпадает ({} != {})", data.len(), decl)); }
        let seg_cnt = rd32(8) as usize;
        if seg_cnt == 0 || seg_cnt > 32 || data.len() < 12 + seg_cnt * 16 + 4 {
            return Err("Некорректные сегменты FOTA".into());
        }

        let mut segs = Vec::with_capacity(seg_cnt);
        for i in 0..seg_cnt {
            let base = 12 + i * 16;
            let id = rd32(base);
            let scrc = rd32(base + 4);
            let pos = rd32(base + 8) as usize;
            let sz = rd32(base + 12) as usize;
            if pos + sz > data.len() { return Err("Сегмент выходит за пределы файла".into()); }
            let slice = &data[pos..pos + sz];
            if crc32(slice) != scrc { return Err(format!("Повреждена CRC32 сегмента #{}", id)); }
            segs.push(FotaSegment { id, crc32: scrc, size: sz as u32, raw_data: slice.to_vec() });
        }

        let trailer_crc32 = rd32(data.len() - 4);
        let sha = sha256_hex(data);
        let s0 = &segs[0].raw_data;
        let (boot_magic, boot_flag) = if s0.len() >= 16 {
            (
                u32::from_le_bytes([s0[0], s0[1], s0[2], s0[3]]),
                u16::from_le_bytes([s0[4], s0[5]]),
            )
        } else {
            (0, 0xFFFF)
        };

        let fw_version = extract_fw_version(s0, file_name);
        let mut detected_model = BudsModel::from_fw_or_sku(&fw_version).unwrap_or(BudsModel::Unknown);
        if detected_model == BudsModel::Unknown {
            let order = [
                BudsModel::U600, BudsModel::R640, BudsModel::R540, BudsModel::R630,
                BudsModel::R420, BudsModel::R530, BudsModel::R410, BudsModel::R400N,
                BudsModel::R510, BudsModel::R177, BudsModel::R190, BudsModel::R180,
                BudsModel::R175, BudsModel::R170,
            ];
            for cand in order {
                if !cand.sm_code().is_empty() && find_bytes(data, cand.sm_code().as_bytes()).is_some() {
                    detected_model = cand;
                    break;
                }
            }
        }
        if detected_model == BudsModel::Unknown {
            detected_model = BudsModel::from_fw_or_sku(file_name).unwrap_or(BudsModel::Unknown);
        }

        let mut chip = detected_model.chip_name().to_string();
        let mut chip_subsys = String::new();
        let mut trailer_parts: Vec<String> = Vec::new();
        let tail_start = s0.len().saturating_sub(4096);
        let tr: String = s0[tail_start..].iter().map(|&b| b as char).collect();
        if let Some(c) = parse_tag_val(&tr, "CHIP") {
            if !c.is_empty() {
                chip = c.clone();
                trailer_parts.push(format!("CHIP={}", c));
            }
        }
        if let Some(cs) = parse_tag_val(&tr, "CHIP_SUBSYS") {
            if !cs.is_empty() {
                chip_subsys = cs.clone();
                trailer_parts.push(format!("CHIP_SUBSYS={}", cs));
                chip = format!("{} ({})", chip, cs);
            }
        }
        for key in ["KERNEL", "OTA_CODE_OFFSET", "OTA_REMAP_OFFSET", "ACTUAL_FLASH_REMAP_SIZE", "REV_INFO", "BUILD_DATE"] {
            if let Some(v) = parse_tag_val(&tr, key) {
                if !v.is_empty() { trailer_parts.push(format!("{}={}", key, v)); }
            }
        }
        let trailer_summary = trailer_parts.join(" | ");
        let co = parse_tag_val(&tr, "OTA_CODE_OFFSET")
            .and_then(|v| i64::from_str_radix(v.trim_start_matches("0x"), 16).ok())
            .unwrap_or(0x20000);
        let ro = parse_tag_val(&tr, "OTA_REMAP_OFFSET")
            .and_then(|v| i64::from_str_radix(v.trim_start_matches("0x"), 16).ok())
            .unwrap_or(0x700000);
        let mut limit = ro - co;
        if let Some(rsz) = parse_tag_val(&tr, "ACTUAL_FLASH_REMAP_SIZE") {
            if let Some((a, b)) = rsz.split_once('-') {
                if let (Ok(av), Ok(bv)) = (
                    i64::from_str_radix(a.trim().trim_start_matches("0x"), 16),
                    i64::from_str_radix(b.trim().trim_start_matches("0x"), 16),
                ) {
                    limit = av - bv;
                }
            } else if let Ok(v) = i64::from_str_radix(rsz.trim_start_matches("0x"), 16) {
                limit = v;
            }
        }
        let free_headroom_kb = (((limit - s0.len() as i64) as f64 / 1024.0) * 10.0).round() / 10.0;

        let chk_start = s0.len().saturating_sub(65536);
        let tail_chk = &s0[chk_start..];
        let mut detected_codecs = Vec::new();
        if find_bytes(tail_chk, &[0x2D, 0x01, 0x00, 0x00, 0xAA, 0x00, 0x3C, 0x07]).is_some()
            || find_bytes(tail_chk, &[0x2D, 0x01, 0x00, 0x00, 0xAA, 0x00, 0x34, 0x07]).is_some()
        {
            detected_codecs.push("LDAC".into());
        }
        if find_bytes(tail_chk, &[0xD7, 0x00, 0x00, 0x00, 0x24, 0x00, 0x32, 0x00]).is_some() {
            detected_codecs.push("aptX HD".into());
        }
        if find_bytes(tail_chk, &[0x4F, 0x00, 0x00, 0x00, 0x01, 0x00, 0x32]).is_some() {
            detected_codecs.push("aptX".into());
        }

        Ok(Self {
            file_name: file_name.to_string(),
            total_size: decl,
            segments: segs,
            trailer_crc32,
            sha256: sha,
            detected_model,
            fw_version,
            boot_magic,
            boot_flag,
            chip,
            chip_subsys,
            trailer_summary,
            free_headroom_kb,
            detected_codecs,
        })
    }

    pub fn serialize_table(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(5 + self.segments.len() * 9);
        out.extend_from_slice(&self.trailer_crc32.to_le_bytes());
        out.push((self.segments.len() & 0xFF) as u8);
        for s in &self.segments {
            out.push((s.id & 0xFF) as u8);
            out.extend_from_slice(&s.size.to_le_bytes());
            out.extend_from_slice(&s.crc32.to_le_bytes());
        }
        out
    }

    pub fn segment_by_id(&self, id: u32) -> Option<&FotaSegment> {
        self.segments.iter().find(|s| s.id == id)
    }

    pub fn to_inspect_json(&self, path: &str, vol_summary: &str) -> JVal {
        let is_bes = self.segments.len() == 1 && self.boot_magic == 0xFFFF_FFFF;
        let is_unsigned = is_bes && self.boot_flag == 0;
        let is_vol = !vol_summary.is_empty();
        let is_custom = !self.detected_codecs.is_empty() || is_vol;
        let compat = is_unsigned && self.detected_model.supported();

        let status = if is_custom {
            if !is_unsigned { "Образ имеет ненулевой флаг подписи".into() }
            else if !self.detected_codecs.is_empty() && is_vol {
                format!("Кастомный образ: {}, DAC {}", self.detected_codecs.join(" + "), vol_summary)
            } else if !self.detected_codecs.is_empty() {
                format!("Верифицированный образ: {}", self.detected_codecs.join(" + "))
            } else {
                format!("Сток с усилением громкости DAC {}", vol_summary)
            }
        } else if !is_bes {
            "Неподдерживаемый формат прошивки (не BES)".into()
        } else if !is_unsigned {
            format!("ЗАБЛОКИРОВАНО: прошивка подписана (boot_struct.flag = 0x{:04X})", self.boot_flag)
        } else if !self.detected_model.supported() {
            format!("Модель {} не поддерживается патчером", self.detected_model.display_name())
        } else {
            "Неподписанный сток BES, готов к патчингу или откату".into()
        };

        JVal::obj(vec![
            ("path", JVal::Str(path.into())),
            ("fileName", JVal::Str(self.file_name.clone())),
            ("fileSize", JVal::Num(self.total_size as f64)),
            ("validFota", JVal::Bool(true)),
            ("magicHex", JVal::Str("0xCAFECAFE".into())),
            ("segmentsCount", JVal::Num(self.segments.len() as f64)),
            ("fotaCrc32", JVal::Str(format!("0x{:08x}", self.trailer_crc32))),
            ("sha256", JVal::Str(self.sha256.clone())),
            ("detectedModel", JVal::Str(self.detected_model.code().into())),
            ("modelDisplayName", JVal::Str(self.detected_model.display_name().into())),
            ("fwVersion", JVal::Str(self.fw_version.clone())),
            ("chip", JVal::Str(self.chip.clone())),
            ("chipSubsys", JVal::Str(self.chip_subsys.clone())),
            ("bootMagicHex", JVal::Str(format!("0x{:08X}", self.boot_magic))),
            ("isUnsigned", JVal::Bool(is_unsigned)),
            ("bootFlagHex", JVal::Str(format!("0x{:04X}", self.boot_flag))),
            ("isLdacPatched", JVal::Bool(is_custom)),
            ("detectedCodecs", JVal::Arr(self.detected_codecs.iter().cloned().map(JVal::Str).collect())),
            ("volumeBoostSummary", JVal::Str(vol_summary.into())),
            ("freeHeadroomKB", JVal::Num(self.free_headroom_kb)),
            ("trailerSummary", JVal::Str(self.trailer_summary.clone())),
            ("patcherCompatible", JVal::Bool(compat)),
            ("statusMessage", JVal::Str(status)),
        ])
    }
}

// ---------- Samsung FOTA Transfer State Machine ----------
pub struct FotaState {
    pub state: &'static str,
    pub binary: Option<FotaBinary>,
    pub mtu_size: usize,
    pub seg_id: u32,
    pub percent: u8,
    pub offset: usize,
    pub bytes_sent: usize,
    pub started_at: Instant,
}

impl FotaState {
    pub fn new() -> Self {
        Self {
            state: "ready",
            binary: None,
            mtu_size: 0,
            seg_id: 0,
            percent: 0,
            offset: 0,
            bytes_sent: 0,
            started_at: Instant::now(),
        }
    }

    pub fn is_in_progress(&self) -> bool {
        matches!(self.state, "initializing" | "uploading" | "verifying")
    }

    pub fn progress_json(&self, message: &str) -> JVal {
        let total = self.binary.as_ref().map(|b| b.total_size).unwrap_or(0);
        let seg_sz = self.binary.as_ref()
            .and_then(|b| b.segment_by_id(self.seg_id))
            .map(|s| s.size as usize)
            .unwrap_or(0);
        let sent = self.bytes_sent.max(((total as f64) * (self.percent as f64 / 100.0)) as usize);
        let elapsed = self.started_at.elapsed().as_secs_f64().max(0.2);
        let speed_kb = (sent as f64 / 1024.0) / elapsed;
        let rem = total.saturating_sub(sent);
        let eta = if speed_kb > 0.5 { ((rem as f64 / 1024.0) / speed_kb) as i64 } else { 0 };
        JVal::obj(vec![
            ("state", JVal::Str(self.state.into())),
            ("percent", JVal::Num(self.percent as f64)),
            ("bytesSent", JVal::Num(sent as f64)),
            ("totalBytes", JVal::Num(total as f64)),
            ("speedKBps", JVal::Num((speed_kb * 10.0).round() / 10.0)),
            ("etaSeconds", JVal::Num(eta as f64)),
            ("mtu", JVal::Num(self.mtu_size as f64)),
            ("segmentId", JVal::Num(self.seg_id as f64)),
            ("segmentOffset", JVal::Num(self.offset as f64)),
            ("segmentSize", JVal::Num(seg_sz as f64)),
            ("targetFileName", JVal::Str(self.binary.as_ref().map(|b| b.file_name.clone()).unwrap_or_default())),
            ("targetFwVersion", JVal::Str(self.binary.as_ref().map(|b| b.fw_version.clone()).unwrap_or_default())),
            ("message", JVal::Str(message.into())),
        ])
    }
}
