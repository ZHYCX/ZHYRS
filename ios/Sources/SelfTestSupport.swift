import Foundation
import UIKit
import SwiftUI

/// 仅通过显式命令行参数触发的自测辅助（正常用户启动完全不会执行）
enum VSRReleaseSelfTest {
    @MainActor
    static func runIfRequested() async -> Bool {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-selftest_interp"), idx + 1 < args.count {
            final class Box { var measured = 0.0, src = 0.0, dst = 0.0; var n = 0 }
            final class LogBox { var lines: [String] = [] }
            let lb = LogBox()
            let b = Box()
            let inPath = args[idx + 1]
            let outPath = args.firstIndex(of: "-selftest_out").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
                ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("selftest_interp_out.mp4").path
            let outURL = URL(fileURLWithPath: outPath)
            try? FileManager.default.removeItem(at: outURL)
            let eng = FrameInterpolator()
            let maxDurSelf: Double = args.firstIndex(of: "-selftest_maxdur").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 3.0
            do {
                try await eng.run(input: URL(fileURLWithPath: inPath), output: outURL, factor: 2, maxDuration: maxDurSelf,
                                  flowAccuracy: .medium, motionStrength: 1.0, targetFPSOverride: 60, targetShortEdge: 0,
                                  onMeta: { m in b.src = m.sourceFPS; b.dst = m.targetFPS },
                                  onStage: { _ in }, onLog: { print("[SELFTEST_LOG]", $0); lb.lines.append($0) },
                                  onProgress: { _, _, _, _ in }, onPreview: { _ in },
                                  onOutputStats: { fps, n in b.measured = fps; b.n = n })
                let rep: [String: Any] = ["ok": true, "sourceFPS": b.src, "targetFPS": b.dst, "measuredFPS": b.measured, "outFrames": b.n, "dupRemoved": eng.lastDupFramesRemoved, "output": outURL.path]
                try JSONSerialization.data(withJSONObject: rep).write(to: URL(fileURLWithPath: outPath + ".json"))
                try? lb.lines.joined(separator: "\n").write(toFile: outPath + ".log", atomically: true, encoding: .utf8)
            } catch {
                let rep: [String: Any] = ["ok": false, "error": error.localizedDescription]
                if let d = try? JSONSerialization.data(withJSONObject: rep) { try? d.write(to: URL(fileURLWithPath: outPath + ".json")) }
            }
            return true
        }
        if args.contains("-openSheetTest") {
            struct SheetHost: View {
                @State var show = true
                var body: some View {
                    Color.white.onAppear { NSLog("[SelfTest] SheetHost onAppear") }
                        .sheet(isPresented: $show) {
                            AlbumPickerSheet(kind: .video, isPresented: $show,
                                             onStart: {}, onProgress: { _ in },
                                             onResult: { _ in NSLog("[SelfTest] sheet result") })
                                .ignoresSafeArea()
                        }
                }
            }
            try? await Task.sleep(nanoseconds: 600_000_000)
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            if let root = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow })?.rootViewController {
                root.present(UIHostingController(rootView: SheetHost()), animated: false)
                NSLog("[SelfTest] presented UIHostingController for SheetHost")
            }
            return true
        }
        if args.contains("-openAlbumTest") {
            try? await Task.sleep(nanoseconds: 600_000_000)
            let t0 = Date()
            AlbumMediaPicker.present(
                kind: .video,
                onStart: { NSLog("[SelfTest] album onStart") },
                onProgress: { _ in },
                onCancel: { NSLog("[SelfTest] album onCancel") },
                onResult: { _ in }
            )
            NSLog("[SelfTest] album present invoked in %.4fs", Date().timeIntervalSince(t0))
            return true
        }
        if let rIdx = args.firstIndex(of: "-selftest_replace"), rIdx + 1 < args.count {
            let videoPath = args[rIdx + 1]
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            var rep: [String: Any] = [:]

            func runLoader(kind: AlbumMediaKind, url: URL) async -> Result<AlbumPickedFile, Error> {
                await withCheckedContinuation { cont in
                    // 模拟相册导出的文件型 NSItemProvider（原地读取不可用 → 自动走 loadFileRepresentation 兜底）
                    let provider = NSItemProvider()
                    let srcURL = url
                    provider.registerFileRepresentation(forTypeIdentifier: kind.utType.identifier, fileOptions: [], visibility: .all) { completion in
                        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("prov_\(UUID().uuidString).\(srcURL.pathExtension)")
                        do {
                            try FileManager.default.copyItem(at: srcURL, to: tmp)
                            completion(tmp, false, nil)
                        } catch {
                            completion(nil, false, error)
                        }
                        return nil
                    }
                    // 内层函数退出后外部没有任何引用指向 loader，完全模拟 sheet Coordinator 销毁场景
                    func startAndDrop() {
                        let l = AlbumItemLoader(kind: kind, onProgress: { _ in }, completion: { res in cont.resume(returning: res) })
                        l.start(with: provider)
                    }
                    startAndDrop()
                }
            }

            // 1) 视频 A、B 连续选择，且选择器 owner 立即释放
            let aVideo = docs.appendingPathComponent("IMG_Alpha_1001.mov")
            let bVideo = docs.appendingPathComponent("IMG_Bravo_2002.mov")
            for u in [aVideo, bVideo] { try? FileManager.default.removeItem(at: u) }
            try? FileManager.default.copyItem(atPath: videoPath, toPath: aVideo.path)
            try? FileManager.default.copyItem(atPath: videoPath, toPath: bVideo.path)

            let resA = await runLoader(kind: .video, url: aVideo)
            let resB = await runLoader(kind: .video, url: bVideo)
            if case .success(let pa) = resA, case .success(let pb) = resB {
                rep["videoLoaderAOK"] = FileManager.default.fileExists(atPath: pa.url.path)
                rep["videoLoaderBOK"] = FileManager.default.fileExists(atPath: pb.url.path)
                rep["videoDistinctURLs"] = pa.url.path != pb.url.path
                rep["videoOriginalNames"] = "\(pa.originalName) | \(pb.originalName)"
            } else {
                rep["videoLoaderAOK"] = false
                rep["videoLoaderBOK"] = false
            }

            // 2) 模拟主视图模型：原本选了 A，再选 B 后 inputURL / 标题 / 持久化全部变成 B
            let vm = await MainActor.run { VideoSRViewModel() }
            if case .success(let pa) = resA, case .success(let pb) = resB {
                await MainActor.run { vm.finishPickedVideoImport(.success(pa)) }
                let afterA = await MainActor.run { vm.inputURL?.path ?? "" }
                await MainActor.run { vm.finishPickedVideoImport(.success(pb)) }
                let afterB = await MainActor.run { vm.inputURL?.path ?? "" }
                let titleB = await MainActor.run { vm.inputTitle }
                rep["vmReplacedInput"] = (afterA != afterB) && afterB == pb.url.path
                rep["vmTitleUpdated"] = (titleB == pb.originalName && titleB != pa.originalName)
                rep["vmPersistedNewPath"] = UserDefaults.standard.string(forKey: "vsr_last_input_abs") == pb.url.path
            } else {
                rep["vmReplacedInput"] = false
            }

            // 3) 图片：先红图 A 再蓝图 B，解码结果与像素颜色必须是新的蓝图 B
            let redURL = docs.appendingPathComponent("Photo_Red_AAAA.png")
            let blueURL = docs.appendingPathComponent("Photo_Blue_BBBB.png")
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
            let redImg = renderer.image { ctx in UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64)) }
            let blueImg = renderer.image { ctx in UIColor.blue.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64)) }
            try? redImg.pngData()?.write(to: redURL)
            try? blueImg.pngData()?.write(to: blueURL)

            let imgA = await runLoader(kind: .image, url: redURL)
            let imgB = await runLoader(kind: .image, url: blueURL)
            if case .success(let ia) = imgA, case .success(let ib) = imgB {
                let decodedB = try? ImageUpscaler.loadImage(from: ib.url, maxPixel: 2048)
                var isBlue = false
                // 绘制到固定 RGBA 上下文取像素颜色断言为蓝色
                if let cg = decodedB?.cg {
                    var px = [UInt8](repeating: 0, count: 4)
                    let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                        space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                    ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    isBlue = Int(px[2]) > 200 && Int(px[0]) < 50
                }
                rep["imageLoaderDistinct"] = ia.url.path != ib.url.path
                rep["imageBDecodedIsBlue"] = isBlue
                rep["imageBName"] = ib.originalName
            } else {
                rep["imageLoaderDistinct"] = false
                rep["imageBDecodedIsBlue"] = false
            }

            if let d = try? JSONSerialization.data(withJSONObject: rep, options: [.prettyPrinted, .sortedKeys]) {
                try? d.write(to: docs.appendingPathComponent("selftest_replace.json"))
                NSLog("[SelfTestReplace] DONE\n\(String(data: d, encoding: .utf8) ?? "")")
            }
            return true
        }

        guard let idx = args.firstIndex(of: "-selftest_v121"), idx + 2 < args.count else { return false }
        let videoPath = args[idx + 1]
        let imgPath = args[idx + 2]
        var report: [String: Any] = [:]
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let outDir = docs.appendingPathComponent("VideoSR", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        func leftovers() -> [String] {
            let all = (try? FileManager.default.contentsOfDirectory(at: outDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            return all.filter {
                $0.lastPathComponent.hasSuffix(".part.mp4") ||
                ($0.lastPathComponent.lowercased().hasSuffix(".mp4") && (((try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int64) ?? 0) == 0))
            }.map { $0.lastPathComponent }
        }

        // 0) 清理函数逻辑与取消分类校验
        report["systemExpiredNotUserCancel"] = !TaskLifecycleCenter.isUserCancellation(TaskLifecycleError.systemExpired)
        report["cancellationIsUserCancel"] = TaskLifecycleCenter.isUserCancellation(CancellationError())

        // 1) 视频超分完整跑通
        let spec = SRModelSpec.defaultModel
        report["defaultModelIsLightweight"] = (SRModelSpec.defaultModel.id == "general-4x")

        // 双线性缩小正确性（4x4 纯色/渐变 → 2x2）
        var srcPix = [UInt8](repeating: 0, count: 4 * 4 * 4)
        for yy in 0..<4 { for xx in 0..<4 {
            let base = (yy * 4 + xx) * 4
            srcPix[base] = UInt8(xx * 60); srcPix[base+1] = UInt8(yy * 60)
            srcPix[base+2] = 128; srcPix[base+3] = 255
        } }
        var dstPix = [UInt8](repeating: 0, count: 2 * 2 * 4)
        srcPix.withUnsafeBufferPointer { sb in
            VideoEngine.downscaleBGRA(src: sb.baseAddress!, srcW: 4, srcH: 4, srcBpr: 16, dst: &dstPix, dstW: 2, dstH: 2)
        }
        // dst (0,0) maps to src center (0.25, 0.25) → R ≈ 15, G ≈ 15
        report["downscaleBilinearOK"] = abs(Int(dstPix[0]) - 30) <= 2 && abs(Int(dstPix[1]) - 30) <= 2 && dstPix[2] == 128
        let srOut = outDir.appendingPathComponent("selftest_v121_sr.mp4")
        try? FileManager.default.removeItem(at: srOut)
        do {
            let eng = VideoEngine()
            try await eng.run(input: URL(fileURLWithPath: videoPath), output: srOut, spec: spec,
                              maxDuration: 1.0, forceCPU: true, targetShortEdge: 192, softening: 0.35,
                              onMeta: { _ in }, onStage: { _ in }, onLog: { NSLog("[SelfTest-SR] \($0)") },
                              onProgress: { _ in }, onPreview: { _ in })
            let sz = (try? FileManager.default.attributesOfItem(atPath: srOut.path)[.size] as? Int64) ?? 0
            report["srFullOK"] = sz > 0
            report["srFullBytes"] = sz
        } catch {
            report["srFullOK"] = false
            report["srFullError"] = error.localizedDescription
        }

        // 2) 视频超分中途取消 → 无 0 字节文件、无 .part 残留
        let cancelOut = outDir.appendingPathComponent("selftest_cancel_sr.mp4")
        try? FileManager.default.removeItem(at: cancelOut)
        let cancelEng = VideoEngine()
        let cancelTask = Task {
            try await cancelEng.run(input: URL(fileURLWithPath: videoPath), output: cancelOut, spec: spec,
                                    maxDuration: 3.0, forceCPU: true, targetShortEdge: 480, softening: 0.35,
                                    onMeta: { _ in }, onStage: { _ in }, onLog: { _ in },
                                    onProgress: { _ in }, onPreview: { _ in })
        }
        try? await Task.sleep(nanoseconds: 900_000_000)
        cancelEng.cancel()
        do { try await cancelTask.value } catch { report["cancelThrewExpected"] = true }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let cancelFileExists = FileManager.default.fileExists(atPath: cancelOut.path)
        let cancelSize = cancelFileExists ? ((try? FileManager.default.attributesOfItem(atPath: cancelOut.path)[.size] as? Int64) ?? 0) : -1
        report["cancelNoPartialOutput"] = !cancelFileExists || cancelSize > 0
        report["leftoversAfterCancel"] = leftovers()

        // 3) 补帧完整跑通
        let interpOut = outDir.appendingPathComponent("selftest_v121_interp.mp4")
        try? FileManager.default.removeItem(at: interpOut)
        do {
            try await FrameInterpolator().run(input: URL(fileURLWithPath: videoPath), output: interpOut,
                                              factor: 2, maxDuration: 0.6,
                                              onMeta: { _ in }, onStage: { _ in }, onLog: { _ in },
                                              onProgress: { _, _, _, _ in }, onPreview: { _ in })
            let sz = (try? FileManager.default.attributesOfItem(atPath: interpOut.path)[.size] as? Int64) ?? 0
            report["interpFullOK"] = sz > 0
            report["interpBytes"] = sz
        } catch {
            report["interpFullOK"] = false
            report["interpError"] = error.localizedDescription
        }

        // 4) 图片无损放大 + 柔化跑通
        do {
            let r = try await ImageUpscaler().upscale(imageURL: URL(fileURLWithPath: imgPath), spec: spec,
                                                     mult: 2, forceCPU: true, softening: 0.35,
                                                     cancelToken: nil, onProgress: nil)
            let sz = (try? FileManager.default.attributesOfItem(atPath: r.outputURL.path)[.size] as? Int64) ?? 0
            report["imageOK"] = sz > 0
            report["imageOut"] = "\(r.outW)x\(r.outH)"
            report["imageBytes"] = sz
        } catch {
            report["imageOK"] = false
            report["imageError"] = error.localizedDescription
        }

        report["leftoversFinal"] = leftovers()
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: docs.appendingPathComponent("selftest_v121.json"))
            NSLog("[SelfTest] DONE \n\(String(data: data, encoding: .utf8) ?? "")")
        }
        return true
    }
}
