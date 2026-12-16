// 眼鏡（Meta DAT SDK）整合——第二批「進眼鏡」時啟用。
// 用 #if canImport 包住：第一批純手機 UI（project.yml 不含 MWDAT）時整檔不編譯，
// 確保雲端模擬器一定編得出畫面截圖；第二批把 MWDAT 加回 project.yml 即自動啟用。
#if canImport(MWDATCore)
import CoreMedia
import Foundation
import Network
import MWDATCore
import MWDATCamera
import MWDATDisplay
#if canImport(MWDATSpeech)
import MWDATSpeech
#endif

/// 封裝 Meta Wearables DAT SDK：連眼鏡、顯示文字、拍照。
/// 並實作 CommandExecutor，讓遠端除錯橋能把 COO 的指令落到眼鏡硬體上。
///
/// 時序鐵則（2026-09-03 noEligibleDevice 實機教訓，官方 display-access SKILL 明文）：
///  1. AutoDeviceSelector 要長駐，等 activeDeviceStream 給出裝置才可 createSession
///  2. session.start() 後要等 state == .started 才能 addDisplay/addCamera
@MainActor
final class GlassesManager: ObservableObject, CommandExecutor {
    static let shared = GlassesManager()

    @Published var registered = false
    @Published var hasDevice = false     // 眼鏡此刻在線（裝置偵測流）
    @Published var connected = false
    @Published var lastError = ""

    private var selector: AutoDeviceSelector?
    private var session: DeviceSession?
    private var display: Display?
    private var camera: Camera?
    private var tokens: [Any] = []       // listen 回傳的訂閱 token，要抓著不放
    private var photoToken: Any?         // 拍照回調訂閱——區域變數會被提早釋放害回調永遠不來
    private var displayToken: Any?       // 顯示狀態訂閱（同上，必須存屬性）
    private var displayState: DisplayState?   // 官方要求：send 前必等 .started
    private var streamState: StreamState = .stopped   // 拍照前置條件：必須 .streaming（官方 sample 鐵則）
    private var watching = false
    private var jarvisRunning = false
    private var coachRunning = false
    @Published var coachStatus = ""   // 手機畫面顯示軍師狀態

    // 即時觀看（董事長 2026-09-21 圈選②）：眼鏡直播幀 → FrameStreamer → claco-hud /api/frame
    private var watchStreamer: FrameStreamer?
    private var frameToken: Any?         // videoFramePublisher 訂閱（同 photoToken，必須存屬性）
    /// 在 stream.start() 之前就要掛好的幀處理器（vision 實機教訓：start 後才掛會漏掉
    /// 第一個關鍵幀，解碼器整條流 -17694 直到下一個關鍵幀）。watch 期間全程保持設定，
    /// 這樣 stall 重連時 connect() 會自動重掛。
    private var pendingFrameHandler: (@Sendable (CMSampleBuffer) -> Void)?
    private var watchRunning = false

    /// 開機就盯註冊狀態流＋裝置偵測流，反映到 UI。（冪等，可重複呼叫）
    func watchState() {
        guard !watching else { return }
        watching = true
        if selector == nil { selector = AutoDeviceSelector(wearables: Wearables.shared) }
        // 先讀「當下值」再聽流（官方樣本寫法）——流不重播現值，只聽流會漏掉已綁定狀態
        let now = Wearables.shared.registrationState
        registered = now == .registered
        RemoteLog.send("watchState: registrationState=\(now)")
        Task { [weak self] in
            for await state in Wearables.shared.registrationStateStream() {
                self?.registered = state == .registered
                RemoteLog.send("registrationStateStream → \(state)")
            }
        }
        Task { [weak self] in
            guard let sel = self?.selector else { return }
            for await dev in sel.activeDeviceStream() {
                self?.hasDevice = dev != nil
                RemoteLog.send("activeDeviceStream → \(dev == nil ? "nil" : "device-online")")
            }
        }
    }

    /// 眼鏡此刻能不能用（2026-11-23 CWO 修）：舊碼各功能只看 `connected`，但 9/22 改版後 UI 已沒人
    /// 呼叫 connect()，`connected` 永遠 false＝看著問/掃菜單永遠走手機相機、答案永遠不上鏡。
    /// 改成「有眼鏡鏈路在線就算可用」，capturePhoto/showText 自己會 ensureConnected。
    var glassesAvailable: Bool {
        guard Self.configured else { return false }
        if connected { return true }
        return Wearables.shared.devices
            .compactMap { Wearables.shared.deviceForIdentifier($0) }
            .contains { $0.linkState == .connected }
    }

    /// SDK 有沒有初始化成功（11/23 CWO：失敗時碰 Wearables.shared 會直接閃退——雲端模擬器實測眼鏡分頁開了就崩）
    nonisolated(unsafe) static var configured = false
    nonisolated(unsafe) static var configureError = ""

    static func configure() {
        do { try Wearables.configure(); configured = true; RemoteLog.send("Wearables.configure OK") }
        catch {
            configureError = "\(error)"
            NSLog("Wearables.configure 失敗: \(error)")
            RemoteLog.send("Wearables.configure FAIL: \(error)")
        }
    }

    func handleUrl(_ url: URL) async {
        let brief = "\(url.scheme ?? "")://\(url.host ?? "")\(url.path)"
        do {
            let handled = try await Wearables.shared.handleUrl(url)
            RemoteLog.send("handleUrl \(brief) → handled=\(handled) state=\(Wearables.shared.registrationState)")
        } catch {
            lastError = "\(error)"
            RemoteLog.send("handleUrl \(brief) → THROW: \(error)")
        }
    }

    func register() async throws {
        watchState()
        if Wearables.shared.registrationState == .registered {
            RemoteLog.send("register(): already registered, skip")
            registered = true
            return   // 已綁定重按①＝直接成功，別再叫 SDK（會丟 RegistrationError）
        }
        RemoteLog.send("register(): startRegistration… state=\(Wearables.shared.registrationState)")
        do { try await Wearables.shared.startRegistration() }
        catch {
            RemoteLog.send("startRegistration THROW: \(error)")
            throw error
        }
    }

