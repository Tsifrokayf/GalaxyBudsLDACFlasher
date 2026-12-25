use crate::buds::{find_bytes, FotaBinary};
use crate::crypto::{crc32, hex_to_bytes, lz4_decompress_block, sha256_hex};
use crate::json::{parse_json, JVal};

pub const MAX_SAFE_DAC_DB: f64 = 6.0;
const CODEC_ORDER: &[&str] = &["ldac", "aptx_hd", "aptx"];

static BDSP_EMBEDDED: &[u8] = include_bytes!("../../Resources/buds_patches.bdsp");

pub struct PatchOutput {
    pub fota_bytes: Vec<u8>,
    pub model_code: String,
    pub fw_version: String,
    pub codecs: Vec<String>,
    pub boost_db: f64,
    pub stock_max_db: f64,
    pub patched_max_db: f64,
    pub crc32_hex: String,
    pub report_json: JVal,
}

pub struct BudsPatchEngine {
    meta: JVal,
    pool: Vec<u8>,
}

impl BudsPatchEngine {
    pub fn load_embedded() -> Result<Self, String> {
        Self::from_bytes(BDSP_EMBEDDED)
    }

    pub fn from_bytes(raw: &[u8]) -> Result<Self, String> {
        if raw.len() < 16 || &raw[0..4] != b"BDSP" {
            return Err("Неверная сигнатура buds_patches.bdsp".into());
        }
        let ver = u32::from_le_bytes([raw[4], raw[5], raw[6], raw[7]]);
        if ver != 1 { return Err(format!("Неподдерживаемая версия BDSP {}", ver)); }
        let meta_len = u32::from_le_bytes([raw[8], raw[9], raw[10], raw[11]]) as usize;
        let pool_len = u32::from_le_bytes([raw[12], raw[13], raw[14], raw[15]]) as usize;
        if 16 + meta_len + pool_len > raw.len() {
            return Err("Пакет BDSP обрезан".into());
        }
        let meta_str = std::str::from_utf8(&raw[16..16 + meta_len]).map_err(|_| "Bad UTF-8 in BDSP")?;
        let meta = parse_json(meta_str)?;
        let pool = raw[16 + meta_len..16 + meta_len + pool_len].to_vec();
        Ok(Self { meta, pool })
    }

    pub fn required_stock_version(&self, model_code: &str) -> String {
        self.meta.get("models")
            .and_then(|m| m.get(model_code))
            .map(|e| e.get_str("fw_version").to_string())
            .unwrap_or_default()
    }

    pub fn required_stock_sha256(&self, model_code: &str) -> String {
        self.meta.get("models")
            .and_then(|m| m.get(model_code))
            .map(|e| e.get_str("stock_sha256").to_string())
            .unwrap_or_default()
    }

