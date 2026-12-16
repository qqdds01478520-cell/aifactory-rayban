import SwiftUI
import UIKit
#if canImport(MWDATCore)
import MWDATCore
import MWDATCamera
#endif

/// 眼鏡分頁（2026-09-22 重做：董事長「別在歪地基上補，從新做一個app、照別人真的做出來的做」）。
/// 整段**照抄 Meta 官方範例 facebook/meta-wearables-dat-ios/samples/CameraAccess 的 CameraViewModel**
/// ——最簡三步：Start Session（createSession→start→聽 state）→ Preview（addCamera→stream.start）。
/// 刻意**不啟動 AudioHub／指令橋／任何背景麥**（omi 產品原碼註明：背景 HFP 麥會害 DAT 相機 session 開不起來）。
/// MWDAT 編譯期存在才有實功能。
struct GlassesView: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        #if canImport(MWDATCore)
        if GlassesManager.configured {
            DATLabView()
        } else {
            // 11/23：SDK 初始化失敗時舊版直接閃退；改成把原因講出來
            VStack(spacing: 14) {
                Spacer(minLength: 80)
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 48)).foregroundStyle(.orange)
                Text("眼鏡 SDK 初始化失敗").font(Theme.title(17)).foregroundStyle(Theme.ink(scheme))
                Text(GlassesManager.configureError)
                    .font(Theme.body(12)).monospaced().foregroundStyle(Theme.inkDim(scheme))
                    .multilineTextAlignment(.center).padding(.horizontal, 30)
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .background(Theme.ground(scheme))
            .onAppear { GlassesMock.log("DONE glasses（SDK 初始化失敗：\(GlassesManager.configureError)）") }
        }
        #else
        VStack(spacing: 14) {
            Spacer(minLength: 80)
            Image(systemName: "eyeglasses").font(.system(size: 52)).foregroundStyle(Theme.glasses)
            Text("此版未編入眼鏡 SDK").font(Theme.title(17)).foregroundStyle(Theme.ink(scheme))
            Text("正式簽署版才含 MWDAT；請安裝 /install 連結的正式版。")
                .font(Theme.body(13)).foregroundStyle(Theme.inkDim(scheme))
                .multilineTextAlignment(.center).padding(.horizontal, 40)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .background(Theme.ground(scheme))
        #endif
    }
}

#if canImport(MWDATCore)

/// 乾淨版 DAT 相機生命週期——**逐段對照 Meta 官方 CameraViewModel**，用 Wearables.shared 直呼，
/// 不碰舊 GlassesManager 的任何 cruft。每個 state 轉換都 RemoteLog，方便遠端讀董手機判斷卡在哪一步。
@MainActor
final class DATLab: ObservableObject {
    @Published var regText = "-"
    @Published var sessionText = "idle"
    @Published var streamText = "stopped"
    @Published var hasActiveDevice = false
    @Published var note = "照 Meta 官方範例最簡三步：①連線(註冊) → ②Start Session → ③Preview 開相機。每步的眼鏡回應我都會遠端收到。"

    // 2026-11-23 CWO：即時預覽畫面＋④鏡片／⑤拍照測試結果（模擬眼鏡、真眼鏡都同一套）
    @Published var frameImage: UIImage?
    @Published var frameCount = 0
    @Published var photo: UIImage?
    private let decoder = VideoFrameDecoder()

    private var session: DeviceSession?
    private var camera: Camera?
    private var sessionTokens: [Any] = []
    private var streamTokens: [Any] = []
    private var deviceMonitorTask: Task<Void, Never>?
    private let selector = AutoDeviceSelector(wearables: Wearables.shared)

    init() {
        regText = Self.regName(Wearables.shared.registrationState)
        // 只監看裝置在不在（抄 Meta startDeviceMonitoring），不自動建 session。
        deviceMonitorTask = Task { [weak self] in
            guard let self else { return }
            for await dev in self.selector.activeDeviceStream() {
                self.hasActiveDevice = (dev != nil)
                RemoteLog.send("DATLab activeDevice → \(dev == nil ? "nil" : "online")")
            }
        }
        // 註冊狀態流
        Task { [weak self] in
            for await st in Wearables.shared.registrationStateStream() {
                self?.regText = Self.regName(st)
                RemoteLog.send("DATLab reg → \(st)")
            }
        }
    }

