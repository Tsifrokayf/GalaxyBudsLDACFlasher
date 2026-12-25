#![cfg_attr(windows, windows_subsystem = "windows")]

mod buds;
mod crypto;
mod json;
mod patcher;
mod win_api;

use buds::*;
use crypto::sha256_hex;
use json::{parse_json, JVal};
use patcher::BudsPatchEngine;
use std::collections::VecDeque;
use std::fs;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const APP_VERSION: &str = "1.1.0";
const APP_VERSION_CODE: i64 = 110;
const AUTHOR: &str = "Tsifrokayf";
const REPO_URL: &str = "https://github.com/Tsifrokayf/GalaxyBudsLDACFlasher";
const DONATE_URL: &str = "https://pay.cloudtips.ru/p/d783fec6";

static UI_HTML: &str = include_str!("../../Resources/ui/index.html");
static UI_CSS: &str = include_str!("../../Resources/ui/styles.css");
static UI_JS: &str = include_str!("../../Resources/ui/app.js");
static UI_ICON: &[u8] = include_bytes!("../../Resources/ui/icon.png");

struct SseHub {
    clients: Mutex<Vec<Arc<(Mutex<VecDeque<String>>, Condvar)>>>,
    seen_any: AtomicBool,
    active_count: AtomicUsize,
}

impl SseHub {
    fn new() -> Self {
        Self {
            clients: Mutex::new(Vec::new()),
            seen_any: AtomicBool::new(false),
            active_count: AtomicUsize::new(0),
        }
    }

    fn subscribe(&self) -> Arc<(Mutex<VecDeque<String>>, Condvar)> {
        let q = Arc::new((Mutex::new(VecDeque::new()), Condvar::new()));
        self.clients.lock().unwrap().push(q.clone());
        self.seen_any.store(true, Ordering::SeqCst);
        self.active_count.fetch_add(1, Ordering::SeqCst);
        q
    }

    fn unsubscribe(&self, q: &Arc<(Mutex<VecDeque<String>>, Condvar)>) {
        let mut c = self.clients.lock().unwrap();
        c.retain(|x| !Arc::ptr_eq(x, q));
        self.active_count.fetch_sub(1, Ordering::SeqCst);
    }

    fn broadcast(&self, event: &str, payload: JVal) {
        let line = format!("data: {}\n\n", JVal::obj(vec![
            ("event", JVal::Str(event.into())),
            ("payload", payload),
        ]).to_json());
        let clients = self.clients.lock().unwrap();
        for c in clients.iter() {
            let (lock, cv) = &**c;
            let mut q = lock.lock().unwrap();
            if q.len() > 512 { q.pop_front(); }
            q.push_back(line.clone());
            cv.notify_one();
        }
    }
}

struct LiveState {
    connected: bool,
    connecting: bool,
    address: String,
    name: String,
    model: BudsModel,
    sw_version: String,
    build_info: String,
    hw_version: String,
    serial_l: String,
    serial_r: String,
    batt_l: i32,
    batt_r: i32,
    batt_c: i32,
    chg_l: bool,
    chg_r: bool,
    chg_c: bool,
    coupled: bool,
}

impl Default for LiveState {
    fn default() -> Self {
        Self {
            connected: false, connecting: false,
            address: String::new(), name: String::new(),
            model: BudsModel::Unknown,
            sw_version: String::new(), build_info: String::new(), hw_version: String::new(),
            serial_l: String::new(), serial_r: String::new(),
            batt_l: -1, batt_r: -1, batt_c: -1,
            chg_l: false, chg_r: false, chg_c: false,
            coupled: false,
        }
    }
}

struct AppCore {
    hub: SseHub,
    patch_engine: Option<BudsPatchEngine>,
    backups_dir: PathBuf,
    builds_dir: PathBuf,
    diagnostics_dir: PathBuf,
    dev: Mutex<LiveState>,
    sock: Mutex<Option<Arc<win_api::RfcommSocket>>>,
    fota: Mutex<FotaState>,
    spp: Mutex<SppStreamParser>,
}

impl AppCore {
    fn new() -> Arc<Self> {
        let base = std::env::var("LOCALAPPDATA")
            .or_else(|_| std::env::var("APPDATA"))
            .map(PathBuf::from)
            .unwrap_or_else(|_| std::env::temp_dir())
            .join("GalaxyBudsLDACFlasher");
        let backups_dir = base.join("backups");
        let builds_dir = base.join("builds");
        let diagnostics_dir = base.join("diagnostics");
        let _ = fs::create_dir_all(&backups_dir);
        let _ = fs::create_dir_all(&builds_dir);
        let _ = fs::create_dir_all(&diagnostics_dir);

        let patch_engine = BudsPatchEngine::load_embedded().ok();
        Arc::new(Self {
            hub: SseHub::new(),
            patch_engine,
            backups_dir,
            builds_dir,
            diagnostics_dir,
            dev: Mutex::new(LiveState::default()),
            sock: Mutex::new(None),
            fota: Mutex::new(FotaState::new()),
            spp: Mutex::new(SppStreamParser::new()),
        })
    }

    fn emit(&self, event: &str, payload: JVal) {
        self.hub.broadcast(event, payload);
    }

    fn emit_log(&self, level: &str, msg: &str) {
        let secs = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
        let h = (secs / 3600) % 24;
        let m = (secs / 60) % 60;
        let s = secs % 60;
        self.emit("log", JVal::obj(vec![
            ("time", JVal::Str(format!("{:02}:{:02}:{:02}", h, m, s))),
            ("level", JVal::Str(level.into())),
            ("message", JVal::Str(msg.into())),
        ]));
    }

    fn emit_toast(&self, kind: &str, msg: &str) {
        self.emit("toast", JVal::obj(vec![
            ("kind", JVal::Str(kind.into())),
            ("message", JVal::Str(msg.into())),
        ]));
    }

    fn emit_step(&self, phase: &str, msg: &str, pct: i32) {
        self.emit("pipelineStep", JVal::obj(vec![
            ("phase", JVal::Str(phase.into())),
            ("message", JVal::Str(msg.into())),
            ("percent", JVal::Num(pct as f64)),
        ]));
    }

    fn emit_environment(&self) {
        self.emit("environment", JVal::obj(vec![
            ("platform", JVal::Str("windows".into())),
            ("appVersion", JVal::Str(APP_VERSION.into())),
            ("appVersionCode", JVal::Num(APP_VERSION_CODE as f64)),
            ("author", JVal::Str(AUTHOR.into())),
            ("repoUrl", JVal::Str(REPO_URL.into())),
            ("donateUrl", JVal::Str(DONATE_URL.into())),
            ("patcherAvailable", JVal::Bool(self.patch_engine.is_some())),
            ("patcherModeLabel", JVal::Str(if self.patch_engine.is_some() {
                "Патчер: встроенный офлайн-пакет (6 моделей x 8 наборов + DAC)".into()
            } else {
                "Патчер: не найден".into()
            })),
            ("backupsDir", JVal::Str(self.backups_dir.to_string_lossy().into())),
            ("buildsDir", JVal::Str(self.builds_dir.to_string_lossy().into())),
            ("budsManagerRunning", JVal::Bool(false)),
        ]));
    }

    fn emit_device_state(&self) {
        let d = self.dev.lock().unwrap();
        self.emit("deviceState", JVal::obj(vec![
            ("connected", JVal::Bool(d.connected)),
            ("connecting", JVal::Bool(d.connecting)),
            ("address", JVal::Str(d.address.clone())),
            ("name", JVal::Str(d.name.clone())),
            ("modelCode", JVal::Str(d.model.code().into())),
            ("modelDisplayName", JVal::Str(d.model.display_name().into())),
            ("chipName", JVal::Str(d.model.chip_name().into())),
            ("isLdacSupported", JVal::Bool(d.model.supported())),
            ("isHardwareTested", JVal::Bool(d.model.hardware_tested())),
            ("stockMaxVolumeDb", JVal::Num(d.model.stock_max_db())),
            ("swVersion", JVal::Str(d.sw_version.clone())),
            ("buildInfo", JVal::Str(d.build_info.clone())),
            ("hwVersion", JVal::Str(d.hw_version.clone())),
            ("serialLeft", JVal::Str(d.serial_l.clone())),
            ("serialRight", JVal::Str(d.serial_r.clone())),
            ("batteryLeft", JVal::Num(d.batt_l as f64)),
            ("batteryRight", JVal::Num(d.batt_r as f64)),
            ("batteryCase", JVal::Num(d.batt_c as f64)),
            ("chargingLeft", JVal::Bool(d.chg_l)),
            ("chargingRight", JVal::Bool(d.chg_r)),
            ("chargingCase", JVal::Bool(d.chg_c)),
            ("isCoupled", JVal::Bool(d.coupled)),
            ("placementLeft", JVal::Num(0.0)),
            ("placementRight", JVal::Num(0.0)),
        ]));
    }

