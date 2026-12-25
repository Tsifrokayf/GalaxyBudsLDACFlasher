import Foundation

@main
struct ProtocolTestRunner {
    static func assertTrue(_ cond: Bool, _ msg: String) {
        if !cond {
            fputs("FAIL: \(msg)\n", stderr)
            exit(1)
        }
    }

    static func main() throws {
        print("=== 1. CRC16-CCITT exact GalaxyBudsClient vector ===")
        // Official comment vector from GalaxyBudsClient/Utils/Crc16.cs:
        // Raw: {0x61, 0x02, 0x00, 0x4B, 0x5F, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x00, 0x02, 0x00, 0x13, 0x0F, 0xF3}
        let body: [UInt8] = [0x61, 0x02, 0x00, 0x4B, 0x5F, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x00, 0x02, 0x00, 0x13]
        let crc = BudsCrc16.ccitt(body)
        assertTrue(crc == 0xF30F, String(format: "Expected CRC16 0xF30F, got 0x%04X", crc))
        let swappedCheck = BudsCrc16.ccitt(body + [0xF3, 0x0F])
        assertTrue(swappedCheck == 0, "Expected CRC16 residue 0, got \(swappedCheck)")
        print("  OK: CRC16 = 0xF30F, residue = 0x0000")

        print("=== 2. SppFrame encode/decode & stream reassembly ===")
        let req = BudsMessageDecoders.makeManagerInfoRequest()
        let reqRaw = req.encode()
        assertTrue(reqRaw[0] == 0xFD && reqRaw.last == 0xDD, "Invalid SOM/EOM")
        let parser = SppStreamParser()
        // Feed garbage + split packet across 3 chunks
        let garbage = Data([0x00, 0xAA, 0x55])
        let f1 = parser.feed(garbage + reqRaw.prefix(4))
        assertTrue(f1.isEmpty, "Should wait for incomplete frame")
        let f2 = parser.feed(reqRaw.dropFirst(4))
        assertTrue(f2.count == 1 && f2[0].id == SppMsgId.managerInfo.rawValue && f2[0].payload == [1, 1, 34], "Frame decode mismatch")

        // Verify FOTA_DOWNLOAD_DATA fragment + response header flags
        let frag = SppFrame(msgId: .fotaDownloadData, type: .response, payload: [0x00, 0x00, 0x00, 0x80, 0xDE, 0xAD], isFragment: true)
        let fragBytes = frag.encode()
        let hdr = UInt16(fragBytes[1]) | (UInt16(fragBytes[2]) << 8)
        assertTrue((hdr & 0x3000) == 0x3000, String(format: "Expected frag+resp bits 0x3000, got 0x%04X", hdr))
        let f3 = parser.feed(fragBytes)
        assertTrue(f3.count == 1 && f3[0].isFragment && f3[0].payload == [0x00, 0x00, 0x00, 0x80, 0xDE, 0xAD], "Fragment roundtrip failed")
        print("  OK: SppFrame & SppStreamParser roundtrip verified")

        print("=== 3. FotaBinary verification on ALL 6 real patched LDAC images ===")
        let outDir = ProcessInfo.processInfo.environment["BUDS_REF_OUT_DIR"] ?? "../GalaxyBudsLDAC/out"
        let expected: [(String, BudsModelCode)] = [
            ("FOTA_R510XXU0AZK1_ldac.bin", .r510),
            ("FOTA_R420XXU0AZC1_ldac.bin", .r420),
            ("FOTA_R530XXU0AZK1_ldac.bin", .r530),
            ("FOTA_R540XXU0AZK2_ldac.bin", .r540),
            ("FOTA_R630XXU0AZL1_ldac.bin", .r630),
            ("FOTA_R640XXU0AZK3_ldac.bin", .r640),
        ]
        var r510Bin: FotaBinary? = nil
        for (fn, model) in expected {
            let url = URL(fileURLWithPath: "\(outDir)/\(fn)")
            let data = try Data(contentsOf: url)
            let fb = try FotaBinary(data: data, fileName: fn)
            assertTrue(fb.detectedModel == model, "\(fn): expected \(model), got \(fb.detectedModel)")
            assertTrue(fb.isLdacPatched, "\(fn): isLdacPatched should be true")
            assertTrue(fb.detectedCodecs == ["LDAC", "aptX HD", "aptX"], "\(fn): expected 3 codecs, got \(fb.detectedCodecs)")
            assertTrue(fb.bootMagic == 0xFFFFFFFF && fb.bootFlag == 0, "\(fn): expected unsigned BES")
            assertTrue(fb.segments.count == 1 && fb.segments[0].isIntact, "\(fn): segment CRC failed")
            assertTrue(fb.serializeTable().count == 14, "\(fn): serializeTable should be 14 bytes")
            if model == .r510 { r510Bin = fb }
            print("  OK: \(fn) -> model=\(fb.detectedModel.rawValue) codecs=\(fb.detectedCodecs.joined(separator: "+")) ver=\(fb.fwVersion) crc=0x\(String(format: "%08x", fb.trailerCrc32))")
        }

        print("=== 4. Simulated end-to-end FotaEngine state machine test ===")
        // Build a small synthetic valid 1-segment FOTA binary (2000 bytes payload)
        let payload = Data((0..<2000).map { UInt8($0 & 0xFF) })
        let segCrc = BudsCrc32.compute(payload)
        var syn = Data()
        func appendU32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { syn.append(contentsOf: $0) } }
        let total = UInt32(12 + 16 + payload.count + 4)
        appendU32(0xCAFECAFE); appendU32(total); appendU32(1)
        appendU32(0); appendU32(segCrc); appendU32(28); appendU32(UInt32(payload.count))
        syn.append(payload)
        appendU32(segCrc)
        let synBin = try FotaBinary(data: syn, fileName: "FOTA_R510XXU0TEST_ldac.bin")

