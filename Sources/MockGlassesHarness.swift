import SwiftUI
import UIKit
#if DEBUG && canImport(MWDATMockDevice)
import MWDATCore
import MWDATMockDevice
#endif

/// 模擬眼鏡（2026-11-23 CWO，董事長令「先在 app 內測功能是不是寫對的」）：
/// MWDAT 1.1.0 的 MockDeviceKit 在手機（含雲端模擬器）裡假造一副 Ray-Ban Display——
/// 會開機、會戴上、相機吐 plant.mp4、拍照回 plant.png、鏡片畫面直接畫在手機上。
/// 只有啟動參數帶 -mockGlasses 才啟用；正式使用（不帶參數）完全不碰，真眼鏡流程不受影響。
enum GlassesMock {
    /// 是否在跑模擬眼鏡（非 DEBUG 或沒帶參數＝永遠 false）
    @MainActor static var active: Bool {
        #if DEBUG && canImport(MWDATMockDevice)
        return MockGlassesHarness.shared.paired
        #else
        return false
        #endif
    }

    static var requested: Bool { ProcessInfo.processInfo.arguments.contains("-mockGlasses") }

    /// 測試記錄：NSLog 帶 MOCKTEST 前綴；模擬眼鏡模式下另寫進 Documents/mocktest.log，
    /// CI 邊跑邊讀這個檔，看到「SHOT 名稱」就當場截圖（不靠猜秒數）。
    static func log(_ msg: String) {
        NSLog("MOCKTEST %@", msg)
        guard requested else { return }
        let line = "\(Date().timeIntervalSince1970) \(msg)\n"
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let data = line.data(using: .utf8) else { return }
        let url = dir.appendingPathComponent("mocktest.log")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    /// 要 CI 截圖：寫一行 SHOT，停 4 秒讓截圖確實拍到這個畫面
    static func shot(_ name: String) async {
        log("SHOT \(name)")
        try? await Task.sleep(nanoseconds: 4_000_000_000)
    }
}

#if DEBUG && canImport(MWDATMockDevice)
@MainActor
final class MockGlassesHarness {
    static let shared = MockGlassesHarness()
    static var requested: Bool { GlassesMock.requested }

    private var glasses: (any MockGlasses)?
    var paired: Bool { glasses != nil }

    /// 照官方 BirdSpotter 順序：enable(已註冊＋已授權) → pairGlasses(.metaRayBanDisplay) →
    /// powerOn/unfold/don → **先設相機畫面再讓任何人開串流**（官方註解：沒設畫面就開串流＝當機）
    func start() {
        guard Self.requested, glasses == nil else { return }
        guard GlassesManager.configured else {
            GlassesMock.log("harness: 跳過——Wearables.configure 失敗 \(GlassesManager.configureError)")
            return
        }
        MockDeviceKit.shared.enable(
            config: MockDeviceKitConfig(initiallyRegistered: true, initialPermissionsGranted: true))
        do {
            let g = try MockDeviceKit.shared.pairGlasses(model: .metaRayBanDisplay)
            if let v = Bundle.main.url(forResource: "plant", withExtension: "mp4") {
                g.services.camera.setCameraFeed(fileURL: v)
            } else { GlassesMock.log("WARN plant.mp4 不在 bundle") }
            if let p = Bundle.main.url(forResource: "plant", withExtension: "png") {
                g.services.camera.setCapturedImage(fileURL: p)
            } else { GlassesMock.log("WARN plant.png 不在 bundle") }
            g.powerOn()
            g.unfold()
            g.don()
            glasses = g
            GlassesMock.log("harness: paired metaRayBanDisplay id=\(g.deviceIdentifier) reg=\(Wearables.shared.registrationState)")
        } catch {
            GlassesMock.log("harness: pair FAIL \(error)")
        }
        // 2026-12-16：開官方 MockDevice 測試伺服器（SDK 1.1.0+），CI 用官方 MockDevice MCP 從外面
        // 讀鏡片內容、點按鈕、塞語音辨識結果。埠號寫進 app 資料夾，MCP 自己找（官方 CameraAccess 寫法）。
        let portFile = ProcessInfo.processInfo.environment["MWDAT_TEST_SERVER_PORT_FILE"]
        Task {
            do {
                let r = try await MockDeviceKit.shared.startTestServer(portFilePath: portFile)
                GlassesMock.log("harness: 官方測試伺服器啟動 \(r)")
            } catch {
                GlassesMock.log("harness: 官方測試伺服器 FAIL \(error)")
            }
        }
        // -mcpDemo：連上就在鏡片放「確認」鈕（點了接官方 Speech 探測），給 CI 的 MCP 驅動測
        // -coachDemo：連上就開對話軍師（模擬眼鏡餵固定台詞），CI 用 MCP 讀鏡片驗提示有出來
        if ProcessInfo.processInfo.arguments.contains("-coachDemo") {
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                GlassesManager.shared.startCoach(goal: .negotiate)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-mcpDemo") {
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                do { try await GlassesManager.shared.buttonDemo() }
                catch { GlassesMock.log("DONE button FAIL \(error)") }
            }
        }
    }

    /// 鏡片畫面（MockDisplayKit 把 Display session 的內容畫在手機上）
    func makeLensView() -> UIView {
        glasses?.services.display.createPreviewView() ?? UIView()
    }
}

/// 手機畫面右下角的「模擬鏡片」小窗：眼鏡上現在顯示什麼，這裡就看到什麼
struct MockLensOverlay: View {
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text("模擬鏡片")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.yellow))
            MockLensPreview()
                .frame(width: 170, height: 170)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.yellow, lineWidth: 2))
        }
        .allowsHitTesting(false)
        .accessibilityIdentifier("mockLens")
    }
}

private struct MockLensPreview: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { MockGlassesHarness.shared.makeLensView() }
    func updateUIView(_ uiView: UIView, context: Context) {}
}
#endif
