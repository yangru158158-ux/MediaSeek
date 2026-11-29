import Foundation
import CoreGraphics
import Photos
import Accelerate

/// 批167:「分块取证」——只记日志,不改搜索结果。用户 2026-11-29 在 A / B / C 里选了 C:
/// 「b 一个符合的结果变没了,这不符合实际……c 方案值得严密论证实施、增加调试信息,严密测试实施」。
///
/// 起因:3 (26) 的取证数据——语义:汽车 海滩 的 3 张结果都是拼贴截图,有汽车的那张「汽车」分
/// 0.137、没有汽车的那张 0.135;分数 / 名次 / 相对分 z 六个量上,该去掉的那张全不比该留的那张差。
/// 整张图交给图片模型只能得到「混合」分数,看不出「画面里有没有汽车」。
///
/// 做什么:把候选图切成 3×3 块(TileGeometry),每块单独过 SigLIP 图像塔,记下每块对各个词的
/// 分数、各块嵌图耗时、整图重算分(与库里的整图分对拍,验证这条链路与索引时一致)。先回答两件事:
/// ①分块能不能把「有 / 没有」分开;②每块嵌图要多少时间(决定正式做法是索引时预算、还是搜索时现算)。
///
/// 怎么跑:搜索返回之后在后台任务里跑,不挡搜索;图像塔没挂就按需挂(冷启动约 14 秒);嵌图走
/// IndexingCoordinator.embedWithANERetry(与索引同一个 ANE 闸 + 一次超时重试),逐块串行,不与索引抢;
/// 同一次进程里同一个 (ref, 词组) 只量一次。链路与索引时一致:取图 → 缩到 320 → 嵌图(向量已归一化)→ 点积。
enum TileProbe {
    /// 与索引时整图的降采样同尺寸(IndexingCoordinator.downscaled(to: 320))
    static let tileSide = 320
    /// 取图上限:块要够 320 像素用,1536 够了(索引取 2048 是为了 OCR / 人脸)
    static let loadMaxPixel: CGFloat = 1536
    /// 一次搜索最多量几张(结果 + 被剔 + 参照)
    static let maxTargets = 8

    /// 一张要量的图。role 写进日志(结果 / 被剔 / 参照·词);db = 各词在库里的整图分数(没有的词不写)
    struct Target: Sendable {
        let key: String
        let role: String
        let db: [String: Float]
    }