    /// 註冊狀態給人看的字（SDK 的 description 印出來是 RegistrationState(rawValue: 3)）
    nonisolated static func regName(_ st: RegistrationState) -> String {
        switch st {
        case .unavailable: return "無法註冊"
        case .available: return "未註冊"
        case .registering: return "註冊中…"
        case .registered: return "已註冊 ✅"
        @unknown default: return "\(st.rawValue)"
        }
    }

    // ① 連線＝註冊（抄 Meta connectGlasses：只叫 startRegistration，其餘走 Meta AI app）
    func connect() async {
        do {
            if Wearables.shared.registrationState == .registered {
                note = "已註冊 ✅ 直接按②Start Session"
                RemoteLog.send("DATLab connect(): already registered")
                return
            }
            RemoteLog.send("DATLab startRegistration…")
            try await Wearables.shared.startRegistration()
            note = "已送出註冊——手機會跳 Meta AI，按同意後回來，再按②"
        } catch {
            note = "註冊失敗：\(error.localizedDescription)"
            RemoteLog.send("DATLab register FAIL: \(error)")
        }
    }

    // ② Start Session＝**逐字抄 Meta CameraViewModel.startSession**：createSession→observe→.starting→start()
    //    Meta 這裡不等 linkState、不先要相機權限，就是這麼簡單。
    func startSession() {
        guard session == nil else { note = "session 已存在"; return }
        do {
            let s = try Wearables.shared.createSession(deviceSelector: selector)
            session = s
            observe(s)                    // 訂閱先於 start，才不漏第一個狀態
            sessionText = "starting"
            RemoteLog.send("DATLab session.start()…")
            try s.start()
        } catch {
            note = "開 session 失敗：\(error.localizedDescription)"
            RemoteLog.send("DATLab startSession catch: \(error)")
            cleanupSession()
        }
    }

    func endSession() {
        guard let s = session else { return }
        sessionText = "stopping"
        s.stop()
    }

    // ③ Preview＝抄 Meta startStreaming/beginStream：session 要在 .started；相機權限查→(沒有就要)→addCamera→start
    func startPreview() async {
        guard let s = session, s.state == .started else {
            note = "先讓 session 到 started 再開相機（現在：\(sessionText)）"; return
        }
        guard camera == nil else { return }
        do {
            let status = try await Wearables.shared.checkPermissionStatus(.camera)
            RemoteLog.send("DATLab camera perm = \(status)")
            if status != .granted {
                let res = try await Wearables.shared.requestPermission(.camera)
                RemoteLog.send("DATLab camera perm after request = \(res)")
                guard res == .granted else { note = "相機權限被拒"; return }
            }
            beginStream(on: s)
        } catch {
            note = "相機權限查詢失敗：\(error.localizedDescription)"
            RemoteLog.send("DATLab perm catch: \(error)")
        }
    }

    private func beginStream(on s: DeviceSession) {
        guard camera == nil else { return }
        let cfg = StreamConfiguration(videoCodec: .hvc1, resolution: .low, frameRate: 24)
        do {
            guard let c = try s.addCamera(config: cfg) else {
                note = "addCamera 回 nil（相機建不起來）"; RemoteLog.send("DATLab addCamera nil"); return
            }
            camera = c
            setupStream(c.stream)
            streamText = "starting"
            RemoteLog.send("DATLab stream.start()…")
            c.stream.start()
        } catch {
            camera = nil
            note = "addCamera 失敗：\(error.localizedDescription)"
            RemoteLog.send("DATLab beginStream catch: \(error)")
        }
    }

    private func observe(_ s: DeviceSession) {
        sessionTokens.append(s.statePublisher.listen { [weak self] st in
            RemoteLog.send("DATLab session state → \(st)")
            Task { @MainActor in
                self?.sessionText = "\(st)"
                if st == .started { self?.note = "✅ session 起來了！按③Preview 開相機" }
                if st == .stopped { self?.cleanupSession() }
            }
        })
        sessionTokens.append(s.errorPublisher.listen { [weak self] err in
            RemoteLog.send("DATLab session ERROR → \(err)")
            Task { @MainActor in self?.note = "session 錯誤：\(err.localizedDescription)（\(err)）" }
        })
    }

