import SwiftUI

@main
struct RaybanCOOApp: App {
    init() {
        #if canImport(MWDATCore)
        GlassesManager.configure()   // 第二批：眼鏡 SDK 初始化
        #endif
        #if DEBUG && canImport(MWDATMockDevice)
        // 2026-11-23：-mockGlasses 啟動參數＝接上模擬眼鏡（必在 Wearables.configure 之後）
        MainActor.assumeIsolated { MockGlassesHarness.shared.start() }
        #endif
    }
    var body: some Scene {
        WindowGroup {
            ContentView()
                #if canImport(MWDATCore)
                .onOpenURL { url in       // Meta AI app 註冊/授權回呼（全域狀態，DATLab 直接讀 Wearables.shared）
                    Task { await GlassesManager.shared.handleUrl(url) }
                }
                // 2026-09-22 重做：**刻意拿掉 AudioHub.startAlwaysOn 與指令橋**。
                // omi 產品原碼證實：背景常駐 HFP 麥會害 DAT 相機 session 開不起來（Device unavailable）。
                // 2026-11-23 CWO：指令橋接回——沒有它，眼鏡網頁的「講話／看著問」從 9/22 起手機端根本沒人接。
                // 常駐麥維持不開；voiceask 改按需收音（AudioHub.listenOnDemand，官方 HFP 順序、收完即放）。
                .task {
                    guard AppConfig.hasRelayKey else {
                        GlassesMock.log("bridge: 沒有 relay 金鑰，指令橋不啟動")
                        return
                    }
                    GlassesMock.log("bridge: 指令橋啟動")
                    RemoteLog.send("bridge: 指令橋啟動（眼鏡網頁下單→本 app 執行）")
                    let bridge = RemoteDebugBridge(authKey: AppConfig.authKey,
                                                   executor: GlassesManager.shared)
                    await bridge.start()
                }
                .task {
                    // 手機心跳：每 20 秒報到一次 → 鏡片頂端顯示「手機✓」，沒開 app 一眼就知道
                    guard !AppConfig.hudToken.isEmpty,
                          let u = URL(string: AppConfig.hudBase + "/api/phonebeat?k=" + AppConfig.hudToken) else { return }
                    var req = URLRequest(url: u)
                    req.httpMethod = "POST"
                    req.setValue("Mozilla/5.0 (iPhone) RaybanCOO", forHTTPHeaderField: "User-Agent")
                    while !Task.isCancelled {
                        _ = try? await URLSession.shared.data(for: req)
                        try? await Task.sleep(nanoseconds: 20_000_000_000)
                    }
                }
                #endif
        }
    }
}
