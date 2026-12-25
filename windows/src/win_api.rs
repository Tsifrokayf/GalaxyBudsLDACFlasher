//! Native Windows Win32 API bindings loaded dynamically via LoadLibraryW / GetProcAddress:
//! - Classic Bluetooth device discovery (bthprops.cpl)
//! - Classic Bluetooth RFCOMM SPP sockets (ws2_32.dll, AF_BTH=32, BTHPROTO_RFCOMM=3)
//! - Native TLS 1.3 HTTPS client with system proxy support (winhttp.dll)
//! - Native file picker (comdlg32.dll), Explorer/URL opener (shell32.dll), clipboard (user32.dll)

use crate::buds::BudsModel;

#[derive(Debug, Clone)]
pub struct PairedDevice {
    pub name: String,
    pub address: String,
    pub addr_u64: u64,
    pub is_connected: bool,
    pub model: BudsModel,
}

pub fn format_bt_mac(addr: u64) -> String {
    format!(
        "{:02X}:{:02X}:{:02X}:{:02X}:{:02X}:{:02X}",
        (addr >> 40) & 0xFF, (addr >> 32) & 0xFF, (addr >> 24) & 0xFF,
        (addr >> 16) & 0xFF, (addr >> 8) & 0xFF, addr & 0xFF
    )
}

pub fn parse_bt_mac(s: &str) -> Result<u64, String> {
    let hex: String = s.chars().filter(|c| c.is_ascii_hexdigit()).collect();
    if hex.len() != 12 { return Err(format!("Некорректный MAC-адрес: {}", s)); }
    u64::from_str_radix(&hex, 16).map_err(|_| "Bad MAC hex".into())
}

// =========================================================================
// WINDOWS IMPLEMENTATION
// =========================================================================
#[cfg(windows)]
mod imp {
    use super::*;
    use std::ffi::c_void;
    use std::ptr::{null, null_mut};

    type HMODULE = *mut c_void;
    type HANDLE = *mut c_void;
    type SOCKET = usize;
    const INVALID_SOCKET: SOCKET = !0usize;

    #[link(name = "kernel32")]
    extern "system" {
        fn LoadLibraryW(name: *const u16) -> HMODULE;
        fn GetProcAddress(h: HMODULE, name: *const u8) -> *const c_void;
        fn GlobalAlloc(flags: u32, bytes: usize) -> HANDLE;
        fn GlobalLock(h: HANDLE) -> *mut c_void;
        fn GlobalUnlock(h: HANDLE) -> i32;
    }

    #[link(name = "ws2_32")]
    extern "system" {
        fn WSAStartup(ver: u16, data: *mut [u8; 408]) -> i32;
        fn socket(af: i32, ty: i32, proto: i32) -> SOCKET;
        fn connect(s: SOCKET, name: *const u8, namelen: i32) -> i32;
        fn send(s: SOCKET, buf: *const u8, len: i32, flags: i32) -> i32;
        fn recv(s: SOCKET, buf: *mut u8, len: i32, flags: i32) -> i32;
        fn closesocket(s: SOCKET) -> i32;
        fn WSAGetLastError() -> i32;
    }

    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    fn from_wide_z(buf: &[u16]) -> String {
        let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
        String::from_utf16_lossy(&buf[..end])
    }

    // --- Bluetooth Device Discovery via bthprops.cpl ---
    #[repr(C)]
    struct BluetoothDeviceSearchParams {
        dw_size: u32,
        f_return_authenticated: i32,
        f_return_remembered: i32,
        f_return_unknown: i32,
        f_return_connected: i32,
        f_issue_inquiry: i32,
        c_timeout_multiplier: u8,
        _pad: [u8; 3],
        h_radio: HANDLE,
    }

    #[repr(C)]
    struct SystemTime {
        w: [u16; 8],
    }

    #[repr(C)]
    struct BluetoothDeviceInfo {
        dw_size: u32,
        _pad0: u32,
        address: u64,
        ul_class_of_device: u32,
        f_connected: i32,
        f_remembered: i32,
        f_authenticated: i32,
        st_last_seen: SystemTime,
        st_last_used: SystemTime,
        sz_name: [u16; 248],
    }