    fn emit_paired_devices(&self) {
        let devs = win_api::list_paired_supported_buds();
        let arr: Vec<JVal> = devs.into_iter().map(|d| JVal::obj(vec![
            ("name", JVal::Str(d.name)),
            ("address", JVal::Str(d.address)),
            ("isConnected", JVal::Bool(d.is_connected)),
            ("isPaired", JVal::Bool(true)),
            ("detectedModel", JVal::Str(d.model.code().into())),
            ("modelDisplayName", JVal::Str(d.model.display_name().into())),
            ("isGalaxyBuds", JVal::Bool(true)),
            ("isLdacSupported", JVal::Bool(true)),
            ("isHardwareTested", JVal::Bool(d.model.hardware_tested())),
        ])).collect();
        self.emit("pairedDevices", JVal::Arr(arr));
    }

    fn list_backups(&self) -> Vec<JVal> {
        let mut list = Vec::new();
        if let Ok(rd) = fs::read_dir(&self.backups_dir) {
            for ent in rd.flatten() {
                let p = ent.path();
                if p.extension().and_then(|s| s.to_str()) != Some("json") { continue; }
                if let Ok(txt) = fs::read_to_string(&p) {
                    if let Ok(v) = parse_json(&txt) {
                        if Path::new(v.get_str("filePath")).exists() {
                            list.push(v);
                        }
                    }
                }
            }
        }
        list.sort_by(|a, b| b.get_str("createdAt").cmp(a.get_str("createdAt")));
        list
    }

    fn find_backup(&self, model: &str, ver: &str) -> Option<JVal> {
        if ver.is_empty() { return None; }
        self.list_backups().into_iter().find(|b| {
            b.get_str("modelCode").eq_ignore_ascii_case(model)
                && b.get_str("fwVersion").eq_ignore_ascii_case(ver)
        })
    }

    fn inspect_file(&self, path: &Path) -> JVal {
        let fname = path.file_name().and_then(|s| s.to_str()).unwrap_or("firmware.bin");
        let raw = match fs::read(path) {
            Ok(d) => d,
            Err(e) => return JVal::obj(vec![
                ("path", JVal::Str(path.to_string_lossy().into())),
                ("fileName", JVal::Str(fname.into())),
                ("validFota", JVal::Bool(false)),
                ("statusMessage", JVal::Str(format!("Ошибка чтения: {}", e))),
            ]),
        };
        match FotaBinary::parse(&raw, fname) {
            Ok(bin) => {
                let mut vol_summary = String::new();
                let sib = path.with_extension("json");
                if let Ok(txt) = fs::read_to_string(&sib) {
                    if let Ok(rep) = parse_json(&txt) {
                        if let Some(vb) = rep.get("volume_boost") {
                            let bdb = vb.get_f64("boost_db");
                            if bdb > 0.01 {
                                vol_summary = format!(
                                    "+{:.1} дБ ({:+.1} -> {:+.1} дБ)",
                                    bdb, vb.get_f64("stock_max_db"), vb.get_f64("patched_max_db")
                                );
                            }
                        }
                    }
                }
                bin.to_inspect_json(&path.to_string_lossy(), &vol_summary)
            }
            Err(e) => JVal::obj(vec![
                ("path", JVal::Str(path.to_string_lossy().into())),
                ("fileName", JVal::Str(fname.into())),
                ("fileSize", JVal::Num(raw.len() as f64)),
                ("validFota", JVal::Bool(false)),
                ("magicHex", JVal::Str("-".into())),
                ("segmentsCount", JVal::Num(0.0)),
                ("fotaCrc32", JVal::Str("-".into())),
                ("sha256", JVal::Str("-".into())),
                ("detectedModel", JVal::Str("UNKNOWN".into())),
                ("modelDisplayName", JVal::Str("Некорректный FOTA-файл".into())),
                ("fwVersion", JVal::Str(String::new())),
                ("chip", JVal::Str("-".into())),
                ("isUnsigned", JVal::Bool(false)),
                ("bootFlagHex", JVal::Str("-".into())),
                ("isLdacPatched", JVal::Bool(false)),
                ("detectedCodecs", JVal::Arr(Vec::new())),
                ("volumeBoostSummary", JVal::Str(String::new())),
                ("freeHeadroomKB", JVal::Num(0.0)),
                ("patcherCompatible", JVal::Bool(false)),
                ("statusMessage", JVal::Str(e)),
            ]),
        }
    }

    fn list_built_images(&self) -> Vec<JVal> {
        let mut out = Vec::new();
        if let Ok(rd) = fs::read_dir(&self.builds_dir) {
            let mut paths: Vec<PathBuf> = rd.flatten().map(|e| e.path())
                .filter(|p| p.extension().and_then(|s| s.to_str()) == Some("bin"))
                .collect();
            paths.sort();
            for p in paths {
                out.push(self.inspect_file(&p));
            }
        }
        out
    }

    fn save_stock_bytes(&self, data: &[u8], file_name: &str, source_label: &str) -> Result<JVal, String> {
        let parsed = FotaBinary::parse(data, file_name)?;
        if !parsed.detected_codecs.is_empty() {
            return Err(format!("Файл уже содержит кастомные кодеки ({}). Для бэкапа нужен сток.", parsed.detected_codecs.join(", ")));
        }
        if parsed.detected_model == BudsModel::Unknown {
            return Err(format!("Не удалось определить модель Galaxy Buds по файлу {}", file_name));
        }
        let ver = if parsed.fw_version.is_empty() { "UNKNOWN" } else { &parsed.fw_version };
        let safe_name = format!("{}_{}_stock.bin", parsed.detected_model.code(), ver);
        let dst_bin = self.backups_dir.join(&safe_name);
        let dst_json = self.backups_dir.join(format!("{}_{}_stock.json", parsed.detected_model.code(), ver));
        fs::write(&dst_bin, data).map_err(|e| format!("Ошибка записи: {}", e))?;

        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
        let (addr, sl, sr) = {
            let d = self.dev.lock().unwrap();
            (d.address.clone(), d.serial_l.clone(), d.serial_r.clone())
        };
        let meta = JVal::obj(vec![
            ("id", JVal::Str(format!("{}_{}", parsed.detected_model.code(), ver))),
            ("modelCode", JVal::Str(parsed.detected_model.code().into())),
            ("modelDisplayName", JVal::Str(parsed.detected_model.display_name().into())),
            ("fwVersion", JVal::Str(ver.into())),
            ("fileName", JVal::Str(safe_name.clone())),
            ("filePath", JVal::Str(dst_bin.to_string_lossy().into())),
            ("fileSize", JVal::Num(data.len() as f64)),
            ("sha256", JVal::Str(parsed.sha256.clone())),
            ("fotaCrc32", JVal::Str(format!("0x{:08x}", parsed.trailer_crc32))),
            ("createdAt", JVal::Str(format!("{}", now))),
            ("source", JVal::Str(source_label.into())),
            ("deviceAddress", JVal::Str(addr)),
            ("serialLeft", JVal::Str(sl)),
            ("serialRight", JVal::Str(sr)),
            ("isVerified", JVal::Bool(true)),
        ]);
        let _ = fs::write(&dst_json, meta.to_json());
        self.emit_log("backup", &format!("Сохранён бэкап стока: {} (CRC32 0x{:08x})", safe_name, parsed.trailer_crc32));
        Ok(meta)
    }

    fn list_remote_archive(&self, model_code: &str) -> Result<Vec<JVal>, String> {
        let url = format!("https://api.github.com/repos/timschneeb/galaxy-buds-firmware-archive/contents/{}", model_code);
        let raw = win_api::https_get(&url)?;
        let txt = String::from_utf8(raw).map_err(|_| "Bad UTF-8")?;
        let parsed = parse_json(&txt)?;
        let items = parsed.as_arr().ok_or("Expected JSON array")?;
        let mut entries = Vec::new();
        for it in items {
            let name = it.get_str("name");
            let dl = it.get_str("download_url");
            if !name.to_ascii_lowercase().ends_with(".bin") || dl.is_empty() { continue; }
            let mut ver = extract_fw_version(name.as_bytes(), name);
            if ver.is_empty() {
                ver = name.trim_start_matches("FOTA_").trim_end_matches(".bin").to_string();
            }
            entries.push(JVal::obj(vec![
                ("modelCode", JVal::Str(model_code.into())),
                ("fwVersion", JVal::Str(ver)),
                ("fileName", JVal::Str(name.into())),
                ("size", JVal::Num(it.get_f64("size"))),
                ("downloadUrl", JVal::Str(dl.into())),
            ]));
        }
        entries.sort_by(|a, b| b.get_str("fwVersion").cmp(a.get_str("fwVersion")));
        Ok(entries)
    }

