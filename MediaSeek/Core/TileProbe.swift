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
/// 做什么:把候选图切成 3×3 块(TileGeometry),每块单独过 SigLIP 图像塔,记下每块对各条提示语的
/// 分数、各块嵌图耗时、整图重算分(与库里的整图分对拍,验证这条链路与索引时一致)。
///
/// 批168(3 (27) 装机数据之后的延伸):①每块除了中文原词,再对各个英文标签键提示语打分
/// (汽车 → car / automobile / vehicle)及其中文名——3 (27) 发现:纯白块对任何词都是 0.040,带中文文字的
/// 块普遍 0.10~0.127(旅游 App 截图九块全是,却没有汽车),真海滩照片对「汽车」只有 0.06~0.08:
/// 中文提示语和截图里的中文字「文字对文字」就挺像,把分数整体抬高了;英文提示语压不压得住这种抬升、
/// 「vehicle」认不认自行车(用户口径:鹈鹕骑自行车算车,可它那块对「汽车」只有 0.121),都要量。
/// ②空白块不嵌图(TileGeometry.blankStats),省时间。
///
/// 批169(3 (28) 装机数据之后的第三轮):字族——与原词同一个尾字的中文名各问一条(搜「汽车」时问
/// 自行车 / 摩托车 / 公交车 / 卡车 / 火车…短名在前,共 30 条)。3 (28) 实测:英文提示语压不住截图的抬升(无汽车
/// 截图对 car 的最高块 0.132,有汽车的 0.139),vehicle 不认自行车(鹈鹕块 0.099,低于无汽车截图的 0.119);
/// 中文「汽车」这条倒分得开(真汽车 0.152~0.167、有汽车缩略图的截图 0.143、无汽车截图 ≤0.127)。
/// 用户口径是「鹈鹕骑自行车就是车」,所以要直接问「自行车」。另加族里牌命中最多的两个名字各两张带牌参照。
/// 3 (28) 实测每块嵌图独占时也是 166~167 毫秒,一张图约 1.7 秒——正式版不能在搜索路径上现算。
///
/// 怎么跑:搜索返回之后在后台任务里跑,不挡搜索;图像塔没挂就按需挂(冷启动约 13 秒);嵌图走
/// IndexingCoordinator.embedWithANERetry(与索引同一个 ANE 闸 + 一次超时重试),逐块串行;
/// 同一次进程里同一 (ref, 提示语组) 只量一次。链路与索引时一致:取图 → 缩到 320 → 嵌图(向量已归一化)→ 点积。
enum TileProbe {
    /// 与索引时整图的降采样同尺寸(IndexingCoordinator.downscaled(to: 320))
    static let tileSide = 320
    /// 取图上限:块要够 320 像素用,1536 够了(索引取 2048 是为了 OCR / 人脸)
    static let loadMaxPixel: CGFloat = 1536
    /// 一次搜索最多量几张(结果 + 被剔 + 参照 + 字族参照;批169 由 8 提到 14)
    static let maxTargets = 14
    /// 每个字族最多取几个名字的参照照片(按牌命中数排)
    static let familyRefNames = 2
    /// 每个族名取几张参照
    static let familyRefsPerName = 2
    /// 空白判定用的小缓冲边长(每块先缩成 probeSide×probeSide 再算标准差)
    static let probeSide = 16

    /// 一张要量的图。role 写进日志(结果 / 被剔 / 参照·词);db = 各词在库里的整图分数(键 = 提示语的 label,没有的不写)
    struct Target: Sendable {
        let key: String
        let role: String
        let db: [String: Float]
    }

    /// 一条提示语:label 写进日志(中文原词就是词本身;英文键形如「汽车·vehicle」)
    struct Prompt: Sendable {
        let label: String
        let query: String
    }