        let engine = FotaEngine()
        var sentFrames = [SppFrame]()
        var finishedCalled = false
        let doneSem = DispatchSemaphore(value: 0)

        engine.sendFrame = { frame in
            sentFrames.append(frame)
            return true
        }
        engine.onFinished = { _ in
            finishedCalled = true
            doneSem.signal()
        }
        engine.onError = { err in
            fputs("FAIL: Unexpected FotaEngine error: \(err)\n", stderr)
            exit(1)
        }

        engine.start(binary: synBin)
        Thread.sleep(forTimeInterval: 0.05)
        assertTrue(sentFrames.count == 1 && sentFrames[0].id == SppMsgId.fotaOpen.rawValue, "Expected FOTA_OPEN")
        assertTrue(sentFrames[0].payload == synBin.serializeTable(), "FOTA_OPEN table mismatch")

        // Device replies: FOTA_OPEN ok (0)
        engine.handleIncomingFrame(SppFrame(msgId: .fotaOpen, type: .response, payload: [0]))
        // Device sends FOTA_CONTROL SendMtu = 700 (must cap to 650!)
        engine.handleIncomingFrame(SppFrame(msgId: .fotaControl, type: .request, payload: [0, 0xBC, 0x02]))
        Thread.sleep(forTimeInterval: 0.05)
        let mtuResp = sentFrames.last!
        assertTrue(mtuResp.id == SppMsgId.fotaControl.rawValue && mtuResp.payload == [0, 0x8A, 0x02], "MTU cap 650 mismatch: \(mtuResp.payload)")

        // Device sends FOTA_CONTROL ReadyToDownload seg 0
        engine.handleIncomingFrame(SppFrame(msgId: .fotaControl, type: .request, payload: [1, 0, 0]))
        Thread.sleep(forTimeInterval: 0.05)
        assertTrue(sentFrames.last!.payload == [1, 0, 0], "ReadyToDownload echo mismatch")

        // Device requests 4 packets starting at offset 0 (4 * 650 = 2600 >= 2000 -> last packet at offset 1950 len 50 with bit31=0!)
        let countBefore = sentFrames.count
        engine.handleIncomingFrame(SppFrame(msgId: .fotaDownloadData, type: .request, payload: [0, 0, 0, 0, 4]))
        Thread.sleep(forTimeInterval: 0.05)
        let dataPkts = Array(sentFrames[countBefore...])
        assertTrue(dataPkts.count == 4, "Expected 4 data packets, got \(dataPkts.count)")
        // First packet: offset=0, bit31=1 (not last), len=4+650
        assertTrue(dataPkts[0].isFragment && dataPkts[0].payload.count == 654 && (dataPkts[0].payload[3] & 0x80) != 0, "Pkt 0 header wrong")
        // Fourth packet: offset=1950 (0x079E), bit31=0 (LAST!), len=4+50=54
        assertTrue(dataPkts[3].isFragment && dataPkts[3].payload.count == 54 && (dataPkts[3].payload[3] & 0x80) == 0, "Last pkt header wrong")

        // Device sends FOTA_UPDATE Percent=100 then StateChange=0
        engine.handleIncomingFrame(SppFrame(msgId: .fotaUpdate, type: .request, payload: [0, 100, 0]))
        engine.handleIncomingFrame(SppFrame(msgId: .fotaUpdate, type: .request, payload: [1, 0, 0]))
        let waitRes = doneSem.wait(timeout: .now() + 2.0)
        assertTrue(waitRes == .success && finishedCalled, "FotaEngine did not finish cleanly")
        assertTrue(sentFrames.last!.id == SppMsgId.fotaUpdate.rawValue && sentFrames.last!.payload == [1], "Missing final FOTA_UPDATE ACK [1]")
        print("  OK: Full FOTA state machine (MTU cap 650, frag bit31, final ACK) verified")

        print("=== 5. Live macOS IOBluetooth enumeration smoke test ===")
        let bt = BluetoothBridge()
        let devs = bt.listPairedDevices()
        print("  Supported paired Galaxy Buds: \(devs.count)")
        for b in devs {
            print("    -> \(b.name) [\(b.detectedModel) / \(b.modelDisplayName)] addr=\(b.address) ldac=\(b.isLdacSupported)")
            assertTrue(b.isGalaxyBuds && b.isLdacSupported, "Unsupported Bluetooth device leaked into picker: \(b.name)")
        }
        assertTrue(BudsModelCode.fromBluetoothName("OnePlus Buds 4") == nil, "OnePlus Buds 4 must be rejected")
        assertTrue(BudsModelCode.fromBluetoothName("HUAWEI FreeBuds3") == nil, "FreeBuds3 must be rejected")
        assertTrue(BudsModelCode.fromBluetoothName("Buds2 Pro пользователя Tsifrokayf") == .r510, "Buds2 Pro must match R510")
        assertTrue(r510Bin != nil, "R510 bin missing")
        print("\nALL PROTOCOL & BINARY TESTS PASSED!")
    }
}