    fn download_stock_backup(&self, model_code: &str, req_ver: &str) -> Result<JVal, String> {
        if let Some(ex) = self.find_backup(model_code, req_ver) {
            if let Ok(d) = fs::read(ex.get_str("filePath")) {
                if sha256_hex(&d).eq_ignore_ascii_case(ex.get_str("sha256")) {
                    self.emit_log("backup", &format!("Верифицированный бэкап {} уже в хранилище (SHA256 OK)", ex.get_str("fileName")));
                    self.emit_step("backup", &format!("Бэкап стока {} проверен локально", ex.get_str("fwVersion")), 100);
                    return Ok(ex);
                }
            }
        }
        self.emit_step("backup", &format!("Поиск официального стока {} в архиве...", model_code), 20);
        let (dl_url, file_name) = match self.list_remote_archive(model_code) {
            Ok(entries) if !entries.is_empty() => {
                let chosen = entries.iter()
                    .find(|e| !req_ver.is_empty() && e.get_str("fwVersion").eq_ignore_ascii_case(req_ver))
                    .unwrap_or(&entries[0]);
                (chosen.get_str("downloadUrl").to_string(), chosen.get_str("fileName").to_string())
            }
            Ok(_) => return Err(format!("В архиве нет прошивок для {}", model_code)),
            Err(e) => {
                if !req_ver.is_empty() {
                    (format!("https://fw.timschneeberger.me/v3/firmware/download/{}", req_ver), format!("FOTA_{}.bin", req_ver))
                } else {
                    return Err(e);
                }
            }
        };
        self.emit_log("backup", &format!("Скачивание стока: {}...", file_name));
        self.emit_step("backup", &format!("Скачивание {}...", file_name), 50);
        let bin = win_api::https_get(&dl_url)?;
        self.emit_step("backup", "Проверка контейнера FOTA и CRC32...", 85);
        let saved = self.save_stock_bytes(&bin, &file_name, &format!("galaxy-buds-firmware-archive ({})", file_name))?;
        self.emit_step("backup", &format!("Бэкап стока {} сохранён", saved.get_str("fwVersion")), 100);
        Ok(saved)
    }

    fn build_custom_from_stock(&self, stock_path: &Path, model_hint: &str, codecs: &[String], vol_db: f64) -> Result<JVal, String> {
        let eng = self.patch_engine.as_ref().ok_or("Офлайн-пакет патчей buds_patches.bdsp не загружен")?;
        let mut stock_bytes = fs::read(stock_path).map_err(|e| format!("Не удалось прочитать сток: {}", e))?;
        let parsed = FotaBinary::parse(&stock_bytes, stock_path.file_name().and_then(|s| s.to_str()).unwrap_or("stock.bin"))?;
        let model_code = if parsed.detected_model != BudsModel::Unknown {
            parsed.detected_model.code().to_string()
        } else {
            model_hint.to_string()
        };

        let req_ver = eng.required_stock_version(&model_code);
        let req_sha = eng.required_stock_sha256(&model_code);
        if !req_sha.is_empty() && !req_sha.eq_ignore_ascii_case(&parsed.sha256) {
            self.emit_log("patcher", &format!("Сток {} отличается от базы {}: скачиваем официальную базу {}...", parsed.fw_version, req_ver, req_ver));
            let base = self.download_stock_backup(&model_code, &req_ver)?;
            stock_bytes = fs::read(base.get_str("filePath")).map_err(|e| format!("Ошибка чтения базы: {}", e))?;
        }

        self.emit_step("patch", "Применение офлайн-патча и пересчёт CRC32...", 45);
        let out = eng.apply(&stock_bytes, &model_code, codecs, vol_db)?;
        let codec_slug = if out.codecs.len() == 3 {
            "multicodec".to_string()
        } else if out.codecs.is_empty() {
            "stock".to_string()
        } else {
            out.codecs.join("_")
        };
        let vol_slug = if out.boost_db >= 0.05 { format!("_vol+{:.1}dB", out.boost_db) } else { String::new() };
        let stem = format!("{}_{}_{}{}", model_code, out.fw_version, codec_slug, vol_slug);
        let out_bin = self.builds_dir.join(format!("{}.bin", stem));
        let out_json = self.builds_dir.join(format!("{}.json", stem));
        fs::write(&out_bin, &out.fota_bytes).map_err(|e| format!("Ошибка записи: {}", e))?;
        let _ = fs::write(&out_json, out.report_json.to_json());

        self.emit_log("patcher", &format!(
            "Готов образ {} (CRC32 {}, DAC +{:.1} дБ -> {:+.1} дБ)",
            out_bin.file_name().unwrap_or_default().to_string_lossy(), out.crc32_hex, out.boost_db, out.patched_max_db
        ));
        self.emit_step("patch", &format!("Образ готов ({}.bin)", stem), 100);
        Ok(self.inspect_file(&out_bin))
    }

    fn emit_spp_trace(&self, dir: &str, frame: &SppFrame) {
        if frame.id == MSG_FOTA_DOWNLOAD_DATA {
            if dir == "tx" { return; }
            let is_nak = frame.payload.len() >= 4 && (frame.payload[3] & 0x80) != 0;
            let off = if frame.payload.len() >= 4 {
                (frame.payload[0] as usize)
                    | ((frame.payload[1] as usize) << 8)
                    | ((frame.payload[2] as usize) << 16)
                    | (((frame.payload[3] & 0x7F) as usize) << 24)
            } else {
                usize::MAX
            };
            if !is_nak && off != 0 { return; }
        }
        let max_bytes = if frame.id == MSG_FOTA_DOWNLOAD_DATA { 16 } else { 128 };
        let shown = &frame.payload[..frame.payload.len().min(max_bytes)];
        let mut hex = shown.iter().map(|b| format!("{:02X}", b)).collect::<Vec<_>>().join(" ");
        if frame.payload.len() > max_bytes {
            hex.push_str(&format!(" ... (+{} B)", frame.payload.len() - max_bytes));
        }
        let secs = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
        let h = (secs / 3600) % 24;
        let m = (secs / 60) % 60;
        let s = secs % 60;
        self.emit("sppTrace", JVal::obj(vec![
            ("time", JVal::Str(format!("{:02}:{:02}:{:02}", h, m, s))),
            ("dir", JVal::Str(dir.into())),
            ("id", JVal::Num(frame.id as f64)),
            ("idHex", JVal::Str(format!("0x{:02X}", frame.id))),
            ("isResponse", JVal::Bool(frame.is_response)),
            ("len", JVal::Num(frame.payload.len() as f64)),
            ("hex", JVal::Str(hex)),
        ]));
    }

    fn send_frame(&self, frame: &SppFrame) -> bool {
        self.emit_spp_trace("tx", frame);
        let guard = self.sock.lock().unwrap();
        if let Some(s) = guard.as_ref() {
            s.send_all(&frame.encode())
        } else {
            false
        }
    }

    fn request_debug_snapshot(self: &Arc<Self>) {
        if self.sock.lock().unwrap().is_none() || self.fota.lock().unwrap().is_in_progress() {
            return;
        }
        let me = self.clone();
        thread::spawn(move || {
            if me.sock.lock().unwrap().is_none() || me.fota.lock().unwrap().is_in_progress() {
                return;
            }
            me.emit_log("spp", "Запрос расширенной диагностики наушников (SKU / Версия / Все данные / S/N)...");
            let ids = [
                MSG_DEBUG_SKU, MSG_DEBUG_GET_VERSION, MSG_DEBUG_GET_ALL_DATA,
                MSG_DEBUG_BUILD_INFO, MSG_DEBUG_SERIAL_NUMBER, MSG_VERSION_INFO,
                MSG_FOTA_DEVICE_INFO_SW_VERSION,
            ];
            for id in ids {
                if me.sock.lock().unwrap().is_none() || me.fota.lock().unwrap().is_in_progress() { break; }
                let _ = me.send_frame(&SppFrame::new(id, false, vec![], false));
                thread::sleep(Duration::from_millis(50));
            }
        });
    }