    pub fn list_paired_supported_buds() -> Vec<PairedDevice> {
        let mut out = Vec::new();
        unsafe {
            let dll = LoadLibraryW(wide("bthprops.cpl").as_ptr());
            if dll.is_null() { return out; }
            type FnFirst = unsafe extern "system" fn(*const BluetoothDeviceSearchParams, *mut BluetoothDeviceInfo) -> HANDLE;
            type FnNext = unsafe extern "system" fn(HANDLE, *mut BluetoothDeviceInfo) -> i32;
            type FnClose = unsafe extern "system" fn(HANDLE) -> i32;

            let p_first = GetProcAddress(dll, b"BluetoothFindFirstDevice\0".as_ptr());
            let p_next = GetProcAddress(dll, b"BluetoothFindNextDevice\0".as_ptr());
            let p_close = GetProcAddress(dll, b"BluetoothFindDeviceClose\0".as_ptr());
            if p_first.is_null() || p_next.is_null() || p_close.is_null() { return out; }

            let f_first: FnFirst = std::mem::transmute(p_first);
            let f_next: FnNext = std::mem::transmute(p_next);
            let f_close: FnClose = std::mem::transmute(p_close);

            let params = BluetoothDeviceSearchParams {
                dw_size: std::mem::size_of::<BluetoothDeviceSearchParams>() as u32,
                f_return_authenticated: 1,
                f_return_remembered: 1,
                f_return_unknown: 0,
                f_return_connected: 1,
                f_issue_inquiry: 0,
                c_timeout_multiplier: 1,
                _pad: [0; 3],
                h_radio: null_mut(),
            };
            let mut info: BluetoothDeviceInfo = std::mem::zeroed();
            info.dw_size = std::mem::size_of::<BluetoothDeviceInfo>() as u32;

            let h = f_first(&params, &mut info);
            if h.is_null() { return out; }
            loop {
                let name = from_wide_z(&info.sz_name);
                if let Some(model) = BudsModel::from_bt_name(&name) {
                    if model.supported() {
                        out.push(PairedDevice {
                            name,
                            address: format_bt_mac(info.address),
                            addr_u64: info.address,
                            is_connected: info.f_connected != 0,
                            model,
                        });
                    }
                }
                if f_next(h, &mut info) == 0 { break; }
            }
            f_close(h);
        }
        out
    }

    // --- Bluetooth RFCOMM Socket via ws2_32.dll ---
    #[repr(C, packed)]
    struct SockAddrBth {
        address_family: u16,   // AF_BTH = 32
        bt_addr: u64,          // 48-bit BTH_ADDR
        service_class_id: [u8; 16], // Windows GUID little-endian layout
        port: u32,             // 0 = resolve via SDP service_class_id
    }

    fn guid_bytes(d1: u32, d2: u16, d3: u16, d4: [u8; 8]) -> [u8; 16] {
        let mut g = [0u8; 16];
        g[0..4].copy_from_slice(&d1.to_le_bytes());
        g[4..6].copy_from_slice(&d2.to_le_bytes());
        g[6..8].copy_from_slice(&d3.to_le_bytes());
        g[8..16].copy_from_slice(&d4);
        g
    }

    pub struct RfcommSocket {
        sock: SOCKET,
    }

    impl RfcommSocket {
        pub fn connect(addr: u64) -> Result<Self, String> {
            unsafe {
                let mut wsa = [0u8; 408];
                let _ = WSAStartup(0x0202, &mut wsa);
            }
            // SppNew (2e73a4ad-...) MUST be first to match GalaxyBudsClient and macOS RFCOMM channel 27!
            let uuids = [
                guid_bytes(0x2e73a4ad, 0x332d, 0x41fc, [0x90, 0xe2, 0x16, 0xbe, 0xf0, 0x65, 0x23, 0xf2]),
                guid_bytes(0xf8620674, 0xa1ed, 0x41ab, [0xa8, 0xb9, 0xde, 0x9a, 0xd6, 0x55, 0x72, 0x9d]),
                guid_bytes(0x00001101, 0x0000, 0x1000, [0x80, 0x00, 0x00, 0x80, 0x5f, 0x9b, 0x34, 0xfb]),
                guid_bytes(0x00001102, 0x0000, 0x1000, [0x80, 0x00, 0x00, 0x80, 0x5f, 0x9b, 0x34, 0xfb]),
            ];
            let mut last_err = 0;
            for guid in uuids {
                unsafe {
                    let s = socket(32 /* AF_BTH */, 1 /* SOCK_STREAM */, 3 /* BTHPROTO_RFCOMM */);
                    if s == INVALID_SOCKET {
                        last_err = WSAGetLastError();
                        continue;
                    }
                    let sa = SockAddrBth {
                        address_family: 32,
                        bt_addr: addr,
                        service_class_id: guid,
                        port: 0,
                    };
                    let rc = connect(s, &sa as *const SockAddrBth as *const u8, std::mem::size_of::<SockAddrBth>() as i32);
                    if rc == 0 {
                        return Ok(Self { sock: s });
                    }
                    last_err = WSAGetLastError();
                    closesocket(s);
                }
            }
            Err(format!("Не удалось открыть Windows RFCOMM SPP (WSAError {}). Закройте Galaxy Buds Client/Manager и откройте кейс.", last_err))
        }