    pub fn apply(
        &self,
        stock_raw: &[u8],
        model_code: &str,
        requested_codecs: &[String],
        volume_boost_db: f64,
    ) -> Result<PatchOutput, String> {
        let m = self.meta.get("models")
            .and_then(|ms| ms.get(model_code))
            .ok_or_else(|| format!("Модель {} отсутствует в офлайн-пакете патчей", model_code))?;

        let expected_sha = m.get_str("stock_sha256");
        let got_sha = sha256_hex(stock_raw);
        if !got_sha.eq_ignore_ascii_case(expected_sha) {
            return Err(format!(
                "Офлайн-патч предназначен для официального стока {} (SHA256 не совпадает)",
                m.get_str("fw_version")
            ));
        }

        let mut active: Vec<String> = Vec::new();
        for &c in CODEC_ORDER {
            if requested_codecs.iter().any(|r| r.trim().eq_ignore_ascii_case(c)) {
                active.push(c.to_string());
            }
        }
        let clamped_boost = ((volume_boost_db * 2.0).round() / 2.0).clamp(0.0, 9.0);
        if active.is_empty() && clamped_boost < 0.05 {
            return Err("Выберите хотя бы один кодек или укажите усиление громкости DAC > 0 дБ.".into());
        }

        let codecs_key = if active.is_empty() { "none".to_string() } else { active.join(",") };
        let var = m.get("variants")
            .and_then(|vs| vs.get(&codecs_key))
            .ok_or_else(|| format!("Вариант {} не найден", codecs_key))?;

        if stock_raw.len() < 32 { return Err("Сток обрезан".into()); }
        let rd32 = |o: usize| u32::from_le_bytes([stock_raw[o], stock_raw[o + 1], stock_raw[o + 2], stock_raw[o + 3]]);
        if rd32(0) != FotaBinary::MAGIC || rd32(4) as usize != stock_raw.len() || rd32(8) != 1 {
            return Err("Некорректный FOTA-контейнер стока".into());
        }
        let sid = rd32(12);
        let seg_off = rd32(20) as usize;
        let seg_sz = rd32(24) as usize;
        let pay = &stock_raw[seg_off..seg_off + seg_sz];

        let bm = u32::from_le_bytes([pay[0], pay[1], pay[2], pay[3]]);
        let bflag = u16::from_le_bytes([pay[4], pay[5]]);
        if bm != 0xFFFF_FFFF || bflag != 0 {
            return Err(format!("ЗАБЛОКИРОВАНО: подписанный сток (flag=0x{:04X})", bflag));
        }

        let orig_tr = var.get_i64("orig_tr") as usize;
        let ins_pad = var.get_i64("insert_pad") as usize;
        let mut head = pay[..orig_tr].to_vec();
        let tail = &pay[orig_tr..];

        if let Some(sites) = var.get("sites").and_then(|v| v.as_arr()) {
            for s in sites {
                let sa = s.as_arr().ok_or("Bad site")?;
                let off = sa[0].as_i64().unwrap_or(0) as usize;
                let old_b = hex_to_bytes(sa[1].as_str().unwrap_or(""))?;
                let new_b = hex_to_bytes(sa[2].as_str().unwrap_or(""))?;
                if head.get(off..off + old_b.len()) != Some(old_b.as_slice()) {
                    return Err(format!("Конфликт сигнатуры @0x{:x}", off));
                }
                head[off..off + new_b.len()].copy_from_slice(&new_b);
            }
        }

        let stock_max_db = m.get_f64("stock_max_db");
        let mut patched_max_db = stock_max_db;
        let mut vol_entries = 0usize;
        if clamped_boost >= 0.05 {
            let v128 = m.get("vol128").and_then(|v| v.as_arr()).ok_or("Missing vol128")?;
            let (o128, s128, vo128) = (v128[0].as_i64().unwrap() as usize, v128[1].as_i64().unwrap() as usize, v128[2].as_i64().unwrap() as usize);
            for i in 1..128 {
                let pos = o128 + i * s128 + vo128;
                let cur = f32::from_le_bytes([head[pos], head[pos + 1], head[pos + 2], head[pos + 3]]) as f64;
                let nxt = MAX_SAFE_DAC_DB.min(((cur + clamped_boost) * 1000.0).round() / 1000.0);
                if (nxt - cur).abs() > 1e-4 {
                    head[pos..pos + 4].copy_from_slice(&(nxt as f32).to_le_bytes());
                    vol_entries += 1;
                }
                if i == 127 { patched_max_db = (nxt * 100.0).round() / 100.0; }
            }
            let v16 = m.get("vol16").and_then(|v| v.as_arr()).ok_or("Missing vol16")?;
            let (o16, s16, vo16) = (v16[0].as_i64().unwrap() as usize, v16[1].as_i64().unwrap() as usize, v16[2].as_i64().unwrap() as usize);
            for i in 0..16 {
                let pos = o16 + i * s16 + vo16;
                let cur = f32::from_le_bytes([head[pos], head[pos + 1], head[pos + 2], head[pos + 3]]) as f64;
                let nxt = MAX_SAFE_DAC_DB.min(((cur + clamped_boost) * 1000.0).round() / 1000.0);
                if (nxt - cur).abs() > 1e-4 {
                    head[pos..pos + 4].copy_from_slice(&(nxt as f32).to_le_bytes());
                    vol_entries += 1;
                }
            }
        }

        let blob_raw_len = var.get_i64("blob_raw_len") as usize;
        let mut new_pay = Vec::with_capacity(pay.len() + ins_pad + blob_raw_len);
        new_pay.extend_from_slice(&head);
        if blob_raw_len > 0 {
            for _ in 0..ins_pad { new_pay.push(b'\n'); }
            let blob_off = var.get_i64("blob_off") as usize;
            let blob_comp_len = var.get_i64("blob_comp_len") as usize;
            let blob = lz4_decompress_block(&self.pool[blob_off..blob_off + blob_comp_len], blob_raw_len)?;
            new_pay.extend_from_slice(&blob);
        }
        new_pay.extend_from_slice(tail);

        // Update all non-zero CRC32_OF_IMAGE=0xXXXXXXXX tags
        let tag = b"CRC32_OF_IMAGE=0x";
        let mut live_crcs = 0usize;
        let mut search = 0usize;
        while let Some(rel) = find_bytes(&new_pay[search..], tag) {
            let pos = search + rel;
            if pos + 25 <= new_pay.len() {
                if let Ok(hex_s) = std::str::from_utf8(&new_pay[pos + 17..pos + 25]) {
                    if let Ok(stored) = u32::from_str_radix(hex_s, 16) {
                        if stored != 0 {
                            let calc = crc32(&new_pay[..pos + 17]);
                            let rep_hex = format!("{:08x}", calc);
                            new_pay[pos + 17..pos + 25].copy_from_slice(rep_hex.as_bytes());
                            live_crcs += 1;
                        }
                    }
                }
            }
            search = pos + 17;
        }
        if live_crcs == 0 { return Err("Не найден активный тег CRC32_OF_IMAGE".into()); }

        let new_seg_crc = crc32(&new_pay);
        let new_crc_hex = format!("0x{:08x}", new_seg_crc);
        if clamped_boost < 0.05 {
            let exp_crc = var.get_str("expected_crc32");
            if !exp_crc.eq_ignore_ascii_case(&new_crc_hex) {
                return Err(format!("CRC32 mismatch: {} != {}", new_crc_hex, exp_crc));
            }
        }

        let new_total_sz = seg_off + new_pay.len() + 4;
        let mut out = Vec::with_capacity(new_total_sz);
        out.extend_from_slice(&stock_raw[..seg_off]);
        out[0..4].copy_from_slice(&FotaBinary::MAGIC.to_le_bytes());
        out[4..8].copy_from_slice(&(new_total_sz as u32).to_le_bytes());
        out[8..12].copy_from_slice(&1u32.to_le_bytes());
        out[12..16].copy_from_slice(&sid.to_le_bytes());
        out[16..20].copy_from_slice(&new_seg_crc.to_le_bytes());
        out[20..24].copy_from_slice(&(seg_off as u32).to_le_bytes());
        out[24..28].copy_from_slice(&(new_pay.len() as u32).to_le_bytes());
        out.extend_from_slice(&new_pay);
        out.extend_from_slice(&new_seg_crc.to_le_bytes());

        let fw_ver = m.get_str("fw_version").to_string();
        let report_json = JVal::obj(vec![
            ("fw_version", JVal::Str(fw_ver.clone())),
            ("chip", JVal::Str(m.get_str("chip").into())),
            ("codecs", JVal::Arr(active.iter().cloned().map(JVal::Str).collect())),
            ("volume_boost", JVal::obj(vec![
                ("boost_db", JVal::Num(clamped_boost)),
                ("stock_max_db", JVal::Num(stock_max_db)),
                ("patched_max_db", JVal::Num(patched_max_db)),
                ("entries_modified", JVal::Num(vol_entries as f64)),
            ])),
            ("fota_crc32", JVal::Str(new_crc_hex.clone())),
        ]);

        Ok(PatchOutput {
            fota_bytes: out,
            model_code: model_code.to_string(),
            fw_version: fw_ver,
            codecs: active,
            boost_db: clamped_boost,
            stock_max_db,
            patched_max_db,
            crc32_hex: new_crc_hex,
            report_json,
        })
    }
}