    fn connect_device(self: &Arc<Self>, addr_str: String, name: String) {
        if self.fota.lock().unwrap().is_in_progress() {
            self.emit_toast("error", "Невозможно переподключиться во время прошивки");
            return;
        }
        self.disconnect_device(true);
        self.spp.lock().unwrap().reset();
        {
            let mut d = self.dev.lock().unwrap();
            *d = LiveState::default();
            d.connecting = true;
            d.address = addr_str.clone();
            d.name = name.clone();
            d.model = BudsModel::from_bt_name(&name).unwrap_or(BudsModel::Unknown);
        }
        self.emit_device_state();

        let me = self.clone();
        thread::spawn(move || {
            let mac = match win_api::parse_bt_mac(&addr_str) {
                Ok(v) => v,
                Err(e) => {
                    me.dev.lock().unwrap().connecting = false;
                    me.emit_device_state();
                    me.emit_toast("error", &e);
                    return;
                }
            };
            me.emit_log("bt", &format!("Подключение RFCOMM SPP к {} ({})...", name, addr_str));
            match win_api::RfcommSocket::connect(mac) {
                Err(e) => {
                    me.dev.lock().unwrap().connecting = false;
                    me.emit_device_state();
                    me.emit_log("error", &e);
                    me.emit_toast("error", &e);
                }
                Ok(s) => {
                    let s_arc = Arc::new(s);
                    *me.sock.lock().unwrap() = Some(s_arc.clone());
                    {
                        let mut d = me.dev.lock().unwrap();
                        d.connecting = false;
                        d.connected = true;
                    }
                    me.emit_device_state();
                    me.emit_log("bt", "SPP-сессия установлена, запрашиваем телеметрию и версию ПО...");

                    // Initial queries thread
                    let me_q = me.clone();
                    thread::spawn(move || {
                        thread::sleep(Duration::from_millis(180));
                        let _ = me_q.send_frame(&SppFrame::new(MSG_MANAGER_INFO, false, vec![1, 1, 34], false));
                        thread::sleep(Duration::from_millis(80));
                        let _ = me_q.send_frame(&SppFrame::new(MSG_DEBUG_SKU, false, vec![], false));
                        thread::sleep(Duration::from_millis(60));
                        let _ = me_q.send_frame(&SppFrame::new(MSG_DEBUG_GET_ALL_DATA, false, vec![], false));
                        thread::sleep(Duration::from_millis(60));
                        let _ = me_q.send_frame(&SppFrame::new(MSG_DEBUG_BUILD_INFO, false, vec![], false));
                        thread::sleep(Duration::from_millis(60));
                        let _ = me_q.send_frame(&SppFrame::new(MSG_DEBUG_SERIAL_NUMBER, false, vec![], false));
                        thread::sleep(Duration::from_millis(60));
                        let _ = me_q.send_frame(&SppFrame::new(MSG_VERSION_INFO, false, vec![], false));
                        thread::sleep(Duration::from_millis(60));
                        let _ = me_q.send_frame(&SppFrame::new(MSG_FOTA_DEVICE_INFO_SW_VERSION, false, vec![], false));
                    });

                    // Reader loop
                    let mut buf = [0u8; 2048];
                    loop {
                        let n = s_arc.recv_chunk(&mut buf);
                        if n <= 0 { break; }
                        me.handle_incoming(&buf[..n as usize]);
                    }
                    me.disconnect_device(false);
                }
            }
        });
    }

    fn disconnect_device(&self, silent: bool) {
        if let Some(s) = self.sock.lock().unwrap().take() {
            s.close_handle();
        }
        {
            let mut f = self.fota.lock().unwrap();
            if f.is_in_progress() {
                f.state = "error";
                f.binary = None;
                let msg = "Соединение Bluetooth прервано во время передачи прошивки";
                self.emit("fotaProgress", f.progress_json(msg));
                self.emit("fotaError", JVal::obj(vec![("message", JVal::Str(msg.into()))]));
            }
        }
        {
            let mut d = self.dev.lock().unwrap();
            d.connected = false;
            d.connecting = false;
        }
        if !silent {
            self.emit_device_state();
            self.emit_log("bt", "Отключено от наушников");
        }
    }

    fn handle_incoming(&self, chunk: &[u8]) {
        let frames = self.spp.lock().unwrap().feed(chunk);
        for f in frames {
            self.emit_spp_trace("rx", &f);
            match f.id {
                MSG_FOTA_OPEN | MSG_FOTA_CONTROL | MSG_FOTA_DOWNLOAD_DATA | MSG_FOTA_UPDATE | MSG_FOTA_RESULT => {
                    self.handle_fota_frame(&f);
                }
                MSG_STATUS_UPDATED | MSG_EXTENDED_STATUS_UPDATED => {
                    let ext = f.id == MSG_EXTENDED_STATUS_UPDATED;
                    if (ext && f.payload.len() >= 8) || (!ext && f.payload.len() >= 7) {
                        let mut d = self.dev.lock().unwrap();
                        if ext {
                            let rev = f.payload[0];
                            d.batt_l = f.payload[2] as i32;
                            d.batt_r = f.payload[3] as i32;
                            d.coupled = f.payload[4] != 0;
                            d.batt_c = f.payload[7] as i32;
                            if f.payload.len() > 43 && (d.model != BudsModel::R510 || rev >= 11) {
                                let cs = f.payload[43];
                                d.chg_l = (cs & 0x10) != 0; d.chg_r = (cs & 0x04) != 0; d.chg_c = (cs & 0x01) != 0;
                            }
                        } else {
                            d.batt_l = f.payload[1] as i32;
                            d.batt_r = f.payload[2] as i32;
                            d.coupled = f.payload[3] != 0;
                            d.batt_c = f.payload[6] as i32;
                            if f.payload.len() >= 8 {
                                let cs = f.payload[7];
                                d.chg_l = (cs & 0x10) != 0; d.chg_r = (cs & 0x04) != 0; d.chg_c = (cs & 0x01) != 0;
                            }
                        }
                        drop(d);
                        self.emit_device_state();
                    }
                }
                MSG_DEBUG_SKU => {
                    let s = decode_ascii(&f.payload);
                    if let Some(m) = BudsModel::from_fw_or_sku(&s) {
                        self.dev.lock().unwrap().model = m;
                        self.emit_device_state();
                    }
                    if !s.is_empty() { self.emit_log("spp", &format!("SKU: {}", s)); }
                }
                MSG_DEBUG_GET_ALL_DATA => {
                    let m = self.dev.lock().unwrap().model;
                    if let Some((hw, sw)) = decode_debug_all_data(&f.payload, m) {
                        let mut changed = false;
                        {
                            let mut d = self.dev.lock().unwrap();
                            if !hw.is_empty() && d.hw_version != hw { d.hw_version = hw.clone(); changed = true; }
                            if !sw.is_empty() && d.sw_version != sw { d.sw_version = sw.clone(); changed = true; }
                            if let Some(dm) = BudsModel::from_fw_or_sku(&sw) {
                                if dm != BudsModel::Unknown && d.model != dm { d.model = dm; changed = true; }
                            }
                        }
                        if changed {
                            self.emit_log("spp", &format!("Устройство: {} ({})", sw, hw));
                            self.emit_device_state();
                        }
                    }
                }
                MSG_DEBUG_BUILD_INFO => {
                    let s = decode_ascii(&f.payload);
                    if !s.is_empty() {
                        {
                            let mut d = self.dev.lock().unwrap();
                            d.build_info = s.clone();
                            if d.model == BudsModel::Unknown {
                                if let Some(dm) = BudsModel::from_fw_or_sku(&s) { d.model = dm; }
                            }
                        }
                        self.emit_device_state();
                    }
                }
                MSG_DEBUG_SERIAL_NUMBER => {
                    if f.payload.len() >= 22 {
                        let mut d = self.dev.lock().unwrap();
                        d.serial_l = decode_ascii(&f.payload[0..11]);
                        d.serial_r = decode_ascii(&f.payload[11..22]);
                        drop(d);
                        self.emit_device_state();
                    }
                }
                MSG_FOTA_DEVICE_INFO_SW_VERSION => {
                    let ver = decode_ascii(&f.payload);
                    if !ver.is_empty() {
                        {
                            let mut d = self.dev.lock().unwrap();
                            d.sw_version = ver.clone();
                            if let Some(dm) = BudsModel::from_fw_or_sku(&ver) { d.model = dm; }
                        }
                        self.emit_log("spp", &format!("FOTA SW Version: {}", ver));
                        self.emit_device_state();
                    }
                }
                _ => {}
            }
        }
    }

