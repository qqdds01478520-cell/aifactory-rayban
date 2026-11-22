import SwiftUI
import UIKit

/// 看著問（董事長 2026-09-03「都做」圈定）：盯著眼前的東西按一下 → 拍下來＋
/// 你的問題一起送給克拉扣 → 答案大字回來。眼鏡版由鏡頭直接拍；手機版先用
/// 手機相機驗流程。沒金鑰＝示範問答走完整流程給截圖。
struct LookAskView: View {
    @Environment(\.colorScheme) private var scheme
    @State private var stage: Stage = .idle
    @State private var shot: UIImage?
    @State private var showCamera = false

    enum Stage { case idle, thinking, done(String) }

    private let demoAnswer = "這是「雷門大燈籠」——高 3.9 公尺、重 700 公斤，燈籠底下刻著一條龍：淺草寺相信龍神管水，刻在燈籠底鎮火災。現在這顆是松下幸之助 1960 年捐的，燈籠腰上還留著 Panasonic 前身的落款。"

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                switch stage {
                case .idle: askButton
                case .thinking: thinking
                case .done(let text): answerCard(text)
                }
            }
            .padding(16)
        }
        .background(Theme.ground(scheme))
        .navigationTitle("看著問")
        .onAppear {
            if ProcessInfo.processInfo.arguments.contains("-lookDemo"),
               case .idle = stage { ask() }
            // 模擬眼鏡測試：-autoTap 自動按一下「這是什麼？」（走跟真人按鈕同一條路）
            if ProcessInfo.processInfo.arguments.contains("-autoTap"),
               case .idle = stage {
                // 等模擬眼鏡藍牙鏈路連上（開 app 後約 1～3 秒）再按，模擬真人看到畫面才按
                Task {
                    #if canImport(MWDATCore)
                    for _ in 0..<40 where !GlassesManager.shared.glassesAvailable {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                    #endif
                    startLook()
                }
            }
        }
        .sheet(isPresented: $showCamera) {
            CameraPicker { img in
                shot = img
                ask()
            }
        }
    }

    private var askButton: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 60)
            Button { startLook() } label: {
                VStack(spacing: 12) {
                    Image(systemName: "eye.fill")
                        .font(.system(size: 44, weight: .semibold)).foregroundStyle(.white)
                    Text("這是什麼？").font(Theme.display(20)).foregroundStyle(.white)
                }
                .frame(width: 200, height: 200)
                .background(Circle().fill(LinearGradient(colors: [Color(hex: 0x6366F1), Color(hex: 0x38BDF8)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing)))
                .shadow(color: Color(hex: 0x6366F1).opacity(0.4), radius: 24, y: 8)
            }
            .buttonStyle(.plain)
            Text("盯著眼前的東西按一下——一棟樓、一道菜、一個招牌，克拉扣看你所看直接答")
                .font(Theme.body(13)).foregroundStyle(Theme.inkDim(scheme))
                .multilineTextAlignment(.center)
        }
    }

    private var thinking: some View {
        VStack(spacing: 14) {
            if let shot {
                Image(uiImage: shot).resizable().scaledToFit()
                    .frame(maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            ProgressView().controlSize(.large)
            Text("克拉扣看著呢…").font(Theme.title(15)).foregroundStyle(Theme.ink(scheme))
        }
        .padding(.top, 60)
    }

    private func answerCard(_ text: String) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "eye.fill").foregroundStyle(Color(hex: 0x6366F1))
                Text("你看到的是").font(Theme.label(13)).foregroundStyle(Theme.inkDim(scheme))
                Spacer()
            }
            Text(text)
                .font(Theme.title(17)).foregroundStyle(Theme.ink(scheme))
                .lineSpacing(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.surface(scheme)))

            Button { stage = .idle; shot = nil } label: {
                Label("再問一個", systemImage: "arrow.counterclockwise")
                    .font(Theme.title(14)).foregroundStyle(Theme.ink(scheme))
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface(scheme)))
            }
            .buttonStyle(.plain)

            if !AppConfig.hasRelayKey {
                Text("示範問答；連線後看什麼問什麼").font(Theme.body(11)).foregroundStyle(Theme.inkDim(scheme))
            }
        }
    }

    /// 「這是什麼？」按鈕：眼鏡在線＝用眼鏡鏡頭拍；否則手機相機；都沒有（模擬器）＝示範
    private func startLook() {
        #if canImport(MWDATCore)
        if GlassesManager.shared.glassesAvailable {
            GlassesMock.log("look: 眼鏡在線→用眼鏡拍照")
            Task {
                do {
                    let data = try await GlassesManager.shared.capturePhoto()
                    GlassesMock.log("look: 眼鏡拍照 OK \(data.count)B")
                    if let img = UIImage(data: data) { shot = img; ask(); return }
                    GlassesMock.log("look: 照片解不開")
                } catch {
                    GlassesMock.log("look: 眼鏡拍照 FAIL \(error)")
                }
                if UIImagePickerController.isSourceTypeAvailable(.camera) { showCamera = true } else { ask() }
            }
            return
        }
        #endif
        GlassesMock.log("look: 眼鏡不在線→手機相機/示範")
        if UIImagePickerController.isSourceTypeAvailable(.camera) { showCamera = true }
        else { ask() }
    }

    private func ask() {
        stage = .thinking
        Task {
            var answer = demoAnswer
            if AppConfig.hasRelayKey, let jpeg = shot?.jpegData(compressionQuality: 0.7) {
                let relay = RelayClient(authKey: AppConfig.authKey)
                // 照片綁問題同一單（kind=photo），克拉扣看著圖答
                if let qid = try? await relay.askPhoto(jpeg, text: "看著問：照片裡是什麼？兩三句講重點，像導遊在耳邊講。"),
                   let ans = await relay.pollAnswer(id: qid) {
                    answer = ans
                }
            } else {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            stage = .done(answer)
            #if canImport(MWDATCore)
            // 畫面在鏡片不在手機（董事長 2026-09-03 核心要求）：答案直接浮上鏡片
            // （11/23 修：舊碼這段只在有金鑰分支、又被 connected 擋，實際上從沒上過鏡）
            if GlassesManager.shared.glassesAvailable {
                do {
                    try await GlassesManager.shared.showText(title: "你看到的是", body: answer)
                    GlassesMock.log("look: 上鏡 OK")
                    await GlassesMock.shot("look_lens")
                } catch {
                    GlassesMock.log("look: 上鏡 FAIL \(error)")
                    await GlassesMock.shot("look_lens_fail")
                }
            }
            #endif
        }
    }
}