        pub fn send_all(&self, data: &[u8]) -> bool {
            let mut sent = 0usize;
            while sent < data.len() {
                let n = unsafe { send(self.sock, data[sent..].as_ptr(), (data.len() - sent) as i32, 0) };
                if n <= 0 { return false; }
                sent += n as usize;
            }
            true
        }

        pub fn recv_chunk(&self, buf: &mut [u8]) -> i32 {
            unsafe { recv(self.sock, buf.as_mut_ptr(), buf.len() as i32, 0) }
        }

        pub fn close_handle(&self) {
            unsafe { closesocket(self.sock); }
        }
    }

    // --- Native HTTPS via winhttp.dll ---
    pub fn https_get(url: &str) -> Result<Vec<u8>, String> {
        let (is_https, rest) = if let Some(r) = url.strip_prefix("https://") {
            (true, r)
        } else if let Some(r) = url.strip_prefix("http://") {
            (false, r)
        } else {
            return Err("Неподдерживаемая схема URL".into());
        };
        let (host_port, path) = match rest.find('/') {
            Some(i) => (&rest[..i], &rest[i..]),
            None => (rest, "/"),
        };
        let (host, port): (&str, u16) = match host_port.rsplit_once(':') {
            Some((h, p)) => (h, p.parse().unwrap_or(if is_https { 443 } else { 80 })),
            None => (host_port, if is_https { 443 } else { 80 }),
        };

        unsafe {
            let dll = LoadLibraryW(wide("winhttp.dll").as_ptr());
            if dll.is_null() { return Err("Не найдена winhttp.dll".into()); }
            type FnOpen = unsafe extern "system" fn(*const u16, u32, *const u16, *const u16, u32) -> HANDLE;
            type FnConnect = unsafe extern "system" fn(HANDLE, *const u16, u16, u32) -> HANDLE;
            type FnOpenReq = unsafe extern "system" fn(HANDLE, *const u16, *const u16, *const u16, *const u16, *const *const u16, u32) -> HANDLE;
            type FnSendReq = unsafe extern "system" fn(HANDLE, *const u16, u32, *const c_void, u32, u32, usize) -> i32;
            type FnRecvResp = unsafe extern "system" fn(HANDLE, *mut c_void) -> i32;
            type FnQueryHdr = unsafe extern "system" fn(HANDLE, u32, *const u16, *mut c_void, *mut u32, *mut u32) -> i32;
            type FnQueryData = unsafe extern "system" fn(HANDLE, *mut u32) -> i32;
            type FnReadData = unsafe extern "system" fn(HANDLE, *mut u8, u32, *mut u32) -> i32;
            type FnClose = unsafe extern "system" fn(HANDLE) -> i32;

            let f_open: FnOpen = std::mem::transmute(GetProcAddress(dll, b"WinHttpOpen\0".as_ptr()));
            let f_conn: FnConnect = std::mem::transmute(GetProcAddress(dll, b"WinHttpConnect\0".as_ptr()));
            let f_req: FnOpenReq = std::mem::transmute(GetProcAddress(dll, b"WinHttpOpenRequest\0".as_ptr()));
            let f_send: FnSendReq = std::mem::transmute(GetProcAddress(dll, b"WinHttpSendRequest\0".as_ptr()));
            let f_recv: FnRecvResp = std::mem::transmute(GetProcAddress(dll, b"WinHttpReceiveResponse\0".as_ptr()));
            let f_qhdr: FnQueryHdr = std::mem::transmute(GetProcAddress(dll, b"WinHttpQueryHeaders\0".as_ptr()));
            let f_qdata: FnQueryData = std::mem::transmute(GetProcAddress(dll, b"WinHttpQueryDataAvailable\0".as_ptr()));
            let f_read: FnReadData = std::mem::transmute(GetProcAddress(dll, b"WinHttpReadData\0".as_ptr()));
            let f_close: FnClose = std::mem::transmute(GetProcAddress(dll, b"WinHttpCloseHandle\0".as_ptr()));

            let ua = wide("GalaxyBudsLDACFlasher/1.1.0 (Windows)");
            let h_sess = f_open(ua.as_ptr(), 4 /* AUTOMATIC_PROXY */, null(), null(), 0);
            if h_sess.is_null() { return Err("WinHttpOpen failed".into()); }
            let h_conn = f_conn(h_sess, wide(host).as_ptr(), port, 0);
            if h_conn.is_null() { f_close(h_sess); return Err("WinHttpConnect failed".into()); }
            let flags = if is_https { 0x0080_0000 /* WINHTTP_FLAG_SECURE */ } else { 0 };
            let h_req = f_req(h_conn, wide("GET").as_ptr(), wide(path).as_ptr(), null(), null(), null(), flags);
            if h_req.is_null() { f_close(h_conn); f_close(h_sess); return Err("WinHttpOpenRequest failed".into()); }

            let ok = f_send(h_req, null(), 0, null(), 0, 0, 0) != 0 && f_recv(h_req, null_mut()) != 0;
            if !ok {
                f_close(h_req); f_close(h_conn); f_close(h_sess);
                return Err("Ошибка сетевого запроса (WinHTTP)".into());
            }

            let mut status: u32 = 0;
            let mut st_len: u32 = 4;
            f_qhdr(h_req, 19 | 0x2000_0000 /* STATUS_CODE | RETURN_NUMBER */, null(), &mut status as *mut u32 as *mut c_void, &mut st_len, null_mut());
            if !(200..300).contains(&status) {
                f_close(h_req); f_close(h_conn); f_close(h_sess);
                return Err(format!("HTTP {}", status));
            }

            let mut body = Vec::new();
            loop {
                let mut avail: u32 = 0;
                if f_qdata(h_req, &mut avail) == 0 || avail == 0 { break; }
                let mut chunk = vec![0u8; avail as usize];
                let mut got: u32 = 0;
                if f_read(h_req, chunk.as_mut_ptr(), avail, &mut got) == 0 || got == 0 { break; }
                body.extend_from_slice(&chunk[..got as usize]);
            }
            f_close(h_req); f_close(h_conn); f_close(h_sess);
            Ok(body)
        }
    }