    fn handle_fota_frame(&self, frame: &SppFrame) {
        let mut f = self.fota.lock().unwrap();
        if f.binary.is_none() { return; }
        let p = &frame.payload;
        match frame.id {
            MSG_FOTA_OPEN => {
                let code = p.first().copied().unwrap_or(0xFF);
                self.emit_log("fota", &format!("FOTA_OPEN ответ: result=0x{:02X}", code));
                if code != 0 {
                    let msg = format!("Отклонено наушниками (FOTA_OPEN): {}", describe_fota_error(code));
                    f.state = "error"; f.binary = None;
                    self.emit("fotaProgress", f.progress_json(&msg));
                    self.emit("fotaError", JVal::obj(vec![("message", JVal::Str(msg))]));
                    return;
                }
                self.emit("fotaProgress", f.progress_json("Сессия открыта, согласование MTU..."));
            }
            MSG_FOTA_CONTROL if p.len() >= 3 => {
                let cid = p[0];
                let param = (p[1] as usize) | ((p[2] as usize) << 8);
                if cid == 0 {
                    let capped = param.min(650);
                    f.mtu_size = capped;
                    self.emit_log("fota", &format!("FOTA_CONTROL SendMtu: device={}, capped={}", param, capped));
                    let _ = self.send_frame(&SppFrame::new(MSG_FOTA_CONTROL, true, vec![0, (capped & 0xFF) as u8, (capped >> 8) as u8], false));
                    self.emit("fotaProgress", f.progress_json(&format!("Согласован MTU {} Б, ожидание сегмента...", capped)));
                } else if cid == 1 {
                    f.seg_id = param as u32;
                    self.emit_log("fota", &format!("FOTA_CONTROL ReadyToDownload: segment={}", param));
                    let _ = self.send_frame(&SppFrame::new(MSG_FOTA_CONTROL, true, vec![1, (param & 0xFF) as u8, (param >> 8) as u8], false));
                    self.emit("fotaProgress", f.progress_json(&format!("Подготовка передачи сегмента #{}...", param)));
                }
            }
            MSG_FOTA_DOWNLOAD_DATA if p.len() >= 5 && f.mtu_size > 0 => {
                f.state = "uploading";
                let offset = (p[0] as usize) | ((p[1] as usize) << 8) | ((p[2] as usize) << 16) | (((p[3] & 0x7F) as usize) << 24);
                let req_cnt = p[4] as usize;
                f.offset = offset;
                let mtu = f.mtu_size;
                let seg_id = f.seg_id;
                let seg_data_opt = f.binary.as_ref().and_then(|b| b.segment_by_id(seg_id)).cloned();
                let seg = match seg_data_opt {
                    Some(s) => s,
                    None => {
                        let msg = format!("Сегмент #{} не найден в .bin", seg_id);
                        f.state = "error"; f.binary = None;
                        self.emit("fotaError", JVal::obj(vec![("message", JVal::Str(msg))]));
                        return;
                    }
                };
                for i in 0..req_cnt {
                    let pkt_off = offset + mtu * i;
                    let is_last = pkt_off + mtu >= seg.size as usize;
                    let chunk_sz = if is_last { (seg.size as usize).saturating_sub(pkt_off) } else { mtu };
                    let safe = chunk_sz.min(seg.raw_data.len().saturating_sub(pkt_off));
                    let mut payload = Vec::with_capacity(4 + safe);
                    let mut hdr = (pkt_off as u32) & 0x7FFF_FFFF;
                    if !is_last { hdr |= 0x8000_0000; }
                    payload.extend_from_slice(&hdr.to_le_bytes());
                    if safe > 0 {
                        payload.extend_from_slice(&seg.raw_data[pkt_off..pkt_off + safe]);
                        f.bytes_sent = f.bytes_sent.max(pkt_off + safe);
                    }
                    if !self.send_frame(&SppFrame::new(MSG_FOTA_DOWNLOAD_DATA, true, payload, true)) {
                        let msg = format!("Ошибка отправки пакета FOTA @ offset {}", pkt_off);
                        f.state = "error"; f.binary = None;
                        self.emit("fotaError", JVal::obj(vec![("message", JVal::Str(msg))]));
                        return;
                    }
                    if is_last { break; }
                }
                let msg = format!("Передача прошивки ({}%)...", f.percent);
                self.emit("fotaProgress", f.progress_json(&msg));
            }
            MSG_FOTA_UPDATE if p.len() >= 3 => {
                if p[0] == 0 {
                    f.percent = p[1];
                    if f.percent >= 100 { f.state = "verifying"; }
                    let msg = if f.percent >= 100 { "Проверка CRC на наушниках...".into() } else { format!("Передача прошивки: {}%", f.percent) };
                    self.emit("fotaProgress", f.progress_json(&msg));
                } else if p[0] == 1 {
                    let _ = self.send_frame(&SppFrame::new(MSG_FOTA_UPDATE, true, vec![1], false));
                    if p[1] == 0 {
                        let ver = f.binary.as_ref().map(|b| b.fw_version.clone()).unwrap_or_default();
                        f.percent = 100; f.state = "rebooting"; f.binary = None;
                        self.emit("fotaProgress", f.progress_json("Передача завершена! Наушники устанавливают прошивку и перезагружаются..."));
                        self.emit("fotaFinished", JVal::obj(vec![("targetFwVersion", JVal::Str(ver))]));
                    } else {
                        let msg = format!("Ошибка копирования на наушниках: {}", describe_fota_error(p[2]));
                        f.state = "error"; f.binary = None;
                        self.emit("fotaError", JVal::obj(vec![("message", JVal::Str(msg))]));
                    }
                }
            }
            MSG_FOTA_RESULT if p.len() >= 2 => {
                let _ = self.send_frame(&SppFrame::new(MSG_FOTA_RESULT, true, vec![1], false));
                if p[0] == 0 {
                    let ver = f.binary.as_ref().map(|b| b.fw_version.clone()).unwrap_or_default();
                    f.percent = 100; f.state = "rebooting"; f.binary = None;
                    self.emit("fotaProgress", f.progress_json("Передача завершена! Наушники устанавливают прошивку и перезагружаются..."));
                    self.emit("fotaFinished", JVal::obj(vec![("targetFwVersion", JVal::Str(ver))]));
                } else {
                    let msg = format!("Проверка прошивки не пройдена: {}", describe_fota_error(p[1]));
                    f.state = "error"; f.binary = None;
                    self.emit("fotaError", JVal::obj(vec![("message", JVal::Str(msg))]));
                }
            }
            _ => {}
        }
    }

