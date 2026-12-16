import Foundation

/// 對話軍師（2026-12-16 CWO，董事長選「黑科技 1」）：眼鏡聽對話 → 雲端 AI → 眼鏡螢幕提示下一句。
/// 這支只管「腦」：對話紀錄、猜誰在講、呼叫 convo-coach worker。耳朵在 AudioHub，螢幕在 GlassesManager。
enum CoachGoal: String, CaseIterable, Identifiable {
    case negotiate, sales, interview, date, general
    var id: String { rawValue }
    var label: String {
        switch self {
        case .negotiate: return "談判"
        case .sales: return "業務"
        case .interview: return "面試"
        case .date: return "約會"
        case .general: return "一般"
        }
    }
}

struct CoachTip: Decodable {
    let read: String
    let say: String
    var model: String?
    var ms: Int?
    var err: String?
}

final class ConvoCoachBrain {
    private(set) var history: [(who: String, text: String)] = []
    private var peaks: [Float] = []

    func reset() { history = []; peaks = [] }

    /// 猜誰在講：戴眼鏡的人嘴巴離麥最近，峰值音量明顯大。看過 3 段以上、且最大/最小差 2.5 倍以上才敢分，
    /// 否則標「?」交給 AI 從語意判斷。實機每段峰值都打遙測，之後用真數據調門檻。
    func speaker(for peak: Float) -> String {
        peaks.append(peak)
        guard peaks.count >= 3, let lo = peaks.min(), let hi = peaks.max(), lo > 0, hi / lo >= 2.5 else { return "?" }
        let threshold = (lo * hi).squareRoot()
        return peak >= threshold ? "me" : "them"
    }

    func add(who: String, text: String) {
        history.append((who, text))
        if history.count > 12 { history.removeFirst(history.count - 12) }
    }

    func ask(goal: CoachGoal) async -> CoachTip? {
        guard AppConfig.hasRelayKey,
              let url = URL(string: "\(AppConfig.coachBase)/coach?k=\(AppConfig.authKey)") else {
            RemoteLog.send("coach: 沒有 RelayAuthKey，軍師連不到雲端 AI")
            GlassesMock.log("COACH FAIL 沒有金鑰")
            return nil
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "goal": goal.rawValue,
            "history": history.map { ["who": $0.who, "text": $0.text] },
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            return try JSONDecoder().decode(CoachTip.self, from: data)
        } catch {
            RemoteLog.send("coach ask fail: \(error)")
            return nil
        }
    }
}
