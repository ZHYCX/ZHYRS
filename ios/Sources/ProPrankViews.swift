import SwiftUI

/// 顶栏品牌字：解锁 Pro 彩蛋后自动切换为 ZHYRsPro（@AppStorage 跨页面实时联动）
struct ZhyrsBrandText: View {
    @AppStorage("pro_unlocked") private var proUnlocked = false
    var body: some View {
        Text(proUnlocked ? "ZHYRsPro" : "ZHYRS")
            .font(.system(size: 30, weight: .bold))
    }
}

/// 解锁 Pro 恶作剧半屏弹窗：一本正经报价 → 假收银台轮播 → 揭晓玩笑并立即自动解锁
struct ProPrankSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("pro_unlocked") private var proUnlocked = false
    @State private var phase = 0 // 0 报价, 1 假支付, 2 揭晓
    @State private var payStep = 0
    @State private var progress = 0.08

    private let payMessages = [
        "正在连接收银台…",
        "正在核对你的钱包余额…",
        "余额查询结果：¥0.00",
        "正在尝试刷老板的脸…",
        "刷脸失败，老板正在开会…"
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if phase == 0 {
                Text("开通 ZHYRS Pro").font(.title3.weight(.bold))
                VStack(alignment: .leading, spacing: 5) {
                    Text("· 超分画质肉眼可见地变强").font(.subheadline)
                    Text("· 补帧丝滑到隔壁小孩馋哭").font(.subheadline)
                    Text("· 专属尊贵感（心理作用为主）").font(.subheadline)
                }
                HStack {
                    Text("原价 ¥648.00/年").strikethrough().foregroundColor(.secondary).font(.subheadline)
                    Spacer()
                    Text("限时 ¥0.00").font(.headline).foregroundColor(.primary)
                }
                HStack(spacing: 10) {
                    Button("再看看") { dismiss() }
                        .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).frame(height: 44)
                        .buttonStyle(CleanPressStyle()).cleanLiquidButton()
                    Button("立即开通（¥0）") { startFakePay() }
                        .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).frame(height: 44)
                        .buttonStyle(CleanPressStyle()).vsrApplePrimaryGlass(enabled: true)
                }
            } else if phase == 1 {
                Text("正在安全支付…").font(.title3.weight(.bold))
                Text(payMessages[min(payStep, payMessages.count - 1)]).font(.subheadline)
                ProgressView(value: progress).tint(.primary)
            } else {
                Text("😜 哈哈，骗你的！").font(.title3.weight(.bold))
                Text("其实根本不用付钱，PRO 已经悄悄帮你自动解锁啦！\n软件名也已升级为 ZHYRsPro，尽情白嫖吧 ✨")
                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                Button {
                    dismiss()
                } label: {
                    Text("老板大气！").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).frame(height: 36)
                }
                .buttonStyle(CleanPressStyle()).vsrApplePrimaryGlass(enabled: true)
            }
            Spacer(minLength: 0)
        }
        .padding(22)
        .presentationDetents([.height(370)])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(phase == 1)
    }

    private func startFakePay() {
        phase = 1
        payStep = 0
        progress = 0.1
        Task { @MainActor in
            for i in 0..<payMessages.count {
                try? await Task.sleep(nanoseconds: 460_000_000)
                if Task.isCancelled { return }
                payStep = i + 1
                progress = Double(15 + i * 20) / 100.0
            }
            // 揭晓玩笑的同时自动解锁并永久写入
            proUnlocked = true
            UserDefaults.standard.synchronize()
            phase = 2
        }
    }
}