    fn check_updates(&self, manual: bool) {
        let bust = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() / 60;
        let url1 = format!("https://raw.githubusercontent.com/Tsifrokayf/GalaxyBudsLDACFlasher/main/updates.json?t={}", bust);
        if let Ok(raw) = win_api::https_get(&url1) {
            if let Ok(txt) = String::from_utf8(raw) {
                if let Ok(obj) = parse_json(&txt) {
                    let rem_ver = obj.get_str("version").to_string();
                    let rem_code = obj.get_i64("versionCode");
                    let rel_url = {
                        let u = obj.get_str("release_url");
                        if u.is_empty() { format!("{}/releases/latest", REPO_URL) } else { u.to_string() }
                    };
                    let win_obj = obj.get("platforms").and_then(|p| p.get("windows"));
                    let dl_url = win_obj.map(|w| w.get_str("url")).filter(|s| !s.is_empty()).unwrap_or(&rel_url).to_string();
                    let fname = win_obj.map(|w| w.get_str("file")).unwrap_or("").to_string();
                    let has_upd = is_remote_newer(APP_VERSION, APP_VERSION_CODE, &rem_ver, rem_code);
                    self.emit("updateStatus", JVal::obj(vec![
                        ("ok", JVal::Bool(true)),
                        ("manual", JVal::Bool(manual)),
                        ("hasUpdate", JVal::Bool(has_upd)),
                        ("localVersion", JVal::Str(APP_VERSION.into())),
                        ("remoteVersion", JVal::Str(rem_ver)),
                        ("updatedAt", JVal::Str(obj.get_str("updated_at").into())),
                        ("changelog", obj.get("changelog").cloned().unwrap_or(JVal::Arr(vec![]))),
                        ("downloadUrl", JVal::Str(dl_url)),
                        ("releaseUrl", JVal::Str(rel_url)),
                        ("fileName", JVal::Str(fname)),
                    ]));
                    return;
                }
            }
        }

        // Fallback: GitHub Releases API
        let url2 = "https://api.github.com/repos/Tsifrokayf/GalaxyBudsLDACFlasher/releases/latest";
        match win_api::https_get(url2) {
            Ok(raw) => {
                if let Ok(txt) = String::from_utf8(raw) {
                    if let Ok(rel) = parse_json(&txt) {
                        let tag = rel.get_str("tag_name").trim_start_matches(|c| c == 'v' || c == 'V').trim().to_string();
                        let rem_ver = if tag.is_empty() { APP_VERSION.to_string() } else { tag };
                        let html_url = {
                            let u = rel.get_str("html_url");
                            if u.is_empty() { format!("{}/releases/latest", REPO_URL) } else { u.to_string() }
                        };
                        let mut dl_url = html_url.clone();
                        if let Some(assets) = rel.get("assets").and_then(|a| a.as_arr()) {
                            for a in assets {
                                if a.get_str("name").to_ascii_lowercase().ends_with(".exe") {
                                    dl_url = a.get_str("browser_download_url").to_string();
                                    break;
                                }
                            }
                        }
                        let cl: Vec<JVal> = rel.get_str("body").lines()
                            .map(|l| l.trim_start_matches(|c: char| c.is_whitespace() || c == '-' || c == '*' || c == '•').trim())
                            .filter(|l| !l.is_empty()).take(6)
                            .map(|l| JVal::Str(l.into())).collect();
                        let pub_date = rel.get_str("published_at").chars().take(10).collect::<String>();
                        let has_upd = is_remote_newer(APP_VERSION, APP_VERSION_CODE, &rem_ver, 0);
                        self.emit("updateStatus", JVal::obj(vec![
                            ("ok", JVal::Bool(true)),
                            ("manual", JVal::Bool(manual)),
                            ("hasUpdate", JVal::Bool(has_upd)),
                            ("localVersion", JVal::Str(APP_VERSION.into())),
                            ("remoteVersion", JVal::Str(rem_ver)),
                            ("updatedAt", JVal::Str(pub_date)),
                            ("changelog", JVal::Arr(cl)),
                            ("downloadUrl", JVal::Str(dl_url)),
                            ("releaseUrl", JVal::Str(html_url)),
                            ("fileName", JVal::Str(String::new())),
                        ]));
                        return;
                    }
                }
                self.emit("updateStatus", JVal::obj(vec![
                    ("ok", JVal::Bool(false)), ("manual", JVal::Bool(manual)),
                    ("hasUpdate", JVal::Bool(false)), ("localVersion", JVal::Str(APP_VERSION.into())),
                    ("error", JVal::Str("Не удалось разобрать ответ GitHub.".into())),
                ]));
            }
            Err(e) => {
                let msg = if e.contains("404") {
                    format!("Релиз ещё не опубликован на GitHub (установлена локальная сборка v{}).", APP_VERSION)
                } else {
                    format!("Не удалось проверить обновления ({}).", e)
                };
                self.emit("updateStatus", JVal::obj(vec![
                    ("ok", JVal::Bool(false)), ("manual", JVal::Bool(manual)),
                    ("hasUpdate", JVal::Bool(false)), ("localVersion", JVal::Str(APP_VERSION.into())),
                    ("error", JVal::Str(msg)),
                ]));
            }
        }
    }

