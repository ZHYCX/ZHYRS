import SwiftUI
import AVKit

/// 预览框内嵌播放器：支持直接播放超分成片（未生成时播放原素材），带系统播放控制与全屏入口
struct VideoPreviewPanel: View {
    let url: URL?
    let badge: String
    let height: CGFloat
    var onExpand: () -> Void

    @State private var player: AVPlayer?
    @State private var loopObserver: NSObjectProtocol?

    var body: some View {
        ZStack {
            Color.black
            if let player = player, url != nil {
                VideoPlayer(player: player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "play.rectangle")
                        .font(.title2)
                        .foregroundColor(.white.opacity(0.6))
                    Text("暂无可播放的视频")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.65))
                }
            }

            VStack {
                HStack {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.black.opacity(0.65)))
                    Spacer()
                    Button(action: onExpand) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.black.opacity(0.6)))
                    }
                    .buttonStyle(CleanPressStyle())
                    .disabled(url == nil)
                    .accessibilityLabel("全屏播放")
                }
                Spacer()
            }
            .padding(10)
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onAppear { preparePlayer() }
        .onChange(of: url) { _, _ in preparePlayer() }
        .onDisappear {
            player?.pause()
            if let obs = loopObserver { NotificationCenter.default.removeObserver(obs); loopObserver = nil }
        }
    }

    private func preparePlayer() {
        guard let u = url else {
            player?.pause()
            player = nil
            return
        }
        if let existing = player, let current = existing.currentItem?.asset as? AVURLAsset, current.url == u {
            return
        }
        player?.pause()
        let p = AVPlayer(url: u)
        p.actionAtItemEnd = .none
        // 循环播放便于连续观察成片细节（切换视频时释放旧观察者）
        if let old = loopObserver { NotificationCenter.default.removeObserver(old) }
        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: p.currentItem,
            queue: .main
        ) { [weak p] _ in
            Task { @MainActor in
                p?.seek(to: .zero)
                p?.play()
            }
        }
        player = p
        p.play()
    }
}

/// 全屏预览弹窗：视频模式全屏播放成片/原片，对比模式全屏拖动拉杆与捏合放大
struct PreviewFullScreenSheet: View {
    let mode: Int
    let videoURL: URL?
    let videoBadge: String
    let orig: UIImage?
    let sr: UIImage?
    let leftTitle: String
    let rightTitle: String
    let title: String

    @Environment(\.dismiss) private var dismiss
    @State private var fullPlayer: AVPlayer?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if mode == 2 {
                    if let fullPlayer = fullPlayer, videoURL != nil {
                        VideoPlayer(player: fullPlayer)
                            .ignoresSafeArea(edges: .bottom)
                    } else {
                        Text("暂无可播放视频").foregroundColor(.white.opacity(0.7))
                    }
                } else {
                    GeometryReader { geo in
                        VStack {
                            BeforeAfterCompareView(
                                orig: orig, sr: sr,
                                leftTitle: leftTitle, rightTitle: rightTitle,
                                height: max(190, geo.size.height - 108)
                            )
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                        .padding(.horizontal, 6)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        fullPlayer?.pause()
                        dismiss()
                    }
                    .tint(.white)
                }
            }
            .toolbarBackground(Color.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .onAppear {
            if mode == 2, let u = videoURL {
                let p = AVPlayer(url: u)
                fullPlayer = p
                p.play()
            }
        }
        .onDisappear { fullPlayer?.pause() }
    }
}