    private func setupStream(_ stream: MWDATCamera.Stream) {
        streamTokens.append(stream.statePublisher.listen { [weak self] st in
            RemoteLog.send("DATLab stream state → \(st)")
            Task { @MainActor in
                self?.streamText = "\(st)"
                if st == .streaming { self?.note = "🎥 相機串流成功！這條路通了。" }
            }
        })
        streamTokens.append(stream.errorPublisher.listen { err in
            RemoteLog.send("DATLab stream ERROR → \(err)")
        })
        // 即時預覽：照官方 CameraViewModel——在回調執行緒解 hvc1，再丟主執行緒更新畫面
        let dec = decoder
        streamTokens.append(stream.videoFramePublisher.listen { [weak self] frame in
            let img = dec.decode(frame.sampleBuffer)
            Task { @MainActor in
                guard let self else { return }
                self.frameCount += 1
                if let img { self.frameImage = img }
            }
        })
    }

    // MARK: - ④ 鏡片顯示／⑤ 拍照測試（走正式功能用的 GlassesManager，等於驗「看著問／掃菜單」那條路）

    private func waitUntil(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return cond()
    }

    /// 眼鏡一次只吃一條 session：實驗室這條先收掉，GlassesManager 才開得起來
    private func releaseSession() async {
        guard session != nil else { return }
        endSession()
        _ = await waitUntil(8) { self.session == nil }
        if session != nil { cleanupSession() }
    }

    func testDisplay() async {
        await releaseSession()
        do {
            try await GlassesManager.shared.showText(title: "克拉扣 鏡片測試", body: "看到這行字＝鏡片顯示正常")
            note = "④ 已送上鏡片 ✅（10 秒後自動還原）"
            GlassesMock.log("auto: ④鏡片顯示 OK")
        } catch {
            note = "④ 鏡片顯示失敗：\(error)"
            GlassesMock.log("auto: ④鏡片顯示 FAIL \(error)")
        }
    }

    func testPhoto() async {
        await releaseSession()
        do {
            let data = try await GlassesManager.shared.capturePhoto()
            photo = UIImage(data: data)
            note = "⑤ 眼鏡拍到 \(data.count / 1024) KB 照片 ✅"
            GlassesMock.log("auto: ⑤拍照 OK \(data.count)B image=\(photo != nil)")
        } catch {
            note = "⑤ 拍照失敗：\(error)"
            GlassesMock.log("auto: ⑤拍照 FAIL \(error)")
        }
    }

    /// -glassesAutoTest：①→②→③→④→⑤ 自動跑一遍，每步寫結果，CI 在 SHOT 點截圖
    func autoTest() async {
        GlassesMock.log("auto: 開始 reg=\(regText) device=\(hasActiveDevice)")
        _ = await waitUntil(15) { self.hasActiveDevice }
        GlassesMock.log("auto: 裝置在線=\(hasActiveDevice)")
        await connect()
        GlassesMock.log("auto: ①連線 reg=\(regText) note=\(note)")
        startSession()
        let started = await waitUntil(20) { self.session?.state == .started }
        GlassesMock.log("auto: ②Session started=\(started) state=\(sessionText)")
        await GlassesMock.shot("glasses_session")
        await startPreview()
        let streaming = await waitUntil(20) { self.frameCount >= 10 && self.frameImage != nil }
        GlassesMock.log("auto: ③串流 ok=\(streaming) stream=\(streamText) frames=\(frameCount) image=\(frameImage != nil)")
        await GlassesMock.shot("glasses_stream")
        await testDisplay()
        await GlassesMock.shot("glasses_lens")
        await testPhoto()
        await GlassesMock.shot("glasses_photo")
        GlassesMock.log("DONE glasses")
    }

    private func cleanupSession() {
        sessionTokens.removeAll()
        streamTokens.removeAll()
        camera = nil
        session = nil
        streamText = "stopped"
    }
}