    fn handle_action(self: &Arc<Self>, body: JVal) {
        let action = body.get_str("action").to_string();
        match action.as_str() {
            "ready" => {
                self.emit_paired_devices();
                self.emit_device_state();
                self.emit("backups", JVal::Arr(self.list_backups()));
                self.emit("prebuiltImages", JVal::Arr(self.list_built_images()));
                self.emit_environment();
                let me = self.clone();
                thread::spawn(move || me.check_updates(false));
            }
            "refreshDevices" => {
                let me = self.clone();
                thread::spawn(move || { me.emit_paired_devices(); me.emit_environment(); });
            }
            "connect" => {
                let addr = body.get_str("address").to_string();
                let name = { let n = body.get_str("name"); if n.is_empty() { addr.clone() } else { n.to_string() } };
                if !addr.is_empty() { self.connect_device(addr, name); }
            }
            "disconnect" => self.disconnect_device(false),
            "backupCurrentStock" => {
                let me = self.clone();
                thread::spawn(move || {
                    let (m, sw) = { let d = me.dev.lock().unwrap(); (d.model, d.sw_version.clone()) };
                    if !m.supported() {
                        me.emit_toast("error", "Подключите поддерживаемые Galaxy Buds (R510/R420/R530/R540/R630/R640).");
                        return;
                    }
                    match me.download_stock_backup(m.code(), &sw) {
                        Ok(meta) => {
                            me.emit("backups", JVal::Arr(me.list_backups()));
                            me.emit("backupReady", meta);
                        }
                        Err(e) => { me.emit_log("error", &e); me.emit_toast("error", &e); }
                    }
                });
            }
            "prepareAutoLdac" => {
                let codecs = parse_codecs_from(&body);
                let vol = body.get_f64("volumeBoostDb");
                let me = self.clone();
                thread::spawn(move || {
                    let (m, sw) = { let d = me.dev.lock().unwrap(); (d.model, d.sw_version.clone()) };
                    if !m.supported() {
                        me.emit("pipelineError", JVal::obj(vec![("message", JVal::Str("Подключите поддерживаемые Galaxy Buds.".into()))]));
                        return;
                    }
                    let bk = match me.download_stock_backup(m.code(), &sw) {
                        Ok(v) => v,
                        Err(e) => { me.emit("pipelineError", JVal::obj(vec![("message", JVal::Str(e))])); return; }
                    };
                    me.emit("backups", JVal::Arr(me.list_backups()));
                    match me.build_custom_from_stock(Path::new(bk.get_str("filePath")), m.code(), &codecs, vol) {
                        Err(e) => me.emit("pipelineError", JVal::obj(vec![("message", JVal::Str(e))])),
                        Ok(built) => {
                            me.emit("prebuiltImages", JVal::Arr(me.list_built_images()));
                            let cs: Vec<String> = built.get("detectedCodecs").and_then(|a| a.as_arr())
                                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                                .unwrap_or_default();
                            me.emit("autoBuildReady", JVal::obj(vec![
                                ("backupPath", JVal::Str(bk.get_str("filePath").into())),
                                ("backupVersion", JVal::Str(bk.get_str("fwVersion").into())),
                                ("backupSha256", JVal::Str(bk.get_str("sha256").into())),
                                ("builtPath", JVal::Str(built.get_str("path").into())),
                                ("builtFileName", JVal::Str(built.get_str("fileName").into())),
                                ("builtFwVersion", JVal::Str(built.get_str("fwVersion").into())),
                                ("builtCrc32", JVal::Str(built.get_str("fotaCrc32").into())),
                                ("builtSize", JVal::Str(format!("{}", built.get_i64("fileSize")))),
                                ("freeHeadroomKB", JVal::Str(format!("{:.1}", built.get_f64("freeHeadroomKB")))),
                                ("chip", JVal::Str(built.get_str("chip").into())),
                                ("detectedCodecs", JVal::Str(cs.join(", "))),
                                ("volumeBoostSummary", JVal::Str(built.get_str("volumeBoostSummary").into())),
                            ]));
                        }
                    }
                });
            }
            "patchLocalStock" => {
                let path = body.get_str("path").to_string();
                let codecs = parse_codecs_from(&body);
                let vol = body.get_f64("volumeBoostDb");
                let me = self.clone();
                thread::spawn(move || {
                    match me.build_custom_from_stock(Path::new(&path), "", &codecs, vol) {
                        Ok(built) => {
                            me.emit("prebuiltImages", JVal::Arr(me.list_built_images()));
                            me.emit("inspectedFile", built.clone());
                            me.emit_toast("success", &format!("Собран образ: {}", built.get_str("fileName")));
                        }
                        Err(e) => me.emit_toast("error", &e),
                    }
                });
            }
            "startFlash" => {
                let path = body.get_str("path").to_string();
                let req_bk = body.get("requireBackup").and_then(|v| v.as_bool()).unwrap_or(true);
                let is_rest = body.get_bool("isStockRestore");
                let me = self.clone();
                thread::spawn(move || {
                    let (conn, m, sw, bl, br, coupled) = {
                        let d = me.dev.lock().unwrap();
                        (d.connected, d.model, d.sw_version.clone(), d.batt_l, d.batt_r, d.coupled)
                    };
                    if !conn || me.sock.lock().unwrap().is_none() {
                        me.emit("fotaError", JVal::obj(vec![("message", JVal::Str("Наушники не подключены по Bluetooth.".into()))]));
                        return;
                    }
                    let raw = match fs::read(&path) {
                        Ok(d) => d,
                        Err(e) => { me.emit("fotaError", JVal::obj(vec![("message", JVal::Str(format!("Ошибка чтения: {}", e)))])); return; }
                    };
                    let bin = match FotaBinary::parse(&raw, Path::new(&path).file_name().and_then(|s| s.to_str()).unwrap_or("fw.bin")) {
                        Ok(b) => b,
                        Err(e) => { me.emit("fotaError", JVal::obj(vec![("message", JVal::Str(e))])); return; }
                    };
                    if m != BudsModel::Unknown && bin.detected_model != BudsModel::Unknown && bin.detected_model != m {
                        let msg = format!("ОСТАНОВЛЕНО: прошивка для {} ({}), а подключены {} ({}).",
                            bin.detected_model.display_name(), bin.detected_model.code(), m.display_name(), m.code());
                        me.emit("fotaError", JVal::obj(vec![("message", JVal::Str(msg))]));
                        return;
                    }
                    if (!bin.detected_codecs.is_empty() || !is_rest) && bin.boot_flag != 0 {
                        let msg = format!("ОСТАНОВЛЕНО: ненулевой флаг Secure Boot (0x{:04X}).", bin.boot_flag);
                        me.emit("fotaError", JVal::obj(vec![("message", JVal::Str(msg))]));
                        return;
                    }
                    if bl >= 0 && br >= 0 && !coupled {
                        me.emit("fotaError", JVal::obj(vec![("message", JVal::Str("Наушники не связаны друг с другом (L+R).".into()))]));
                        return;
                    }
                    if (bl >= 0 && bl < 15) || (br >= 0 && br < 15) {
                        me.emit("fotaError", JVal::obj(vec![("message", JVal::Str(format!("Заряд ниже 15% (L: {}%, R: {}%).", bl, br)))]));
                        return;
                    }
                    if req_bk && !is_rest && m.supported() && me.find_backup(m.code(), &sw).is_none() {
                        if let Err(e) = me.download_stock_backup(m.code(), &sw) {
                            me.emit("fotaError", JVal::obj(vec![("message", JVal::Str(format!("Автобекап не удался: {}", e)))]));
                            return;
                        }
                        me.emit("backups", JVal::Arr(me.list_backups()));
                    }

                    let table = bin.serialize_table();
                    let open_log = format!("FOTA_OPEN: {} ({} B, CRC32=0x{:08x})", bin.file_name, bin.total_size, bin.trailer_crc32);
                    {
                        let mut f = me.fota.lock().unwrap();
                        *f = FotaState::new();
                        f.state = "initializing";
                        f.started_at = Instant::now();
                        f.binary = Some(bin);
                        me.emit("fotaProgress", f.progress_json("Открытие FOTA-сессии с наушниками..."));
                    }
                    me.emit_log("fota", &open_log);
                    if !me.send_frame(&SppFrame::new(MSG_FOTA_OPEN, false, table, false)) {
                        me.fota.lock().unwrap().state = "error";
                        me.emit("fotaError", JVal::obj(vec![("message", JVal::Str("Не удалось отправить FOTA_OPEN по Bluetooth".into()))]));
                    }
                });
            }
            "cancelFlash" => {
                {
                    let mut f = self.fota.lock().unwrap();
                    f.state = "ready"; f.binary = None;
                    self.emit("fotaProgress", f.progress_json("Отменено"));
                }
                let (addr, name) = { let d = self.dev.lock().unwrap(); (d.address.clone(), d.name.clone()) };
                self.disconnect_device(true);
                if !addr.is_empty() {
                    let me = self.clone();
                    thread::spawn(move || { thread::sleep(Duration::from_millis(350)); me.connect_device(addr, name); });
                }
            }
            "pickBinFile" => {
                let purpose = body.get_str("purpose").to_string();
                let me = self.clone();
                thread::spawn(move || {
                    let title = if purpose == "importBackup" { "Выберите оригинальный стоковый .bin" } else { "Выберите файл прошивки FOTA (.bin)" };
                    if let Some(p) = win_api::pick_bin_file(title) {
                        if purpose == "importBackup" {
                            match fs::read(&p).map_err(|e| e.to_string()).and_then(|d| {
                                let fnm = Path::new(&p).file_name().and_then(|s| s.to_str()).unwrap_or("stock.bin");
                                me.save_stock_bytes(&d, fnm, &format!("Локальный импорт ({})", fnm))
                            }) {
                                Ok(meta) => {
                                    me.emit("backups", JVal::Arr(me.list_backups()));
                                    me.emit_toast("success", &format!("Импортирован бэкап: {}", meta.get_str("fileName")));
                                }
                                Err(e) => me.emit_toast("error", &e),
                            }
                        } else {
                            let info = me.inspect_file(Path::new(&p));
                            me.emit("inspectedFile", info);
                        }
                    }
                });
            }
            "listRemoteArchive" => {
                let code = body.get_str("modelCode").to_string();
                let me = self.clone();
                thread::spawn(move || {
                    match me.list_remote_archive(&code) {
                        Ok(entries) => me.emit("remoteArchive", JVal::obj(vec![
                            ("modelCode", JVal::Str(code)), ("entries", JVal::Arr(entries)),
                        ])),
                        Err(e) => me.emit("remoteArchiveError", JVal::obj(vec![
                            ("modelCode", JVal::Str(code)), ("message", JVal::Str(e)),
                        ])),
                    }
                });
            }
            "downloadArchiveEntry" => {
                if let Some(entry) = body.get("entry").cloned() {
                    let me = self.clone();
                    thread::spawn(move || {
                        let url = entry.get_str("downloadUrl");
                        let fnm = entry.get_str("fileName");
                        match win_api::https_get(url).and_then(|d| me.save_stock_bytes(&d, fnm, &format!("galaxy-buds-firmware-archive ({})", fnm))) {
                            Ok(meta) => {
                                me.emit("backups", JVal::Arr(me.list_backups()));
                                me.emit_toast("success", &format!("Сохранён бэкап стока: {}", meta.get_str("fileName")));
                            }
                            Err(e) => me.emit_toast("error", &e),
                        }
                    });
                }
            }
            "deleteBackup" => {
                let id = body.get_str("id");
                for b in self.list_backups() {
                    if b.get_str("id") == id {
                        let p = PathBuf::from(b.get_str("filePath"));
                        let _ = fs::remove_file(&p);
                        let _ = fs::remove_file(p.with_extension("json"));
                    }
                }
                self.emit("backups", JVal::Arr(self.list_backups()));
            }
            "revealInFinder" => {
                let p = body.get_str("path");
                if !p.is_empty() && Path::new(p).exists() {
                    win_api::reveal_in_explorer(p);
                } else {
                    win_api::open_shell_target(&self.backups_dir.to_string_lossy());
                }
            }
            "copyText" => win_api::copy_to_clipboard(body.get_str("text")),
            "requestDebugSnapshot" => self.request_debug_snapshot(),
            "exportDiagnostics" => {
                let raw_name = {
                    let s = body.get_str("fileName");
                    if s.is_empty() { "buds_diag.json" } else { s }
                };
                let mut safe_name: String = raw_name.chars()
                    .map(|c| if c.is_ascii_alphanumeric() || c == '.' || c == '_' || c == '-' { c } else { '_' })
                    .collect();
                if !safe_name.ends_with(".json") { safe_name.push_str(".json"); }
                let content = body.get_str("content");
                let out_path = self.diagnostics_dir.join(&safe_name);
                match fs::write(&out_path, content.as_bytes()) {
                    Ok(_) => {
                        if content.len() <= 512_000 {
                            win_api::copy_to_clipboard(content);
                        }
                        let path_s = out_path.to_string_lossy().to_string();
                        win_api::reveal_in_explorer(&path_s);
                        self.emit("diagExported", JVal::obj(vec![
                            ("ok", JVal::Bool(true)),
                            ("fileName", JVal::Str(safe_name.clone())),
                            ("path", JVal::Str(path_s)),
                            ("message", JVal::Str(format!("Диагностика сохранена в проводнике и скопирована: {}", safe_name))),
                        ]));
                    }
                    Err(e) => {
                        self.emit("diagExported", JVal::obj(vec![
                            ("ok", JVal::Bool(false)),
                            ("message", JVal::Str(format!("Ошибка сохранения диагностики: {}", e))),
                        ]));
                    }
                }
            }
            "openExternalUrl" => {
                let u = body.get_str("url");
                if u.starts_with("https://") || u.starts_with("http://") {
                    win_api::open_shell_target(u);
                }
            }
            "checkUpdates" => {
                let manual = body.get("manual").and_then(|v| v.as_bool()).unwrap_or(true);
                let me = self.clone();
                thread::spawn(move || me.check_updates(manual));
            }
            _ => {}
        }
    }
}

fn parse_codecs_from(body: &JVal) -> Vec<String> {
    match body.get("codecs").and_then(|v| v.as_arr()) {
        Some(a) => a.iter().filter_map(|v| v.as_str().map(String::from)).collect(),
        None => vec!["ldac".into(), "aptx_hd".into(), "aptx".into()],
    }
}

