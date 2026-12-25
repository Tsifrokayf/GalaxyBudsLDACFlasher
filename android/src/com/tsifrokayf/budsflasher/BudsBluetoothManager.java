package com.tsifrokayf.budsflasher;

import android.annotation.SuppressLint;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothSocket;
import android.content.Context;
import android.os.ParcelUuid;
import android.os.PowerManager;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.InputStream;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Native Android Bluetooth Classic RFCOMM (SPP) bridge for Samsung Galaxy Buds.
 * Strictly filters paired devices to supported unsigned BES models (R510/R420/R530/R540/R630/R640).
 */
@SuppressLint("MissingPermission")
public final class BudsBluetoothManager {

    public interface Callback {
        void onLog(String level, String msg);
        void onConnected(BudsModels.Model detectedModel);
        void onConnectFailed(String error);
        void onData(byte[] buf, int len);
        void onDisconnected(String reason);
    }

    // SppNew (2e73a4ad-...) MUST be first to match GalaxyBudsClient and macOS RFCOMM channel 27!
    private static final UUID[] SAMSUNG_SPP_UUIDS = {
        UUID.fromString("2e73a4ad-332d-41fc-90e2-16bef06523f2"), // Samsung SppNew (Buds2 Pro / Buds3 / Buds4 FOTA)
        UUID.fromString("f8620674-a1ed-41ab-a8b9-de9ad655729d"), // Samsung secondary SPP
        UUID.fromString("00001101-0000-1000-8000-00805f9b34fb"), // Generic SPP fallback
        UUID.fromString("00001102-0000-1000-8000-00805f9b34fb"), // Legacy SPP fallback
    };

    private final Context context;
    private final Callback callback;
    private final ExecutorService ioExec = Executors.newSingleThreadExecutor();
    private volatile BluetoothSocket socket;
    private volatile OutputStream outStream;
    private volatile boolean closing = false;
    private PowerManager.WakeLock wakeLock;

    public BudsBluetoothManager(Context context, Callback callback) {
        this.context = context.getApplicationContext();
        this.callback = callback;
    }

    private BluetoothAdapter adapter() {
        BluetoothManager bm = (BluetoothManager) context.getSystemService(Context.BLUETOOTH_SERVICE);
        return bm != null ? bm.getAdapter() : BluetoothAdapter.getDefaultAdapter();
    }

    public boolean isConnected() {
        BluetoothSocket s = socket;
        return s != null && s.isConnected();
    }