    private var releaseGen = 0   // 自動斷線世代碼：新動作進來就取消舊的斷線排程

    /// 已連就直接用，沒連就連——③④「用時才連」的入口
    func ensureConnected() async throws {
        releaseGen += 1   // 新動作開始＝取消排程中的自動斷線，別在動作中途被斷
        if connected, let s = session, s.state == .started { return }
        // 自動重試（董事長「你自己遠端搞」＝不能靠他重握手）：session 起不來多半是
        // 眼鏡端上一條連線還沒釋放，斷乾淨＋等一下再連就會成。最多 3 輪。
        var lastErr: Error?
        for attempt in 1...3 {
            do {
                try await connect()
                if attempt > 1 { RemoteLog.send("connect 第 \(attempt) 次重試成功") }
                return
            } catch {
                lastErr = error
                RemoteLog.send("connect 第 \(attempt)/3 次失敗: \(error)")
                disconnect()   // 清乾淨本地 session，讓眼鏡端也釋放
                if attempt < 3 { try? await Task.sleep(nanoseconds: 3_000_000_000) }
            }
        }
        throw lastErr ?? GlassesError.notConnected
    }

    /// 動作完成後 N 秒自動斷線，把眼鏡畫面還給原生系統（SDK session 期間眼鏡 HUD 會被熄掉，
    /// 董事長 9/5 直令處理——唯一繞法＝不長掛連線）。賈維斯模式運作中不斷。
    func scheduleAutoDisconnect(after seconds: UInt64 = 8) {
        releaseGen += 1
        let gen = releaseGen
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard let self, self.releaseGen == gen, !self.jarvisRunning, !self.watchRunning, !self.coachRunning else { return }
            self.disconnect()
            RemoteLog.send("session released (auto) — 眼鏡畫面已還原")
        }
    }

    private var lnBrowser: NWBrowser?

    /// 主動戳一下 Bonjour 掃描，逼 iOS 跳「區域網路」詢問（影像走 Wi-Fi 直連，
    /// 這權限沒開＝串流永遠 waitingForDevice；詢問一生只跳一次，被略過就得靠這招補問）
    private func triggerLocalNetworkPrompt() {
        guard lnBrowser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_bonjour._tcp", domain: nil), using: .init())
        b.stateUpdateHandler = { st in RemoteLog.send("localNetwork browse state: \(st)") }
        b.start(queue: .main)
        lnBrowser = b
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            self?.lnBrowser?.cancel()
            self?.lnBrowser = nil
        }
    }

    /// 連線＝整段照抄 vision GlassesCamera 實機驗證版（董事長 9/22「整個照別人的方法全部重寫」）。
    /// 舊做法卡點＝靠長駐 selector 的 hasDevice 流 + 輪詢 s.state；vision 的鐵則是「新鮮 selector 暖到
    /// activeDevice → createSession 重試 → 訂閱先於 start 用 Inbox 收第一個 .started/.stopped（含
    /// already-started race）」，這才是 40-50 次卡 stopped 的真正修法。
    func connect() async throws {
        lastError = ""
        watchState()
        if session != nil { disconnect() }   // 舊 session 沒清就 createSession 會 sessionAlreadyExists
        triggerLocalNetworkPrompt()
        guard registered else { throw GlassesError.notRegistered }

        // 0) 【董 9/22 補回：485eafc 誤刪的 ensureAccess 閘】逐段抄 vision GlassesCamera.ensureAccess 實機版。
        //    485eafc「全部重寫」時把這段當成 2bd1790 的 patch 一起砍了，是錯的——vision 的 ensureAccess 是
        //    createSession「之前」的必經閘，砍掉才是董實機 log「Session ended by device / Device unavailable」
        //    的真因（session 在 device 只是 online、link 還沒 .connected 時開，眼鏡端立刻回絕）。
        //    ① 等眼鏡藍牙鏈路真的 .connected（裝置「已知」≠ link 在線；摺著/待機時不是 .connected）。
        let linkDeadline = Date().addingTimeInterval(30)
        var lastReport = ""
        var linkUp = false
        while Date() < linkDeadline {
            let devices = Wearables.shared.devices.compactMap { Wearables.shared.deviceForIdentifier($0) }
            let report = devices.map { "link=\($0.linkState)" }.joined(separator: ";")
            if report != lastReport { RemoteLog.send("devices: \(report.isEmpty ? "none" : report)"); lastReport = report }
            if devices.contains(where: { $0.linkState == .connected }) { linkUp = true; break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard linkUp else { throw GlassesError.noDeviceOnline }
        // ② 相機權限在「開 session 之前」就要授權（vision ensureAccess 順序）——綁定≠授權，沒授權眼鏡端
        //    會直接回絕 session。.denied 不是終態（使用者仍可在提示按同意），所以照 vision 一律 request。
        let perm0 = try await Wearables.shared.checkPermissionStatus(.camera)
        RemoteLog.send("camera permission (連線前) = \(perm0)")
        if perm0 != .granted {
            RemoteLog.send("requestPermission(.camera) → 跳 Meta AI…")
            let res0 = try await Wearables.shared.requestPermission(.camera)
            RemoteLog.send("camera permission after request = \(res0)")
            guard res0 == .granted else { throw GlassesError.cameraPermissionDenied }
        }

        // 1) 用「新鮮的」AutoDeviceSelector，暖它到自己觀察出 activeDevice（≤15s）。vision 原註解：
        //    剛建的 selector 有一拍還沒 activeDevice，這拍 createSession 會丟 noEligibleDevice；要暖
        //    「同一個」實例再交出去。硬體上眼鏡也可能在 app 詢問後一拍才連上——比只查 hasDevice 流可靠。
        let sel = AutoDeviceSelector(wearables: Wearables.shared)
        try await Self.bounded(15, "device selection") {
            while sel.activeDevice == nil && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        guard sel.activeDevice != nil else { throw GlassesError.noDeviceOnline }
        selector = sel

        // 2) createSession——stop() 回傳早於 DAT 真正釋放裝置，那空窗會誤報「session already exists」，
        //    重試 6 次（每次隔 1s）而非直接失敗（vision 實機 stall 重啟教訓）。
        var made: DeviceSession?
        for attempt in 1...6 {
            do { made = try Wearables.shared.createSession(deviceSelector: sel); break }
            catch {
                RemoteLog.send("createSession 第 \(attempt)/6 失敗: \(error)")
                if attempt == 6 { throw error }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        guard let s = made else { throw GlassesError.noDeviceOnline }
        session = s

        // 3) 訂閱「先於」start()，用 Inbox 收第一個 .started/.stopped；補 already-started race。vision
        //    原註解：舊碼在 start() 後才 iterate stateStream，會漏掉那次轉換而永久卡住。.stopped 立即當
        //    失敗回報（不再空等 30 秒才逾時）——這正是董卡 stopped 的病灶。
        let live = Inbox<Result<Void, GlassesError>>()
        tokens.append(s.errorPublisher.listen { [weak self] err in
            Task { @MainActor in self?.lastError = "\(err)" }
            RemoteLog.send("session ERROR: \(err)")
        })
        tokens.append(s.statePublisher.listen { [weak self] st in
            RemoteLog.send("session state → \(st)")
            Task { @MainActor in if st == .stopped { self?.connected = false } }
            switch st {
            case .started: live.deliver(.success(()))
            case .stopped: live.deliver(.failure(.sessionTimeout("stopped")))
            default: break
            }
        })
        do {
            try s.start()
            if s.state == .started { live.deliver(.success(())) }   // already-started race
            try await Self.bounded(30, "session start") { await live.wait() }.get()
            // 相機權限已在連線前（步驟②）授權完畢，這裡不再檢查（vision ensureAccess 順序）。
        } catch {
            disconnect()   // 清殭屍 session，讓下次連線是全新的
            throw error
        }

        // 4) 相機＋串流：訂閱先於 start（官方 sample）、幀處理器 start() 前掛（vision 鐵則，不漏首關鍵幀）。
        //    不在連線時 addDisplay——接管鏡片會蓋掉眼鏡原生畫面（董 9/5：畫面獨立），顯示改 showText 用時才掛。
        let cfg = StreamConfiguration(videoCodec: .hvc1, resolution: .medium, frameRate: 15)
        if let c = try s.addCamera(config: cfg) {
            tokens.append(c.stream.statePublisher.listen { [weak self] st in
                Task { @MainActor in self?.streamState = st }
                RemoteLog.send("streamState → \(st)")
            })
            tokens.append(c.stream.errorPublisher.listen { [weak self] err in
                Task { @MainActor in self?.lastError = "\(err)" }
                RemoteLog.send("streamError → \(err)")
            })
            if let handler = pendingFrameHandler {
                frameToken = c.stream.videoFramePublisher.listen { frame in handler(frame.sampleBuffer) }
            }
            c.stream.start()
            camera = c
        }
        connected = true
        RemoteLog.send("connect OK: \(statusText())")
    }

    /// 有界等待（整抄 vision GlassesCamera.bounded）：眼鏡可能永遠不回（闔上/超距/過熱/沒電），
    /// 每個等待都設上限，逾時丟 sessionTimeout 而不是把整條命令鏈卡死。
    private static func bounded<T: Sendable>(
        _ seconds: Double, _ label: String,
        _ work: @escaping @Sendable () async -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw GlassesError.sessionTimeout(label)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw GlassesError.sessionTimeout(label) }
            return first
        }
    }

    func disconnect() {
        camera?.stop()
        display?.stop()
        session?.stop()
        camera = nil; display = nil; session = nil
        displayToken = nil; displayState = nil
        frameToken = nil
        tokens.removeAll()
        streamState = .stopped
        connected = false
    }

    // MARK: - 即時觀看（watch 模式）

    /// 開始把眼鏡看到的畫面以 ~1fps 送 claco-hud，COO 端輪詢 /api/frame 當眼睛。
    /// 每次都拆掉舊連線重來（vision 實機：接到半路流的解碼器 5 次卡 2 次，新流 3 秒起）。
    func startWatch(seconds: Double = 600) async throws {
        stopWatch(disconnectToo: false)
        disconnect()
        let streamer = FrameStreamer(config: .init(maxSeconds: seconds)) { [weak self] in
            Task { @MainActor in self?.stopWatch() }
        }
        streamer.onStall = { [weak self] in
            Task { @MainActor in
                guard let self, self.watchRunning else { return }
                RemoteLog.send("WATCH: stall — 重開一條新流")
                self.disconnect()   // pendingFrameHandler 還在，connect() 會重掛
                try? await self.ensureConnected()
            }
        }
        watchStreamer = streamer
        pendingFrameHandler = { buffer in streamer.handle(buffer) }
        watchRunning = true
        do { try await ensureConnected() }
        catch {
            stopWatch()
            throw error
        }
        RemoteLog.send("WATCH: running（上限 \(Int(seconds))s）")
    }

    func stopWatch(disconnectToo: Bool = true) {
        watchRunning = false
        pendingFrameHandler = nil
        watchStreamer?.stop()
        watchStreamer = nil
        frameToken = nil
        if disconnectToo, connected {
            disconnect()
            RemoteLog.send("WATCH: session released — 眼鏡畫面已還原")
        }
    }

    private var displayGen = 0   // 自動釋放用世代碼：新內容進來就取消舊的還原排程

    // MARK: - 鏡片按鈕＋官方 Speech 探測（2026-12-16 CWO，董事長令「都做完」）

    /// 掛好 Display 並等到 .started（showText 同一套官方順序），回傳可 send 的 display
    private func readyDisplay() async throws -> Display {
        guard let s = session, s.state == .started else { throw GlassesError.notConnected }
        if display == nil {
            let d = try s.addDisplay()
            displayState = nil
            displayToken = d.statePublisher.listen { [weak self] st in
                Task { @MainActor in
                    self?.displayState = st
                    RemoteLog.send("displayState → \(st)")
                }
            }
            d.start()
            display = d
        }
        guard let display else { throw GlassesError.notConnected }
        var dw = 0
        while displayState != .started && dw < 32 {
            try await Task.sleep(nanoseconds: 250_000_000)
            dw += 1
        }
        guard displayState == .started else {
            throw GlassesError.streamNotReady("display \(String(describing: displayState))")
        }
        return display
    }

    /// 鏡片放一顆「確認」鈕：點下去鏡片改成「按鈕已按 ✅」，接著自動開官方 Speech 探測。
    /// CI 用官方 MockDevice MCP 讀鏡片內容＋點按鈕驗證；真眼鏡上董用神經手環點也是同一條路。
    func buttonDemo(thenSpeech: Bool = true) async throws {
        try await ensureConnected()
        scheduleAutoDisconnect(after: 120)
        let d = try await readyDisplay()
        displayGen += 1
        try await d.send(
            FlexBox(direction: .column, spacing: 12) {
                Text("CWO 眼鏡測試", style: .heading)
                Text("點下面的按鈕", style: .body, color: .secondary)
                Button(label: "確認", style: .primary, iconName: .checkmark, onClick: { [weak self] in
                    Task { @MainActor in await self?.demoClicked(thenSpeech: thenSpeech) }
                })
            }
            .padding(24)
            .background(.card)
        )
        GlassesMock.log("BUTTON shown")
        RemoteLog.send("buttonDemo: 鏡片按鈕已顯示")
    }

    private func demoClicked(thenSpeech: Bool) async {
        GlassesMock.log("DONE button clicked")
        RemoteLog.send("buttonDemo: ✅ 鏡片按鈕被點")
        if let d = display {
            try? await d.send(
                FlexBox(direction: .column, spacing: 12) {
                    Text("按鈕已按 ✅", style: .heading)
                }
                .padding(24)
                .background(.card)
            )
        }
        guard thenSpeech else { return }
        #if canImport(MWDATSpeech)
        // 讓「按鈕已按」在鏡片上停 2 秒（人看得到、CI 也讀得到），再換語音畫面
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let r = await speechProbe(seconds: 60)
        RemoteLog.send("speechProbe: \(r)")
        #endif
    }

    #if canImport(MWDATSpeech)
    private var speech: Speech?

    /// 官方眼鏡端語音辨識（實驗功能）探測：開 Speech → 鏡片顯示聽到的字 → 回報語言(locale)與結果。
    /// 目的＝驗中文能不能直接走眼鏡麥克風，取代現在「HFP→手機 iOS 辨識」繞路。
    func speechProbe(seconds: Double = 15) async -> String {
        var localeSeen = "?"
        var finalText = ""
        var partials = 0
        var errs: [String] = []
        do {
            // 權限要在開 session 前拿（跟相機同一條鐵則：request 會跳去 Meta AI，session 中途跳走會被踢）
            let perm = try await Wearables.shared.checkPermissionStatus(.microphone)
            RemoteLog.send("speechProbe: 眼鏡麥克風權限=\(perm)")
            if perm != .granted {
                let res = try await Wearables.shared.requestPermission(.microphone)
                RemoteLog.send("speechProbe: requestPermission(.microphone) → \(res)")
                guard res == .granted else {
                    GlassesMock.log("DONE speech 麥克風權限沒給")
                    return "mic permission \(res)"
                }
            }
            try await ensureConnected()
            scheduleAutoDisconnect(after: UInt64(seconds) + 20)
            guard let s = session, s.state == .started else { throw GlassesError.notConnected }
            guard let sp = try s.addSpeech() else {
                GlassesMock.log("DONE speech addSpeech=nil")
                return "addSpeech nil（這副眼鏡/韌體不支援）"
            }
            speech = sp
            let box = SpeechBox()
            tokens.append(sp.localePublisher.listen { loc in
                box.set(locale: "\(loc)")
                RemoteLog.send("speechProbe: locale=\(loc)")
                GlassesMock.log("SPEECH locale \(loc)")
            })
            tokens.append(sp.statePublisher.listen { st in
                RemoteLog.send("speechProbe: state → \(st)")
                GlassesMock.log("SPEECH state \(st)")
            })
            tokens.append(sp.errorPublisher.listen { err in
                box.add(error: "\(err)")
                RemoteLog.send("speechProbe: error \(err)")
                GlassesMock.log("SPEECH error \(err)")
            })
            tokens.append(sp.transcriptionPublisher.listen { [weak self] r in
                box.add(text: r.text, final: r.isFinal)
                GlassesMock.log("SPEECH \(r.isFinal ? "final" : "partial") 「\(r.text)」 conf=\(r.confidence)")
                if r.isFinal { RemoteLog.send("speechProbe: final「\(r.text)」conf=\(r.confidence)") }
                Task { @MainActor in
                    guard let d = self?.display else { return }
                    try? await d.send(
                        FlexBox(direction: .column, spacing: 10) {
                            Text(r.isFinal ? "你說（官方語音）" : "聽到…", style: .heading)
                            Text(r.text, style: .body, color: .secondary)
                        }
                        .padding(24)
                        .background(.card)
                    )
                }
            })
            let d = try await readyDisplay()
            try? await d.send(
                FlexBox(direction: .column, spacing: 10) {
                    Text("🎤 請說中文", style: .heading)
                    Text("官方眼鏡語音測試", style: .body, color: .secondary)
                }
                .padding(24)
                .background(.card)
            )
            sp.start()
            GlassesMock.log("SPEECH started")
            var waited = 0.0
            while waited < seconds && !box.hasFinal {
                try await Task.sleep(nanoseconds: 250_000_000)
                waited += 0.25
            }
            sp.stop()
            localeSeen = box.locale; finalText = box.finalText; partials = box.partials; errs = box.errors
        } catch {
            errs.append("\(error)")
        }
        speech = nil
        let summary = "locale=\(localeSeen) final=「\(finalText)」 partials=\(partials) errors=\(errs)"
        GlassesMock.log("DONE speech \(summary)")
        return summary
    }
    #endif

    func showText(title: String, body: String) async throws {
        try await ensureConnected()
        defer { scheduleAutoDisconnect(after: 13) }   // 比顯示釋放（10秒）晚一點再斷線
        guard let s = session, s.state == .started else { throw GlassesError.notConnected }
        if display == nil {
            let d = try s.addDisplay()
            displayState = nil
            displayToken = d.statePublisher.listen { [weak self] st in
                Task { @MainActor in
                    self?.displayState = st
                    RemoteLog.send("displayState → \(st)")
                }
            }
            d.start()
            display = d
        }
        guard let display else { throw GlassesError.notConnected }
        // 官方鐵則：display.start() 後必等 DisplayState.started 才能 send（最多 8 秒）
        var dw = 0
        while displayState != .started && dw < 32 {
            try await Task.sleep(nanoseconds: 250_000_000)
            dw += 1
        }
        guard displayState == .started else {
            throw GlassesError.streamNotReady("display \(String(describing: displayState))")
        }
        // 11/23 模擬眼鏡實測：鏡片 Text 不吃「\n」，多行會擠成一團（掃菜單五道菜連成一段）→ 一行一個 Text
        let lines = body.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        try await display.send(
            FlexBox(direction: .column, spacing: 10) {
                Text(title, style: .heading)
                for line in lines {
                    Text(line, style: .body, color: .secondary)
                }
            }
            .padding(24)
            .background(.card)
        )
        RemoteLog.send("showText OK: \(title)")
        displayGen += 1
        let gen = displayGen
        Task { [weak self] in   // 10 秒後自動釋放顯示，把鏡片還給眼鏡原生畫面
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, self.displayGen == gen else { return }
            self.display?.stop()
            self.display = nil
            self.displayToken = nil
            self.displayState = nil
            RemoteLog.send("display released (auto)")
        }
    }

    func capturePhoto() async throws -> Data {
        try await ensureConnected()
        defer { scheduleAutoDisconnect(after: 8) }
        guard let camera else { throw GlassesError.notConnected }
        // 等串流真正進 .streaming（最多 10 秒）——沒到就拍，SDK 直接回 false 沒回調
        var waited = 0
        while streamState != .streaming && waited < 40 {
            try await Task.sleep(nanoseconds: 250_000_000)
            waited += 1
        }
        guard streamState == .streaming else {
            RemoteLog.send("capturePhoto: stream not streaming (\(streamState))")
            throw GlassesError.streamNotReady("\(streamState)")
        }
        RemoteLog.send("capturePhoto: request…")
        let once = ResumeOnce()
        defer { photoToken = nil }
        let data: Data = try await withCheckedThrowingContinuation { cont in
            photoToken = camera.stream.photoDataPublisher.listen { photo in
                if once.claim() { cont.resume(returning: photo.data) }
            }
            let accepted = camera.stream.capturePhoto(format: .jpeg)
            RemoteLog.send("capturePhoto: accepted=\(accepted)")
            if !accepted {
                if once.claim() { cont.resume(throwing: GlassesError.photoRejected) }
                return
            }
            Task {   // 12 秒逾時保護：沒回調就丟錯，別讓 busy 卡死整排按鈕
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                if once.claim() { cont.resume(throwing: GlassesError.photoTimeout) }
            }
        }
        RemoteLog.send("capturePhoto: got \(data.count)B")
        return data
    }

    func statusText() -> String {
        let s = session != nil ? "up" : "no-session"
        return "reg=\(Wearables.shared.registrationState) device=\(hasDevice) session=\(s) "
             + "display=\(display != nil) camera=\(camera != nil) lastError=\(lastError.isEmpty ? "-" : lastError)"
    }

    /// 聽一句話（最長 maxSeconds 秒；辨識器自然收尾就提早停），回最終文字。
    /// 走 AudioHub 常駐麥克風——引擎前景就開好，這裡只掛辨識請求，背景也聽得到、不掐死。
    func listenOnce(maxSeconds: Int = 7) async -> String {
        return await AudioHub.shared.listenOnce(maxSeconds: maxSeconds)
    }

    /// 賈維斯 v3（2026-09-05 董事長「賈維斯本來就該自動把我講話變中文字」）：純聽寫版。
    /// 主業＝一開就自動聽你講話→即時轉繁中→(1)顯示在鏡片上 (2)傳給 COO→答案回鏡片。
    /// 只開一條連線給鏡片顯示，全程不拍照（連拍會反覆重連、把 session 搶走害畫面一直關）。
    /// 鏡片上有「結束」鈕；安全上限 15 分鐘。
    private func startJarvis() {
        guard !jarvisRunning else { return }
        jarvisRunning = true
        // 麥克風已由 AudioHub 常駐開著（前景啟動），背景也聽得到——不需要在這裡管 audio session
        let relay = RelayClient(authKey: AppConfig.authKey)
        let started = Date()
        RemoteLog.send("jarvis v4 start（AudioHub 常駐麥克風・背景可聽）")
        Task { [weak self] in   // 唯一迴圈：連線＋鏡片畫面＋自動聽寫（無拍照，不搶 session）
            guard let self else { return }
            do {
                try await self.ensureConnected()
                await self.jarvisShow(status: "在聽了", you: "直接講話就好，我會把你的話變成字", ans: "")
            } catch {
                RemoteLog.send("jarvis connect fail: \(error)")
                self.jarvisRunning = false
                return
            }
            while self.jarvisRunning, Date().timeIntervalSince(started) < 900 {
                let heard = await self.listenOnce(maxSeconds: 10)
                guard self.jarvisRunning else { break }
                guard !heard.isEmpty else { continue }
                RemoteLog.send("jarvis heard: \(heard)")
                // 一聽到就立刻：鏡片顯示中文字 ＋ 把逐字稿傳給 COO
                await self.jarvisShow(status: "聽到了", you: heard, ans: "想中…")
                if let qid = try? await relay.askText("[賈維斯] " + heard),
                   let ans = await relay.pollAnswer(id: qid, timeout: 90), self.jarvisRunning {
                    let short = ans.count > 140 ? String(ans.prefix(140)) + "…" : ans
                    await self.jarvisShow(status: "答", you: heard, ans: short)
                }
            }
            self.jarvisRunning = false
            await self.jarvisCleanup()
        }
    }

    /// 賈維斯鏡片畫面（持續連線版：不排自動釋放；含結束鈕）
    private func jarvisShow(status: String, you: String, ans: String) async {
        do {
            guard let s = session, s.state == .started else { return }
            if display == nil {
                let d = try s.addDisplay()
                displayState = nil
                displayToken = d.statePublisher.listen { [weak self] st in
                    Task { @MainActor in self?.displayState = st }
                }
                d.start()
                display = d
            }
            var w = 0
            while displayState != .started && w < 32 {
                try await Task.sleep(nanoseconds: 250_000_000)
                w += 1
            }
            guard displayState == .started, let display else {
                RemoteLog.send("jarvisShow: display not ready (\(String(describing: displayState)))")
                return
            }
            try await display.send(
                FlexBox(direction: .column, spacing: 8) {
                    Text("✦ 賈維斯・" + status, style: .heading)
                    if !you.isEmpty { Text("你：" + you, style: .body, color: .secondary) }
                    if !ans.isEmpty { Text(ans, style: .body) }
                    ButtonGroup {
                        Button(label: "結束賈維斯", onClick: { [weak self] in
                            Task { @MainActor in self?.jarvisRunning = false }
                        })
                    }
                }
                .padding(20)
                .background(.card)
            )
        } catch { RemoteLog.send("jarvisShow fail: \(error)") }
    }

    /// 賈維斯收尾：鏡片顯示結束卡→釋放顯示＋斷線還原眼鏡畫面
    private func jarvisCleanup() async {
        // 麥克風常駐不關（AudioHub 全程開著）；只收鏡片顯示＋斷眼鏡連線
        await jarvisShow(status: "已結束", you: "", ans: "畫面即將還原")
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        display?.stop()
        display = nil; displayToken = nil; displayState = nil
        disconnect()
        RemoteLog.send("jarvis v2 stopped，畫面已還原（背景保活關）")
    }

    // MARK: 對話軍師（2026-12-16 CWO）
    // 眼鏡麥一路聽 → 以「停頓」切段 → 猜誰在講 → 每段送 convo-coach → 鏡片：💡 下一句＋👀 對方在幹嘛。
    // 跟賈維斯同一套「持續連線＋結束鈕」，安全上限 30 分鐘。模擬眼鏡（CI）不收音，改餵固定台詞走同一條腦＋鏡片。

    var isCoaching: Bool { coachRunning }

    func startCoach(goal: CoachGoal) {
        guard !coachRunning else { return }
        coachRunning = true
        coachStatus = "啟動中…"
        let brain = ConvoCoachBrain()
        let started = Date()
        RemoteLog.send("coach start goal=\(goal.rawValue)")
        GlassesMock.log("COACH start \(goal.rawValue)")
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.ensureConnected()
                await self.coachShow(say: "", read: "軍師在聽（\(goal.label)）", heard: "")
            } catch {
                RemoteLog.send("coach connect fail: \(error)")
                GlassesMock.log("COACH FAIL connect \(error)")
                self.coachStatus = "眼鏡連不上：\(error)"
                self.coachRunning = false
                return
            }
            var script: [(String, String)]? = nil
            #if DEBUG
            if GlassesMock.requested {
                script = [("them", "這台車最低四十二萬，真的不能再少了"), ("them", "而且月底就有別人要來看")]
            }
            #endif
            if script == nil {
                guard await AudioHub.shared.openGlassesMic() else {
                    RemoteLog.send("coach: 眼鏡麥開不起來")
                    await self.coachShow(say: "", read: "眼鏡麥克風沒連上", heard: "")
                    self.coachStatus = "眼鏡麥克風沒連上（藍牙音訊要連手機）"
                    self.coachRunning = false
                    await self.coachCleanup()
                    return
                }
            }
            self.coachStatus = "在聽（\(goal.label)）"
            while self.coachRunning, Date().timeIntervalSince(started) < 1800 {
                var text = "", who = "?"
                if var lines = script {
                    if lines.isEmpty { try? await Task.sleep(nanoseconds: 1_000_000_000); continue }
                    let l = lines.removeFirst(); script = lines
                    who = l.0; text = l.1
                } else {
                    let u = await AudioHub.shared.listenUtterance()
                    text = u.text
                    guard !text.isEmpty else { continue }
                    who = brain.speaker(for: u.peak)
                    RemoteLog.send("coach heard [\(who) peak=\(String(format: "%.3f", u.peak))] \(text)")
                }
                guard self.coachRunning else { break }
                brain.add(who: who, text: text)
                let t0 = Date()
                guard let tip = await brain.ask(goal: goal), self.coachRunning else { continue }
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                RemoteLog.send("coach tip \(ms)ms read=\(tip.read) say=\(tip.say) \(tip.err ?? "")")
                GlassesMock.log("COACH tip say=\(tip.say) read=\(tip.read)")
                if !tip.say.isEmpty || !tip.read.isEmpty {
                    await self.coachShow(say: tip.say, read: tip.read, heard: text)
                    self.coachStatus = "💡 \(tip.say)"
                }
            }
            if script == nil { AudioHub.shared.closeGlassesMic() }
            self.coachRunning = false
            self.coachStatus = "已結束"
            await self.coachCleanup()
        }
    }

    func stopCoach() { coachRunning = false }

    /// 軍師鏡片畫面：最大字＝下一句（照著講），小字＝對方意圖、剛聽到的話；底下結束鈕
    private func coachShow(say: String, read: String, heard: String) async {
        do {
            guard let s = session, s.state == .started else { return }
            if display == nil {
                let d = try s.addDisplay()
                displayState = nil
                displayToken = d.statePublisher.listen { [weak self] st in
                    Task { @MainActor in self?.displayState = st }
                }
                d.start()
                display = d
            }
            var w = 0
            while displayState != .started && w < 32 {
                try await Task.sleep(nanoseconds: 250_000_000)
                w += 1
            }
            guard displayState == .started, let display else {
                RemoteLog.send("coachShow: display not ready (\(String(describing: displayState)))")
                return
            }
            try await display.send(
                FlexBox(direction: .column, spacing: 8) {
                    if !say.isEmpty { Text("💡 " + say, style: .heading) }
                    if !read.isEmpty { Text("👀 " + read, style: .body, color: .secondary) }
                    if !heard.isEmpty { Text("🗣 " + String(heard.suffix(30)), style: .body, color: .secondary) }
                    ButtonGroup {
                        Button(label: "結束軍師", onClick: { [weak self] in
                            Task { @MainActor in self?.coachRunning = false }
                        })
                    }
                }
                .padding(20)
                .background(.card)
            )
            GlassesMock.log("COACH lens say=\(say)")
        } catch { RemoteLog.send("coachShow fail: \(error)") }
    }

    private func coachCleanup() async {
        await coachShow(say: "", read: "軍師已結束", heard: "")
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        display?.stop()
        display = nil; displayToken = nil; displayState = nil
        disconnect()
        RemoteLog.send("coach stopped，畫面已還原")
    }

    /// 開機自動自測（董事長「你自己測」令）：綁定過就自動跑一次完整拍照鏈，
    /// 結果全走遙測回報 COO，不需要使用者按任何鍵。每次啟動只跑一次。
    private var selfTestDone = false
    func autoSelfTest() async {
        guard !selfTestDone, registered else { return }
        selfTestDone = true
        RemoteLog.send("selfTest: build=wifi-ent-v7 開始自動自測（等眼鏡在線）")
        var waited = 0
        while !hasDevice && waited < 60 {   // 最多等 30 秒眼鏡上線
            try? await Task.sleep(nanoseconds: 500_000_000); waited += 1
        }
        guard hasDevice else { RemoteLog.send("selfTest: 眼鏡 30 秒內沒上線，略過"); return }
        do {
            let data = try await capturePhoto()
            let id = try await RelayClient(authKey: AppConfig.authKey).uploadPhoto(data)
            RemoteLog.send("selfTest: ✅ 拍照成功 \(data.count)B photo:\(id)")
        } catch {
            RemoteLog.send("selfTest: ❌ \(error)")
        }
    }

    func execute(_ cmd: RemoteCommand) async -> CommandResult {
        do {
            switch cmd.action {
            case "display":
                try await showText(title: cmd.args?["title"] ?? "COO",
                                   body: cmd.args?["text"] ?? "")
                return CommandResult(id: cmd.id, ok: true, result: "displayed", log: "")
            case "capture":
                let data = try await capturePhoto()
                let id = try await RelayClient(authKey: AppConfig.authKey).uploadPhoto(data)
                return CommandResult(id: cmd.id, ok: true, result: "photo:\(id)", log: "\(data.count)B")
            case "voiceask":
                // 全域雙捏手勢：聽一句 → 傳克拉扣 → 答案回蓋在當前眼鏡頁上
                // 2026-11-23：改按需收音（官方 HFP 順序，收完即放），不靠已拿掉的常駐麥
                let heard = await AudioHub.shared.listenOnDemand(maxSeconds: 8)
                GlassesMock.log("voice: 聽到「\(heard)」")
                guard !heard.isEmpty else {
                    return CommandResult(id: cmd.id, ok: false, result: "", log: "沒收到聲音，再捏兩下重講")
                }
                // 賈維斯模式（2026-11-23）：只負責「耳朵」，聽到就回；腦在 claco-hud /api/jarvis（Haiku），答案再下 speak 指令回來唸
                if cmd.args?["mode"] == "jarvis" {
                    GlassesMock.log("DONE voice jarvis heard")
                    return CommandResult(id: cmd.id, ok: true, result: "🗣 \(heard)", log: "jarvis")
                }
                let vr = RelayClient(authKey: AppConfig.authKey)
                let vqid = try await vr.askText("[語音] " + heard)
                GlassesMock.log("voice: 已問 COO qid=\(vqid)")
                if let ans = await vr.pollAnswer(id: vqid, timeout: 90) {
                    GlassesMock.log("DONE voice ok 答=「\(ans)」")
                    return CommandResult(id: cmd.id, ok: true, result: "🗣 \(heard)\n— \(ans)", log: "qid:\(vqid)")
                }
                GlassesMock.log("DONE voice 等不到答案")
                return CommandResult(id: cmd.id, ok: false, result: "", log: "克拉扣還在想，再捏兩下重問")
            case "watch_start":
                let secs = Double(cmd.args?["seconds"] ?? "") ?? 600
                try await startWatch(seconds: secs)
                return CommandResult(id: cmd.id, ok: true, result: "watch on \(Int(secs))s", log: "")
            case "watch_stop":
                stopWatch()
                return CommandResult(id: cmd.id, ok: true, result: "watch off", log: "")
            case "jarvis_start":
                startJarvis()
                return CommandResult(id: cmd.id, ok: true, result: "jarvis on", log: "")
            case "jarvis_stop":
                jarvisRunning = false
                return CommandResult(id: cmd.id, ok: true, result: "jarvis off", log: "")
            case "lookask", "menuscan":
                // 眼鏡網頁下的單（網頁＝畫面、app＝後台引擎）：眼鏡拍→送問→答案回網頁
                let data = try await capturePhoto()
                let relay = RelayClient(authKey: AppConfig.authKey)
                let prompt = cmd.action == "lookask"
                    ? "看著問：照片裡是什麼？兩三句講重點，像導遊在耳邊講。"
                    : "菜單翻譯：把照片裡的菜單翻成繁體中文，一行一道「菜名　價錢」，最多八行，最後加一行推薦。"
                let qid = try await relay.askPhoto(data, text: prompt)
                if let ans = await relay.pollAnswer(id: qid) {
                    return CommandResult(id: cmd.id, ok: true, result: ans, log: "qid:\(qid)")
                }
                return CommandResult(id: cmd.id, ok: false, result: "", log: "克拉扣還在想，捏一下重試")
            case "speak":
                // 賈維斯答案朗讀：走眼鏡喇叭（藍牙 A2DP），zh-TW
                let text = cmd.args?["text"] ?? ""
                guard !text.isEmpty else { return CommandResult(id: cmd.id, ok: false, result: "", log: "no text") }
                JarvisVoice.shared.speak(text)
                GlassesMock.log("DONE speak 「\(text)」")
                return CommandResult(id: cmd.id, ok: true, result: "spoken", log: "")
            case "buttondemo":
                // 2026-12-16：鏡片放「確認」鈕（點了會接著開官方 Speech 探測）
                try await buttonDemo(thenSpeech: cmd.args?["speech"] != "0")
                return CommandResult(id: cmd.id, ok: true, result: "button shown", log: "")
            case "speechprobe":
                // 2026-12-16：官方眼鏡端語音辨識探測——回報 locale＋聽到的字（驗中文能不能直接用）
                #if canImport(MWDATSpeech)
                let r = await speechProbe(seconds: Double(cmd.args?["seconds"] ?? "") ?? 15)
                return CommandResult(id: cmd.id, ok: true, result: r, log: "")
                #else
                return CommandResult(id: cmd.id, ok: false, result: "", log: "MWDATSpeech 沒編進來")
                #endif
            case "coach_start":
                let goal = CoachGoal(rawValue: cmd.args?["goal"] ?? "") ?? .general
                startCoach(goal: goal)
                return CommandResult(id: cmd.id, ok: true, result: "coach on \(goal.rawValue)", log: "")
            case "coach_stop":
                stopCoach()
                return CommandResult(id: cmd.id, ok: true, result: "coach off", log: "")
            case "status":
                return CommandResult(id: cmd.id, ok: true, result: statusText(), log: "")
            default:
                return CommandResult(id: cmd.id, ok: false, result: "", log: "unknown action \(cmd.action)")
            }
        } catch {
            return CommandResult(id: cmd.id, ok: false, result: "", log: "\(error)")
        }
    }
}