fn is_remote_newer(local_ver: &str, local_code: i64, rem_ver: &str, rem_code: i64) -> bool {
    if rem_code > 0 && local_code > 0 { return rem_code > local_code; }
    let lp: Vec<i64> = local_ver.split('.').map(|s| s.parse().unwrap_or(0)).collect();
    let rp: Vec<i64> = rem_ver.split('.').map(|s| s.parse().unwrap_or(0)).collect();
    for i in 0..lp.len().max(rp.len()) {
        let a = *lp.get(i).unwrap_or(&0);
        let b = *rp.get(i).unwrap_or(&0);
        if b != a { return b > a; }
    }
    false
}

fn handle_http(mut stream: TcpStream, core: Arc<AppCore>) {
    let mut req_buf = Vec::with_capacity(4096);
    let mut tmp = [0u8; 2048];
    let header_end;
    loop {
        match stream.read(&mut tmp) {
            Ok(0) | Err(_) => return,
            Ok(n) => {
                req_buf.extend_from_slice(&tmp[..n]);
                if let Some(pos) = find_bytes(&req_buf, b"\r\n\r\n") {
                    header_end = pos + 4;
                    break;
                }
                if req_buf.len() > 65536 { return; }
            }
        }
    }
    let header_txt = String::from_utf8_lossy(&req_buf[..header_end]).to_string();
    let first_line = header_txt.lines().next().unwrap_or("");
    let mut parts = first_line.split_whitespace();
    let method = parts.next().unwrap_or("GET");
    let raw_path = parts.next().unwrap_or("/");
    let path = raw_path.split('?').next().unwrap_or("/");

    if method == "GET" && path == "/api/events" {
        let hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n: connected\n\n";
        if stream.write_all(hdr.as_bytes()).is_err() { return; }
        let _ = stream.flush();
        let q = core.hub.subscribe();
        loop {
            let msg = {
                let (lock, cv) = &*q;
                let mut guard = lock.lock().unwrap();
                while guard.is_empty() {
                    let (g, res) = cv.wait_timeout(guard, Duration::from_secs(10)).unwrap();
                    guard = g;
                    if res.timed_out() { break; }
                }
                guard.pop_front()
            };
            let chunk = msg.unwrap_or_else(|| ": ping\n\n".to_string());
            if stream.write_all(chunk.as_bytes()).is_err() || stream.flush().is_err() {
                break;
            }
        }
        core.hub.unsubscribe(&q);
        return;
    }

    if method == "POST" && path == "/api/action" {
        let mut content_len = 0usize;
        for line in header_txt.lines() {
            if let Some((k, v)) = line.split_once(':') {
                if k.trim().eq_ignore_ascii_case("content-length") {
                    content_len = v.trim().parse().unwrap_or(0);
                }
            }
        }
        while req_buf.len() < header_end + content_len {
            match stream.read(&mut tmp) {
                Ok(0) | Err(_) => break,
                Ok(n) => req_buf.extend_from_slice(&tmp[..n]),
            }
        }
        let body_bytes = &req_buf[header_end..(header_end + content_len).min(req_buf.len())];
        if let Ok(txt) = std::str::from_utf8(body_bytes) {
            if let Ok(v) = parse_json(txt) {
                core.handle_action(v);
            }
        }
        let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}");
        return;
    }

    let (ctype, body): (&str, &[u8]) = match path {
        "/" | "/index.html" => ("text/html; charset=utf-8", UI_HTML.as_bytes()),
        "/styles.css" => ("text/css; charset=utf-8", UI_CSS.as_bytes()),
        "/app.js" => ("application/javascript; charset=utf-8", UI_JS.as_bytes()),
        "/icon.png" | "/favicon.ico" => ("image/png", UI_ICON),
        _ => {
            let _ = stream.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        }
    };
    let resp = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n",
        ctype, body.len()
    );
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.write_all(body);
}

fn main() {
    let listener = TcpListener::bind("127.0.0.1:0").expect("Failed to bind 127.0.0.1");
    let port = listener.local_addr().unwrap().port();
    let url = format!("http://127.0.0.1:{}/", port);
    let core = AppCore::new();

    // Auto-exit monitor: once UI opens and later closes all tabs/windows for >4s, exit cleanly (unless flashing!)
    let core_mon = core.clone();
    thread::spawn(move || {
        let mut zero_since: Option<Instant> = None;
        loop {
            thread::sleep(Duration::from_millis(800));
            if core_mon.hub.seen_any.load(Ordering::SeqCst) {
                if core_mon.hub.active_count.load(Ordering::SeqCst) == 0
                    && !core_mon.fota.lock().unwrap().is_in_progress()
                {
                    match zero_since {
                        None => zero_since = Some(Instant::now()),
                        Some(t) if t.elapsed() >= Duration::from_secs(4) => std::process::exit(0),
                        _ => {}
                    }
                } else {
                    zero_since = None;
                }
            }
        }
    });

    win_api::launch_app_window(&url);

    for stream in listener.incoming().flatten() {
        let c = core.clone();
        thread::spawn(move || handle_http(stream, c));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_crc16_exact_galaxybudsclient_vector() {
        let body = [0x61, 0x02, 0x00, 0x4B, 0x5F, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x00, 0x02, 0x00, 0x13];
        assert_eq!(crypto::crc16_ccitt(&body), 0xF30F);
        let mut chk = body.to_vec();
        chk.extend_from_slice(&[0xF3, 0x0F]);
        assert_eq!(crypto::crc16_ccitt(&chk), 0);
    }

    #[test]
    fn test_spp_roundtrip_and_filter() {
        let f = SppFrame::new(MSG_MANAGER_INFO, false, vec![1, 1, 34], false);
        let enc = f.encode();
        let mut p = SppStreamParser::new();
        let mut stream = vec![0x00, 0xAA];
        stream.extend_from_slice(&enc);
        let got = p.feed(&stream);
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].id, MSG_MANAGER_INFO);
        assert_eq!(got[0].payload, vec![1, 1, 34]);

        assert_eq!(BudsModel::from_bt_name("OnePlus Buds 4"), None);
        assert_eq!(BudsModel::from_bt_name("HUAWEI FreeBuds3"), None);
        assert_eq!(BudsModel::from_bt_name("Buds2 Pro пользователя Tsifrokayf"), Some(BudsModel::R510));
    }

    #[test]
    fn test_embedded_bdsp_bit_exact_all_6_models() {
        let eng = BudsPatchEngine::load_embedded().expect("Failed to load embedded BDSP");
        let stock_dir = PathBuf::from(std::env::var("BUDS_STOCK_DIR").unwrap_or_else(|_| "../patcher/stock".into()));
        let out_dir = PathBuf::from(std::env::var("BUDS_REF_OUT_DIR").unwrap_or_else(|_| "../patcher/out".into()));
        if !stock_dir.exists() || !out_dir.exists() { return; }

        let models = [
            ("R510", "FOTA_R510XXU0AZK1.bin", "FOTA_R510XXU0AZK1_ldac.bin"),
            ("R420", "FOTA_R420XXU0AZC1.bin", "FOTA_R420XXU0AZC1_ldac.bin"),
            ("R530", "FOTA_R530XXU0AZK1.bin", "FOTA_R530XXU0AZK1_ldac.bin"),
            ("R540", "FOTA_R540XXU0AZK2.bin", "FOTA_R540XXU0AZK2_ldac.bin"),
            ("R630", "FOTA_R630XXU0AZL1.bin", "FOTA_R630XXU0AZL1_ldac.bin"),
            ("R640", "FOTA_R640XXU0AZK3.bin", "FOTA_R640XXU0AZK3_ldac.bin"),
        ];
        let all3 = vec!["ldac".into(), "aptx_hd".into(), "aptx".into()];
        for (code, sfn, rfn) in models {
            let stock = fs::read(stock_dir.join(sfn)).unwrap();
            let ref_bin = fs::read(out_dir.join(rfn)).unwrap();
            let res = eng.apply(&stock, code, &all3, 0.0).expect(code);
            assert_eq!(sha256_hex(&res.fota_bytes), sha256_hex(&ref_bin), "SHA256 mismatch for {}", code);
            let parsed = FotaBinary::parse(&res.fota_bytes, rfn).unwrap();
            assert_eq!(parsed.detected_codecs, vec!["LDAC", "aptX HD", "aptX"]);

            // Verify DAC volume boost (+3.5 dB) parses cleanly & stays <= +6.0 dB
            let res_vol = eng.apply(&stock, code, &all3, 3.5).expect(code);
            assert!(res_vol.patched_max_db <= 6.01);
            let _ = FotaBinary::parse(&res_vol.fota_bytes, "vol.bin").unwrap();
        }
    }
}