struct DATLabView: View {
    @Environment(\.colorScheme) private var scheme
    @StateObject private var lab = DATLab()
    @ObservedObject private var gm = GlassesManager.shared
    @State private var busy = false
    @State private var coachGoal: CoachGoal = .negotiate

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("DAT 原生實驗室")
                    .font(Theme.display(20)).foregroundStyle(Theme.ink(scheme))
                Text("2026-09-22 重做・照 Meta 官方 CameraAccess 範例・已拿掉背景搶麥")
                    .font(Theme.body(11)).foregroundStyle(Theme.inkDim(scheme))

                stateGrid

                btn("① 連線（Meta AI 註冊）", "link") { await lab.connect() }
                btn("② Start Session", "antenna.radiowaves.left.and.right") { lab.startSession() }
                btn("③ Preview（開相機）", "camera.fill") { await lab.startPreview() }
                btn("停止 Session", "stop.circle") { lab.endSession() }
                btn("④ 鏡片顯示測試", "eyeglasses") { await lab.testDisplay() }
                btn("⑤ 眼鏡拍照測試", "camera.shutter.button") { await lab.testPhoto() }

                coachCard

                if let img = lab.frameImage {
                    shotCard("眼鏡即時畫面（已收 \(lab.frameCount) 幀）", img)
                }
                if let img = lab.photo {
                    shotCard("眼鏡拍到的照片", img)
                }

                Text(lab.note)
                    .font(Theme.body(13)).foregroundStyle(Theme.inkDim(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface(scheme)))
            }
            .padding(16)
            .padding(.bottom, GlassesMock.active ? 200 : 0)   // 模擬鏡片小窗蓋在右下，留空間別擋到內容
        }
        .background(Theme.ground(scheme))
        .task {
            guard ProcessInfo.processInfo.arguments.contains("-glassesAutoTest") else { return }
            busy = true
            await lab.autoTest()
            busy = false
        }
    }

    /// 對話軍師（2026-12-16）：選情境 → 開始；之後手機放口袋，提示全在眼鏡螢幕
    private var coachCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("🧠 對話軍師").font(Theme.title(16)).foregroundStyle(Theme.ink(scheme))
            Text("眼鏡聽對話，下一句該講什麼直接浮在眼鏡上").font(Theme.body(12)).foregroundStyle(Theme.inkDim(scheme))
            Picker("情境", selection: $coachGoal) {
                ForEach(CoachGoal.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Button {
                if gm.isCoaching { gm.stopCoach() } else { gm.startCoach(goal: coachGoal) }
            } label: {
                Text(gm.isCoaching ? "結束軍師" : "開始軍師")
                    .font(Theme.title(15)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(gm.isCoaching ? Color.red : Color(hex: 0x6366F1)))
            }
            .buttonStyle(.plain)
            if !gm.coachStatus.isEmpty {
                Text(gm.coachStatus).font(Theme.body(12)).foregroundStyle(Theme.inkDim(scheme))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface(scheme)))
    }

    private func shotCard(_ title: String, _ img: UIImage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Theme.body(12)).foregroundStyle(Theme.inkDim(scheme))
            Image(uiImage: img).resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 200)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private var stateGrid: some View {
        VStack(spacing: 6) {
            row("裝置在線", lab.hasActiveDevice ? "是" : "否")
            row("註冊", lab.regText)
            row("Session", lab.sessionText)
            row("Stream", lab.streamText)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface(scheme)))
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(Theme.body(13)).foregroundStyle(Theme.inkDim(scheme))
            Spacer()
            Text(v).font(Theme.title(14)).monospaced().foregroundStyle(Theme.ink(scheme))
        }
    }

    private func btn(_ title: String, _ icon: String, _ action: @escaping () async -> Void) -> some View {
        Button {
            guard !busy else { return }
            busy = true
            Task { await action(); busy = false }
        } label: {
            HStack {
                Image(systemName: icon).frame(width: 26)
                Text(title).font(Theme.title(15))
                Spacer()
                if busy { ProgressView().controlSize(.small) }
            }
            .foregroundStyle(Theme.ink(scheme))
            .padding(.vertical, 13).padding(.horizontal, 14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surfaceHi(scheme)))
        }
        .buttonStyle(.plain)
    }
}
#endif