    /// 会话内的「量过 / 正在量」名单。值装进 final class 容器(与 IndexingCoordinator.Counter 同一种写法)
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var measured: Set<String> = []
        var running: Set<String> = []
    }
    private static let state = State()

    static func run(query: String, targets: [Target], words: [(word: String, query: String)],
                    models: ModelManager, photo: PhotoLibraryService, siglip: SigLIPEmbedder) async {
        let signature = words.map { $0.word }.joined(separator: " ")
        guard !signature.isEmpty, !targets.isEmpty else { return }
        var pending: [Target] = []
        state.lock.lock()
        for t in targets.prefix(maxTargets) {
            let k = t.key + "|" + signature
            if !state.measured.contains(k), !state.running.contains(k) {
                state.running.insert(k)
                pending.append(t)
            }
        }
        state.lock.unlock()
        guard !pending.isEmpty else { return }
        defer {
            state.lock.lock()
            for t in pending {
                let k = t.key + "|" + signature
                state.running.remove(k)
                state.measured.insert(k)
            }
            state.lock.unlock()
        }

        var qvecs: [(word: String, vec: [Float])] = []
        for w in words {
            if let v = try? siglip.embedQuery(w.query) { qvecs.append((w.word, v)) }
        }
        guard !qvecs.isEmpty else {
            IndexingCoordinator.DiagLog.shared.event("分块取证[\(query)] 查询向量取不到,跳过")
            return
        }
        // 图像塔:没挂就按需挂(后台等,不挡搜索——搜索早已返回)
        let tTower = Date()
        guard await models.ensureImageTower() else {
            IndexingCoordinator.DiagLog.shared.event(String(
                format: "分块取证[%@] 图像塔未就绪(等了 %.0fms),跳过 %d 张",
                query, Date().timeIntervalSince(tTower) * 1000, pending.count))
            return
        }
        let towerWaitMs = Date().timeIntervalSince(tTower) * 1000
        IndexingCoordinator.DiagLog.shared.event(String(
            format: "分块取证[%@] 开始 %d 张(塔等待 %.0fms)", query, pending.count, towerWaitMs))

        for t in pending {
            if Task.isCancelled { break }
            let tag = "\(t.role) \(t.key.prefix(8))"
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [t.key], options: nil).firstObject else {
                IndexingCoordinator.DiagLog.shared.event("分块取证[\(query)] \(tag) 取不到相册资产,跳过")
                continue
            }
            let tLoad = Date()
            guard let cg = try? await photo.image(for: asset, maxPixel: loadMaxPixel) else {
                IndexingCoordinator.DiagLog.shared.event("分块取证[\(query)] \(tag) 取图失败,跳过")
                continue
            }
            let loadMs = Date().timeIntervalSince(tLoad) * 1000
            let rects = TileGeometry.tiles(width: cg.width, height: cg.height)
            guard rects.count == TileGeometry.rows * TileGeometry.cols else {
                IndexingCoordinator.DiagLog.shared.event(String(
                    format: "分块取证[%@] %@ 图 %dx%d 太小切不出 %d 块,跳过",
                    query, tag, cg.width, cg.height, TileGeometry.rows * TileGeometry.cols))
                continue
            }
            let isScreenshot = asset.mediaSubtypes.contains(.photoScreenshot)

            // 整图重算:与库里的向量对拍——两边是同一条链路(取图 → 320 → 嵌图),分数应当接近
            var wholeVec: [Float]? = nil
            if let whole = IndexingCoordinator.downscaled(cg, to: tileSide) {
                wholeVec = try? await IndexingCoordinator.embedWithANERetry(siglip, whole)
            }
            var tileVecs: [[Float]] = []
            var embedMs: [Double] = []
            for r in rects {
                let rect = CGRect(x: r.x, y: r.y, width: r.w, height: r.h)
                guard let tile = cg.cropping(to: rect),
                      let small = IndexingCoordinator.downscaled(tile, to: tileSide) else {
                    tileVecs.append([])
                    continue
                }
                let t0 = Date()
                if let v = try? await IndexingCoordinator.embedWithANERetry(siglip, small) {
                    embedMs.append(Date().timeIntervalSince(t0) * 1000)
                    tileVecs.append(v)
                } else {
                    tileVecs.append([])
                }
            }
            IndexingCoordinator.DiagLog.shared.event(String(
                format: "分块取证[%@] %@ 截图标记=%@ 图=%dx%d 载图=%.0fms 块=%dx%d",
                query, tag, isScreenshot ? "是" : "否", cg.width, cg.height, loadMs,
                TileGeometry.cols, TileGeometry.rows))
            for q in qvecs {
                // 空块(嵌图失败)记 nil;最高块与网格文本的算法在 TileGeometry 里(本机可测)
                let scores: [Float?] = tileVecs.map { $0.isEmpty ? nil : dot($0, q.vec) }
                let best = TileGeometry.bestTile(scores)
                let grid = TileGeometry.gridText(scores, format: { String(format: "%.3f", $0) })
                let wholeText = wholeVec.map { String(format: "%.3f", dot($0, q.vec)) } ?? "-"
                let dbText = t.db[q.word].map { String(format: "(库%.3f)", $0) } ?? ""
                IndexingCoordinator.DiagLog.shared.event(String(
                    format: "分块取证[%@] %@ %@ 整图=%@%@ 块=[%@] 最优=块%d %.3f",
                    query, tag, q.word, wholeText, dbText, grid, best.index, best.score))
            }
            let avg = embedMs.isEmpty ? 0 : embedMs.reduce(0, +) / Double(embedMs.count)
            IndexingCoordinator.DiagLog.shared.event(String(
                format: "分块取证[%@] %@ 嵌图=均%.0fms 最慢%.0fms(%d块)",
                query, tag, avg, embedMs.max() ?? 0, embedMs.count))
        }
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        return vDSP.dot(a, b)
    }
}