    /// 会话内的「量过 / 正在量」名单。值装进 final class 容器(与 IndexingCoordinator.Counter 同一种写法)
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var measured: Set<String> = []
        var running: Set<String> = []
    }
    private static let state = State()

    static func run(query: String, targets: [Target], prompts: [Prompt],
                    families: [(word: String, names: [String])] = [], store: VectorStore? = nil,
                    models: ModelManager, photo: PhotoLibraryService, siglip: SigLIPEmbedder) async {
        let signature = prompts.map { $0.label }.joined(separator: " ")
        guard !signature.isEmpty, !targets.isEmpty else { return }
        // 字族参照(批169):族里牌命中最多的两个名字,各取两张带牌照片——给族内各词的块分数一个参照带。
        // 在后台算(全表牌 × 族名逐个匹配),不占搜索
        var allTargets = targets
        if !families.isEmpty, let rows = try? store?.allPhotoLabels() {
            let known = Set(targets.map { $0.key })
            for fam in families {
                var hits: [(name: String, refs: [String])] = []
                for name in fam.names {
                    let tokens = QueryUnderstanding.labelTokens(name)
                    var refs: [String] = []
                    for r in rows where QueryUnderstanding.labelTokensMatchCount(tokens, r.title) > 0 {
                        refs.append(r.refKey)
                    }
                    if !refs.isEmpty { hits.append((name, refs)) }
                }
                for h in hits.sorted(by: { $0.refs.count > $1.refs.count }).prefix(familyRefNames) {
                    for ref in h.refs.prefix(familyRefsPerName) where !known.contains(ref) {
                        allTargets.append(Target(key: ref, role: "参照·\(h.name)", db: [:]))
                    }
                }
            }
        }
        var pending: [Target] = []
        state.lock.lock()
        for t in allTargets.prefix(maxTargets) {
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

        var qvecs: [(label: String, vec: [Float])] = []
        for p in prompts {
            if let v = try? siglip.embedQuery(p.query) { qvecs.append((p.label, v)) }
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
            format: "分块取证[%@] 开始 %d 张 %d 条提示语(塔等待 %.0fms)",
            query, pending.count, qvecs.count, towerWaitMs))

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
            var tileBlank: [Bool] = []
            var embedMs: [Double] = []
            for r in rects {
                let rect = CGRect(x: r.x, y: r.y, width: r.w, height: r.h)
                guard let tile = cg.cropping(to: rect) else {
                    tileVecs.append([])
                    tileBlank.append(false)
                    continue
                }
                // 空白块不嵌图(记 nil、日志写「空」)
                if TileGeometry.blankStats(smallBuffer(tile)).isBlank {
                    tileVecs.append([])
                    tileBlank.append(true)
                    continue
                }
                guard let small = IndexingCoordinator.downscaled(tile, to: tileSide) else {
                    tileVecs.append([])
                    tileBlank.append(false)
                    continue
                }
                let t0 = Date()
                if let v = try? await IndexingCoordinator.embedWithANERetry(siglip, small) {
                    embedMs.append(Date().timeIntervalSince(t0) * 1000)
                    tileVecs.append(v)
                } else {
                    tileVecs.append([])
                }
                tileBlank.append(false)
            }
            let blankCount = tileBlank.filter { $0 }.count
            IndexingCoordinator.DiagLog.shared.event(String(
                format: "分块取证[%@] %@ 截图标记=%@ 图=%dx%d 载图=%.0fms 块=%dx%d 空白块=%d",
                query, tag, isScreenshot ? "是" : "否", cg.width, cg.height, loadMs,
                TileGeometry.cols, TileGeometry.rows, blankCount))
            for q in qvecs {
                // 空块(空白或嵌图失败)记 nil;最高块与网格文本的算法在 TileGeometry 里(本机可测)
                let scores: [Float?] = tileVecs.map { $0.isEmpty ? nil : dot($0, q.vec) }
                let best = TileGeometry.bestTile(scores)
                let grid = TileGeometry.gridText(scores, blank: tileBlank, format: { String(format: "%.3f", $0) })
                let wholeText = wholeVec.map { String(format: "%.3f", dot($0, q.vec)) } ?? "-"
                let dbText = t.db[q.label].map { String(format: "(库%.3f)", $0) } ?? ""
                IndexingCoordinator.DiagLog.shared.event(String(
                    format: "分块取证[%@] %@ %@ 整图=%@%@ 块=[%@] 最优=块%d %.3f",
                    query, tag, q.label, wholeText, dbText, grid, best.index, best.score))
            }
            let avg = embedMs.isEmpty ? 0 : embedMs.reduce(0, +) / Double(embedMs.count)
            IndexingCoordinator.DiagLog.shared.event(String(
                format: "分块取证[%@] %@ 嵌图=均%.0fms 最慢%.0fms(%d块)",
                query, tag, avg, embedMs.max() ?? 0, embedMs.count))
        }
    }

    /// 把一块先缩成 probeSide×probeSide 的 RGBA 小缓冲(空白判定用;画法与 ImagePreprocess.normalizedNCHW 同式)
    private static func smallBuffer(_ image: CGImage) -> [UInt8] {
        let side = probeSide
        var buf = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(data: &buf, width: side, height: side,
                                  bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return buf
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        return vDSP.dot(a, b)
    }
}
