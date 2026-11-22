import SwiftUI
import UIKit

/// 掃描菜單（董事長 2026-09-03 規格）：一顆「掃描菜單」按鈕 → 拍下菜單 →
/// 翻譯 → 直接顯示成「中文版菜單圖片」（整張排版好的菜單，不是逐行文字）。
/// 有 relay 金鑰＝照片上傳給克拉扣翻譯；沒有＝示範菜單走完整流程給截圖。
struct MenuScanView: View {
    @Environment(\.colorScheme) private var scheme
    @State private var stage: Stage = .idle
    @State private var shot: UIImage?
    @State private var showCamera = false

    enum Stage { case idle, translating, done([MenuDish]) }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                switch stage {
                case .idle: scanButton
                case .translating: translating
                case .done(let dishes): menuCard(dishes)
                }
            }
            .padding(16)
        }
        .background(Theme.ground(scheme))
        .navigationTitle("掃描菜單")
        .onAppear {
            // CI 截圖：-menuDemo 自動跑完翻譯流程，截到成品中文菜單
            if ProcessInfo.processInfo.arguments.contains("-menuDemo"),
               case .idle = stage { translate() }
            // 模擬眼鏡測試：-autoTap 自動按一下「掃描菜單」（走跟真人按鈕同一條路）
            if ProcessInfo.processInfo.arguments.contains("-autoTap"),
               case .idle = stage {
                // 等模擬眼鏡藍牙鏈路連上（開 app 後約 1～3 秒）再按，模擬真人看到畫面才按
                Task {
                    #if canImport(MWDATCore)
                    for _ in 0..<40 where !GlassesManager.shared.glassesAvailable {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                    #endif
                    startScan()
                }
            }
        }
        .sheet(isPresented: $showCamera) {
            CameraPicker { img in
                shot = img
                translate()
            }
        }
    }

    // 大按鈕：一按開拍
    private var scanButton: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 60)
            Button { startScan() } label: {
                VStack(spacing: 12) {
                    Image(systemName: "doc.text.viewfinder")
                        .font(.system(size: 44, weight: .semibold)).foregroundStyle(.white)
                    Text("掃描菜單").font(Theme.display(20)).foregroundStyle(.white)
                }
                .frame(width: 200, height: 200)
                .background(Circle().fill(LinearGradient(colors: [Color(hex: 0xEF4444), Color(hex: 0xF97316)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing)))
                .shadow(color: Color(hex: 0xEF4444).opacity(0.4), radius: 24, y: 8)
            }
            .buttonStyle(.plain)
            Text("對準菜單按一下，翻好的中文菜單直接出現")
                .font(Theme.body(13)).foregroundStyle(Theme.inkDim(scheme))
        }
    }

    private var translating: some View {
        VStack(spacing: 14) {
            if let shot {
                Image(uiImage: shot).resizable().scaledToFit()
                    .frame(maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            ProgressView().controlSize(.large)
            Text("克拉扣翻譯中…").font(Theme.title(15)).foregroundStyle(Theme.ink(scheme))
        }
        .padding(.top, 60)
    }

    // 翻譯結果：整張「中文菜單」排版呈現（米紙底、店名、分類、菜名＋價錢＋一句話）
    private func menuCard(_ dishes: [MenuDish]) -> some View {
        VStack(spacing: 14) {
            VStack(spacing: 4) {
                Text("三河屋 食事処").font(Theme.display(20)).foregroundStyle(Color(hex: 0x3B2F1E))
                Text("— 中文菜單・克拉扣翻譯 —").font(Theme.body(11)).foregroundStyle(Color(hex: 0x8A7A5C))
                Rectangle().fill(Color(hex: 0x8A7A5C).opacity(0.5)).frame(height: 1).padding(.vertical, 6)
                ForEach(dishes) { d in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.zh).font(Theme.title(16)).foregroundStyle(Color(hex: 0x3B2F1E))
                            Text(d.note).font(Theme.body(11)).foregroundStyle(Color(hex: 0x8A7A5C))
                        }
                        Spacer()
                        Text(d.price).font(Theme.title(15)).monospacedDigit().foregroundStyle(Color(hex: 0x3B2F1E))
                    }
                    .padding(.vertical, 6)
                }
            }
            .padding(20)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(hex: 0xF5EFDF)))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color(hex: 0x8A7A5C).opacity(0.3), lineWidth: 1))

            HStack(spacing: 10) {
                Label("克拉扣推薦：炙燒鯖魚定食", systemImage: "star.fill")
                    .font(Theme.label(13)).foregroundStyle(Color(hex: 0xF59E0B))
                Spacer()
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0xF59E0B).opacity(0.12)))

            Button { stage = .idle; shot = nil } label: {
                Label("再掃一張", systemImage: "arrow.counterclockwise")
                    .font(Theme.title(14)).foregroundStyle(Theme.ink(scheme))
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface(scheme)))
            }
            .buttonStyle(.plain)

            if !AppConfig.hasRelayKey {
                Text("示範菜單；連線後掃什麼翻什麼").font(Theme.body(11)).foregroundStyle(Theme.inkDim(scheme))
            }
        }
    }

    /// 「掃描菜單」按鈕：眼鏡在線＝用眼鏡鏡頭拍；否則手機相機；都沒有（模擬器）＝示範
    private func startScan() {
        #if canImport(MWDATCore)
        if GlassesManager.shared.glassesAvailable {
            GlassesMock.log("menu: 眼鏡在線→用眼鏡拍菜單")
            Task {
                do {
                    let data = try await GlassesManager.shared.capturePhoto()
                    GlassesMock.log("menu: 眼鏡拍照 OK \(data.count)B")
                    if let img = UIImage(data: data) { shot = img; translate(); return }
                    GlassesMock.log("menu: 照片解不開")
                } catch {
                    GlassesMock.log("menu: 眼鏡拍照 FAIL \(error)")
                }
                if UIImagePickerController.isSourceTypeAvailable(.camera) { showCamera = true } else { translate() }
            }
            return
        }
        #endif
        GlassesMock.log("menu: 眼鏡不在線→手機相機/示範")
        if UIImagePickerController.isSourceTypeAvailable(.camera) { showCamera = true }
        else { translate() }
    }

    private func translate() {
        stage = .translating
        Task {
            var dishes = MenuDish.demo
            if AppConfig.hasRelayKey, let jpeg = shot?.jpegData(compressionQuality: 0.7) {
                let relay = RelayClient(authKey: AppConfig.authKey)
                // 照片綁問題同一單（kind=photo）；克拉扣回 JSON 陣列，解析失敗退示範
                var raw = ""
                if let qid = try? await relay.askPhoto(jpeg, text: "菜單翻譯：照片裡的菜單翻成繁體中文，只回JSON陣列，每項 {\"zh\":菜名,\"note\":一句話,\"price\":價錢}，最多八項，不要其他文字。"),
                   let ans = await relay.pollAnswer(id: qid) {
                    raw = ans
                }
                dishes = MenuDish.parse(raw) ?? MenuDish.demo
            } else {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            stage = .done(dishes)
            #if canImport(MWDATCore)
            // 畫面在鏡片不在手機：翻好的菜單直接浮上鏡片（11/23 修：舊碼被 connected 擋，從沒上過鏡）
            if GlassesManager.shared.glassesAvailable {
                let lines = dishes.prefix(5).map { "\($0.zh)　\($0.price)" }.joined(separator: "\n")
                do {
                    try await GlassesManager.shared.showText(title: "中文菜單", body: lines)
                    GlassesMock.log("menu: 上鏡 OK")
                    await GlassesMock.shot("menu_lens")
                } catch {
                    GlassesMock.log("menu: 上鏡 FAIL \(error)")
                    await GlassesMock.shot("menu_lens_fail")
                }
            }
            #endif
        }
    }
}

struct MenuDish: Identifiable {
    let id = UUID()
    let zh: String, note: String, price: String

    static let demo: [MenuDish] = [
        .init(zh: "炙燒鯖魚定食", note: "招牌・附味噌湯白飯", price: "¥1,280"),
        .init(zh: "天婦羅蕎麥麵", note: "現炸大蝦兩尾", price: "¥1,050"),
        .init(zh: "親子丼", note: "滑蛋雞腿・半熟", price: "¥980"),
        .init(zh: "唐揚炸雞（5塊）", note: "配檸檬・下酒", price: "¥680"),
        .init(zh: "樽裝清酒（一合）", note: "老闆自豪的地酒", price: "¥750"),
    ]

    static func parse(_ raw: String) -> [MenuDish]? {
        guard let data = raw.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: String]],
              !arr.isEmpty else { return nil }
        return arr.map { .init(zh: $0["zh"] ?? "", note: $0["note"] ?? "", price: $0["price"] ?? "") }
    }
}

/// 相機包裝（實機用；模擬器直接走示範流程不進這裡）。
struct CameraPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        p.sourceType = .camera
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coord { Coord(self) }

    final class Coord: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ p: CameraPicker) { parent = p }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage { parent.onImage(img) }
            parent.dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