    public void acquireWakeLock() {
        try {
            if (wakeLock == null) {
                PowerManager pm = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
                if (pm != null) {
                    wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "BudsFlasher::FotaTransfer");
                }
            }
            if (wakeLock != null && !wakeLock.isHeld()) {
                wakeLock.acquire(15 * 60 * 1000L);
            }
        } catch (Exception ignored) {}
    }

    public void releaseWakeLock() {
        try {
            if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        } catch (Exception ignored) {}
    }

    public JSONArray listPairedSupportedBuds() {
        JSONArray arr = new JSONArray();
        try {
            BluetoothAdapter ad = adapter();
            if (ad == null || !ad.isEnabled()) return arr;
            Set<BluetoothDevice> bonded = ad.getBondedDevices();
            if (bonded == null) return arr;
            for (BluetoothDevice dev : bonded) {
                String name = dev.getName();
                if (name == null || name.isEmpty()) continue;
                BudsModels.Model model = detectModelFromUuids(dev);
                if (model == null) model = BudsModels.Model.fromBluetoothName(name);
                if (model == null || !model.supported) continue;

                JSONObject o = new JSONObject();
                o.put("name", name);
                o.put("address", dev.getAddress());
                o.put("isConnected", false);
                o.put("isPaired", true);
                o.put("detectedModel", model.code);
                o.put("modelDisplayName", model.displayName);
                o.put("isGalaxyBuds", true);
                o.put("isLdacSupported", true);
                o.put("isHardwareTested", model.hardwareTested);
                arr.put(o);
            }
        } catch (SecurityException se) {
            callback.onLog("warn", "Нет разрешения BLUETOOTH_CONNECT: выдайте доступ к Bluetooth в диалоге.");
        } catch (Exception e) {
            callback.onLog("error", "Ошибка чтения Bluetooth: " + e.getMessage());
        }
        return arr;
    }

    private BudsModels.Model detectModelFromUuids(BluetoothDevice dev) {
        try {
            ParcelUuid[] uuids = dev.getUuids();
            if (uuids == null) return null;
            for (ParcelUuid pu : uuids) {
                String s = pu.getUuid().toString().toLowerCase();
                if (s.startsWith("d908aab5-7a90-4cbe-8641-86a553db")) {
                    int id = Integer.parseInt(s.substring(s.length() - 4), 16);
                    if (id >= 325 && id <= 328) return BudsModels.Model.R510;
                    if (id >= 333 && id <= 334) return BudsModels.Model.R530;
                    if (id >= 340 && id <= 341) return BudsModels.Model.R630;
                    if (id >= 347 && id <= 348) return BudsModels.Model.R420;
                    if (id >= 355 && id <= 356) return BudsModels.Model.R540;
                    if (id >= 359 && id <= 361) return BudsModels.Model.R640;
                    if (id == 330) return BudsModels.Model.R400N;
                    if (id == 363) return BudsModels.Model.U600;
                }
            }
        } catch (Exception ignored) {}
        return null;
    }

    public void connect(String address) {
        disconnect(true);
        ioExec.execute(() -> {
            try {
                BluetoothAdapter ad = adapter();
                if (ad == null || !ad.isEnabled()) {
                    callback.onConnectFailed("Bluetooth выключен на телефоне. Включите Bluetooth и повторите.");
                    return;
                }
                ad.cancelDiscovery();
                BluetoothDevice dev = ad.getRemoteDevice(address);
                BudsModels.Model det = detectModelFromUuids(dev);
                if (det == null) det = BudsModels.Model.fromBluetoothName(dev.getName());
                if (det == null) det = BudsModels.Model.UNKNOWN;

                List<UUID> tryUuids = new ArrayList<>();
                try {
                    ParcelUuid[] advertised = dev.getUuids();
                    if (advertised != null) {
                        for (UUID pref : SAMSUNG_SPP_UUIDS) {
                            for (ParcelUuid pu : advertised) {
                                if (pref.equals(pu.getUuid()) && !tryUuids.contains(pref)) tryUuids.add(pref);
                            }
                        }
                    }
                } catch (Exception ignored) {}
                for (UUID u : SAMSUNG_SPP_UUIDS) {
                    if (!tryUuids.contains(u)) tryUuids.add(u);
                }

                BluetoothSocket connected = null;
                Exception lastErr = null;
                for (UUID u : tryUuids) {
                    for (boolean insecure : new boolean[]{ false, true }) {
                        BluetoothSocket cand = null;
                        try {
                            callback.onLog("bt", "RFCOMM попытка UUID=" + u.toString().substring(0, 8) + (insecure ? " (insecure)" : ""));
                            cand = insecure
                                ? dev.createInsecureRfcommSocketToServiceRecord(u)
                                : dev.createRfcommSocketToServiceRecord(u);
                            cand.connect();
                            connected = cand;
                            break;
                        } catch (Exception e) {
                            lastErr = e;
                            try { if (cand != null) cand.close(); } catch (Exception ignored) {}
                        }
                    }
                    if (connected != null) break;
                }

                if (connected == null) {
                    callback.onConnectFailed("Не удалось открыть RFCOMM SPP канал (" + (lastErr != null ? lastErr.getMessage() : "нет ответа") + "). Убедитесь, что кейс открыт и Galaxy Wearable не держит соединение.");
                    return;
                }

                closing = false;
                socket = connected;
                outStream = connected.getOutputStream();
                callback.onConnected(det);

                InputStream in = connected.getInputStream();
                byte[] buf = new byte[2048];
                while (!closing) {
                    int n = in.read(buf);
                    if (n < 0) break;
                    if (n > 0) callback.onData(buf, n);
                }
                if (!closing) {
                    closeSocketQuiet();
                    callback.onDisconnected("Соединение закрыто наушниками");
                }
            } catch (SecurityException se) {
                callback.onConnectFailed("Нет разрешения на Bluetooth. Выдайте разрешение в настройках приложения.");
            } catch (Exception e) {
                if (!closing) {
                    closeSocketQuiet();
                    callback.onDisconnected(e.getMessage() != null ? e.getMessage() : "Обрыв Bluetooth");
                }
            }
        });
    }

    public synchronized boolean sendData(byte[] data) {
        OutputStream os = outStream;
        if (os == null) return false;
        try {
            os.write(data);
            os.flush();
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    public void disconnect(boolean silent) {
        closing = true;
        releaseWakeLock();
        closeSocketQuiet();
        if (!silent) callback.onDisconnected("Отключено пользователем");
    }

    private void closeSocketQuiet() {
        outStream = null;
        BluetoothSocket s = socket;
        socket = null;
        if (s != null) {
            try { s.close(); } catch (Exception ignored) {}
        }
    }
}