    // --- Native Open File Dialog (comdlg32.dll) ---
    #[repr(C)]
    struct OpenFileNameW {
        l_struct_size: u32,
        hwnd_owner: HANDLE,
        h_instance: HANDLE,
        lpstr_filter: *const u16,
        lpstr_custom_filter: *mut u16,
        n_max_cust_filter: u32,
        n_filter_index: u32,
        lpstr_file: *mut u16,
        n_max_file: u32,
        lpstr_file_title: *mut u16,
        n_max_file_title: u32,
        lpstr_initial_dir: *const u16,
        lpstr_title: *const u16,
        flags: u32,
        n_file_offset: u16,
        n_file_extension: u16,
        lpstr_def_ext: *const u16,
        l_cust_data: usize,
        lpfn_hook: *const c_void,
        lp_template_name: *const u16,
        pv_reserved: *mut c_void,
        dw_reserved: u32,
        flags_ex: u32,
    }

    pub fn pick_bin_file(title: &str) -> Option<String> {
        unsafe {
            let dll = LoadLibraryW(wide("comdlg32.dll").as_ptr());
            if dll.is_null() { return None; }
            type FnOfn = unsafe extern "system" fn(*mut OpenFileNameW) -> i32;
            let p = GetProcAddress(dll, b"GetOpenFileNameW\0".as_ptr());
            if p.is_null() { return None; }
            let f: FnOfn = std::mem::transmute(p);

            let mut file_buf = vec![0u16; 1024];
            let filter: Vec<u16> = "Samsung FOTA (*.bin)\0*.bin\0All Files (*.*)\0*.*\0\0".encode_utf16().collect();
            let title_w = wide(title);
            let mut ofn: OpenFileNameW = std::mem::zeroed();
            ofn.l_struct_size = std::mem::size_of::<OpenFileNameW>() as u32;
            ofn.lpstr_filter = filter.as_ptr();
            ofn.n_filter_index = 1;
            ofn.lpstr_file = file_buf.as_mut_ptr();
            ofn.n_max_file = file_buf.len() as u32;
            ofn.lpstr_title = title_w.as_ptr();
            ofn.flags = 0x0000_1808; // FILEMUSTEXIST | PATHMUSTEXIST | NOCHANGEDIR
            if f(&mut ofn) != 0 {
                let s = from_wide_z(&file_buf);
                if !s.is_empty() { return Some(s); }
            }
            None
        }
    }

