import AVFoundation
import Speech

/// 只讓第一個回呼生效（權限框／辨識結果 vs 逾時計時器，誰先到誰算）
final class OnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ f: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true
        f()
    }
}

/// 麥克風收音中樞。董事長 2026-09-05 定調：手機常駐錄音＝不要；眼鏡常駐背景聽＝可以。
/// 所以：**只用眼鏡藍牙 HFP 麥**——眼鏡連著就把麥一直開著、背景持續聽（跟連續轉錄助手一樣）；
/// 眼鏡一斷開就立刻關麥，**絕不掉回用手機內建麥錄音**。聽寫走 zh-TW。
/// 眼鏡連上/斷開靠 routeChange 監看自動開關（syncToGlasses）。
@MainActor
final class AudioHub {
    static let shared = AudioHub()

    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh_TW"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var running = false
    private var finished = false
    private var observersInstalled = false
    private var metering = false
    private var peakLevel: Float = 0   // 聽寫期間麥克風實際收到的最大音量（診斷用）

    var transcript = ""
    var authorized = false

    func requestPermission() async {
        let sp = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        let mic = await withCheckedContinuation { c in
            AVAudioSession.sharedInstance().requestRecordPermission { c.resume(returning: $0) }
        }
        authorized = sp && mic
    }

    /// 啟用（app 一開就呼叫一次）：設好 audio session＋掛路由/中斷監看，
    /// 然後 syncToGlasses——眼鏡藍牙連著就開麥常駐、沒連就完全不錄。
    func startAlwaysOn() {
        let s = AVAudioSession.sharedInstance()
        do {
            // 眼鏡收音走 Bluetooth HFP：.allowBluetoothHFP＋mode .videoRecording（照官方範例）。
            try s.setCategory(.playAndRecord, mode: .videoRecording,
                              options: [.allowBluetoothHFP, .mixWithOthers, .defaultToSpeaker])
        } catch { RemoteLog.send("audioHub 設定 session 失敗: \(error)") }

        if !observersInstalled {
            observersInstalled = true
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, let info = note.userInfo,
                      let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
                Task { @MainActor in self.resume() }
            }
            // 路由變（眼鏡連上/斷開）→ 重新對齊：連上就開眼鏡麥、斷開就關麥。
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.syncToGlasses() }
            }
        }
        syncToGlasses()
    }

    /// 眼鏡藍牙麥連著→開麥常駐（背景持續聽）；沒連著→關麥、絕不掉回手機麥錄音。
    /// 董事長 2026-09-05：手機常駐錄音不要，眼鏡常駐背景聽可以。
    private func syncToGlasses() {
        let s = AVAudioSession.sharedInstance()
        let hfp = s.availableInputs?.first(where: { $0.portType == .bluetoothHFP })
        if let hfp {
            if !running { beginCapture(preferred: hfp) }
        } else {
            if running {
                stopEngine()
                RemoteLog.send("audioHub: 眼鏡斷開→關麥（不掉回手機麥）")
            }
        }
    }

    /// 真正開麥收音（只在偵測到眼鏡藍牙麥時呼叫）。
    private func beginCapture(preferred: AVAudioSessionPortDescription) {
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setActive(true, options: [])
            try? s.setPreferredInput(preferred)
            let input = engine.inputNode
            let fmt = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
                guard let self else { return }
                self.request?.append(buf)   // 有辨識請求就餵給辨識器
                if self.metering, let ch = buf.floatChannelData?[0] {
                    var mx: Float = 0
                    let n = Int(buf.frameLength)
                    for i in 0..<n { let v = abs(ch[i]); if v > mx { mx = v } }
                    if mx > self.peakLevel { self.peakLevel = mx }
                }
            }
            engine.prepare()
            try engine.start()
            running = true
            RemoteLog.send("audioHub: 眼鏡藍牙麥常駐開啟 \(preferred.portName)（背景持續聽）")
        } catch {
            RemoteLog.send("audioHub 開眼鏡麥失敗: \(error)")
        }
    }

    private func resume() {
        guard running else { return }   // 閒置（沒在聽）就不自動復活麥克風
        do {
            try AVAudioSession.sharedInstance().setActive(true, options: [])
            if !engine.isRunning { try engine.start() }
            running = engine.isRunning
            RemoteLog.send("audioHub: 中斷後已復活")
        } catch { RemoteLog.send("audioHub resume 失敗: \(error)") }
    }

    /// 聽一句話：掛一條辨識請求到「眼鏡麥已在流動的 buffer」上，最多 maxSeconds 秒、
    /// 自然停頓(isFinal)就提早收，回最終繁中文字。眼鏡沒連＝不開麥、直接回空（不掉回手機麥）。
    func listenOnce(maxSeconds: Int = 10) async -> String {
        if !authorized { await requestPermission() }
        guard authorized else { return "" }
        if !running { syncToGlasses() }   // 眼鏡連著會開起來；沒連仍是 false
        guard running, let recognizer, recognizer.isAvailable else {
            RemoteLog.send("listenOnce: 眼鏡沒連上藍牙→沒開麥（戴上眼鏡+藍牙連線再試）")
            return ""
        }

        transcript = ""
        finished = false
        peakLevel = 0
        metering = true
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        request = req
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result { self.transcript = result.bestTranscription.formattedString }
            if error != nil || (result?.isFinal ?? false) { self.finished = true }
        }
        for _ in 0..<(maxSeconds * 4) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if finished { break }
        }
        req.endAudio()
        task?.cancel()
        task = nil
        request = nil
        metering = false
        let inPort = AVAudioSession.sharedInstance().currentRoute.inputs.first
        let route = inPort?.portName ?? "無"
        let which = inPort?.portType == .bluetoothHFP ? "眼鏡麥" : (inPort?.portType == .builtInMic ? "手機麥" : "其他")
        let out = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        // 診斷：麥克風實收峰值音量＋當前用哪支麥＋辨識到的字，一次打回遙測
        RemoteLog.send("listenOnce 用\(which)(\(route)) 峰值=\(String(format: "%.3f", peakLevel)) 字=「\(out)」")
        // 不關麥——眼鏡常駐背景聽（董事長要）。眼鏡斷開時 syncToGlasses 才會關。
        return out
    }

    /// 按需收音（2026-11-23 CWO，董事長「我要的就是透過眼鏡講中文」）：給眼鏡網頁的「講話」用。
    /// 9/22 拿掉常駐麥是因為 HFP 一開眼鏡 session 就被踢（官方 issue #342，Ray-Ban Display 130 版已修）。
    /// 這裡照官方 microphones-and-speakers 文件的順序：先設 HFP → 等路由穩（~2 秒）→ 確認是眼鏡麥 → 才收音；
    /// 收完立刻關麥放掉 HFP，不常駐、不跟相機 session 搶。眼鏡麥不在＝回空，絕不掉回手機麥。
    func listenOnDemand(maxSeconds: Int = 8) async -> String {
        #if DEBUG
        if GlassesMock.requested { return await listenFromTestFile() }
        #endif
        guard await openGlassesMic() else { return "" }
        let out = await listenOnce(maxSeconds: maxSeconds)
        stopEngine()   // 收完就放掉 HFP，眼鏡畫面／相機不被通話路由卡住
        return out
    }

    /// 開眼鏡藍牙麥（HFP）並開始收音，照官方順序：設 HFP → 等路由穩（~2 秒）→ 確認是眼鏡麥。
    /// listenOnDemand 收一句就關；對話軍師開著一路聽，結束時呼叫 closeGlassesMic。
    func openGlassesMic() async -> Bool {
        if !authorized { await requestPermission() }
        guard authorized else { RemoteLog.send("openGlassesMic: 沒有麥克風／語音辨識權限"); return false }
        if running { return true }
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP])
            try s.setActive(true, options: [])
        } catch {
            RemoteLog.send("openGlassesMic 設 HFP session 失敗: \(error)")
            return false
        }
        var hfp: AVAudioSessionPortDescription?
        for _ in 0..<12 {
            hfp = s.availableInputs?.first(where: { $0.portType == .bluetoothHFP })
            if hfp != nil { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard let hfp else {
            RemoteLog.send("openGlassesMic: 3 秒內沒看到眼鏡藍牙麥（HFP）——眼鏡藍牙音訊沒連手機")
            try? s.setActive(false, options: .notifyOthersOnDeactivation)
            return false
        }
        try? s.setPreferredInput(hfp)
        try? await Task.sleep(nanoseconds: 2_000_000_000)   // 官方：HFP 路由要先穩，約 2 秒
        let inNow = s.currentRoute.inputs.first
        RemoteLog.send("openGlassesMic: 路由穩定後輸入=\(inNow?.portName ?? "無")(\(inNow?.portType.rawValue ?? "-"))")
        beginCapture(preferred: hfp)
        return running
    }

    func closeGlassesMic() { stopEngine() }

    /// 對話軍師用：聽「一段話」。跟 listenOnce 不同——不等辨識器的 isFinal（連續收音時常常要等很久），
    /// 而是辨識文字停止變化 silence 秒就當這段講完，切下來回傳；另回這段的麥克風峰值音量，
    /// 用來猜是誰在講（戴眼鏡的人離麥最近，音量明顯大）。
    private var lastChange = Date()
    func listenUtterance(maxSeconds: Double = 20, silence: Double = 1.2) async -> (text: String, peak: Float) {
        guard running, let recognizer, recognizer.isAvailable else { return ("", 0) }
        transcript = ""
        finished = false
        peakLevel = 0
        metering = true
        lastChange = Date()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        request = req
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let t = result.bestTranscription.formattedString
                if t != self.transcript { self.transcript = t; self.lastChange = Date() }
            }
            if error != nil || (result?.isFinal ?? false) { self.finished = true }
        }
        let start = Date()
        while Date().timeIntervalSince(start) < maxSeconds {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if finished { break }
            if !transcript.isEmpty && Date().timeIntervalSince(lastChange) >= silence { break }
        }
        req.endAudio()
        task?.cancel()
        task = nil
        request = nil
        metering = false
        return (transcript.trimmingCharacters(in: .whitespacesAndNewlines), peakLevel)
    }

    #if DEBUG
    /// 模擬眼鏡測試用：雲端模擬器沒有眼鏡藍牙麥，改把 bundle 裡的中文錄音 voiceq.wav 當成「對眼鏡講的話」，
    /// 走同一顆 zh_TW 辨識器。模擬器辨識不可用（權限框沒人按／無網路）就退固定逐字稿，讓後段整條照測。
    private func listenFromTestFile() async -> String {
        let fixed = "今天台北天氣怎麼樣"
        guard let url = Bundle.main.url(forResource: "voiceq", withExtension: "wav") else {
            GlassesMock.log("voice: voiceq.wav 不在 bundle → 用固定逐字稿")
            return fixed
        }
        let st: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { c in
            let once = OnceBox()
            SFSpeechRecognizer.requestAuthorization { s in once.run { c.resume(returning: s) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                once.run { c.resume(returning: SFSpeechRecognizer.authorizationStatus()) }
            }
        }
        GlassesMock.log("voice: 語音辨識權限=\(st.rawValue)（3=已允許）")
        guard st == .authorized, let recognizer, recognizer.isAvailable else {
            GlassesMock.log("voice: 模擬器辨識不可用 → 用固定逐字稿「\(fixed)」")
            return fixed
        }
        let req = SFSpeechURLRecognitionRequest(url: url)
        let text: String = await withCheckedContinuation { c in
            let once = OnceBox()
            _ = recognizer.recognitionTask(with: req) { r, e in
                if let r, r.isFinal { once.run { c.resume(returning: r.bestTranscription.formattedString) } }
                else if let e { GlassesMock.log("voice: 辨識錯誤 \(e)"); once.run { c.resume(returning: "") } }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { once.run { c.resume(returning: "") } }
        }
        GlassesMock.log("voice: 音檔辨識結果=「\(text)」")
        return text.isEmpty ? fixed : text
    }
    #endif

    /// 關掉麥克風引擎＋放掉 audio session，回到「完全不錄音」狀態。
    private func stopEngine() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        RemoteLog.send("audioHub: 已關麥克風（回到不錄音）")
    }
}

/// 賈維斯答案朗讀（2026-11-23）：切 .playback 走眼鏡喇叭（A2DP），zh-TW；唸完放掉 session
@MainActor
final class JarvisVoice: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = JarvisVoice()
    private let synth = AVSpeechSynthesizer()
    override init() { super.init(); synth.delegate = self }

    func speak(_ text: String) {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? s.setActive(true)
        synth.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "zh-TW")
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.1
        synth.speak(u)
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