/// Speech 回調（SDK 執行緒）跟探測迴圈（MainActor）之間共用的結果，上鎖
final class SpeechBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var locale = "?"
    private(set) var finalText = ""
    private(set) var partials = 0
    private(set) var errors: [String] = []
    private(set) var hasFinal = false
    func set(locale l: String) { lock.lock(); locale = l; lock.unlock() }
    func add(error e: String) { lock.lock(); errors.append(e); lock.unlock() }
    func add(text: String, final: Bool) {
        lock.lock(); defer { lock.unlock() }
        if final { finalText = text; hasFinal = true } else { partials += 1 }
    }
}

/// continuation 只准 resume 一次（回調 vs 逾時賽跑）
final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

enum GlassesError: LocalizedError {
    case notConnected
    case notRegistered
    case noDeviceOnline
    case sessionTimeout(String)
    case photoTimeout
    case streamNotReady(String)
    case photoRejected
    case cameraPermissionDenied

    var errorDescription: String? {
        switch self {
        case .notConnected: return "還沒連線眼鏡（先按②）"
        case .notRegistered: return "還沒綁定（先按①，跳 Meta AI 按同意）"
        case .noDeviceOnline: return "眼鏡不在線——確認眼鏡開機戴著、Meta AI app 顯示已連線，再按一次"
        case .sessionTimeout(let s): return "連線逾時（卡在 \(s)）——眼鏡收一下再展開重試"
        case .photoTimeout: return "拍照 12 秒沒回應——眼鏡戴著再按一次③；連兩次沒反應就按②重連"
        case .streamNotReady(let s): return "鏡頭串流還沒就緒（\(s)）——等幾秒再按③；一直不行就按②重連"
        case .photoRejected: return "眼鏡拒收拍照指令——按②重連後再試③"
        case .cameraPermissionDenied: return "相機權限沒開——按②會跳 Meta AI，請選「一律允許」再回來"
        }
    }
}

/// 把 DAT 的回調式 Announcer 橋成 async（整抄 vision GlassesCamera.Inbox）。兩個眉角：announcer 會
/// 重複觸發但 continuation 只准 resume 一次；且值可能早於 wait() 就到——先握住第一個值兩者都涵蓋。
private final class Inbox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    private var waiter: CheckedContinuation<T, Never>?

    func deliver(_ incoming: T) {
        lock.lock()
        guard value == nil else { return lock.unlock() }
        value = incoming
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: incoming)
    }

    func wait() async -> T {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let value {
                lock.unlock()
                continuation.resume(returning: value)
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }
}
#endif