    pub fn open_shell_target(target: &str) {
        unsafe {
            let dll = LoadLibraryW(wide("shell32.dll").as_ptr());
            if dll.is_null() { return; }
            type FnShell = unsafe extern "system" fn(HANDLE, *const u16, *const u16, *const u16, *const u16, i32) -> HANDLE;
            let p = GetProcAddress(dll, b"ShellExecuteW\0".as_ptr());
            if p.is_null() { return; }
            let f: FnShell = std::mem::transmute(p);
            f(null_mut(), wide("open").as_ptr(), wide(target).as_ptr(), null(), null(), 5 /* SW_SHOW */);
        }
    }

    pub fn reveal_in_explorer(path: &str) {
        let arg = format!("/select,\"{}\"", path);
        unsafe {
            let dll = LoadLibraryW(wide("shell32.dll").as_ptr());
            if dll.is_null() { return; }
            type FnShell = unsafe extern "system" fn(HANDLE, *const u16, *const u16, *const u16, *const u16, i32) -> HANDLE;
            let p = GetProcAddress(dll, b"ShellExecuteW\0".as_ptr());
            if p.is_null() { return; }
            let f: FnShell = std::mem::transmute(p);
            f(null_mut(), wide("open").as_ptr(), wide("explorer.exe").as_ptr(), wide(&arg).as_ptr(), null(), 5);
        }
    }

    pub fn copy_to_clipboard(text: &str) {
        unsafe {
            let dll = LoadLibraryW(wide("user32.dll").as_ptr());
            if dll.is_null() { return; }
            type FnOpen = unsafe extern "system" fn(HANDLE) -> i32;
            type FnEmpty = unsafe extern "system" fn() -> i32;
            type FnSet = unsafe extern "system" fn(u32, HANDLE) -> HANDLE;
            type FnClose = unsafe extern "system" fn() -> i32;
            let f_open: FnOpen = std::mem::transmute(GetProcAddress(dll, b"OpenClipboard\0".as_ptr()));
            let f_empty: FnEmpty = std::mem::transmute(GetProcAddress(dll, b"EmptyClipboard\0".as_ptr()));
            let f_set: FnSet = std::mem::transmute(GetProcAddress(dll, b"SetClipboardData\0".as_ptr()));
            let f_close: FnClose = std::mem::transmute(GetProcAddress(dll, b"CloseClipboard\0".as_ptr()));
            if f_open(null_mut()) == 0 { return; }
            f_empty();
            let w = wide(text);
            let h = GlobalAlloc(0x0002 /* GMEM_MOVEABLE */, w.len() * 2);
            if !h.is_null() {
                let dst = GlobalLock(h) as *mut u16;
                if !dst.is_null() {
                    std::ptr::copy_nonoverlapping(w.as_ptr(), dst, w.len());
                    GlobalUnlock(h);
                    f_set(13 /* CF_UNICODETEXT */, h);
                }
            }
            f_close();
        }
    }

    pub fn launch_app_window(url: &str) {
        let candidates = [
            r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
            r"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
            r"C:\Program Files\Google\Chrome\Application\chrome.exe",
            r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
        ];
        for exe in candidates {
            if std::path::Path::new(exe).exists() {
                let _ = std::process::Command::new(exe)
                    .arg(format!("--app={}", url))
                    .arg("--window-size=1120,740")
                    .spawn();
                return;
            }
        }
        open_shell_target(url);
    }
}

// =========================================================================
// NON-WINDOWS HOST STUBS (for cargo test on macOS/Linux)
// =========================================================================
#[cfg(not(windows))]
mod imp {
    use super::*;
    pub fn list_paired_supported_buds() -> Vec<PairedDevice> { Vec::new() }
    pub struct RfcommSocket;
    impl RfcommSocket {
        pub fn connect(_addr: u64) -> Result<Self, String> { Err("Windows RFCOMM unavailable on host".into()) }
        pub fn send_all(&self, _data: &[u8]) -> bool { false }
        pub fn recv_chunk(&self, _buf: &mut [u8]) -> i32 { -1 }
        pub fn close_handle(&self) {}
    }
    pub fn https_get(_url: &str) -> Result<Vec<u8>, String> { Err("WinHTTP unavailable on host".into()) }
    pub fn pick_bin_file(_title: &str) -> Option<String> { None }
    pub fn open_shell_target(_target: &str) {}
    pub fn reveal_in_explorer(_path: &str) {}
    pub fn copy_to_clipboard(_text: &str) {}
    pub fn launch_app_window(_url: &str) {}
}

pub use imp::*;
