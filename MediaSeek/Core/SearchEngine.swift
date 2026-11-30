import Foundation
import Photos
import CoreLocation

enum SearchScope: String, CaseIterable, Identifiable {
    case all = "全部"
    case photo = "照片"
    case video = "视频"
    case file = "文件"
    var id: String { rawValue }
}

enum SearchTarget {
    case asset(PHAsset)        // 按 mediaType 区分照片/视频
    case file(ImportedFile)
}

struct DisplayHit: Identifiable {
    let id: String
    let refKey: String
    let target: SearchTarget
    let kind: ItemKind
    let title: String
    let score: Float
    let date: Date?
    let color: String?
}

/// 检索:查询同时嵌入 SigLIP 空间(查图/查视频)与 EmbeddingGemma 空间
/// (查文件、文本块、照片标签),合并去重后按相似度排序。
/// 一次搜索的完整产出:全部命中 + 文字命中集合(供 全部/文字/语义 三维度切换)
/// + 已应用的时间/地点标签(展示用)
struct SearchOutcome {
    let hits: [DisplayHit]
    let textIDs: Set<String>
    let timeLabel: String?
    let placeLabel: String?
    /// 批96:AND 契约显式化——零命中词被 combine 静默丢弃时的点名提示
    /// (「『XX』全网无命中,已从同时匹配中忽略」);nil=无。带默认值,
    /// 既有构造点零改动
    var note: String? = nil
    static let empty = SearchOutcome(hits: [], textIDs: [], timeLabel: nil, placeLabel: nil)
}

final class SearchEngine {
    private let store: VectorStore
    private let models: ModelManager
    private let photo: PhotoLibraryService
    private let imports: ImportLibrary

    /// 空结果诊断:本次查询在全库的最高原始语义分(百分数展示用);
    /// 有结果或语义通道未参与时为 nil
    private(set) var lastSemanticTopScore: Float?

    init(store: VectorStore, models: ModelManager, photo: PhotoLibraryService, imports: ImportLibrary) {
        self.store = store
        self.models = models
        self.photo = photo
        self.imports = imports
    }

    // MARK: - 相对分(批153 起是设置页的实验开关;批156 起默认打开,用户:「默认值开着就好」)

    /// 开关:设置页「视觉相对分」。UserDefaults 里没有这个键时为开(批156)。依据=3 (14)~(16)
    /// 装机,用户确认「多出来结果是对的」「搜鱼已经过滤掉了不相关视频」
    static var relativeScoreEnabled: Bool {
        UserDefaults.standard.object(forKey: "relativeScoreEnabled") as? Bool ?? true
    }
    /// 相对分线 z = (查询分 − 该照片对 66 个参照分的均值) / 标准差:
    /// 批152 装机数据上汇总精度 86% / 召回 20.1% 的点(现行绝对分线 83% / 4.7%)
    private static let relativeZ: Float = 2.90
    /// 只凭分数进场的视频帧要过的相对分线(批155):批154 的 v3 装机数据(1062 帧 / 357 个视频)
    /// ——现行视频线(绝对分 ≥ 0.15×gate)放进 496 个「词×视频」,其中有一个视频被 32 个词
    /// 放进、8 个视频被 10 个以上的词放进(万金油帧);加这道闸后单个视频最多被 2 个词放进,
    /// 放进 156 个。搜 鱼:保住水族馆那个视频(z 2.45),挡掉 3 个无关的(z ≤ 1.04);照片线
    /// 2.9 会把它也挡掉,故取低一档。主题类词在视频上的牌精度:z≥2.4 为 49%,现行线 45%
    private static let relativeFrameZ: Float = 2.4
    /// 参照词向量的缓存;owner = 生成它的 SigLIPEmbedder 实例(换模型即失效重算)
    private let relRefLock = NSLock()
    private var relRefCache: (owner: ObjectIdentifier, rows: [Float])?

    /// 66 个参照词的查询向量,与「门槛校准测量」同一份词表、同一条查询串,按行拼成一个数组。
    /// z 的线是在这 66 个词上量的——要换词表,先改 ThresholdCalibration.words 并重新测量
    private func relativeReferenceVectors(_ siglip: SigLIPEmbedder) throws -> [Float] {
        let owner = ObjectIdentifier(siglip)
        relRefLock.lock()
        if let c = relRefCache, c.owner == owner {
            relRefLock.unlock()
            return c.rows
        }
        relRefLock.unlock()
        var rows: [Float] = []
        for word in ThresholdCalibration.words {
            rows.append(contentsOf: try siglip.embedQuery(Self.siglipQuery(word, nativeZh: true)))
        }
        relRefLock.lock()
        relRefCache = (owner, rows)
        relRefLock.unlock()
        return rows
    }

    /// 批172:某词在全库「相对分 z ≥ relativeZ」的命中数(= 模型认不认得清这个词),一次进程里每个词
    /// 只数一次(全库相对分扫描约 0.3 秒;库在增长,数字会略变,按词缓存够用)。键含空间与地板
    private let trustedCountLock = NSLock()
    private var trustedCountCache: [String: Int] = [:]
    private func siglipWordTrustedCount(_ word: String, query: [Float], floor: Float, space: String,
                                       store: VectorStore, refVecs: [Float]) -> Int {
        let key = "\(space)|\(floor)|\(word)"
        trustedCountLock.lock()
        let cached = trustedCountCache[key]
        trustedCountLock.unlock()
        if let cached { return cached }
        let n = (try? store.searchRelative(
            space: space, kinds: [.photo], query: query, refs: refVecs,
            limit: 20000, minAbs: floor, minZ: Self.relativeZ))?.count ?? 0
        trustedCountLock.lock()
        trustedCountCache[key] = n
        trustedCountLock.unlock()
        return n
    }

    /// 预热参照词向量(66 次文本塔推理):设置页打开开关时、以及 App 启动时(批156 起默认开)
    /// 各调一次,免得每次冷启动后的第一次搜索现算。冷启动时模型可能还没加载完,
    /// 等它就绪再算,最多等 120 秒
    func warmRelativeReferences() {
        Task.detached(priority: .utility) {
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline {
                if let siglip = await MainActor.run(body: { self.models.siglip }) {
                    _ = try? self.relativeReferenceVectors(siglip)
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// 查询规格:连接词(and/or/无)× 通道(文字/语义/自动)可自由组合
    /// 例:「or 文字:发票 收据」「and 语义:猫 狗」「文字:身份证」「and:2026 屏幕」
    struct QuerySpec {
        enum Connector { case and, or, none }
        enum Channel { case any, text, semantic, native }
        let connector: Connector
        let channel: Channel
        let body: String
        var isExplicit: Bool { channel != .any || connector != .none }
        /// 批94:.native(原生语义:)与 .semantic 同享排他待遇:关 OCR 免占座、
        /// 一档地板 0.25、textCovered 按「无」计——A/B 实验唯一变量=向量
        var semanticOnly: Bool { (channel == .semantic || channel == .native) && connector == .none }
    }

    static func parseQuery(_ raw: String) -> QuerySpec {
        // 全角符号归一(第十八批):中文输入法打 and：/文字：/全角空格是常态。
        // 此前 and:/or: 只认半角冒号——全角版本整个前缀失效,「and：」三个
        // 字被当进查询词去做语义检索,结果自然是垃圾;全角空格也不分词
        var s = raw.replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: "\u{3000}", with: " ")
        var connector = QuerySpec.Connector.none
        let lower = s.lowercased()
        // and:/or:(冒号,40 版写法)与 and /or:(空格)都支持
        if lower.hasPrefix("and:") || lower.hasPrefix("and ") {
            connector = .and
            s = String(s.dropFirst(4))
        } else if lower.hasPrefix("or:") || lower.hasPrefix("or ") {
            connector = .or
            s = String(s.dropFirst(3))
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " :"))

        var channel = QuerySpec.Channel.any
        if s.hasPrefix("文字:") || s.hasPrefix("文字:") {
            channel = .text
            s = String(s.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: " :"))
        } else if s.hasPrefix("原生语义:") {
            // 第九十四批:原生语义:=SigLIP 原生能力受控实验前缀。通道待遇
            // 与 语义: 完全同构(semanticOnly 含 .native),唯一区别=向量:
            // 官方模板壳+原文零转换(不词典/不桥/不平均/不繁简/不 core 清洗/
            // 不时间解析),构造见 QueryUnderstanding.nativeSiglipQuery。
            // 判在 语义: 前:两前缀互不为对方前缀,先后无行为差,仅为可读
            channel = .native
            s = String(s.dropFirst(5)).trimmingCharacters(in: CharacterSet(charactersIn: " :"))
        } else if s.hasPrefix("语义:") || s.hasPrefix("语义:") {
            channel = .semantic
            s = String(s.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: " :"))
        }
        // 「文字:」未写连接词时默认 and(与旧版行为一致)
        if channel == .text && connector == .none { connector = .and }
        return QuerySpec(connector: connector, channel: channel, body: s)
    }

    /// 「不相关」黑名单:该查询词下被用户标记的结果不再出现(term 归一化为小写去空白)
    func blockRef(term: String, refKey: String) throws {
        try store.blockRef(term: term.lowercased().trimmingCharacters(in: .whitespaces), refKey: refKey)
    }
    func unblockRef(term: String, refKey: String) throws {
        try store.unblockRef(term: term.lowercased().trimmingCharacters(in: .whitespaces), refKey: refKey)
    }
    func blockedRefs(term: String) -> Set<String> {
        (try? store.blockedRefs(term: term.lowercased().trimmingCharacters(in: .whitespaces))) ?? []
    }
    /// 库内标签词典(标签,出现次数降序)——标签通道可精确命中的全部英文词
    func labelVocabCounts() -> [(label: String, count: Int)] {
        (try? store.labelVocabCounts()) ?? []
    }

    /// OCR 命中片段(标题展示用):截取命中词前后各 12 字
    static func ocrSnippet(_ text: String, _ term: String) -> String {
        guard let r = text.range(of: term) else { return String(text.prefix(30)) }
        let s = text.index(r.lowerBound, offsetBy: -12, limitedBy: text.startIndex) ?? text.startIndex
        let e = text.index(r.upperBound, offsetBy: 12, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[s..<e]).replacingOccurrences(of: "\n", with: " ")
    }

    static func containsDigit(_ t: String) -> Bool {
        t.unicodeScalars.contains { $0.value >= 48 && $0.value <= 57 }
    }

    static func splitTerms(_ query: String) -> [String] {
        query.components(separatedBy: CharacterSet(charactersIn: " ,,、,，；/"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 取证表每次搜索最多写多少整行(后面的结果进汇总行,只记标识)——聊天附件 64KB 截断,
    /// 文件又有上限(SearchFeatureLog.maxBytes),整行多了几次搜索就装不下
    private static let featureRowLimit = 60

    /// 批175(用户 2026-11-29:「或许你需要加更多调试信息,我多测试一些词汇语句,才能确定哪种模式最好」):
    /// 多词搜索的取证表,只记录、不改结果。每次全局多词搜索(裸搜 / 语义: / 原生语义: / and: / or: / 文字:)
    /// 把显示顺序前 featureRowLimit 名的每个结果,连同查询里每个词在该照片上的 SigLIP 绝对分与相对分 z、
    /// 牌面、证据标签、OCR 开头,写进「搜索取证.tsv」(SearchFeatureLog),再给后面的结果各留一行标识汇总,
    /// 并在 diag 留一行摘要。同一句话三种写法各搜一次,离线就能算出各模式的交集与差集、差在哪一项
    /// 分数上——不靠肉眼在几百张里比。
    /// 3 (34) 装机的由头:阳光 沙滩 裸搜 27 / 语义: 227 / 原生语义: 353,用户说分不出哪种更对。
    /// 只记照片与视频帧的分数(文件不参与多词语义;视频取各帧里最高的);单字查询与结果内搜索不记。
    /// 在搜索返回之后的后台任务里跑:每词两次全库扫描(绝对分 + 只对结果集算 z),两三个词约 0.1 秒
    private func searchFeatureBlock(raw: String, outcome: SearchOutcome, siglip: SigLIPEmbedder?,
                                    store: VectorStore) -> (block: String, summary: String)? {
        let spec = Self.parseQuery(raw)
        let query = spec.channel == .native ? spec.body : QueryUnderstanding.core(spec.body)
        let terms = Self.splitTerms(query)
        guard terms.count >= 2, !outcome.hits.isEmpty else { return nil }
        var mode = "裸搜"
        if spec.channel == .native {
            mode = spec.connector == .and ? "and原生语义" : (spec.connector == .or ? "or原生语义" : "原生语义")
        } else if spec.channel == .semantic {
            // 批180:and:语义:x y 与 and:x y 同一条路,取证表里分开记
            mode = spec.connector == .and ? "and语义" : (spec.connector == .or ? "or语义" : "语义")
        } else if spec.channel == .text {
            mode = spec.connector == .or ? "or文字" : "文字"
        } else if spec.connector == .and {
            mode = "and"
        } else if spec.connector == .or {
            mode = "or"
        }
        let n = outcome.hits.count
        let sid = String(Int64(Date().timeIntervalSince1970 * 1000))
        // 批176:只给显示顺序前 featureRowLimit 名算分数、写整行,后面的进汇总行(只记标识)——
        // 一次几百行整行会把文件撑到聊天附件的 64KB 之外(第一份取证表第二次发来还是开头那三段)
        let full = Array(outcome.hits.prefix(Self.featureRowLimit))
        let rest = outcome.hits.dropFirst(Self.featureRowLimit)
        var features: [String: String] = [:]
        // 批179:视频也记分数(帧里最高的那个)——3 (38) 装机「汽车 海滩」的视频规则要靠它定,
        // 之前只给照片算,视频那列是空的
        let scoredRefs = Set(full.filter {
            $0.kind == .photo || $0.kind == .videoFrame || $0.kind == .videoFrameLabel
        }.map(\.refKey))
        if let siglip, !scoredRefs.isEmpty {
            let refList = Array(scoredRefs)
            var parts: [String: [String]] = [:]
            for t in terms {
                guard let q = try? siglip.embedQuery(Self.siglipQuery(t, nativeZh: true)) else { continue }
                let absScore = Dictionary(((try? store.search(
                    space: siglip.space, kinds: [.photo, .videoFrame], query: q,
                    limit: max(4000, refList.count * 8), minScore: -1, among: scoredRefs)) ?? [])
                    .map { ($0.refKey, $0.score) }, uniquingKeysWith: { max($0, $1) })
                var z: [String: Float] = [:]
                if let refVecs = try? relativeReferenceVectors(siglip),
                   let rows = try? store.searchRelative(
                    space: siglip.space, kinds: [.photo, .videoFrame], query: q, refs: refVecs,
                    limit: max(refList.count * 12, 1), minAbs: -1,
                    minZ: -Float.greatestFiniteMagnitude, only: refList) {
                    // 一条视频有多帧:取 z 最高的那帧
                    for r in rows { z[r.hit.refKey] = max(z[r.hit.refKey] ?? -99, r.z) }
                }
                for r in refList {
                    parts[r, default: []].append(SearchFeatureRow.feature(t, abs: absScore[r], z: z[r]))
                }
            }
            // 批181:性别词的搜索多记四列绝对分(相对分记 -):英文对比串、本义词 / 反义词的中文提示语——
            // enFwd / enOpp / zhFwd / zhOpp(fwd = 查的那个性别)。装机后「是不是男的」逐张可核,调容差不用再发取证版
            let genderKey = terms
                .map { QueryUnderstanding.genderAlias(of: QueryUnderstanding.simplified($0)) ?? QueryUnderstanding.simplified($0) }
                .first { QueryUnderstanding.genderContrast(of: $0) != nil }
            if let genderKey, let enPair = QueryUnderstanding.genderContrast(of: genderKey),
               let zhPair = QueryUnderstanding.genderChinesePair(of: genderKey) {
                let extra: [(label: String, text: String)] = [
                    ("enFwd", enPair.fwd), ("enOpp", enPair.opp),
                    ("zhFwd", Self.siglipQuery(zhPair.fwd, nativeZh: true)),
                    ("zhOpp", Self.siglipQuery(zhPair.opp, nativeZh: true)),
                ]
                for item in extra {
                    guard let q = try? siglip.embedQuery(item.text) else { continue }
                    let absScore = Dictionary(((try? store.search(
                        space: siglip.space, kinds: [.photo, .videoFrame], query: q,
                        limit: max(4000, refList.count * 8), minScore: -1, among: scoredRefs)) ?? [])
                        .map { ($0.refKey, $0.score) }, uniquingKeysWith: { max($0, $1) })
                    for r in refList {
                        parts[r, default: []].append(SearchFeatureRow.feature(item.label, abs: absScore[r], z: nil))
                    }
                }
            }
            for (r, v) in parts { features[r] = v.joined(separator: ";") }
        }
        let plates = Self.plateMap(store)
        // OCR 开头(批176):截图是什么页面、为什么被 / 没被认成 App 自身,离线也看得到
        let ocrHeads = (try? store.ocrSnippets(refKeys: full.map(\.refKey), maxChars: 40)) ?? [:]
        var lines: [String] = []
        lines.reserveCapacity(full.count + 2)
        for (rank, h) in full.enumerated() {
            lines.append(SearchFeatureRow.row(
                sid: sid, rank: rank + 1, mode: mode, query: query, n: n,
                kind: h.kind.rawValue, ref: String(h.refKey.prefix(8)),
                disp: SearchFeatureRow.percent(h.score),
                features: features[h.refKey] ?? "",
                plates: SearchFeatureRow.plateHead(plates[h.refKey] ?? "", limit: 4),
                title: String(h.title.prefix(24)),
                ocr: ocrHeads[h.refKey] ?? ""))
        }
        for (kindName, itemKind) in [("photoRefs", ItemKind.photo), ("videoRefs", ItemKind.videoFrame)] {
            let refs = rest.filter { $0.kind == itemKind }.map { String($0.refKey.prefix(8)) }
            if !refs.isEmpty {
                lines.append(SearchFeatureRow.bulkRow(sid: sid, from: Self.featureRowLimit + 1, mode: mode,
                                                      query: query, n: n, kind: kindName, refs: refs))
            }
        }
        let termList = terms.joined(separator: ",")
        let summary = "取证表[\(query)] 模式=\(mode) n=\(n) 词=\(termList)"
        return (lines.joined(separator: "\n") + "\n", summary)
    }

// topK 4000 ≈ 全库:SQLite 向量检索本就全表扫描,加大 LIMIT 几乎零成本
    func search(_ rawQuery: String, scope: SearchScope, topK: Int = 4000,
                within: Set<String>? = nil) async throws -> SearchOutcome {
        let outcome = try await searchCore(rawQuery, scope: scope, topK: topK, within: within)
        // 批175:全局多词搜索记一张取证表(只记录);结果算完才记,放后台,不拖慢返回
        if within == nil, !outcome.hits.isEmpty {
            let siglip = await MainActor.run { models.siglip }
            let raw = rawQuery.trimmingCharacters(in: .whitespaces)
            Task.detached(priority: .utility) { [self] in
                if let made = searchFeatureBlock(raw: raw, outcome: outcome, siglip: siglip, store: store) {
                    SearchFeatureLog.shared.append(made.block)
                    IndexingCoordinator.DiagLog.shared.event(made.summary)
                }
            }
        }
        return outcome
    }

    private func searchCore(_ rawQuery: String, scope: SearchScope, topK: Int = 4000,
                            within: Set<String>? = nil) async throws -> SearchOutcome {
        let raw = rawQuery.trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return .empty }
        let spec = Self.parseQuery(raw)
        // 批94:原生语义: 零转换从源头守起——core() 的指令/否定/载体清洗
        // 也是变换(「没有猫的照片」会被截成空),原生前缀直取 spec.body
        var query = spec.channel == .native ? spec.body : QueryUnderstanding.core(spec.body)
        guard !query.isEmpty else { return .empty }

        let siglip = await MainActor.run { models.siglip }
        lastSemanticTopScore = nil

        // 自然语言时间/地点:普通查询与结果内都参与(第七十四批起 语义: 前缀
        // 也参与时间解析;地点仍仅普通查询——语义: 若挂 GPS 过滤,无定位的
        // 语义命中会被整批滤掉,裸搜侧靠「地点浏览并集」规避而该分支只对
        // .any 开放)。时间词命中即剥离——结果内同样生效:从当前基数集里按
        // 拍摄/创建时间筛(与第一次搜索同构);地点「在XX」失败原样保留。
        var dateRange: QueryDateRange?
        var placeRegion: CLCircularRegion?
        var placeLabel: String?
        // 第七十四批:时间解析从「仅裸搜」扩到「裸搜 + 语义: 前缀」——
        // 语义: 排他下数字/年份词没有任何通道能消费(数字不走视觉,OCR 被
        // 排他),「语义:2026 杨如」实测与直接搜杨如无异(498 全标签照片)。
        // 剥离成时间过滤器后剩余词继续语义排他管线,resolve 按拍摄时间过滤。
        // 文字:/and:/or: 维持不解析:文字前缀的本义就是逐词精确匹配,
        // and: 的契约是逐词命中交集——年份在这两处是合法的内容词
        if spec.channel == .any || spec.channel == .semantic, spec.connector == .none {
            let t = TimeQueryParser.parse(query)
            if let r = t.range {
                dateRange = r
                query = t.remaining.trimmingCharacters(in: .whitespaces)
            }
            if spec.channel == .any, within == nil {
                if !query.isEmpty, let cand = PlaceQueryParser.extract(query) {
                    if let region = await PlaceGeocoder.region(for: cand.name) {
                        placeRegion = region
                        placeLabel = cand.name
                        query = cand.remaining.trimmingCharacters(in: .whitespaces)
                    }
                }
                // 裸地名(整个查询就是「南京」「马尔代夫」):城市名无视觉特征,
                // 语义通道认不出;清空 query 落入下方纯地点浏览分支
                // (GPS 全量拍摄记录 ∪ 用户命名——加法,不是过滤)。
                // 地理编码失败则原地降级为普通内容搜索,不误伤
                // 批135(293 装机实锤):批103 删并集分支换交集门时,分支条件
                // 「query 非空」把裸地名一起捕进去——裸地名变成 语义(城市名)
                // ∩(GPS∪命名),城市名无视觉特征→语义名单≈噪声,交集≈0
                // (南京 0/杭州 大减,293 截图+日记实锤);e13a4c9 教义「裸地名
                // 是加法不是过滤」自此复活。「在X+内容词」走上方 extract 路径
                // remaining 非空,批103 交集语义不变
                if placeRegion == nil, !query.isEmpty,
                   let p = QueryUnderstanding.barePlace(query),
                   let region = await PlaceGeocoder.region(for: p, radius: 50_000) {
                    placeRegion = region
                    placeLabel = p
                    query = ""
                }
                if query.isEmpty, dateRange == nil, placeRegion == nil {
                    query = QueryUnderstanding.core(spec.body)   // 时间词没能构成区间,回退原查询
                }
            } else if query.isEmpty, dateRange == nil {
                query = QueryUnderstanding.core(spec.body)   // 结果内:没有成区间的时间词,回退原查询
            }
        }

        // 批103:抽取路径(在X+内容词)改交集——用户教义「地点+内容=在地拍摄∩
        // 内容」(批97/99 确立)取代旧加法并集。254 装机实锤「在杭州 猫」=248:
        // 旧加法把全网猫(语义220)灌进结果,杭州拍摄反而被淹没。旧设计注释
        // (挂 GPS 过滤会杀掉无定位截图)由交集基数只含「GPS 在域 ∪ 用户
        // 命名该地」化解:无定位又无命名的照片本就不属于「在杭州拍的」。
        // 实现:先收基数集合,内容搜索全局跑完按基数过滤(规避 SQLite IN
        // 参数上限,排序继承内容通道全局名次)
        if let placeRegion, let pl = placeLabel, !query.isEmpty,
           spec.channel == .any, spec.connector == .none, within == nil {
            // 批135仪器:地点路由行——交集(在X+内容词)与纯浏览(裸地名)
            // 分道后在 diag.log 一眼可辨,批103 类静默换门不再可能
            IndexingCoordinator.DiagLog.shared.event("地点[\(pl)] 路径=交集(在X+内容词)")
            var base = Set<String>()
            photo.fetchAllAssets().enumerateObjects { asset, _, _ in
                if scope == .file { return }   // 文件无 GPS
                if scope == .photo, asset.mediaType != .image { return }
                if scope == .video, asset.mediaType != .video { return }
                guard Self.assetPasses(asset, dateRange: dateRange, place: placeRegion) else { return }
                base.insert(asset.localIdentifier)
            }
            if scope == .all || scope == .photo {
                for vt in QueryUnderstanding.scriptVariants(of: pl) {
                    for r in ((try? store.searchUserTags(query: vt)) ?? []) { base.insert(r) }
                }
            }
            guard !base.isEmpty else {
                return SearchOutcome(hits: [], textIDs: [],
                                     timeLabel: dateRange?.label, placeLabel: pl)   // 该地无拍摄:诚实空
            }
            let main = try await runBareSearch(query: query, spec: spec, scope: scope, topK: topK,
                                               siglip: siglip, dateRange: dateRange,
                                               placeRegion: nil, placeLabel: nil, among: nil)
            let filtered = main.hits.filter { base.contains($0.refKey) }
            let textIDs = Set(filtered
                .map { "\($0.kind.rawValue)-\($0.refKey)" }
                .filter { main.textIDs.contains($0) })
            return SearchOutcome(hits: filtered, textIDs: textIDs,
                                 timeLabel: dateRange?.label, placeLabel: pl)
        }

        // 纯时间/地点浏览:无内容词,按拍摄时间倒序列出该时段的照片/视频/文件
        if query.isEmpty, dateRange != nil || placeRegion != nil {
            // 批135仪器:裸地名路由行(纯时间浏览无 placeLabel,不打,防刷屏)
            if let pl = placeLabel {
                IndexingCoordinator.DiagLog.shared.event("地点[\(pl)] 路径=纯浏览(GPS∪命名,批135复原)")
            }
            var hits: [SearchHit] = []
            photo.fetchAllAssets().enumerateObjects { asset, _, _ in
                guard hits.count < topK else { return }
                // 批135二修(验收发现):页签守卫——批103 交集分支有(L218-220
                // 同款),浏览分支一直漏;裸地名改走本分支后暴露面放大(照片
                // 页签混视频/文件页签混照片)。文件页签不列相册资产,该页签
                // 的地点查询由下方内容兜底接管(文件无 GPS,GPS 结构性为空)
                if scope == .file { return }
                if scope == .photo, asset.mediaType != .image { return }
                if scope == .video, asset.mediaType != .video { return }
                guard Self.assetPasses(asset, dateRange: dateRange, place: placeRegion) else { return }
                hits.append(SearchHit(kind: asset.mediaType == .video ? .videoFrame : .photo,
                                      refKey: asset.localIdentifier, frameIndex: 0,
                                      space: "browse", title: nil, date: asset.creationDate,
                                      score: 1.0, color: nil))
            }
            // 批99全局化:纯地点浏览同样并入用户命名标签(用户证据全局适用);
            // 批102:补 scope 守卫(验收 medium:userTag 是照片侧数据,视频
            // 页签不得混入);本分支末尾 resolve 的 dateRange 同批补透传
            if let pl = placeLabel, scope == .all || scope == .photo {
                var seenB = Set(hits.map(\.refKey))
                for h in placeUserTagHits(pl) where !seenB.contains(h.refKey) {
                    seenB.insert(h.refKey)
                    hits.append(h)
                }
            }
            // 批136(294 装机实锤:地名文字栏全空):裸地名补跑 OCR 文字通道
            // ——批99 四通道定稿(用户三轮纠正):「GPS 拍摄(语义侧)+ OCR 文字
            // 命中(文字侧,杭州上海既是地址也是文字)+ 用户标签」;批135 只搬
            // 了 GPS∪命名,文字栏被一起丢掉(293 走交集时内容搜索在跑,通道
            // [南京] 文字=8)。SigLIP 视觉仍按批135二修主从不参与(误报教义),
            // Vision 标签照旧出局(机器物体标签,批99)。全部页签不收文字命中
            // 的文件(与批135「地点浏览不列文件」同口径),文件页签照收(文件
            // 无 GPS,文字是其唯一可达通道)
            var textIDs: Set<String> = []
            if let pl = placeLabel {
                let classifier = OCRRefClassifier(store: store)
                let allowed = Self.scopeAllowedKinds(scope)
                var seenT = Set(hits.map(\.refKey))
                var ocrCount = 0
                for r in ocrUnionHits(pl, scope: scope, within: nil, topK: topK, classifier: classifier)
                where allowed.contains(r.kind)
                    && (scope == .file || (r.kind != .file && r.kind != .fileChunk))
                    && !seenT.contains(r.refKey) {
                    seenT.insert(r.refKey)
                    hits.append(SearchHit(kind: r.kind, refKey: r.refKey, frameIndex: 0,
                                          space: "ocr",
                                          title: "含「\(pl)」:\(Self.ocrSnippet(r.text, pl))",
                                          date: nil, score: 0.9, color: nil))
                    textIDs.insert("\(r.kind.rawValue)-\(r.refKey)")
                    ocrCount += 1
                }
                IndexingCoordinator.DiagLog.shared.event("地点[\(pl)] 文字栏=\(ocrCount)")
            }
            // 批135:文件无 GPS——凡带地点的浏览不列文件(恢复 f219edf 原设计
            // 「文件无 GPS,地点浏览只列相册内容」);旧代码 placeRegion 非空时
            // fileMatchesFilters(dateRange:nil)=true,「在南京」与裸地名同病全量
            // 灌入文件。纯时间浏览照常按时间列文件
            if placeRegion == nil, let allFiles = try? imports.allFiles() {
                for f in allFiles where hits.count < topK {
                    if fileMatchesFilters(f, dateRange: dateRange) {
                        hits.append(SearchHit(kind: .file, refKey: f.id, frameIndex: 0,
                                              space: "browse", title: f.name,
                                              date: f.addedAt, score: 1.0, color: nil))
                    }
                }
            }
            // 批135二修(用户拍板)/批136 顺延:SigLIP 对地名误报多(城市名无
            // 视觉特征教义)——主从分明:GPS∪命名∪文字(批136 补)有结果时
            // 语义完全不参与;全空才交给内容搜索兜底(该地确无拍摄且无文字
            // 命中时,「马尔代夫」类查询还能捞回含该地名的截图/文章)。
            // 兜底=完整内容搜索(SigLIP 视觉∪标签∪OCR∪命名),不带 📍 地点标
            // (结果非 GPS 圈选,挂标误导)
            if let pl = placeLabel, hits.isEmpty {
                IndexingCoordinator.DiagLog.shared.event("地点[\(pl)] 路径=纯浏览空→内容兜底")
                return try await runBareSearch(query: pl, spec: spec, scope: scope, topK: topK,
                                               siglip: siglip, dateRange: dateRange,
                                               placeRegion: nil, placeLabel: nil, among: nil)
            }
            // 批102:纯浏览 resolve 补 dateRange(GPS 侧已 assetPasses 预滤,
            // 此处为 userTag 侧的照片真实日期裁决补闸);批136:文字栏命中集
            // 随行(纯时间浏览 textIDs 恒空,行为不变)
            return SearchOutcome(hits: resolve(hits, dateRange: dateRange), textIDs: textIDs,
                                 timeLabel: dateRange?.label, placeLabel: placeLabel)
        }

        // 第四十一批:此分支只接管裸搜——前缀查询(and:/or:/文字:)在结果内
        // 也要落到下方 searchScoped 保持 AND/排他语义,与全库搜索一致;此前
        // 被拦进主管线,文字: 在结果内多词退化成并集。第七十一批:文件范围
        // 的整批接管撤销(searchScoped 守卫已删,文件页签结果内与全库同规)
        if let within, !within.isEmpty,
           spec.channel == .any && spec.connector == .none {
            // 结果内纯时间词(如「2025年」):基数集合本身按拍摄/创建时间筛+倒序,
            // 与第一次搜索的纯时间浏览同构,只是范围缩进当前结果集
            if query.isEmpty, let dateRange {
                var hits: [SearchHit] = []
                if scope != .file {
                    let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(within), options: nil)
                    assets.enumerateObjects { asset, _, _ in
                        if scope == .photo, asset.mediaType != .image { return }
                        if scope == .video, asset.mediaType != .video { return }
                        guard Self.assetPasses(asset, dateRange: dateRange, place: nil) else { return }
                        hits.append(SearchHit(kind: asset.mediaType == .video ? .videoFrame : .photo,
                                              refKey: asset.localIdentifier, frameIndex: 0,
                                              space: "browse", title: nil, date: asset.creationDate,
                                              score: 1.0, color: nil))
                    }
                }
                if scope == .all || scope == .file, let allFiles = try? imports.allFiles() {
                    for f in allFiles where within.contains(f.id) {
                        if fileMatchesFilters(f, dateRange: dateRange) {
                            hits.append(SearchHit(kind: .file, refKey: f.id, frameIndex: 0,
                                                  space: "browse", title: f.name,
                                                  date: f.addedAt, score: 1.0, color: nil))
                        }
                    }
                }
                hits.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
                return SearchOutcome(hits: resolve(hits), textIDs: [],
                                     timeLabel: dateRange.label, placeLabel: nil)
            }
            // 结果内 = 同一条主管线 + 基数集合约束:三维度/排名/标题与第一次搜索
            // 完全一致(旧 searchWithin 是特设核验流程,通道与主流程不同步,
            // 反复出病:门槛悬空、漏标签通道,已删);时间词由 runMainSearch 内部
            // 按 dateRange 过滤(时间+内容词组合,如「2025年 海滩」)
            return try await runBareSearch(query: query, spec: spec, scope: scope, topK: topK,
                                           siglip: siglip, dateRange: dateRange, placeRegion: nil,
                                           placeLabel: nil, among: within)
        }
        if spec.channel == .text || spec.connector != .none {
            // 批180(用户 2026-11-29 夜「做」):and: 后面全是画面词时走「且」(与「语义:」多词同一套:
            // 牌 / 命名的硬证据、SigLIP 词过线、截图复核),不加视频和尾巴。老算法(searchScoped 的逐词求交)
            // 每个词只认 SigLIP 绝对分的前 15%:校准表离线复现 18 句,老 AND 155 张、「且」302 张,多出来的
            // 147 张里 139 张两个词都有牌;老 AND 的结果里截图很多(狗 海滩 20 张里 18 张、猫 狗 17 张里 9 张)。
            // 3 (39) 装机 and:阳光 沙滩 = 19,老人脸视频与房产 / 天气截图排最前。
            // 带人名 / 数字 / 地名 / 性别词的 and: 不改(3 (39) 装机 and:身份证 杨如 69、and:杨如 男 122
            // 都是好的:人名本身已是精确筛选);结果内搜索、文件范围、单词的 and: 照旧。
            // 「and:语义:x y」同理(parseQuery 先连接词再通道,searchScoped 原本把「语义:」忽略掉,
            // 等同 and:)。「and:文字:」本就是文字求交、「or:」与「and:原生语义:」不动
            if spec.connector == .and, (spec.channel == .any || spec.channel == .semantic),
               within == nil, scope != .file, let siglip, andAllVisualTerms(query) {
                IndexingCoordinator.DiagLog.shared.event("and改道[\(query)] 全是画面词\(spec.channel == .semantic ? "(and:语义:)" : "(and:)") → 走「且」(与语义:多词同一套,不加视频和尾巴)")
                return try await runMainSearch(
                    query: query, spec: QuerySpec(connector: .none, channel: .semantic, body: query),
                    semanticOnly: true, scope: scope, topK: topK, siglip: siglip,
                    dateRange: dateRange, placeRegion: placeRegion, placeLabel: placeLabel)
            }
            let scoped = try await searchScoped(spec: spec, scope: scope,
                                                topK: topK, siglip: siglip, within: within)
            return SearchOutcome(hits: scoped.hits, textIDs: scoped.textIDs,
                                 timeLabel: nil, placeLabel: nil,
                                 note: Self.andNote(scoped.ignored))
        }
        return try await runBareSearch(query: query, spec: spec, scope: scope, topK: topK,
                                       siglip: siglip, dateRange: dateRange,
                                       placeRegion: placeRegion, placeLabel: placeLabel,
                                       among: within)
    }

    /// 第四十一批:裸搜执行器——多词(有分隔符)=每词同时命中(AND)。
    /// 此前裸搜多词逐词取并集(第二十一批「或」语义),「宝宝 老公」190 个
    /// 结果几乎全是只含「宝宝」的;用户定规(2026-10-21):有分隔符=同时
    /// 完全匹配。AND 复用 searchScoped 的 and: 路径(每词 OCR∪语义∪标签
    /// 命中再交集,已验收实现,不另造一套防漂移);单词保持原主管线;or: 前缀
    /// 仍可显式取并集。第七十一批:文件范围的多词豁免随 searchScoped 守卫
    /// 删除而撤销——文件页签多词同样走逐词 AND(文字命中交集),单词/文件
    /// 范围照旧主管线(OCR 通道已放行)。
    /// 已知收窄(有意):全部范围多词改道后不跑 Gemma 文件语义通道——旧裸搜
    /// 对文件是整句模糊匹配,与逐词 AND 精确语义不兼容,文件改靠 OCR 原文
    /// (PDF/CSV/XLSX/TXT 内容均已入库 ocr_text)双词精确命中。
    /// 空态分数提示(lastSemanticTopScore)仅 语义: 查询展示,而 语义: 已被
    /// 下方 channel 校验挡回主管线(主管线自己写该字段),本函数无需写
    /// 批99全局化(用户定则):用户产生的证据适用全局——地址搜索任何路径,
    /// 用户命名符合地址的标签与 GPS 拍摄合并入结果。简繁并查、refKey 去重;
    /// 照片侧数据;title 标注证据来源便于核对
    private func placeUserTagHits(_ place: String) -> [SearchHit] {
        var out: [SearchHit] = []
        var seen = Set<String>()
        for vt in QueryUnderstanding.scriptVariants(of: place) {
            for r in ((try? store.searchUserTags(query: vt)) ?? []) where !seen.contains(r) {
                seen.insert(r)
                out.append(SearchHit(kind: .photo, refKey: r, frameIndex: 0,
                                     space: "userTag", title: "用户命名「\(place)」",
                                     date: nil, score: 0.9, color: nil))
            }
        }
        return out
    }

    /// 批96:AND 零命中提示文案——按契约返回空(用户拍板改②):零命中词使
    /// 「同时包含」无法成立,诚实出 0 并点名;出路(去词重搜/结果内缩小)
    /// 由空态页补充。「无命中」不带范围限定词:全局=全网零命中,结果内=
    /// 基数集内零命中,两态皆准
    private static func andNote(_ ignored: [String]) -> String? {
        ignored.isEmpty ? nil : "『\(ignored.joined(separator: "』『"))』无命中——同时匹配无法成立"
    }

    /// 批96:纯 ASCII 多词判定——英文的空格是构词符不是意图分隔符,
    /// "a man riding a horse" 被逐词 AND 肢解剥夺自然语言表达(用户点名:
    /// 交集能力结果内搜已完美承载,裸搜该说人话);中文/中英混合带分隔符
    /// =用户显式意图,照旧 AND(用户拍板:「猫 cat」保持 AND)
    static func isAsciiPhrase(_ query: String) -> Bool {
        let ts = splitTerms(query)
        return ts.count >= 2 && ts.allSatisfy { $0.unicodeScalars.allSatisfy(\.isASCII) }
    }

    private func runBareSearch(query: String, spec: QuerySpec, scope: SearchScope,
                               topK: Int, siglip: SigLIPEmbedder?, dateRange: QueryDateRange?,
                               placeRegion: CLCircularRegion?, placeLabel: String?,
                               among: Set<String>? = nil) async throws -> SearchOutcome {
        // 只对裸搜(channel == .any)生效:语义: 前缀排他(只要语义命中),
        // 不得被改道 and: 并入 OCR——验收 medium 实锤(此前只看 scope 和
        // 词数,语义:多词被误改道且未在提交说明声明)。批119 起 OCR 文字
        // 通道对语义:多词放行(分流定稿:文字证据归文字 tab),此注释的
        // 「排他」指本函数的 AND 改道,与通道放行不冲突
        // 批96:纯 ASCII 多词(英文短语/描述句)不改道——整串概念走主管线
        if spec.channel == .any, Self.splitTerms(query).count >= 2,
           !Self.isAsciiPhrase(query) {
            let andSpec = QuerySpec(connector: .and, channel: .any, body: query)
            // 批146(用户选「混合方案」):裸搜多词走词分流——画面词合成一句
            // (单词语义阶梯),精确证据逐词求交;and:/or: 前缀不经此处
            let scoped = try await searchScoped(spec: andSpec, scope: scope, topK: topK,
                                                siglip: siglip, within: among,
                                                dateRange: dateRange, phraseRecall: true)
            // 批178(用户 2026-11-29「做吧」):全部词都是画面词、全局、非文件范围时,把「语义:」那份
            // (且)放在最前,再接视频、过线的尾巴照片、文字——见 mergeBareWithAnd。
            // 含人名 / 地名 / 数字等非画面词的句子不合并(精确证据不能被补充项绕过),照旧逐词求交
            let visualWords = bareVisualWords(query)
            if among == nil, scope != .file, let siglip,
               visualWords.count == Self.splitTerms(query).count {
                let gate = await MainActor.run { models.siglipGateScale }
                let andOutcome = try await runMainSearch(
                    query: query, spec: QuerySpec(connector: .none, channel: .semantic, body: query),
                    semanticOnly: true, scope: scope, topK: topK, siglip: siglip,
                    dateRange: dateRange, placeRegion: placeRegion, placeLabel: placeLabel)
                return mergeBareWithAnd(query: query, scoped: scoped, andOutcome: andOutcome,
                                        words: visualWords, siglip: siglip, gate: gate,
                                        dateRange: dateRange)
            }
            return SearchOutcome(hits: scoped.hits, textIDs: scoped.textIDs,
                                 timeLabel: dateRange?.label, placeLabel: placeLabel,
                                 note: Self.andNote(scoped.ignored))
        }
        return try await runMainSearch(query: query, spec: spec, semanticOnly: spec.semanticOnly,
                                       scope: scope, topK: topK, siglip: siglip,
                                       dateRange: dateRange, placeRegion: placeRegion,
                                       placeLabel: placeLabel, among: among)
    }

    /// 批180:and: 后面是不是「全是画面词」——至少两个词,每个词都是画面词(与 bareVisualWords 同一判据),
    /// 且没有性别词。只有这种句子把 and: 交给「且」算法;带人名 / 数字 / 地名 / 性别词的照旧逐词求交。
    /// 批181 续:单字「男 / 女」算性别词(与「男人 / 女人」同一个判法),and:汽车 男 与 and:汽车 男人 走同一条路
    private func andAllVisualTerms(_ query: String) -> Bool {
        let terms = Self.splitTerms(query)
        guard terms.count >= 2, bareVisualWords(query).count == terms.count else { return false }
        return !terms.contains {
            QueryUnderstanding.genderContrast(of: QueryUnderstanding.visualTerm($0)) != nil
                || QueryUnderstanding.genderOpposite(of: QueryUnderstanding.visualTerm($0)) != nil
        }
    }

    /// 批178:裸搜多词里的画面词——与 searchScoped 判 visualIndexes 同一判据(不含数字、不是地名、
    /// 不被人名 / 专名闸跳过),只是地名按 barePlace 判、不等地理编码。
    /// 批181 续:出来的是「画面概念」,单独的「男 / 女」换成「男人 / 女人」(尾巴照片逐词过线、日志都用它)
    private func bareVisualWords(_ query: String) -> [String] {
        Self.splitTerms(query).filter {
            !Self.containsDigit($0) && QueryUnderstanding.barePlace($0) == nil
                && !siglipSkipped(QueryUnderstanding.simplified($0))
        }.map { QueryUnderstanding.genderAlias(of: QueryUnderstanding.simplified($0)) ?? $0 }
    }

    /// 批178:把「语义:」那份(且)与裸搜整句那份合并。依据 = 3 (35) / 3 (36) 的取证表:三句里错的
    /// 尾巴项都有一个词 z ≤ 0.3(渡船、下载截图、海边秋千……),对的尾巴项两个词 z ≥ 1.4(人群照、
    /// 被精选线挡掉的那张猫);人 火车「且」漏了 3 张人群照。四组依次排:且 → 视频 → 尾巴照片 →
    /// 其他 → 文字,显示分见 BareMergeScale。「语义:」那份自带的文字命中不用(裸搜整句那份的
    /// 文字命中是同一批,以它为准)。
    /// 批179(3 (38) 装机,用户:「汽车海滩几乎把所有车的视频,或者有海视频都加进去了」):视频只留裸搜
    /// 整句那份里过了帧护栏的(整句很像,缆车视频就是这么进来的)。批178 另收的「帧的牌命中任一画面词
    /// 的视频」去掉——「汽车 海滩」的 74 个结果里 72 条是它收的(有车或有海标签的视频全进来,还按帧
    /// 重复),而词面分不清「猫咪 小狗」(任一词合理)和「汽车 海滩」(要且)。
    private func mergeBareWithAnd(query: String,
                                  scoped: (hits: [DisplayHit], textIDs: Set<String>, ignored: [String]),
                                  andOutcome: SearchOutcome,
                                  words: [String], siglip: SigLIPEmbedder, gate: Float,
                                  dateRange: QueryDateRange?) -> SearchOutcome {
        let andText = andOutcome.textIDs
        let scopedText = scoped.textIDs
        var head: [DisplayHit] = []
        for h in andOutcome.hits where !andText.contains(h.id) { head.append(h) }
        let headKeys = Set(head.map(\.refKey))
        var text: [DisplayHit] = []
        var videos: [DisplayHit] = []
        var tailPhotos: [DisplayHit] = []
        var others: [DisplayHit] = []
        for h in scoped.hits where !headKeys.contains(h.refKey) {
            if scopedText.contains(h.id) { text.append(h) }
            else if h.kind == .videoFrame || h.kind == .videoFrameLabel { videos.append(h) }
            else if h.kind == .photo { tailPhotos.append(h) }
            else { others.append(h) }
        }
        // ③ 尾巴照片:每个画面词都过得了自己那条线
        let candidates = tailPhotos.count
        let passing = tailPassingRefs(tailPhotos.map(\.refKey), words: words, siglip: siglip, gate: gate)
        tailPhotos = tailPhotos.filter { passing.contains($0.refKey) }
        // 显示分:每组最高 = 上一组最低 × 0.9
        head = Self.rescaledGroup(head, top: BareMergeScale.nextTop(previousMin: nil))
        var lowest = head.map(\.score).min()
        videos = Self.rescaledGroup(videos, top: BareMergeScale.nextTop(previousMin: lowest))
        lowest = min(lowest ?? 1.0, videos.map(\.score).min() ?? 1.0)
        tailPhotos = Self.rescaledGroup(tailPhotos, top: BareMergeScale.nextTop(previousMin: lowest))
        others = Self.rescaledGroup(others, top: BareMergeScale.nextTop(previousMin: lowest))
        lowest = min(lowest ?? 1.0, (tailPhotos + others).map(\.score).min() ?? 1.0)
        text = Self.rescaledGroup(text, top: BareMergeScale.nextTop(previousMin: lowest))
        var merged: [DisplayHit] = []
        var mergedTextIDs = Set<String>()
        var seen = Set<String>()
        for h in head + videos + tailPhotos + others + text {
            // 同一张 / 同一条视频只出现一次(各组之间按 refKey 去重,留先出现的那组)
            if seen.insert(h.refKey).inserted {
                merged.append(h)
                if scopedText.contains(h.id) { mergedTextIDs.insert(h.id) }
            }
        }
        IndexingCoordinator.DiagLog.shared.event(
            "裸搜合并[\(query)] 且=\(head.count) 视频=\(videos.count) 尾巴=\(tailPhotos.count)/\(candidates) 其他=\(others.count) 文字=\(text.count)")
        return SearchOutcome(hits: merged, textIDs: mergedTextIDs,
                             timeLabel: andOutcome.timeLabel ?? dateRange?.label,
                             placeLabel: andOutcome.placeLabel,
                             note: merged.isEmpty ? Self.andNote(scoped.ignored) : nil)
    }

    private static func reScored(_ h: DisplayHit, _ score: Float) -> DisplayHit {
        DisplayHit(id: h.id, refKey: h.refKey, target: h.target, kind: h.kind, title: h.title,
                   score: score, date: h.date, color: h.color)
    }

    /// 一组结果按 BareMergeScale 拉直显示分(最高 = top),顺序不变
    private static func rescaledGroup(_ hits: [DisplayHit], top: Float) -> [DisplayHit] {
        let scores = BareMergeScale.rescale(hits.map(\.score), top: top)
        var out: [DisplayHit] = []
        out.reserveCapacity(hits.count)
        for (i, h) in hits.enumerated() { out.append(reScored(h, scores[i])) }
        return out
    }

    /// 批178:尾巴照片的逐词过线——查询里每个画面词在该照片上的 SigLIP 绝对分 ≥ 地板(0.08×gate)、
    /// 相对分 z ≥ 自己那条线(SiglipWordGate,与「语义:」多词里 SigLIP 词的卡线同一条)。任一个词
    /// 不过就不算;模型给不出向量时一张不放。「认得清」的张数每个词一次进程只数一次(有缓存)
    private func tailPassingRefs(_ refs: [String], words: [String], siglip: SigLIPEmbedder,
                                 gate: Float) -> Set<String> {
        guard !refs.isEmpty, let refVecs = try? relativeReferenceVectors(siglip) else { return [] }
        let refSet = Set(refs)
        let floor: Float = 0.08 * gate
        var kept = refSet
        for t in words {
            guard let q = try? siglip.embedQuery(Self.siglipQuery(t, nativeZh: true)) else { return [] }
            let trusted = siglipWordTrustedCount(t, query: q, floor: floor, space: siglip.space,
                                                 store: store, refVecs: refVecs)
            let line = SiglipWordGate.line(trustedCount: trusted)
            let absScore = Dictionary(((try? store.search(
                space: siglip.space, kinds: [.photo], query: q,
                limit: max(4000, refs.count * 8), minScore: -1, among: refSet)) ?? [])
                .map { ($0.refKey, $0.score) }, uniquingKeysWith: { max($0, $1) })
            var z: [String: Float] = [:]
            if let rows = try? store.searchRelative(
                space: siglip.space, kinds: [.photo], query: q, refs: refVecs,
                limit: max(refs.count, 1), minAbs: -1,
                minZ: -Float.greatestFiniteMagnitude, only: refs) {
                for r in rows { z[r.hit.refKey] = r.z }
            }
            kept = Set(kept.filter { (absScore[$0] ?? -1) >= floor && (z[$0] ?? -99) >= line })
        }
        return kept
    }

    /// 门槛阶梯的降档判据(第六十二批):「捞到 0 条才降档」→「捞不足 30 条
    /// 就降档」。61 批按模型缩放把各档地板整体下移后,分数分布上沿恰好越过
    /// 新一档地板的查询,会在高一档捞到顶部一小撮(非空即停),把更宽的低档
    /// 彻底堵死——so400m 搜 woman 46→8(211 用户实测)。低档结果天然是高档
    /// 的超集(同查询同 limit 只降地板),替换即合并;放宽进来的命中仍受
    /// 性别对比过滤与低置信尾线收口,不会灌屏。30=结果页首屏量级
    private static let tierMinResults = 30

    /// 批144(用户定「捞得多的词收尾线」):AND 逐词宽召回的免尾线豁免只留给
    /// 捞得少的词。批103「交集即精度」的前提是每个词的宽召回足够窄——对弱词
    /// (阳光:裸搜语义仅 9 张)成立;常见词不成立:3 (3) 装机 搜「猫咪 小狗」,
    /// 猫咪 宽召回 3,909(0.104~0.177)、小狗 3,912,交集 3,019 几乎全错,而
    /// 「语义:猫咪 小狗」(另一条逐词收尾线的路)=8。阈值沿用 tierMinResults
    /// (薄判同款):宽召回不足这个数的词照旧免尾线,达到的按单词搜索同规收
    /// 尾线。只作用于 AND 宽召回(and:/or: 的 and、裸搜多词),单词与 语义:
    /// 多词不经此处
    private static func andRecallTailApplies(_ wideCount: Int) -> Bool {
        wideCount > tierMinResults
    }

    /// 第六十八批:第三档底网(全局 0.08×gate)从「薄了就换网」收紧为反空兜底。
    /// 旧逻辑命中不足 tierMinResults 就整网换到噪声带底网,而 so400m 分数压缩后
    /// 真命中与噪声挤在 15% 带宽内、尾线切不开——「智搜」187 张/「id」15 张/
    /// 「动物」尾部文档全是底网杂音(2026-10-23 用户实测三案)。允许降档,满足其一:
    ///   ① 结果内(among 非空)或证件类词(ocrAliases 在册):小集合/人像面的
    ///      弱分真命中仍靠这档浮顶(证件照对「身份证」只有 0.05-0.08,批 43 先例)
    ///   ② 纯反空:上两档零命中,且该词文字通道也零命中(财报类生词先例保留);
    ///      文字已有命中时底网只剩噪声,不启用
    /// 语义: 前缀(semanticOnly)排他跳过文字通道,文字覆盖按「无」计
    static func floorTierPermitted(among: Set<String>?, semanticOnly: Bool,
                                   upperTierEmpty: Bool, aliasExempt: Bool,
                                   textCovered: Bool) -> Bool {
        if among != nil { return true }
        if aliasExempt { return true }
        if semanticOnly { return upperTierEmpty }
        return upperTierEmpty && !textCovered
    }

    private func runMainSearch(query: String, spec: QuerySpec, semanticOnly: Bool,
                               scope: SearchScope, topK: Int, siglip: SigLIPEmbedder?,
                               dateRange: QueryDateRange?, placeRegion: CLCircularRegion?,
                               placeLabel: String?, among: Set<String>? = nil) async throws -> SearchOutcome {
        // among = 结果内基数(第一次搜索的结果集合):非 nil 时所有通道只在此集合内
        // 取命中,管线其余部分(通道权重/RRF 排名/三维度切分)与全局搜索完全一致
        // 多词查询:「2026 电脑屏幕」→ 每个词独立走自己的通道(数字词天然
        // 只会命中文字;中文词 视觉/标签/OCR 三路都试),「或」语义:照片
        // 满足任一条件(像/含字)即显示(第二十一批恢复逐词,见 OCR 层注释)
        let terms = Self.splitTerms(query)
        // 第七十二批:语义/标签侧全按简体键运转(词典英文模板/专名闸/证件豁免/
        // 标签 token),繁体词原样进会绕过整套校准——「駕駛證」裸嵌入捞 254 个
        // 文档噪声(221 装机实测)。视觉词与 concept 统一繁→简归一;文字通道
        // 保留原词,转换词以追加变体并入(scriptVariants,原词+转换词双向无损)
        let simTerms = terms.map { QueryUnderstanding.simplified($0) }
        // 批181(用户 2026-11-30 凌晨):单字「男 / 女」App 不认识(词典未收、不是性别词、标签词集只有自己;
        // 3 (40) 装机「2024 男」画面 0~4 张)。年份被剥成时间筛子后它单独成词,视觉概念按「男人 / 女人」走
        // (QueryUnderstanding.visualTerm):SigLIP 查询串、性别深潜、对比边距、标签词集都跟着变;
        // 文字 / 用户标签仍用原词 terms。
        // 批181 续(用户 2026-11-30 上午「改…女与女人一样逻辑一起改」):3 (41) 装机「杨如 男」语义 76 张而
        // 「杨如 男人」179 张——首版只在整句单独成词时归一,多词里的「男」仍走普通阶梯。现在不论位置一律归一
        // (交集路径、裸搜多词的整句、and: / or: 的逐词、结果内同规,见 searchScoped / semanticHits / bareVisualWords)
        let genderAliasTerm = terms.compactMap {
            QueryUnderstanding.genderAlias(of: QueryUnderstanding.simplified($0))
        }.first
        let visualTerms = simTerms.filter { !Self.containsDigit($0) }.map { QueryUnderstanding.genderAlias(of: $0) ?? $0 }
        let concept = visualTerms.isEmpty ? query : visualTerms.joined(separator: " ")
        // 第六十二批:专名词(华研机器人——连续生字符≥2,判据见
        // QueryUnderstanding.isProperNoun)整词只走文字通道。第六十批管住了
        // 碎片捐赠,但整词原文兜底仍把词交给 SigLIP 多语言,行业相关截图的
        // 噪声带分数(≥第三档地板)整批捞成「语义」命中(211 实测 96 张)。
        // 多词「或」语义:剩下的词照常走视觉;全专名时整条视觉通道跳过
        // (纯数字词同此:SigLIP 嵌数字串只有噪声,211 前靠门槛挡、如今直接不跑)
        let semanticTerms = visualTerms.filter { term in
            if QueryUnderstanding.isProperNoun(term) { return false }
            // 第六十四批人名闸(与 semanticHits 同规):零命中词命中用户标签
            // (归组命名的名字)→ 人名。SigLIP 分不开同段人名(「管雯」「程玉婷」
            // 的嵌入都是「中文女性人名」互相同义),语义对人名只有噪声(213 用户
            // 实测:结果内搜管雯混入大量程玉婷);名字→脸的绑定只在标签与 OCR
            // 文字里,这两条通道照常。判据与标签通道同一调用(searchUserTags
            // 子串匹配)——标签通道能命中的词,语义对它只会添乱。
            // 判据边界(验收拦下后收窄):①只对真零命中(isDictionaryUnknown)
            // 生效——english==nil 还涵盖盖不满的修饰词(红裙子),批 62 的
            // 原文兜底承诺不破;②性别词豁免(genderOpposite 命中即非人名)——
            // 裸英文性别词(woman/man)也是零命中,不豁免会在标签含其子串的
            // 边角废掉性别深潜
            if QueryUnderstanding.isDictionaryUnknown(term),
               QueryUnderstanding.genderOpposite(of: term) == nil,
               !((try? store.searchUserTags(query: term)) ?? []).isEmpty {
                return false
            }
            return true
        }
        // 第六十三批性别词深潜:查询含性别词(woman/女人/美女…)时照片档直接
        // 下探第三档噪声地板并豁免尾线。一档收网对品类词是召回天花板(212 实测
        // 搜 woman=42 全卡一档,~700 张真命中躺在低分段没人捞);「是不是该性别」
        // 交给对比边距(≥0.010)裁决。低分段可行性已双模型实测(run 39898534426
        // dist:远景女照 margin +0.019~+0.030/男照 -0.006~-0.030/合影 +0.005~+0.006
        // 被 0.010 挡住;中性物体历史标定 ±0.004 同样过不了线)
        let genderDive = simTerms.contains { QueryUnderstanding.genderOpposite(of: $0) != nil }
            || genderAliasTerm != nil   // 批181:归一后的「男人 / 女人」本身就是性别词

        let imageKinds: [ItemKind] = scope == .all ? [.photo, .videoFrame]
            : (scope == .photo ? [.photo] : (scope == .video ? [.videoFrame] : []))
        // Gemma 语义只负责文件名/文件内容——照片标签的余弦虚高且区分度低
        // (「猫」vs「people, adult」和 vs「cat」差不了几分),会顶掉真命中
        let fileKinds: [ItemKind] = scope == .all || scope == .file ? [.file, .fileChunk] : []

        var channels: [(weight: Double, hits: [SearchHit])] = []
        let gemma = await MainActor.run { models.gemma }

        // 标签精确通道(优先):词典英译+同义词与 Vision 英文标签 token 级比对,零幻觉。
        // 文字: 前缀 = 排他文字通道,标签/视觉/用户标签一概不参与(用户 2026-10-11:
        // 「结果内搜指定了文字,视频还出现就不对」——111 重构后主管线漏了这层排他)
        var labelHits: [SearchHit] = []
        // 批124仪器:分通道命中计数(裸搜身份证杂音案用户拍板 C)——裸搜/
        // 单词此前无任何通道拆分日志,405=190语义+215文字 只见总数不见构成
        var chLabel = 0, chOcr = 0, chTag = 0, chVisual = 0
        let tokens = QueryUnderstanding.labelTokens(concept)
        // 有标签实据的视频 refKey(查询词∩帧标签非空)——视觉通道放行视频帧的唯一证据
        var videoLabelRefs: Set<String> = []
        // 批115:改道标志——仅照片范围(交集块包在 contains(.photo) 内,
        // 视频页签交集块不执行,抑制即恒空=验收 medium;视频页签保留旧通道
        // 照常显示帧标签命中)。改道时牌/命名证据只进交集块 a 侧,本通道
        // 整体跳过(含计算,验收 low:全量算完丢弃纯浪费)
        // 批116:词表换 visualTerms(不剔专名/人名)——267 装机实锤「杨如
        // 电脑」:人名被批62/64 旧闸剔除后 semanticTerms 只剩 1 词,整对词
        // 没进交集,走旧整串+双通道 OR 直显 1263 张(杨如照+电脑照各自进门
        // 从未相遇)。人名的精确证据=用户命名(a 侧正查它),交集架构下人名
        // 是天然精确词;旧闸防的「人名走 SigLIP 添乱」不会发生(SigLIP 只
        // 对无精确命中的词跑)。与 isectWords 分支/视觉通道守卫三处同步
        let isectDivert = spec.channel == .semantic && visualTerms.count >= 2
            && imageKinds.contains(.photo)
        if !tokens.isEmpty, spec.channel != .text, !isectDivert {
            // 照片标签行(视频范围不得参与,否则照片漏进视频结果)
            if imageKinds.contains(.photo), let rows = try? store.allPhotoLabels() {
                var scored: [(refKey: String, matches: Int, title: String)] = []
                for row in rows where among?.contains(row.refKey) ?? true {
                    // 批126:复合牌精确匹配(替换 E2 的 flatMap 拆词交集)
                    let m = QueryUnderstanding.labelTokensMatchCount(tokens, row.title)
                    if m > 0 { scored.append((row.refKey, m, row.title)) }
                }
                labelHits = Array(scored.sorted { $0.matches > $1.matches }.prefix(topK).map {
                    SearchHit(kind: .photo, refKey: $0.refKey, frameIndex: 0,
                              space: "label", title: $0.title, date: nil,
                              score: Float($0.matches), color: nil)
                })
            }
            // 视频帧标签:视频侧最可靠的召回(帧画面打 Vision 标签,与照片同款)。
            // SigLIP 图文分数区分度不足(马尔代夫旅行视频 vs 抖音下载视频分不开),
            // 标签零幻觉;结果卡带标签文本可解释
            if scope == .all || scope == .video, let rows = try? store.allVideoFrameLabels() {
                var scored: [(refKey: String, matches: Int, title: String)] = []
                for row in rows where among?.contains(row.refKey) ?? true {
                    // 批126:复合牌精确匹配
                    let m = QueryUnderstanding.labelTokensMatchCount(tokens, row.title)
                    if m > 0 {
                        scored.append((row.refKey, m, row.title))
                        videoLabelRefs.insert(row.refKey)
                    }
                }
                labelHits += scored.sorted { $0.matches > $1.matches }.prefix(topK).map {
                    SearchHit(kind: .videoFrameLabel, refKey: $0.refKey, frameIndex: 0,
                              space: "label", title: $0.title, date: nil,
                              score: Float($0.matches), color: nil)
                }
            }
        }
        // 批115:isectDivert 时上方已整体跳过计算(labelHits 恒空),
        // 此处自然不 append;视频页签/单词/裸搜照旧
        if !labelHits.isEmpty { channels.append((1.6, labelHits)); chLabel = labelHits.count }
        // 批143仪器:标签通道明细——命中的是哪些牌词、各多少张(照片/视频分开
        // 计,同一照片/视频多行只算一次)。通道行的「标签=N」只有总数,看不
        // 出构成:3 (2) 装机 搜 balloon_hotair 标签=56、搜 热气球 标签=7,
        // 差的是「气球 balloon」牌(balloon_hotair 拆出的 balloon 片段顺带
        // 命中)。只在全局搜索记(结果内搜索不刷屏)
        if !labelHits.isEmpty, among == nil {
            var photoSeen = Set<String>(), frameSeen = Set<String>()
            var photoTerms: [String: Int] = [:], frameTerms: [String: Int] = [:]
            for h in labelHits {
                let inserted: Bool
                if h.kind == .videoFrameLabel {
                    inserted = frameSeen.insert(h.refKey).inserted
                } else {
                    inserted = photoSeen.insert(h.refKey).inserted
                }
                guard inserted else { continue }
                for term in QueryUnderstanding.labelTokensMatchedTerms(tokens, h.title ?? "") {
                    if h.kind == .videoFrameLabel { frameTerms[term, default: 0] += 1 }
                    else { photoTerms[term, default: 0] += 1 }
                }
            }
            IndexingCoordinator.DiagLog.shared.event(
                "标签明细[\(query)] 照片\(photoSeen.count): " + Self.countsLine(photoTerms, 20)
                + " | 视频\(frameSeen.count): " + Self.countsLine(frameTerms, 20))
        }

        // 视觉通道:SigLIP2 原生多语言(分词实验已证),中文原文直接查;
        // 不再用语义路由——泛化标签(document/screenshot)会被几乎任何词
        // 以 ≥0.60 命中,造成整库截图照灌进结果(「医学出生证明」事故)
        // 显式「语义:」查询门槛放宽到 0.14(用户点名要语义召回)
        // 文字: 前缀排他:视觉通道(照片/视频帧)不参与
        // 批94:原生语义: 不看 semanticTerms(其逐词过滤闸对整句向量无意义,
        // 专名/纯数字句也会空表直接跳过通道)——判 .native 即跑
        // 批116:语义:多词用 visualTerms 收词(人名不剔)——全人名词对
        // (杨如 管雯)的 semanticTerms 为空,无此放行则交集块永不执行
        if !imageKinds.isEmpty, spec.channel != .text,
           (!semanticTerms.isEmpty || spec.channel == .native
            || (spec.channel == .semantic && visualTerms.count >= 2)), let siglip {
            // so400m 校准(第六十一批):SigLIP 绝对门槛按激活模型缩放
            // (so400m 命中带 = base × 0.87,CI 双模型分布实测,详见
            // ModelManager.siglipGateScale 注释)
            let gate = await MainActor.run { models.siglipGateScale }
            // 批95:so400m 下裸搜/语义: 的中文词走原生模板壳(矩阵三族 3:0
            // 实证);标准版 false=词典英译原配。批107 起单词径与 语义:多词
            // 交集径同用此原料(批106 先扩到平均径,批107 平均退役改交集)
            let nativeZh = await MainActor.run { models.preferNativeZhQuery }
            // 2.0:Base 停用后唯一图像模型是 so400m,上面两个值恒为 0.87 / true
            // (「标准版 false=词典英译」那一半已不存在,见 ModelManager)。本文件
            // 代码零改动,只在此标注——siglipQuery 的 nativeZh 形参与其各调用点
            // 原样保留(其中默认 false 的一处是批95 既有边界,不是遗漏)
            // 批93:语义: 多词=组合概念——各词模板向量「归一化→平均→再归一化」
            // (CLIP 论文 80 模板 ensemble 同款配方)。整串拼嵌的落点由文本塔
            // 注意力决定、不可控(词袋效应:license certificate document 拼串
            // 落 document 带 992 灌屏,换组词可能落荒地);平均向量确定落在
            // 各概念向量的中间地带。裸搜多词不经过此处(批41 改道逐词 AND),
            // 单词两路等价——行为变化仅 语义: 多词,正是要消灭的洪水
            // 批107:平均向量退役——「中间地带」恰是错位所在:用户意图是
            // AND 交集,熔合概念在异质词对上落荒地(259 装机 猫沙发 594 张
            // 房产广告灌屏),改逐词宽召回交集(见下方 isectWords 分支)
            // 批105①:摘要行路径标签与嵌入分支同源赋值——批104 三态标签把
            // 批96 英文整串与批93 平均分支错标成「模板/条件原生」,标准版英文
            // 短语日志失真;标签只能来自实际执行的分支,平均失败降级也自动正确
            let q: [Float]
            var embedPath: String
            // 批143仪器:实际送进 SigLIP 文本塔的查询串(视觉明细行用)
            var sigQueryText = ""
            // 批143仪器:各档地板与该档命中数(视觉明细行用;交集/性别深潜不适用)
            var tierDiag = ""
            // 批109:非 nil=语义:多词交集路径(阶梯/视频帧/空态三处按它改道);
            // pureSig=全部词都无精确命中(唯一保留组级尾线的交集形态)
            var isectWords: [String]? = nil
            var isectPureSig = true
            if spec.channel == .native {
                // 批94:原生向量——唯一规则=官方模板壳+spec.body 原文(未过
                // core 清洗/时间剥离,也不经词典/桥/平均三道变换);多词语句
                // 整句直进,SigLIP 原生判断首次可受控测量
                sigQueryText = QueryUnderstanding.nativeSiglipQuery(spec.body)
                q = try siglip.embedQuery(sigQueryText)
                embedPath = "原生前缀"
            } else if spec.channel == .any, Self.isAsciiPhrase(query) {
                // 批96:英文整串概念——构词空格不当意图分隔,整句(经 core/时间
                // 剥离后的 query)套原生模板壳,与 原生语义: 同款构造
                sigQueryText = QueryUnderstanding.nativeSiglipQuery(query)
                q = try siglip.embedQuery(sigQueryText)
                embedPath = "英文整串"
            } else if spec.channel == .semantic, visualTerms.count >= 2 {
                // 批107:语义:多词 = AND 意图(「猫 沙发」=有猫且有沙发)。
                // 批93/批106 的平均向量是概念熔合:共现词对(阳光 海滩)碰巧
                // 熔出风景照,异质词对(猫 沙发)熔出「毛绒室内质感」——259
                // 装机实测原生「沙发」邻域的房产广告截图 best 抬到 0.151、
                // 尾线 0.128 切完仍 594 张灌屏(258 模板系 84 张)。改逐词宽
                // 召回取交集(与裸搜 AND 线批103 同规),综合分=min(各词分)。
                // 批116:词表=visualTerms(人名不剔,与 isectDivert/视觉守卫
                // 三处同步);q 置空:本路径不消费它,下游消费点按 isectWords 跳过
                isectWords = visualTerms
                q = []
                embedPath = "交集"   // 批110:是否有牌约束在下方交集块内细化(标签∩语义)
            } else {
                let joined = semanticTerms.joined(separator: " ")
                sigQueryText = Self.siglipQuery(joined, nativeZh: nativeZh)
                q = try siglip.embedQuery(sigQueryText)
                // 条件原生的生效线与 siglipQuery 内部一致:仅非 ASCII 串吃原生壳
                embedPath = (nativeZh && !joined.unicodeScalars.allSatisfy(\.isASCII))
                    ? "条件原生" : "模板"
            }
            // 照片与视频帧分开走各自的门槛阶梯:分数分布不同,且照片行为已验收冻结
            var hits: [SearchHit] = []
            if imageKinds.contains(.photo) {
                if let words = isectWords {
                    // 批114(用户逻辑定稿+R1):词分流——所有词先过精确手段
                    // 预判,符合的词用精确结果(不进 SigLIP,不盲目重复筛选),
                    // 不符合的才进 SigLIP:
                    //   a = ∩( 精确词的精确命中:牌∪用户命名 )
                    //   b = ∩( SigLIP 词宽召回 ) + 尾线
                    //   结果 = a ∩ b(一组空时=另一组;a∩b 即结果,不再组级尾线;
                    //   仅全 SigLIP 形态保留批108 尾线)
                    // R1(用户认可):词典直译是多词短语的词无精确资格——
                    // 美女→"beautiful woman"是复合主观概念,牌上的 woman≠美女,
                    // 走 SigLIP;单词直译(桥→bridge/猫→cat/沙发→sofa/海滩→
                    // beach)与词典未收词(阳光)照常查牌,命中即精确词。
                    // 历史教训:批109 死因之一=美女→woman 映射算精确,
                    // bridge∩woman=0;批113 死因=每词都盲目进 SigLIP 统考。
                    // 预期:桥美女=bridge牌(a)∩美女SigLIP+尾线(b)≈几百;
                    // 猫沙发=cat牌∩sofa牌(a)=0(真值0);阳光海滩=beach牌(a)
                    // ∩阳光SigLIP(b)≈几十
                    // 批163(用户拍板「固定为精确词」):「是不是多词短语」改问
                    // QueryUnderstanding.isCompositeTranslation。旧判据看的是
                    // english(for:) 结果里有没有空格,而同名多键名(汽车→car 与
                    // automobile 两个标签键)每次启动可能拼成一个词、也可能拼成
                    // 两个同义词,于是「人 汽车 火车 厨房 浴室 眼镜 耳机 蛋糕 面条」
                    // 这 9 个词在精确词与 SigLIP 词之间随启动变(装机实测:语义:汽车
                    // 海滩 = 4 张 / 93 张,只隔一次重启)。现在固定为精确词;其余词
                    // (单词直译、真短语、复合词、词典未收词)判据与之前逐一相同
                    var preciseSets: [Set<String>] = []
                    var sigWords: [String] = []
                    var firstWordTop: Float = 0
                    // 批164:每个精确词在补精选【之前】的硬证据集(牌 / 命名 / GPS)与词序,
                    // 交集证据日志用;platesByRef 是照片标签牌一览,一次搜索里按需读一次
                    // (精选做截图抑制、证据日志都查它)
                    var hardSets: [Set<String>] = []
                    var hardWords: [String] = []
                    var platesByRef: [String: String]? = nil
                    // 批165:各精确词的精选候选全名单(分数 ≥ 该词精选线的全部,含被截图抑制剔掉的;
                    // refKey → 该词 SigLIP 分数),与 hardWords 同序,「交集被剔」日志用
                    var refineBands: [[String: Float]] = []
                    // 批166:各精确词的精选线(该词最高分 best、精选线 line),与 hardWords 同序,
                    // 「精选线」日志用——离线模拟任何分数线规则都靠它
                    var refineTops: [(best: Float, line: Float)] = []
                    // 批116仪器:逐词类型+命中数(用户要求:词是什么类型、
                    // 中间过程各命中几个、最后交集几个——中间过程透明化)
                    var wordDiag: [String] = []
                    var labelCount = 0
                    var namingCount = 0
                    for t in words {
                        var h: Set<String> = []
                        labelCount = 0
                        namingCount = 0

                        var isPlace = false
                        // 批118修2:地名维度——城市名无视觉特征(教义),SigLIP 是
                        // 死路(269 实锤 上海=SigLIP·R1拦:2 张噪声∩女孩 OCR=2 张
                        // 订单/文章截图);正确证据=GPS 拍摄地∪用户命名(批103 契约,
                        // 不含 OCR——文字含地名的截图不是「在该地拍摄」)
                        if let p = QueryUnderstanding.barePlace(t),
                           let region = await PlaceGeocoder.region(for: p, radius: 50_000) {
                            isPlace = true
                            photo.fetchAllAssets().enumerateObjects { asset, _, _ in
                                if (among?.contains(asset.localIdentifier) ?? true),
                                   Self.assetPasses(asset, dateRange: nil, place: region) {
                                    h.insert(asset.localIdentifier)
                                }
                            }
                            for vt in QueryUnderstanding.scriptVariants(of: p) {
                                for r in ((try? store.searchUserTags(query: vt)) ?? [])
                                    where among?.contains(r) ?? true { namingCount += h.insert(r).inserted ? 1 : 0 }
                            }
                        }
                        if !isPlace, !QueryUnderstanding.isCompositeTranslation(t) {
                            let lt = QueryUnderstanding.labelTokens(t)
                            if !lt.isEmpty {
                                if imageKinds.contains(.photo), let rows = try? store.allPhotoLabels() {
                                    for row in rows where among?.contains(row.refKey) ?? true {
                                        // 批126:复合牌精确匹配
                                        if QueryUnderstanding.labelTokensMatchCount(lt, row.title) > 0 {
                                            labelCount += h.insert(row.refKey).inserted ? 1 : 0
                                        }
                                    }
                                }
                                if scope == .all || scope == .video, let rows = try? store.allVideoFrameLabels() {
                                    for row in rows where among?.contains(row.refKey) ?? true {
                                        // 批126:复合牌精确匹配
                                        if QueryUnderstanding.labelTokensMatchCount(lt, row.title) > 0 {
                                            labelCount += h.insert(row.refKey).inserted ? 1 : 0
                                        }
                                    }
                                }
                            }
                            // 批119(用户分流定稿):OCR 不参与语义交集——文字
                            // 证据归文字栏目(下方 OCR 通道在语义:多词时放行),
                            // 语义 tab 只收画面证据(牌∪命名∪地名GPS∩SigLIP)。
                            // 批117 曾并入 a(杨如电脑 8 张)+批118 曾丢弃——
                            // 都不如分流干净:每张照片去它该去的栏
                            for vt in QueryUnderstanding.scriptVariants(of: t) {
                                for r in ((try? store.searchUserTags(query: vt)) ?? [])
                                    where among?.contains(r) ?? true { namingCount += h.insert(r).inserted ? 1 : 0 }
                            }
                        }
                        if h.isEmpty {
                            sigWords.append(t)
                            wordDiag.append("\(t)=SigLIP·\(QueryUnderstanding.isCompositeTranslation(t) ? "R1拦" : "无命中")")
                        } else {
                            hardSets.append(h)
                            hardWords.append(t)
                            // 批122(用户拍板):已精确词补 SigLIP 词级精选——牌覆盖
                            // 极低的词(猫牌2,273 重建后仍 2:猫娃娃/猫妆/人怀猫
                            // Vision 置信度<0.3 不发牌,名额扩容治不了)的真值通道,
                            // "视觉上确实像"该词(宽召回 best×0.85/0.95 线,批113
                            // 配方回归);⚠️精选只并入已精确词(牌/命名/GPS 先命中),
                            // 不单独抬词——批118 OCR 教训:无牌词并入会形态翻转
                            // (阳光沙滩 a∩b→全精确交集,数量骤变)
                            var refineCount = 0
                            // 批164(用户:3 (23) 装机搜 语义:厨房 猫,唯一的结果是一张订酒店
                            // 的截图——相册里并没有厨房里的猫):精选接截图抑制,与单字阶梯、
                            // 不带前缀的整句路径同一条规则(shouldSuppressScreenshotHit):
                            // Vision 把这张图认成了截图、牌上又没有这个概念、分数不到一档
                            // 线 → 不并入精选。SigLIP2 会读图里的照片和字,房源 / 文章类
                            // 截图对「厨房」「汽车」这类概念词能拿到接近真照片的分数,两个
                            // 词的精选都进了,交集里就成了「同时满足」的假命中。此前全 App
                            // 只有另两处接了这道抑制,这里漏着。批165 收窄(3 (24) 装机:语义:汽车
                            // 海滩 原有 4 张全是只靠精选进的,按弱档那条剔掉 3 张——精选档的
                            // 分数本就在最高分的 85% 以上,「不到一档线」拦不住任何东西,等于
                            // 只要是截图就剔):精选档只剔「整张图只认出纸面」的截图牌
                            // (shouldSuppressRefineScreenshotHit),牌上认出了别的画面的留给交集去判
                            var refineSuppressed = 0
                            var refineBand: [String: Float] = [:]
                            var bandBest: Float = 0
                            var bandLine: Float = 0
                            let wordTokens = QueryUnderstanding.labelTokens(t)
                            let suppressScreenshots = QueryUnderstanding.conceptScreenshotSuppressible(wordTokens, query: t)
                            if suppressScreenshots, platesByRef == nil {
                                platesByRef = Self.plateMap(store)
                            }
                            if let qw = try? siglip.embedQuery(
                                Self.siglipQuery(t, nativeZh: nativeZh)) {
                                let exempt = QueryUnderstanding.floorExemptWords.contains(t)
                                    || QueryUnderstanding.chineseCounterpart(for: t) != nil
                                let wh = Self.dedupByRef(try store.search(
                                    space: siglip.space, kinds: [.photo], query: qw,
                                    limit: topK, minScore: exempt ? 0.04 : 0.08 * gate, among: among))
                                let wb = wh.first?.score ?? 0
                                let line = wb >= 0.13 * gate ? wb * 0.85 : wb * 0.95
                                bandBest = wb
                                bandLine = line
                                for hh in wh where hh.score >= line {
                                    refineBand[hh.refKey] = hh.score
                                    if suppressScreenshots,
                                       QueryUnderstanding.shouldSuppressRefineScreenshotHit(platesByRef?[hh.refKey] ?? nil) {
                                        refineSuppressed += 1
                                        continue
                                    }
                                    refineCount += h.insert(hh.refKey).inserted ? 1 : 0
                                }
                            }
                            let suppressedNote = refineSuppressed > 0 ? "(剔截图\(refineSuppressed))" : ""
                            preciseSets.append(h)
                            refineBands.append(refineBand)
                            refineTops.append((best: bandBest, line: bandLine))
                            wordDiag.append(isPlace
                                ? "\(t)=精确·地名∪名\(namingCount)∪精\(refineCount)\(suppressedNote):\(h.count)"
                                : "\(t)=精确·牌\(labelCount)∪名\(namingCount)∪精\(refineCount)\(suppressedNote):\(h.count)")
                        }
                    }
                    // a 的词间运算按形态分流(用户定规):
                    //   全精确(无 SigLIP 词)→词间交集——所有词都要有牌证据,
                    //     AND 语义(cat牌∩sofa牌,猫沙发=0,266 装机验证);
                    //   有 SigLIP 词→精确词并集=证据池,SigLIP 词做主筛
                    //     (桥猫美女=(bridge牌∪cat牌)∩美女SigLIP=「桥上或
                    //     猫旁的美女」——精确词之间不互筛,证据池∪主筛∩)
                    var aKeys: Set<String>? = nil
                    if !preciseSets.isEmpty {
                        if sigWords.isEmpty {
                            var a = preciseSets[0]
                            for s in preciseSets.dropFirst() { a.formIntersection(s) }
                            aKeys = a
                        } else {
                            var a = Set<String>()
                            for s in preciseSets { a.formUnion(s) }
                            aKeys = a
                        }
                    }
                    // b:SigLIP 词命中(仪器记每词命中数)。
                    // 批117修(topK 截断):有 a(精确证据池)时对 a 集合逐词
                    // 打分而非全库宽召回再交——268 装机实锤「阳光 沙滩」:
                    // beach牌17张∩阳光宽召回4000(topK 截断在 0.110)=1,
                    // 16 张阳光分∈[0.070,0.110) 的海滩照被截断线挡在 b 外;
                    // among(a) 打分数学等价(∩a 的命中=a 内≥地板)且小集合
                    // 全量无截断。全 SigLIP 形态(a 空)保持批107 全库宽召回
                    var bKeys: Set<String>? = nil
                    // 批172(用户:「人与火车最明显的错误就是排最前面的两张…可以修的掉吗?」):精确∩语义形态
                    // 里 SigLIP 词不再只要 ≥ 地板——按「相对分 z」(这个词在该照片自己的 66 个参照分里
                    // 有多突出,见 VectorStore.searchRelative)卡线。线随词变:先数该词在全库 z ≥ relativeZ
                    // 的命中有多少张(N_z);N_z ≥ SiglipWordGate.trustedZCountLine = 模型认得清这个词
                    // (3 (31) 装机:身份证 66、鱼 38),池内命中要 z ≥ hardLine(2.0);否则 = 说不清
                    // (人 0、江 0——参照词里有 女人 / 男人 / 人群 / 河流 / 湖 这些近亲,z 天然压低),
                    // 要 z ≥ softLine(1.0)。3 (31) 取证对出来的:身份证 杨如 对的前 20 张 z ≥ 2.2、
                    // 错的 ≤ 1.5;鱼 花 28 张全 < 1(应为 0);人 火车 对的 ≥ 1.1、错的 ≤ 0.9(证件打印页 /
                    // App 截图 / 没人的铁轨站台);桥 江 去 15 留 136(牌坊那张 z 2.0 留下)。
                    // 阳光 这类气氛词 N_z 多半为 0 → 走 1.0 线(未量,装上要看阳光 沙滩)。
                    // 尾线照旧不施加(批114);纯 SigLIP 形态与全精确形态不受影响
                    var mixedGate: [(word: String, trusted: Int, line: Float, before: Int, after: Int,
                                     z: [String: Float])] = []
                    for t in sigWords {
                        guard let qw = try? siglip.embedQuery(
                            Self.siglipQuery(t, nativeZh: nativeZh)) else { continue }
                        let exempt = QueryUnderstanding.floorExemptWords.contains(t)
                            || QueryUnderstanding.chineseCounterpart(for: t) != nil
                        let floor: Float = exempt ? 0.04 : 0.08 * gate
                        let amongSet = aKeys ?? among
                        let wh = Self.dedupByRef(try store.search(
                            space: siglip.space, kinds: [.photo], query: qw,
                            limit: max(topK, (amongSet?.count ?? 0) * 8),
                            minScore: floor, among: amongSet))
                        if bKeys == nil { firstWordTop = wh.first?.score ?? 0 }
                        var kept = wh
                        var gateNote = ""
                        if aKeys != nil, !wh.isEmpty, let refVecs = try? relativeReferenceVectors(siglip) {
                            let refs = wh.map { $0.refKey }
                            var zby: [String: Float] = [:]
                            if let rows = try? store.searchRelative(
                                space: siglip.space, kinds: [.photo], query: qw, refs: refVecs,
                                limit: max(refs.count, 1), minAbs: -1,
                                minZ: -Float.greatestFiniteMagnitude, only: refs) {
                                for r in rows { zby[r.hit.refKey] = r.z }
                            }
                            let trusted = siglipWordTrustedCount(
                                t, query: qw, floor: floor, space: siglip.space, store: store, refVecs: refVecs)
                            let line = SiglipWordGate.line(trustedCount: trusted)
                            kept = wh.filter { (zby[$0.refKey] ?? -99) >= line }
                            gateNote = "(卡线 认得清=\(SiglipWordGate.isHard(trustedCount: trusted) ? "是" : "否") 全库z≥2.9=\(trusted) 线=\(line) 过地板\(wh.count)→\(kept.count))"
                            mixedGate.append((word: t, trusted: trusted, line: line,
                                              before: wh.count, after: kept.count, z: zby))
                        }
                        let keys = Set(kept.map(\.refKey))
                        bKeys = bKeys.map { $0.intersection(keys) } ?? keys
                        if let i = wordDiag.firstIndex(where: { $0.hasPrefix("\(t)=") }) {
                            wordDiag[i] += ":\(wh.count)\(gateNote)"
                        }
                    }
                    // 结果=a∩b(一组空时=另一组);精确参与即定型,尾线只在
                    // 全 SigLIP 形态由组级施加(下方 tailFactor 按 isectPureSig)
                    var result: Set<String>
                    if let a = aKeys {
                        result = sigWords.isEmpty ? a : a.intersection(bKeys ?? [])
                    } else {
                        result = bKeys ?? []
                    }
                    // 批170(用户在 A / B 里选 B:「还是 b」):截图复核。建索引时给每张截图算好 3×3 块向量
                    // (IndexingCoordinator 截图分块相位,存 photoTile 行),这里直接查:有块记录的截图,每个
                    // 「只靠精选进来」的词(没有牌 / 命名硬证据)都要有一块过线,不过的从交集里去掉。
                    // 线表在 TileRule(汽车 → 汽车 / 车辆 ≥0.135、自行车 ≥0.145;海滩 → ≥0.13),都来自
                    // 批167~169 三轮取证:真汽车 0.148~0.167、有汽车缩略图的截图 0.143、无汽车截图 ≤0.127、
                    // 鹈鹕骑自行车那块对「自行车」0.170、对「汽车」只有 0.121。只验全精确形态;
                    // 真照片没有块记录,不受影响;没有线表的词不验(没数据就没线);块还没算的截图不验
                    var tileRemoved = 0
                    if sigWords.isEmpty, !result.isEmpty,
                       hardWords.contains(where: { TileRule.members(for: $0) != nil }),
                       let withTiles = try? store.refKeysWithTiles() {
                        let candidates = result.filter { withTiles.contains($0) }
                        if !candidates.isEmpty {
                            var failing: Set<String> = []
                            var notes: [String: [String]] = [:]
                            for (j, w) in hardWords.enumerated() {
                                guard TileRule.members(for: w) != nil else { continue }
                                // 只验「只靠精选」的词:这个词有硬证据(牌 / 命名 / GPS)的不用验
                                let need = candidates.filter { !hardSets[j].contains($0) }
                                guard !need.isEmpty else { continue }
                                var best: [String: [String: Float]] = [:]      // ref → 提示语 → 最高块
                                for m in TileRule.members(for: w) ?? [] {
                                    guard let qw = try? siglip.embedQuery(QueryUnderstanding.nativeSiglipQuery(m.prompt)),
                                          let tileHits = try? store.tileBest(space: siglip.space, refKeys: Array(need), query: qw)
                                    else { continue }
                                    for (ref, h) in tileHits { best[ref, default: [:]][m.prompt] = h.score }
                                }
                                for ref in need {
                                    guard let v = TileRule.verdict(word: w, best: best[ref] ?? [:]) else { continue }
                                    notes[ref, default: []].append("\(w)=\(v.passed ? "过" : "不过")(\(v.detail))")
                                    if !v.passed { failing.insert(ref) }
                                }
                            }
                            if !failing.isEmpty {
                                result.subtract(failing)
                                tileRemoved = failing.count
                            }
                            for ref in candidates.sorted().prefix(8) {
                                IndexingCoordinator.DiagLog.shared.event(
                                    "截图复核[\(query)] \(ref.prefix(8)) \(notes[ref]?.joined(separator: " ") ?? "") → \(failing.contains(ref) ? "去" : "留")")
                            }
                            IndexingCoordinator.DiagLog.shared.event(
                                "截图复核[\(query)] 验了 \(candidates.count) 张 未验 \(result.count - candidates.count + tileRemoved) 张(没有块记录) 去掉 \(tileRemoved) 张")
                        }
                    }
                    isectPureSig = (aKeys == nil)
                    // 排序分:结果集上逐词(全部词)SigLIP min(证据强度;
                    // 牌命中照片无该词 SigLIP 分者按已有分计;视频多帧同
                    // refKey 保最高,与性别对比同规)
                    var sigMin: [String: Float] = [:]
                    if !result.isEmpty {
                        for t in words {
                            guard let qw = try? siglip.embedQuery(
                                Self.siglipQuery(t, nativeZh: nativeZh)) else { continue }
                            let scored = Self.dedupByRef((try? store.search(
                                space: siglip.space, kinds: [.photo, .videoFrame], query: qw,
                                limit: max(topK, result.count * 8), minScore: -1, among: result)) ?? [])
                            for s in scored {
                                sigMin[s.refKey] = min(sigMin[s.refKey] ?? .greatestFiniteMagnitude, s.score)
                            }
                        }
                    }
                    // 批164 仪器:有精确词参与、交集很小(≤8 张)时,列出每张是怎么进来的
                    // ——各精确词是有硬证据(牌 / 命名 / GPS,记「牌」)还是只靠精选(记「精」),
                    // SigLIP 词记「图」。「同时满足」的成员本该有硬证据;装机核对假命中
                    // (如 房源截图)靠这一行。交集大时不记(防刷日志)
                    // 批166 再加三样(3 (25) 装机:语义:汽车 海滩 3 张全靠精选,最低分 0.127~0.137
                    // 挤在一起,分不开「有汽车的」和「没汽车的」):①每个词各自的精选分数与名次
                    // (精0.142#7/62);②每个词各自的相对分 z——这个词在该照片自己的 66 个参照分
                    // 里有多突出,与单字路径同一个 searchRelative(批152 数据:绝对分在真机相册上
                    // 分不开真伪,相对分分得开),只对这些 ref 算;③文字开头与文字里字面出现的
                    // 各个词。另记一行「精选线[词]」(各词最高分 / 精选线 / 候选数)——离线模拟
                    // 任何「分数线」规则都够用。「交集被剔」(批165;每个词的精选候选里都有、却
                    // 不在结果里的,多半是两边都被截图抑制剔了)同一格式。两类各最多 8 行
                    var evidenceDropped: [String] = []
                    if aKeys != nil, sigWords.isEmpty, refineBands.count >= 2 {
                        var commonBand = Set(refineBands[0].keys)
                        for band in refineBands.dropFirst() { commonBand.formIntersection(band.keys) }
                        evidenceDropped = commonBand.filter { !result.contains($0) }
                            .sorted { (refineBands[0][$0] ?? 0) > (refineBands[0][$1] ?? 0) }
                    }
                    let evidenceKept: [String] = (aKeys != nil && !result.isEmpty && result.count <= 8)
                        ? result.sorted { (sigMin[$0] ?? 0) > (sigMin[$1] ?? 0) } : []
                    let evidenceDroppedTop = Array(evidenceDropped.prefix(8))
                    if !evidenceKept.isEmpty || !evidenceDroppedTop.isEmpty {
                        if platesByRef == nil { platesByRef = Self.plateMap(store) }
                        let evPlates = platesByRef ?? [:]
                        let evRefs = evidenceKept + evidenceDroppedTop
                        let evOCR = (try? store.ocrSnippets(refKeys: evRefs, maxChars: 40)) ?? [:]
                        var evZ: [[String: Float]] = []
                        if let refVectors = try? relativeReferenceVectors(siglip) {
                            for w in hardWords {
                                var zByRef: [String: Float] = [:]
                                if let qw = try? siglip.embedQuery(Self.siglipQuery(w, nativeZh: nativeZh)),
                                   let rows = try? store.searchRelative(
                                    space: siglip.space, kinds: [.photo], query: qw, refs: refVectors,
                                    limit: max(topK, evRefs.count), minAbs: -1,
                                    minZ: -Float.greatestFiniteMagnitude, only: evRefs) {
                                    for r in rows { zByRef[r.hit.refKey] = r.z }
                                }
                                evZ.append(zByRef)
                            }
                        }
                        let evWordParts: (String) -> String = { ref in
                            var parts: [String] = []
                            for (j, w) in hardWords.enumerated() {
                                if hardSets[j].contains(ref) {
                                    parts.append("\(w)=牌")
                                } else if let s = refineBands[j][ref] {
                                    let rank = refineBands[j].values.filter { $0 > s }.count + 1
                                    var zText = ""
                                    if evZ.count == hardWords.count, let z = evZ[j][ref] {
                                        zText = String(format: " z%.2f", Double(z))
                                    }
                                    parts.append("\(w)=\(preciseSets[j].contains(ref) ? "精" : "剔")"
                                        + String(format: "%.3f", Double(s)) + "#\(rank)/\(refineBands[j].count)\(zText)")
                                } else {
                                    parts.append("\(w)=" + (preciseSets[j].contains(ref) ? "名" : "无"))
                                }
                            }
                            for w in sigWords { parts.append("\(w)=图") }
                            return parts.joined(separator: " ")
                        }
                        let evTail: (String) -> String = { ref in
                            let ocr = evOCR[ref] ?? ""
                            let mentioned = words.filter { ocr.contains($0) }.joined(separator: ",")
                            return "含=\(mentioned) 牌=\((evPlates[ref] ?? "").prefix(70)) 文=\(ocr)"
                        }
                        for ref in evidenceKept {
                            IndexingCoordinator.DiagLog.shared.event(
                                "交集证据[\(query)] \(ref.prefix(8)) \(evWordParts(ref)) 分=\(sigMin[ref] ?? 0) \(evTail(ref))")
                        }
                        for ref in evidenceDroppedTop {
                            IndexingCoordinator.DiagLog.shared.event(
                                "交集被剔[\(query)] \(ref.prefix(8)) \(evWordParts(ref)) \(evTail(ref))")
                        }
                        if refineTops.count == hardWords.count, !hardWords.isEmpty {
                            var lineParts: [String] = []
                            for (j, w) in hardWords.enumerated() {
                                lineParts.append("\(w) 最高=" + String(format: "%.3f", Double(refineTops[j].best))
                                    + " 线=" + String(format: "%.3f", Double(refineTops[j].line))
                                    + " 候选=\(refineBands[j].count)")
                            }
                            IndexingCoordinator.DiagLog.shared.event(
                                "精选线[\(query)] " + lineParts.joined(separator: " | "))
                        }
                    }
                    hits = result.map { ref -> SearchHit in
                        SearchHit(kind: .photo, refKey: ref, frameIndex: 0,
                                  space: "isect", title: nil, date: nil,
                                  score: sigMin[ref] ?? 0, color: nil)
                    }.sorted { $0.score > $1.score }
                    // 批171/172 仪器:精确∩语义形态——每个 SigLIP 词一行卡线汇总(认不认得清、全库 z ≥ 2.9 的
                    // 张数、线、过地板 → 过线),再按显示顺序逐张记前 12 张(各精确词的证据类型、各 SigLIP 词的
                    // z、牌面)。装机核对「去掉的是不是不对的、留下的对不对」靠它
                    if !mixedGate.isEmpty {
                        for g in mixedGate {
                            IndexingCoordinator.DiagLog.shared.event(
                                "交集卡线[\(query)] 词=\(g.word) 认得清=\(SiglipWordGate.isHard(trustedCount: g.trusted) ? "是" : "否") 全库z≥2.9=\(g.trusted) 线=\(g.line) 过地板=\(g.before) 过线=\(g.after)")
                        }
                        if platesByRef == nil { platesByRef = Self.plateMap(store) }
                        let gatePlates = platesByRef ?? [:]
                        for (rank, h) in hits.prefix(12).enumerated() {
                            var parts: [String] = []
                            for (j, w) in hardWords.enumerated() {
                                let ev = hardSets[j].contains(h.refKey) ? "硬" : (preciseSets[j].contains(h.refKey) ? "精" : "-")
                                parts.append("\(w)=\(ev)")
                            }
                            for g in mixedGate {
                                parts.append(String(format: "%@=z%.1f", g.word, g.z[h.refKey] ?? -99))
                            }
                            IndexingCoordinator.DiagLog.shared.event(
                                "交集卡线[\(query)] #\(rank + 1) \(String(h.refKey.prefix(8))) \(parts.joined(separator: " ")) 牌=\((gatePlates[h.refKey] ?? "").prefix(60))")
                        }
                    }
                    embedPath = aKeys == nil ? "交集"
                        : (sigWords.isEmpty ? "精确交集" : "精确∩语义")
                    // 批116仪器:逐词类型/命中数+a/b/交集,与组级摘要行配合
                    // (词=精确·牌X∪名Y:总数 | 词=SigLIP·原因:召回数)
                    IndexingCoordinator.DiagLog.shared.event(
                        "语义明细[\(query)] " + wordDiag.joined(separator: " ")
                        + " a=\(aKeys?.count ?? 0) b=\(bKeys?.count ?? 0) 交集=\(result.count) 复核去=\(tileRemoved)")
                    // 批173仪器:库里的 App 自身截图(画面通道已排除,见 AppSelfText)——张数 + 前几张的
                    // 文字开头。装机核对「排最前的那两张结果页截图有没有被认出来」靠它
                    let appSelf = store.appSelfRefs()
                    if !appSelf.isEmpty {
                        let shown = Array(appSelf.sorted().prefix(20))
                        let heads = (try? store.ocrSnippets(refKeys: shown, maxChars: 24)) ?? [:]
                        IndexingCoordinator.DiagLog.shared.event(
                            "App自身截图[\(query)] 全库=\(appSelf.count) 张(画面结果里已排除)"
                            + shown.map { " \($0.prefix(8))(\(heads[$0] ?? ""))" }.joined())
                    }
                    // 交集空:空态提示用首个 SigLIP 词最高分(下方空态守卫段
                    // 按 isectWords 跳过;不引行号——批107 验收教训)
                    if hits.isEmpty, !sigWords.isEmpty { lastSemanticTopScore = firstWordTop }
                } else if genderDive {
                    // 深潜:第三档地板直取(阶梯与薄判都不适用——品类词要的是
                    // 全量召回,质量裁决交给下方性别对比线)
                    let floor: Float = (among != nil ? 0.03 : 0.08) * gate
                    hits = Self.dedupByRef(try store.search(
                        space: siglip.space, kinds: [.photo], query: q, limit: topK,
                        minScore: floor, among: among))
                } else {
                let floor: Float = (semanticOnly ? 0.25 : 0.30) * gate
                hits = Self.dedupByRef(try store.search(
                    space: siglip.space, kinds: [.photo], query: q, limit: topK,
                    minScore: floor, among: among))
                tierDiag += String(format: "一档%.3f=%d ", floor, hits.count)
                // 弱信号兜底:品牌词/抽象词(「微信」「聊天」)对截图的视觉相似度
                // 天然低于常规门槛,一刀切会整词清零(2026-10-10 用户实测三个词全空);
                // 降档条件=薄判(不足 tierMinResults,第六十二批)
                if hits.count < Self.tierMinResults {
                    let tier2: Float = 0.18 * gate
                    hits = Self.dedupByRef(try store.search(
                        space: siglip.space, kinds: [.photo], query: q, limit: topK,
                        minScore: tier2, among: among))
                    tierDiag += String(format: "二档%.3f=%d ", tier2, hits.count)
                }
                if hits.count < Self.tierMinResults {
                    // 第三档分两种:全局地板 0.08(旧注释称「高于无关带上沿」,
                    // so400m 实测噪声带已越过此线——智搜 187/id 15/动物尾部三案,
                    // 故不再常规启用);结果内 0.03——用户点名的小集合里相对排名
                    // 优先,弱分真匹配(证件照对「身份证」只有 0.05-0.08)也要
                    // 浮顶,噪声由低置信尾线 0.95 收。
                    // 第六十八批:全局模式改反空兜底——文字通道已有命中或上两档
                    // 已有命中时不再换底网(判据与三案实测见 floorTierPermitted)
                    // 第七十二批:探测与文字通道同口径(原词+繁→简转换词)——
                    // 文字通道命中过任一变体即算 covered,否则繁体词探测简体库恒空
                    let probeTerms = (terms.isEmpty ? [query] : terms)
                        .flatMap { QueryUnderstanding.scriptVariants(of: $0) }
                    // 批82:底网豁免白名单(floorExemptWords)+英文证件桥;
                    // 批90:驾驶证/驾照入白名单
                    let exempt = probeTerms.contains {
                        QueryUnderstanding.floorExemptWords.contains($0)
                            || QueryUnderstanding.chineseCounterpart(for: $0) != nil
                    }
                    // 批91:证件类豁免词的底网固定、不随模型缩放——so400m
                    // 分布整体下移(批61),0.08×0.87=0.070 捞不到真卡(244 装机:
                    // licence/驾驶证 语义全空,用户确认在 so400m);批43 先例本是
                    // 0.05-0.08,白名单窄+模板已收窄,固定值不放杂音。
                    // 批92:0.05→0.04——ANE 查询嵌入非确定(±0.005 抖动,见
                    // SigLIPEmbedder.queryVecCache),卡分数贴线会话间横跳,
                    // 0.04 留出抖动余量;反空兜底维持 0.08×gate
                    let floor: Float
                    if among != nil {
                        floor = 0.03
                    } else if exempt {
                        floor = 0.04
                    } else {
                        floor = 0.08 * gate
                    }
                    if Self.floorTierPermitted(
                        among: among, semanticOnly: semanticOnly, upperTierEmpty: hits.isEmpty,
                        aliasExempt: exempt,
                        textCovered: !semanticOnly && probeTerms.contains {
                            !((try? store.searchOCR(query: $0)) ?? []).isEmpty }) {
                        hits = Self.dedupByRef(try store.search(
                            space: siglip.space, kinds: [.photo], query: q, limit: topK,
                            minScore: floor, among: among))
                        tierDiag += String(format: "三档%.3f=%d ", floor, hits.count)
                    }
                }
                }
            }
            if imageKinds.contains(.videoFrame), isectWords == nil {
                // 批107:交集路径不含视频帧——AND 即精度,多词交集下单帧分无
                // 稳定语义;打了对应标签的视频仍由标签通道(零幻觉)独立承载
                // 真尺度校准:纯 SigLIP 的视频帧区分度不足——古庙绿崖 0.11 vs 真海滩 0.13-0.14,
                // 相对标定尾线必然放进噪声(2026-10-12 马尔代夫实测)。按 113 确立的通道优先级
                // (标签零幻觉 > OCR > SigLIP 兜底),视频帧入场必须有实据:
                // 帧标签与查询词有交集,或分数 ≥0.15 的强信号
                var vHits = Self.dedupByRef(try store.search(
                    space: siglip.space, kinds: [.videoFrame], query: q, limit: topK,
                    minScore: 0.08 * gate, among: among))
                vHits = vHits.filter { videoLabelRefs.contains($0.refKey) || $0.score >= 0.15 * gate }
                hits.append(contentsOf: vHits)
                hits = Self.dedupByRef(hits)
            }
            // 兜底后仍空 = 全库最高分都不到 0.08,记下最高原始分供空态提示
            // (批107:交集路径的空态分已在交集计算内置,此处须跳过——q 为空数组)
            if hits.isEmpty, isectWords == nil {
                lastSemanticTopScore = (try? store.search(
                    space: siglip.space, kinds: imageKinds, query: q, limit: 1,
                    minScore: -1, among: among))?.first?.score
            }
            // 第五十批:性别词对比过滤——SigLIP 绝对分区分男女弱(0.08 地板
            // 男女同放行,用户实测搜 woman 杨如程玉婷混列),相对差才可靠
            // (第五十五批真实照片+文献式提示词实测:女照 +0.030~+0.049 /
            // 男照 -0.056~-0.023 / 中性 -0.002~+0.004)。对比串用文献标准
            // 「a photo of a woman/man」(CVPR 2025 口径),正反向对称打分,
            // 只留正向分领先 ≥0.010 的命中(女性最低值3倍余量,中性最高值
            // 2倍间隔);合影两性
            // 分数相抵(差≈0)也被滤掉——性别词搜索要的是单一性别主导的照片。
            // 第五十一/五十二/五十三批收紧:①逐词探测(多词整串查单词表不命中);
            // ②反查 among=本组命中集 + limit×8 余量(limit 截的是行数不是键数,
            // 视频多帧行数可超 limit;×8 覆盖后仍截断者按 0 放行=与旧行为同,不劣化);
            // ③正反向都用性别单词嵌入打分——hits.score 是整串 concept 的分,
            // 多词查询下与单词反向分做差不符 0.012 的单词-单词标定口径,边距一律对称
            // 批121:交集路径豁免性别对比——第五十批的对比闸为「单词性别
            // 搜索」设计(SigLIP 分不清男女,靠正反向边距);交集场景照片
            // 已过牌+SigLIP 双重关,再砍边距把 272 的桥美女 7→1(合影/侧脸/
            // 远景的边距普遍 <0.010)。单词径照旧用对比闸,女人搜索不受影响
            // 批123(用户拍板)收窄:全 SigLIP 形态(isectPureSig,两词均无
            // 牌/命名/GPS,如 美女+阳光)不豁免——该形态无牌关,豁免理由
            // 「已过双重关」不成立,且性别词同时免尾线=两闸齐开;收窄后与
            // 单词径同款裁决(对比把关)。车道②(有精确证据,桥美女)豁免保持
            if isectWords == nil || isectPureSig,
               let oppTerm = terms.first(where: { QueryUnderstanding.genderOpposite(of: $0) != nil }) ?? genderAliasTerm,
               let pair = QueryUnderstanding.genderContrast(of: oppTerm),
               let qFwd = try? siglip.embedQuery(pair.fwd),
               let qOpp = try? siglip.embedQuery(pair.opp) {
                let cands = Set(hits.map(\.refKey))
                func scores(_ query: [Float]) -> [String: Float] {
                    Dictionary(((try? store.search(space: siglip.space, kinds: imageKinds, query: query,
                                  limit: max(topK, cands.count * 8), minScore: 0, among: cands)) ?? [])
                        .map { ($0.refKey, $0.score) },
                    uniquingKeysWith: { max($0, $1) })   // 视频多帧同 refKey,保最高分
                }
                let fwdScores = scores(qFwd)
                let oppScores = scores(qOpp)
                hits = Self.dedupByRef(hits.filter {
                    ((fwdScores[$0.refKey] ?? $0.score) - (oppScores[$0.refKey] ?? 0)) >= 0.010
                })
            }
            // 批181(用户 2026-11-30 凌晨:「截图上有男人也算呀,有时候只是找数据不一定专挑相片,你得确保是男的吧」):
            // 性别词的画面命中过两道新关——截图不剔。
            // ① 先得有人:牌(全牌)里必须有「人」的标签(QueryUnderstanding.plateHasPerson)。3 (40) 装机「2024 男人」
            //    57 张里 43 张牌上无人(文档 / 截图 34 + 笔记本 / 钱 / 桌子 9),全库对比边距之后 968 张里 ≥452 张无人
            //    (diag 牌词分布 people=516);苹果的标签在用户相册里从不标男女(man / woman 全库 0 个),「有人」是
            //    标签系统能给的唯一硬证据。用户本人 4 张自拍就在那 57 张里(第 5 / 6 / 9 / 11 名),people 排在全牌
            //    第 6~10 个位——所以看全牌。视频帧看帧牌:任一帧有人就算。
            // ② 中文第二意见:英文对比边距(上面 ≥0.010)照旧,再用中文「男人 / 女人」各打一次分,反义词的分比本义词
            //    高出 0.005 以上的不要(QueryUnderstanding.genderSecondOpinionRejects,容差依据见那边的注释)。
            // 只管单词径(年份剥成时间筛子后剩下的那个词、语义: / 原生语义: 单词、结果内单词);多词交集路径不走这里
            if genderDive, isectWords == nil, !hits.isEmpty {
                let genderKey = terms.first(where: { QueryUnderstanding.genderOpposite(of: $0) != nil }) ?? genderAliasTerm
                var personRefs = Set<String>()
                if imageKinds.contains(.photo), let rows = try? store.allPhotoLabels() {
                    for r in rows where QueryUnderstanding.plateHasPerson(r.title) { personRefs.insert(r.refKey) }
                }
                if imageKinds.contains(.videoFrame), let rows = try? store.allVideoFrameLabels() {
                    for r in rows where QueryUnderstanding.plateHasPerson(r.title) { personRefs.insert(r.refKey) }
                }
                let afterContrast = hits.count
                hits = hits.filter { personRefs.contains($0.refKey) }
                let noPerson = afterContrast - hits.count
                var oppositeLed = 0
                if let genderKey, let zhPair = QueryUnderstanding.genderChinesePair(of: genderKey),
                   let qZhFwd = try? siglip.embedQuery(Self.siglipQuery(zhPair.fwd, nativeZh: true)),
                   let qZhOpp = try? siglip.embedQuery(Self.siglipQuery(zhPair.opp, nativeZh: true)) {
                    let cands = Set(hits.map(\.refKey))
                    func zhScores(_ query: [Float]) -> [String: Float] {
                        Dictionary(((try? store.search(space: siglip.space, kinds: imageKinds, query: query,
                                  limit: max(topK, cands.count * 8), minScore: 0, among: cands)) ?? [])
                            .map { ($0.refKey, $0.score) },
                            uniquingKeysWith: { max($0, $1) })   // 视频多帧同 refKey,保最高分
                    }
                    let zhFwd = zhScores(qZhFwd)
                    let zhOpp = zhScores(qZhOpp)
                    let beforeOpinion = hits.count
                    hits = hits.filter {
                        !QueryUnderstanding.genderSecondOpinionRejects(fwd: zhFwd[$0.refKey] ?? 0, opp: zhOpp[$0.refKey] ?? 0)
                    }
                    oppositeLed = beforeOpinion - hits.count
                }
                IndexingCoordinator.DiagLog.shared.event(
                    "性别取证[\(query)] 对比后=\(afterContrast) 无人剔=\(noPerson) 反义剔=\(oppositeLed) 余=\(hits.count)")
            }
            // 相对尾部截断:远弱于头部的长尾(如「人」里混入的屏幕翻拍照)直接砍掉。
            // 低置信收紧(真尺度 2026-10-12):整组最佳 <0.13 = 没有真匹配,列表全是
            // 人像/风景基线噪声(同一张海景人像 马尔代夫0.09/护照0.12/身份证0.12),
            // 此时尾线收到 best×0.95 只留贴近最佳的一小撮,不灌整屏
            let best = hits.first?.score ?? 0
            // 性别词深潜豁免尾线(第六十三批):尾线以最佳分为基准,最佳 0.35 时
            // 85% 线=0.298,下探捞回的低分段真命中会被一刀全砍,深潜白做;
            // 性别词的噪声闸=对比边距(0.010),尾线职责由它接管
            // 批114:尾线只作用于全 SigLIP 形态(无任何精确词,批108 行为);
            // 精确词参与(a∩b)即结果——用户逻辑:筛完再去 SigLIP,交集就是
            // 结果,不再尾线(否则会把牌筛出的真值按 SigLIP 分二次错砍);
            // 性别词豁免与全局同规(深潜的裁决在对比边距)
            let tailFactor: Float = genderDive || (isectWords != nil && !isectPureSig)
                ? 0 : (best >= 0.13 * gate ? 0.85 : 0.95)
            // 批104⑤:语义查询摘要行——分数带从「推断」变「读数」:边界项抖动
            // (255 装机 原生语义:阳光 9→10 的 ±0.005 疑云)、档位取舍、尾线
            // 切割,此后全部凭 diag.log 原始分定案,不再靠猜
            // 批108:增记「尾线后」计数——命中=尾线切割前(诊断阶梯),尾线后=
            // 切割后幸存(≈界面语义通道基数,259 装机曾把命中数误当界面数,
            // 两口径并列后不再靠推算)
            var survivors = best > 0 && tailFactor > 0
                ? hits.filter { $0.score >= best * tailFactor } : hits
            IndexingCoordinator.DiagLog.shared.event(
                String(format: "语义[%@] 路径=%@ 命中=%d best=%.3f min=%.3f 尾线后=%d",
                       query,
                       embedPath,
                       hits.count, best, hits.map(\.score).min() ?? 0, survivors.count))
            // 批153(用户「做」;批156 起默认打开):相对分命中——绝对分阶梯与尾线之后,
            // 再按「这个词在该照片自己的 66 词分数里有多突出」(z,见
            // VectorStore.searchRelative)补一批照片:不在幸存集里的并进来,随后照旧过下面的
            // 截图抑制(批152 数据:相对分对库里没有的词也更灵敏——无人机 44→69,其中 63 张
            // 是截图牌;截图抑制正是它的闸)。不吃尾线(相对分命中的绝对分天然低于头部,套
            // 尾线等于全砍);只管全局单词径,交集/性别深潜/结果内不参与。
            // 批155(批154 的 v3 装机数据,视频帧 1062 行):只凭分数进场的视频帧(帧标签与
            // 查询词没有交集)再过一道相对分 z ≥ relativeFrameZ,过了的排在相对分照片命中
            // 后面(批154:它们是比相对分命中更弱的证据)。开关关着时这里整段不走
            if Self.relativeScoreEnabled, !q.isEmpty, among == nil, isectWords == nil, !genderDive,
               imageKinds.contains(.photo) || imageKinds.contains(.videoFrame),
               let refs = try? relativeReferenceVectors(siglip) {
                var weakFrames: [SearchHit] = []
                if imageKinds.contains(.videoFrame) {
                    // 只凭分数进场:帧标签与查询词没有交集,分数够视频线 0.15×gate(0.1305)、
                    // 够不着照片二档线 0.157。3 (14) 装机搜 鱼:4 个这样的视频,湖边自拍 ×2
                    // (z 0.87 / 0.68)、手写笔记(z 1.04)与鱼无关,水下那个(z 2.45)相关
                    let isWeakFrame: (SearchHit) -> Bool = {
                        $0.kind == .videoFrame && !videoLabelRefs.contains($0.refKey)
                    }
                    weakFrames = survivors.filter(isWeakFrame)
                    if !weakFrames.isEmpty {
                        // 同一个视频只要有一帧过线就算过(与校准分析同口径:每个视频取最高的一帧)
                        let passed = Set(((try? store.searchRelative(
                            space: siglip.space, kinds: [.videoFrame], query: q, refs: refs,
                            limit: 1_000_000, minAbs: 0.08 * gate, minZ: Self.relativeFrameZ)) ?? [])
                            .map { $0.hit.refKey })
                        let before = weakFrames.count
                        weakFrames = weakFrames.filter { passed.contains($0.refKey) }
                        tierDiag += "视频过相对分 \(before)→\(weakFrames.count) "
                        survivors.removeAll(where: isWeakFrame)
                    }
                }
                if imageKinds.contains(.photo) {
                    let kept = Set(survivors.map(\.refKey))
                    // 返回的相对分命中已按 z 从高到低排:接在绝对分命中后面(下游按名次融合,
                    // 通道内的顺序就是相关性顺序),不重新按绝对分排
                    let rel = ((try? store.searchRelative(
                        space: siglip.space, kinds: [.photo], query: q, refs: refs,
                        limit: topK, minAbs: 0.08 * gate, minZ: Self.relativeZ)) ?? [])
                        .filter { !kept.contains($0.hit.refKey) }
                    if !rel.isEmpty {
                        survivors.append(contentsOf: rel.map { $0.hit })
                    }
                    tierDiag += "相对分+\(rel.count) "
                }
                survivors.append(contentsOf: weakFrames)
            }
            // 批143仪器:视觉通道明细——实际送进 SigLIP 的查询串、各档地板与
            // 命中数、幸存命中的牌词分布(每个牌词各挂在多少个命中上,前 12 个)
            // 与头部 8 个命中(P=照片 V=视频帧;各带分数与前 3 个牌词)。
            // 背景:3 (2) 装机 搜 无人机 视觉=42 全是 App 截图/终端/文章,
            // 标签=0 文字=1——第二档(0.18×gate=0.157)放进来的 0.157~0.171
            // 与真证件照(0.158~0.193)分数带重叠,光看语义行的 best/min 定
            // 不了修法,得知道这些命中挂着什么牌。只在全局、非交集路径记。
            // 记分布不逐条列(验收 low):diag.log 超 500KB 是整份删除,逐条列
            // 30 个×5 词约 1.5KB/次,三四百次搜索就把之前的日志全挤掉;
            // 分布一行约 400 字节,且比逐条清单更直接回答「是不是都是截图」
            if !survivors.isEmpty, among == nil, isectWords == nil {
                // 批145(用户定「做」):概念词截图抑制——Vision 认得出这个概念、把
                // 这张图认成了截图、却没在上面认出这个概念 → 弱档 SigLIP 命中不
                // 算数(判据与四类不适用、卡/证件豁免见
                // QueryUnderstanding.conceptScreenshotSuppressible)。3 (3) 装机:搜
                // 无人机 视觉 46 个里 40 个是文档截图,热气球 3 个里 2 个。牌表
                // 与下面的视觉明细共用一次读取;性别深潜靠对比边距把关,不叠加
                let suppressScreenshots = !genderDive
                    && QueryUnderstanding.conceptScreenshotSuppressible(tokens, query: concept)
                var plates: [String: String] = [:]
                // 批143三修(验收 low):只在结果里确有该类命中时才读对应的牌表
                // ——两张都是无 LIMIT 的全表读,纯诊断不该在搜索路径上白读
                let hasVideo = survivors.contains { $0.kind == .videoFrame }
                if survivors.contains(where: { $0.kind != .videoFrame }),
                   let rows = try? store.allPhotoLabels() {
                    for r in rows where plates[r.refKey] == nil { plates[r.refKey] = r.title }
                }
                if hasVideo, let rows = try? store.allVideoFrameLabels() {
                    for r in rows where plates[r.refKey] == nil { plates[r.refKey] = r.title }
                }
                if suppressScreenshots {
                    let strongLine: Float = (semanticOnly ? 0.25 : 0.30) * gate
                    let before = survivors.count
                    survivors = survivors.filter {
                        !QueryUnderstanding.shouldSuppressScreenshotHit(
                            tokens, plate: plates[$0.refKey], score: $0.score, strongLine: strongLine)
                    }
                    if survivors.count != before {
                        IndexingCoordinator.DiagLog.shared.event(
                            String(format: "截图抑制[%@] 尾线后=%d 剔除截图=%d 余=%d",
                                   query, before, before - survivors.count, survivors.count))
                    }
                }
                var wordCounts: [String: Int] = [:]
                var noPlate = 0
                var head: [String] = []
                for h in survivors {
                    if let plate = plates[h.refKey] {
                        for w in Set(plate.components(separatedBy: ", ")) where !w.isEmpty {
                            wordCounts[w, default: 0] += 1
                        }
                    } else {
                        noPlate += 1
                    }
                    if head.count < 8 {
                        let kindLetter = h.kind == .videoFrame ? "V" : "P"
                        let words = (plates[h.refKey] ?? "无牌").components(separatedBy: ", ")
                        head.append(kindLetter + String(format: "%.3f:", h.score)
                                    + words.prefix(3).joined(separator: ","))
                    }
                }
                IndexingCoordinator.DiagLog.shared.event(
                    "视觉明细[\(query)] 串=\(sigQueryText) " + tierDiag
                    + "尾线后=\(survivors.count) 牌词分布=" + Self.countsLine(wordCounts, 12)
                    + " 无牌=\(noPlate) 头部=" + head.joined(separator: " | "))
            }
            // 视觉通道基数按截图抑制之后的幸存集计(批145)
            chVisual = survivors.count
            channels.append((1.0, survivors))
        }

        // 用户标签通道:中文子串精确匹配(文字: 排他,不参与)
        // 批115:语义:多词改道同步——命名证据已在交集块 a 侧(searchUserTags
        // 逐词并入 h),此处不再 OR 直显(验收 low:残留缺口,有匹配命名时
        // 「猫沙发=0」会被此通道打破);视频页签/单词/裸搜照旧
        if spec.channel != .text, imageKinds.contains(.photo), !isectDivert {
            // 第二十一批:多词按「或」逐词命中标签——整串「杨如 男」永远匹配
            // 不到标签「杨如」,他本人的照片在裸搜多词下一张出不来
            var tagRefs = Set<String>()
            // 第七十二批:标签按繁→简变体并查(归组命名是用户手敲简体)
            for t in (terms.isEmpty ? [concept] : terms)
                .flatMap({ QueryUnderstanding.scriptVariants(of: $0) }) {
                for r in ((try? store.searchUserTags(query: t)) ?? [])
                where among?.contains(r) ?? true { tagRefs.insert(r) }
            }
            if !tagRefs.isEmpty {
                chTag = tagRefs.count
                channels.append((1.6, tagRefs.map {
                    SearchHit(kind: .photo, refKey: $0, frameIndex: 0,
                              space: "userTag", title: nil, date: nil, score: 1.0, color: nil)
                }))
            }
        }

        // 文件语义通道(文字: 排他,不参与):Gemma 文本嵌入查文件名/内容。
        // 绝对门槛不可靠:嵌入基线高且随查询/语言漂移(「马尔代夫」能把
        // 汇丰结单和 rar 灌进来,0.30/0.50 都拦不住)。改自校准离群检测:
        // 低门槛取候选后,只有「最高分 ≥0.40 且显著高于中位数(+0.10)」
        // 才认为查询真的指向文件,否则整通道静默。
        // 文件标签页(范围=文件)不做离群门槛,保留完整语义浏览。
        if !fileKinds.isEmpty, spec.channel != .text, let gemma {
            let q = try gemma.embedQuery(concept)
            var fileHits = Self.dedupByRef(try store.search(
                space: gemma.space, kinds: fileKinds, query: q, limit: topK,
                minScore: scope == .file ? 0.25 : 0.20, among: among))
            // 结果内不做离群门槛(基数是用户点名的小集合),只留相对截断
            if among == nil {
                // 全局:自校准离群检测(基线高且随查询漂移,绝对门槛不可靠)
                if fileHits.count > 1 {
                    let scores = fileHits.map(\.score).sorted()
                    let median = scores[scores.count / 2]
                    let best = scores.last ?? 0
                    if best < 0.40 || best - median < 0.10 { fileHits = [] }
                }
            } else if let best = fileHits.first?.score, best < 0.40 {
                // 结果内(2026-10-12 食物实测):此前跳过质量线,CSV/结单灌进食物结果。
                // Gemma 文本-文本基线高,弱相关全挤在 0.3 档;结果内同样要过 0.40 强线
                fileHits = []
            }
            let topScore = fileHits.first?.score ?? 0
            if topScore > 0 { fileHits = fileHits.filter { $0.score >= topScore * 0.75 } }
            if fileHits.count > 60 { fileHits = Array(fileHits.prefix(60)) }
            channels.append((1.0, fileHits))
        }

        // Reciprocal Rank Fusion:贡献 = 权重/(60+名次);OCR 通道权重 8,必压语义通道
        let K = 60.0
        var fused: [String: (hit: SearchHit, score: Double)] = [:]
        func add(_ hit: SearchHit, weight: Double, rank: Int) {
            let s = weight / (K + Double(rank + 1))
            if let cur = fused[hit.refKey] {
                // 第六十二批文字先行:已被 OCR 文字命中的照片归文字通道,
                // 语义/标签/用户标签通道不再叠加它(so400m 门槛下移后,含
                // 查询词文字的截图——搜索结果截图之类——同时被视觉通道捞到,
                // 旧规则把双命中条目的归属翻成语义、融合分又带着 OCR 权重 8
                // 的底子,语义栏前排全是文字截图,真照片被压到尾部;211 用户
                // 实测搜 woman 语义栏前两名是 100%/97% 的文字截图)。
                // OCR 块先于通道循环 add,cur 只可能是先落座的 OCR 条目
                if cur.hit.space == "ocr" { return }
                let winner = hit.score > cur.hit.score ? hit : cur.hit
                fused[hit.refKey] = (winner, cur.score + s)
            } else {
                fused[hit.refKey] = (hit, s)
            }
        }

        // OCR 文字精确通道:「或」语义——每个词独立命中"含该文字"的照片,
        // 与视觉通道取并集;标题附命中片段,方便核对为什么命中(小字/页脚也会算)
        // 语义: 单词前缀模式下跳过(只要语义命中);批119:语义:多词放行——
        // 文字证据归文字栏目(用户分流定稿:语义 tab=画面证据[牌∪命名∪GPS∩
        // SigLIP],文字 tab=OCR 文字命中,互不掺和——「都命中 OCR 的直接显示
        // 文字栏目,不用进行下一步」;批111 用户原话的落地)
        // 第四十三批:视频范围放行 + 命中按范围过滤(与 searchScoped 的
        // d04d122 同规)。此前通道只在 全部/照片 范围跑:视频范围裸搜单词
        // 恒空——转写文字在 ocr_text 里,文字: 前缀与多词 AND 走 searchScoped
        // 都能命中,唯独裸搜单词不通(2026-10-21 用户实测 老公:视频范围 0,
        // 老公 宝宝/文字:老公 均正常);且照片范围不过滤命中身份,视频的
        // OCR 命中会泄漏进照片结果
        // 第七十一批:文件范围放行(与批 43 视频范围同病漏修)。文件内容
        // (PDF/CSV/XLSX/TXT)早已入库 ocr_text,全部范围下本通道一直能精确
        // 命中文件,唯独文件页签被排除在外——精确文字命中被 Gemma 模糊语义
        // 单通道顶替,两字词(美團)埋在长文里相似度过不了离群闸 → 恒 0
        // (220 用户实测:全部范围搜得到月结单,文件范围 0)。放行后
        // scopeAllowedKinds(.file)=[.file] 天然只出文件,照片/视频不会泄
        if !semanticOnly || (spec.channel == .semantic && visualTerms.count >= 2) {
            // 批120:语义:多词的文字命中=词间交集——用户原话「多词**都**命中
            // OCR 的直接显示文字栏目」("都"=全部词的文字都在);批119 误用本
            // 通道既有的「或」规则(每词独立并集),271 装机实锤「猫 沙发」
            // 文字 tab=68 张购物截图(天猫的猫∪商品页沙发)灌屏;AND 化后
            // =同时含两词文字的(269 实测≈2 张)。单词/裸搜照旧或语义
            if spec.channel == .semantic && visualTerms.count >= 2 {
                var ocrSets: [Set<String>] = []
                for t in terms where !t.isEmpty {
                    var keys = Set<String>()
                    // 拆步构造(1058 行老教训:链式 + 数组拼接类型推断爆炸)
                    var variants: [String] = [t]
                    variants += QueryUnderstanding.ocrAliases[t] ?? []
                    // 批132补修(验收 medium):AND 分支同去桥——批132 只改了
                    // 逐词分支(1141)与 ocrUnionHits(1479),此处漏改致多词语义
                    // 查询仍经桥接拉入"驾照"中文命中(130 漏改 ocrUnionHits 同型)
                    let conv = QueryUnderstanding.simplified(t)
                    if conv != t {
                        variants.append(conv)
                        variants += QueryUnderstanding.ocrAliases[conv] ?? []
                    }
                    for term in variants {
                        for r in ((try? store.searchOCR(query: term)) ?? [])
                            where among?.contains(r.refKey) ?? true { keys.insert(r.refKey) }
                    }
                    ocrSets.append(keys)
                }
                if let first = ocrSets.first, !first.isEmpty {
                    var common = first
                    for s in ocrSets.dropFirst() { common.formIntersection(s) }
                    let andClassifier = OCRRefClassifier(store: store)
                    let kinds = andClassifier.classify(Array(common))
                    // 批120修(验收 medium):范围过滤同规——批43(视频 OCR 泄
                    // 照片)/批71(文件范围)两次教训都挂在这,AND 分支不得豁免
                    let allowedKinds = Self.scopeAllowedKinds(scope)
                    // 批120修(验收 low):片段用第一词查(整串 LIKE 连续子串
                    // 在两词分散命中的照片上大多落空,标题退化为无片段不可核对)
                    let rows = ((try? store.searchOCR(query: terms.first ?? "")) ?? [])
                    var snippets: [String: String] = [:]
                    for r in rows { snippets[r.refKey] = Self.ocrSnippet(r.text, terms.first ?? "") }
                    var andHits: [SearchHit] = []
                    for ref in common {
                        guard let k = kinds[ref], allowedKinds.contains(k) else { continue }
                        andHits.append(SearchHit(kind: k, refKey: ref, frameIndex: 0,
                                                 space: "ocr", title: "含「\(terms.joined(separator: " "))」:\(snippets[ref] ?? "")",
                                                 date: nil, score: 1.0, color: nil))
                    }
                    if !andHits.isEmpty { channels.append((8.0, andHits)); chOcr = andHits.count }
                }
            } else {
            let allowedKinds = Self.scopeAllowedKinds(scope)
            let classifier = OCRRefClassifier(store: store)
            var seen = Set<String>()
            var rank = 0
            // 第二十一批:恢复「每词独立命中」(build 32 的「或」语义在 CI 88
            // 重构时窄化成了「只有含数字的词走 OCR」)——纯中文多词(杨如 男)
            // 整串带空格当子串查,健康码印的是「杨如，男」永远 miss,用户实测
            // 裸搜搜不出、and: 反而搜得出。逐词并集,与 and:/or: 通道同构
            // 批96:ASCII 整串概念按整串查——逐词并集会让 "a"/"the" 单字母
            // 子串灌整库文字命中(批41 前的老病从这扇门复活)
            let ocrTerms = (spec.channel == .any && Self.isAsciiPhrase(query))
                ? [query] : (terms.isEmpty ? [query] : terms)
            for t in ocrTerms where !t.isEmpty {
                // 证件类 OCR 别名:人像面不印证件名(身份证正面只有「公民身份号码」等字段),
                // 只搜证件名会漏掉全部正面照——补字段级别名并集保召回
                // 第六十九批英文证件桥(纯加法):表内英文词追加中文对应词+别名,
                // 原词匹配不动——大陆证件只印中文,不追加则英文查询漏全部大陆证件
                // 第七十二批:追加繁→简转换词及其别名(原词优先,排序不变)——
                // 「駕駛證」同时命中大陆简体驾驶证 OCR,「美團」原词照常命中繁体月结单
                let conv = QueryUnderstanding.simplified(t)
                // 拆步构造(不用三目嵌链式 +,类型推断会爆炸——CI 实测 688 行
                // unable to type-check in reasonable time)
                // 批132(用户确认):OCR 通道去掉 bridgedVariants——搜 licence 时
                // 文字栏只搜"licence"原文,不再通过桥接拉入"驾照"(287 装机
                // 实锤:中文驾校评价/司机评分截图含"驾照"两字全灌进文字栏);
                // 桥接保留两个作用:SigLIP 视觉嵌入+floor 豁免,不进 OCR 搜索
                var variants: [String] = [t] + (QueryUnderstanding.ocrAliases[t] ?? [])
                if conv != t {
                    variants.append(conv)
                    variants.append(contentsOf: QueryUnderstanding.ocrAliases[conv] ?? [])
                }
                // 批129(用户拍板):全部变体结果收集→去重→全局按文本长度升序
                // —批127/128 的排序只在单个变体内做,正面照(变体"公民身份"搜到,
                // rank 跨变体递增)永远排在背面(变体"身份证"搜到,rank 0-10)后面;
                // 全局合并后按字数排:背面(15-20字)最前/正面(80-120字)中前/
                // 聊天截图(几百字)沉底——简单方案胜过字段表(批128 certFields 弃用)
                // 批130→132:护照优先信号 MRZ P<→PASSPORT 大写——287 装机
                // 实锤 Vision OCR 对 MRZ 机读区(OCR-B 字体)识别不稳定;
                // 改用 PASSPORT 大写(护照信息页/封面都印着,表单截图极少
                // 全大写 PASSPORT)作为浮顶信号。
                // 批132补修(验收 medium):大小写**敏感**——判别力恰来自"表单
                // 截图极少全大写";原 uppercased() 归一使表单里混合大小写的
                // "Passport No." 同样浮顶,信号失效
                var allRows: [(refKey: String, text: String, term: String)] = []
                for term in variants {
                    // 批177:App 自身的截图只有显式「文字:」前缀才找(其余通道默认不进)
                    for r in ((try? store.searchOCR(query: term, includeAppSelf: spec.channel == .text)) ?? []) {
                        allRows.append((r.refKey, r.text, term))
                    }
                }
                let rows = allRows.sorted { a, b in
                    let ma = a.text.contains("PASSPORT"), mb = b.text.contains("PASSPORT")
                    if ma != mb { return ma }
                    return a.text.count < b.text.count
                }
                let kinds = classifier.classify(rows.map(\.refKey))
                for ref in rows {
                    guard let k = kinds[ref.refKey], allowedKinds.contains(k),
                          !seen.contains(ref.refKey),
                          among?.contains(ref.refKey) ?? true else { continue }
                    seen.insert(ref.refKey)
                    chOcr += 1
                    add(SearchHit(kind: k, refKey: ref.refKey, frameIndex: 0,
                                  space: "ocr", title: "含「\(ref.term)」:\(Self.ocrSnippet(ref.text, ref.term))",
                                  date: nil, score: 1.0, color: nil),
                        weight: 8.0, rank: rank)
                    rank += 1
                }

                // 二字滑窗已废除(第三十五批,用户点名「无分隔符请使用完整匹配,
                // 否则无法做到精确搜索」):滑窗把碎片≥2 的照片全放进结果
                // (实测搜台胞证全名灌入 81 张,绝大多数是碎片巧合),精确性
                // 崩坏。现在无分隔长词只做整词完整子串匹配(上方 searchOCR);
                // 语序记反/说法不同的模糊召回改用 语义: 或拆多词空格
            }
            }   // 批120:else(非语义:多词)的原逐词并集通道闭合
        }

        for ch in channels {
            for (rank, hit) in ch.hits.enumerated() { add(hit, weight: ch.weight, rank: rank) }
        }
        // 批124仪器:分通道摘要(裸搜身份证杂音案用户拍板 C)——裸搜/单词
        // 此前只有界面总数(405=190语义+215文字),构成全靠猜;现四通道各记
        // 命中数,与语义摘要行/明细行同属 diag 可观测层
        if chLabel + chOcr + chTag + chVisual > 0 {
            IndexingCoordinator.DiagLog.shared.event(
                "通道[\(query)] 标签=\(chLabel) 文字=\(chOcr) 视觉=\(chVisual) 命名=\(chTag)")
        }
        guard !fused.isEmpty else { return .empty }

        // 显示分 = 相对融合分(第一名 100%)
        let maxScore = fused.values.map { $0.score }.max() ?? 1.0
        let merged: [SearchHit] = fused.values.sorted { $0.score > $1.score }.map {
            SearchHit(kind: $0.hit.kind, refKey: $0.hit.refKey, frameIndex: $0.hit.frameIndex,
                      space: $0.hit.space, title: $0.hit.title, date: $0.hit.date,
                      score: Float($0.score / maxScore), color: $0.hit.color)
        }
        return SearchOutcome(
            hits: resolve(merged, dateRange: dateRange, place: placeRegion),
            textIDs: Set(merged.filter { $0.space == "ocr" }.map { "\($0.kind.rawValue)-\($0.refKey)" }),
            timeLabel: dateRange?.label, placeLabel: placeLabel)
    }

    /// 显式语法流程:通道(文字/语义/自动)× 连接词(and/or)自由组合。
    /// 返回 hits + textIDs(文字维度命中集,第十五批:此前调用方写死空集,
    /// 「文字:」前缀的全部命中被三维度切换栏归进语义栏——用户实测
    /// 文字:地图 189 个全挂语义、文字 0)。
    /// phraseRecall(批146,默认 false):裸搜多词专用——画面词合成一句走单词语义
    /// 阶梯,见下方「批146」注释;and:/or:/文字: 前缀不传,行为不变
    private func searchScoped(spec: QuerySpec, scope: SearchScope,
                              topK: Int, siglip: SigLIPEmbedder?, within: Set<String>? = nil,
                              dateRange: QueryDateRange? = nil, phraseRecall: Bool = false)
        async throws -> (hits: [DisplayHit], textIDs: Set<String>, ignored: [String]) {
        // 第七十一批:删除「文件范围整体返回空」守卫(第三十九批为拦照片/视频
        // 而设,把文字通道一并拦死——文件页签 文字:/and: 恒空,与裸搜同病)。
        // 放行后各通道自筛:文字通道 scopeAllowedKinds 过滤只出文件;视觉通道
        // 在 semanticHits 内对文件范围早退(文件无 SigLIP 向量)
        let terms = Self.splitTerms(spec.body)
        guard !terms.isEmpty else { return ([], [], []) }
        // so400m 校准(第六十一批):SigLIP 门槛按激活模型缩放,透传给 semanticHits
        let gate = await MainActor.run { models.siglipGateScale }
        // 批102(C5):AND/or: 逐词线接原生化——253 装机实锤「马尔代夫 阳光/
        // 骑车」恒空:落空词(词典未收)裸嵌入弱带全灭。so400m 下逐词也走
        // 原生模板壳(与单词径批95 同源);标准版 false=原行为
        let nativeZh = await MainActor.run { models.preferNativeZhQuery }
        // 2.0:唯一图像模型 so400m,gate/nativeZh 恒为 0.87 / true(同主管线注释)
        // 第五十批:归类器一次搜索共用一个实例——逐词各建一套会把 files/
        // videoFrame 全表查询与 PHAsset 批查放大数倍(多词×别名×常见词数千命中)
        let classifier = OCRRefClassifier(store: store)

        // 文字通道:每个词独立查 OCR,连接词决定 AND/OR。
        // and 模式标题列出全部命中词(交集里每张都含全部词,不能只显示第一个)
        // 结果内模式:只在这些照片的文字索引里查
        if spec.channel == .text {
            var perTerm: [[SearchHit]] = []
            for t in terms {
                // 第三十九批修:按范围过滤 OCR 命中——验收 medium 发现,视频
                // 范围下照片 OCR 泄漏进结果(ocrKind 只归类不过滤)
                // 第四十批:改用 scopeAllowedKinds 统一映射,消除并行维护的
                // 内联 switch(其 .file 分支在批 39-70 间因顶部 file 守卫永不可达;
                // 第七十一批守卫删除后 .file 分支可达,此处为路径史实记录)
                // 批177:显式「文字:」前缀是唯一还找得到 App 自身截图的通道(用户明说要找字)
                let rows = ocrUnionHits(t, scope: scope, within: within, topK: topK, classifier: classifier,
                                        includeAppSelf: true)
                    .filter { Self.scopeAllowedKinds(scope).contains($0.kind) }
                let connectorIsAnd = (spec.connector == .and)
                perTerm.append(rows.enumerated().map { rank, ref in
                    let base = within != nil
                        ? "结果内文字命中「\(t)」"
                        : (connectorIsAnd
                           ? "文字全含:\(terms.joined(separator: " ")) —「\(t)」\(Self.ocrSnippet(ref.text, t))"
                           : "文字命中「\(t)」:\(Self.ocrSnippet(ref.text, t))")
                    return SearchHit(kind: ref.kind, refKey: ref.refKey, frameIndex: 0, space: "ocr",
                              title: base,
                              date: nil, score: Float(1.0 / Double(rank + 1)), color: nil)
                })
            }
            let combined = combine(perTerm, connector: spec.connector)
            let textIDs = Set(combined.filter { $0.space == "ocr" }
                .map { "\($0.kind.rawValue)-\($0.refKey)" })
            // 批96二改(用户拍板按契约返回空):有词零命中(全局=全网,结果内=基数集内)=任何照片不可能
            // 同时包含全部词,诚实出 0——与结果内「基数空绝不静默退化全局」
            // 同一哲学;原因与出路交空态页呈现,不再返回剩余词的交集
            let ignored = spec.connector == .and
                ? zip(terms, perTerm).filter { $0.1.isEmpty }.map(\.0) : []
            if !ignored.isEmpty { return ([], [], ignored) }
            return (resolve(combined, dateRange: dateRange), textIDs, ignored)
        }

        // 语义/自动通道:数字词→文字,其余词→视觉
        var perTerm: [[SearchHit]] = []
        // 地名先定位(地理编码要等):地名词走 GPS 拍摄通道,不进下面的整句
        var placeRegionByIndex: [Int: CLCircularRegion] = [:]
        for (i, t) in terms.enumerated() where scope != .file {
            if let p = QueryUnderstanding.barePlace(t),
               let region = await PlaceGeocoder.region(for: p, radius: 50_000) {
                placeRegionByIndex[i] = region
            }
        }
        // 批146(用户选「混合方案」):裸搜多词的词分流。画面词不再逐词跑 SigLIP
        // 再求交,而是合成一句走单词语义阶梯+尾线(与「原生语义:」同款构造:
        // 原生模板壳+原文,不拆词),整句命中同时算作每个画面词的证据;人名/
        // 专名/数字/地名/文字这类精确证据照旧逐词求交。只对裸搜多词生效
        // (phraseRecall),and:/or: 前缀不变,需要严格「同时命中」用 and:。
        // 起因:3 (4) 装机 搜「猫咪 小狗」按逐词 AND 只剩同框的——真猫视频只
        // 满足「猫咪」、小狗视频只满足「小狗」,按定义进不来;用户确认
        // 「原生语义:猫咪 小狗」(=6)是想要的结果。
        // 已知取舍(用户知情):「猫 沙发」「宝宝 老公」这类要求同框的纯画面词
        // 组合,从「必须同时有」变成「按整句相似度排序」(同框通常在前,只含
        // 其一的受尾线限制可能出现在后面)。标签牌是精确证据,仍要求全部画面词
        // 都在牌上命中——不按「任一词」放(否则「宝宝 老公」会把所有带 baby 牌
        // 的照片灌进来,批41 事故重演)。
        var visualIndexes = Set<Int>()
        var phraseHits: [SearchHit] = []
        var phraseCount = 0
        if phraseRecall {
            for (i, t) in terms.enumerated()
            where !Self.containsDigit(t) && placeRegionByIndex[i] == nil
                && !siglipSkipped(QueryUnderstanding.simplified(t)) {
                visualIndexes.insert(i)
            }
            // 批181 续:单独成词的「男 / 女」按「男人 / 女人」走——整句、标签词集都用归一后的词(与「杨如 男人」同一条路);
            // 3 (41) 装机「杨如 男」语义 76 张而「杨如 男人」179 张,差的就是这里;别的词保持原样,OCR 仍用原词 terms
            let visualTerms = visualIndexes.sorted().map {
                QueryUnderstanding.genderAlias(of: QueryUnderstanding.simplified(terms[$0])) ?? terms[$0]
            }
            if !visualTerms.isEmpty {
                let phrase = visualTerms.joined(separator: " ")
                let phraseTokens = QueryUnderstanding.labelTokens(phrase)
                // 语义阶梯(单词语义同规:0.25/0.15 阶梯、反空兜底、尾线、帧实据护栏)
                // 批174(3 (33) 装机:裸搜「阳光 沙滩」0 张):整句不再过 semanticHits 开头的专名闸
                // (vettedPhrase)——进 visualIndexes 的词上面已逐词过了那道闸,拼起来的整句却会
                // 被它误判:「阳光」词典未收(单独 = 零命中,不算专名)、「沙滩」在册,拼起来 = 部分
                // 覆盖 + 连续 2 个生字符 → 判专名 → 整句早退,日志里连「语义[阳光 沙滩]」行都没有;
                // 单字画面词同理(「人 火车」:人 后面跟空格就是 2 个生字符)。批98 的「的」豁免
                // 只救了「美丽的天空」这一种写法
                var merged: [SearchHit] = semanticHits(phrase, siglip: siglip, topK: topK,
                                                       within: within, scope: scope, gateScale: gate,
                                                       nativeZh: nativeZh, vettedPhrase: true)
                // 标签牌是精确证据:必须【全部】画面词都在牌上命中才算(批41 事故
                // 不重演——「宝宝 老公」里 老公 没有 Vision 标签,若按「任一词」算,
                // 所有带 baby 牌的照片都会灌进来)。「模糊的任一」只放在整句那一层
                let termTokens = visualTerms.map { QueryUnderstanding.labelTokens($0) }
                func plateMatchesAll(_ title: String) -> Bool {
                    termTokens.allSatisfy { QueryUnderstanding.labelTokensMatchCount($0, title) > 0 }
                }
                var plateHits: [SearchHit] = []
                if scope == .all || scope == .photo, let rows = try? store.allPhotoLabels() {
                    for r in rows where (within?.contains(r.refKey) ?? true) && plateMatchesAll(r.title) {
                        plateHits.append(SearchHit(kind: .photo, refKey: r.refKey, frameIndex: 0,
                                                   space: "label", title: r.title, date: nil,
                                                   score: 1.0, color: nil))
                    }
                }
                if scope == .all || scope == .video, let rows = try? store.allVideoFrameLabels() {
                    for r in rows where (within?.contains(r.refKey) ?? true) && plateMatchesAll(r.title) {
                        plateHits.append(SearchHit(kind: .videoFrameLabel, refKey: r.refKey, frameIndex: 0,
                                                   space: "label", title: r.title, date: nil,
                                                   score: 1.0, color: nil))
                    }
                }
                // 与其它标签通道同规:命中数降序(全中恒为 1)+ topK 截断,通道自身有界
                merged.append(contentsOf: plateHits.prefix(topK))
                phraseHits = Self.dedupByRef(merged)
                // 批145:概念词截图抑制(与主管线同规;这里的「一档」是 0.25×gate)
                if !phraseHits.isEmpty,
                   QueryUnderstanding.conceptScreenshotSuppressible(phraseTokens, query: phrase) {
                    var plates: [String: String] = [:]
                    for r in (try? store.allPhotoLabels()) ?? [] where plates[r.refKey] == nil {
                        plates[r.refKey] = r.title
                    }
                    for r in (try? store.allVideoFrameLabels()) ?? [] where plates[r.refKey] == nil {
                        plates[r.refKey] = r.title
                    }
                    let strongLine: Float = 0.25 * gate
                    let before = phraseHits.count
                    phraseHits = phraseHits.filter {
                        !QueryUnderstanding.shouldSuppressScreenshotHit(
                            phraseTokens, plate: plates[$0.refKey], score: $0.score, strongLine: strongLine)
                    }
                    if phraseHits.count != before {
                        IndexingCoordinator.DiagLog.shared.event(
                            String(format: "截图抑制[%@] 尾线后=%d 剔除截图=%d 余=%d",
                                   phrase, before, before - phraseHits.count, phraseHits.count))
                    }
                }
                phraseCount = phraseHits.count
            }
        }
        for (i, t) in terms.enumerated() {
            // 第三十九批:自动通道与文字通道同规按范围过滤(验收 medium 发现:
            // and:/or: 前缀在视频范围下仍混入照片命中)
            let allowed = Self.scopeAllowedKinds(scope)
            if Self.containsDigit(t) {
                // 数字词也走 OCR 并集(带 kind 归类)再按范围过滤——此前写死
                // .photo,视频范围下数字词命中全是照片泄漏
                perTerm.append(ocrUnionHits(t, scope: scope, within: within, topK: topK, classifier: classifier)
                    .filter { allowed.contains($0.kind) }
                    .enumerated().map { rank, r in
                        SearchHit(kind: r.kind, refKey: r.refKey, frameIndex: 0, space: "ocr",
                                  title: "含「\(t)」文字", date: nil,
                                  score: Float(1.0 / Double(rank + 1)), color: nil)
                    })
            } else {
                // 批97:地点词=GPS 拍摄通道,真相优先(用户拍板方案B)。城市名
                // 无视觉特征——词典城市模板的邻居=全世界的城市感照片(249 装机
                // 实测 or:上海 杭州 语义栏 110 个多为异地城市照、相对分贴 14%
                // 弱带;而杭州 GPS 拍摄 318 张大量漏在结果外——精度与召回双病)。
                // 根因:地点解析圈死在 connector==.none 的闸内,前缀查询结构性
                // 绕过 GPS。文字: 前缀不注入(纯文字语义不变);and: 地名+
                // 内容词由此获得「在地拍摄∩内容」能力(and:上海 猫=在上海
                // 拍的猫)。裸搜整串单地名走既有地点浏览并集(路径不变)
                var hits: [SearchHit] = []
                // 地名在循环前已定位(placeRegionByIndex,批146 随词分流前移,判据不变)
                if let p = QueryUnderstanding.barePlace(t), let region = placeRegionByIndex[i] {
                    photo.fetchAllAssets().enumerateObjects { asset, _, _ in
                        guard hits.count < topK else { return }
                        if scope == .photo, asset.mediaType != .image { return }
                        if scope == .video, asset.mediaType != .video { return }
                        guard Self.assetPasses(asset, dateRange: dateRange, place: region) else { return }
                        guard within?.contains(asset.localIdentifier) ?? true else { return }
                        hits.append(SearchHit(
                            kind: asset.mediaType == .video ? .videoFrame : .photo,
                            refKey: asset.localIdentifier, frameIndex: 0,
                            space: "browse", title: "\(p)拍摄",
                            date: asset.creationDate, score: 1.0, color: nil))
                    }
                    // 批99:地点词四通道定稿(用户三轮纠正):GPS 拍摄(语义侧)+
                    // OCR 文字命中(文字侧,杭州上海既是地址也是文字)+用户标签
                    // (用户亲手命名某组/某照「上海」=精度极高,绝不能出局);
                    // 出局者仅机器侧的语义视觉填充与 Vision 帧标签——前者是
                    // 「城市名无视觉特征」教义下的定义性噪声(250 装机误报源
                    // =福州/黄山城市感图片混入语义栏),后者是机器物体标签非
                    // 用户命名。区域零照片→GPS 侧空名单(OR=他词兜着,AND=
                    // 批96 契约空);地理编码失败→不进此分支照旧全填充
                    var seenPlace = Set(hits.map(\.refKey))
                    for (rank, r) in ocrUnionHits(t, scope: scope, within: within,
                                                  topK: topK, classifier: classifier)
                        .filter({ allowed.contains($0.kind) })
                        .enumerated() where !seenPlace.contains(r.refKey) {
                        seenPlace.insert(r.refKey)
                        hits.append(SearchHit(kind: r.kind, refKey: r.refKey, frameIndex: 0,
                                              space: "ocr", title: "含「\(t)」文字", date: nil,
                                              score: Float(1.0 / Double(rank + 1)), color: nil))
                    }
                    if allowed.contains(.photo) {
                        // 用户标签(批99三改;helper 同款构造,within 基数照守)
                        for h in placeUserTagHits(p)
                            where !seenPlace.contains(h.refKey)
                                && (within?.contains(h.refKey) ?? true) {
                            seenPlace.insert(h.refKey)
                            hits.append(h)
                        }
                    }
                    perTerm.append(hits)
                    continue
                }
                // 非地点词(能走到这里 hits 必为空):语义主座直接落座。
                // 批146:裸搜多词的画面词不逐词跑 SigLIP,直接用循环前算好的整句
                // 命中当证据(照片/视频帧标签已在整句里);其余词照旧
                let usesPhrase = phraseRecall && visualIndexes.contains(i)
                if usesPhrase {
                    hits = phraseHits
                } else {
                    hits.append(contentsOf: semanticHits(t, siglip: siglip, topK: topK,
                                                          within: within, scope: scope, gateScale: gate,
                                                          nativeZh: nativeZh,
                                                          andRecall: spec.connector == .and))
                    if let within { hits = hits.filter { within.contains($0.refKey) } }
                }
                var seen = Set(hits.map(\.refKey))
                // 「像或含字」同构(第十六批):裸搜模式里每个词 = OCR∪视觉任一
                // 命中即算,and:/or: 自动通道此前只送语义——证件/文件类词语义
                // 天生弱(0.05-0.08 过不了地板),and:身份证 正面 恒空。每词并入
                // OCR(含证件别名)命中再按连接词交并;同照片双命中时语义条目
                // 优先(带真实分),OCR 只补缺口。(批99:地点词已在上方 continue
                // 出局,以下填充仅服务非地点词)
                // 第六十五批:视频帧标签通道(与主管线 runMainSearch 同构)——
                // 帧标签与查询词有交集的视频直接命中,零幻觉、不依赖分数。
                // 此前结果内路径没有这条通道,视频只剩 semanticHits 一跳:打了
                // 对应标签但帧分低于各档门槛的形态(结果内 0.20/0.10/0.03×gate、
                // 全局 and:/or: 0.25/0.15/0.08×gate)出不来。「无对应标签」形态
                // 本通道同样无解(命中前提就是标签∩),根治属挂起的相对证据
                // 重设计。标签条目只补缺口(语义条目带真实分排前,与 OCR 补
                // 缺口同规);照片范围不并入(视频侧数据,与下方人名标签同规)
                // 批146:画面词的帧标签已并入整句命中,这里不再逐词读一遍
                if !usesPhrase, allowed.contains(.videoFrame), let rows = try? store.allVideoFrameLabels() {
                    // 批181 续:单独的「男 / 女」按「男人 / 女人」对牌(与 semanticHits 入口同规),别的词原样
                    let tokens = QueryUnderstanding.labelTokens(
                        QueryUnderstanding.genderAlias(of: QueryUnderstanding.simplified(t)) ?? t)
                    if !tokens.isEmpty {
                        // 与主管线同通道完全同构(验收拦下初版无界返回):命中数
                        // 降序 + topK 截断——全局 and:/or: 路径 within=nil 时
                        // 命中全库标签行也必须有界;分数=命中数(与主管线一致)
                        var scored: [(refKey: String, title: String, matches: Int)] = []
                        for row in rows where (within?.contains(row.refKey) ?? true) {
                            // 批126:复合牌精确匹配
                            let m = QueryUnderstanding.labelTokensMatchCount(tokens, row.title)
                            if m > 0 { scored.append((row.refKey, row.title, m)) }
                        }
                        for row in scored.sorted(by: { $0.matches > $1.matches }).prefix(topK)
                        where !seen.contains(row.refKey) {
                            seen.insert(row.refKey)
                            hits.append(SearchHit(kind: .videoFrameLabel, refKey: row.refKey,
                                                  frameIndex: 0, space: "label", title: row.title,
                                                  date: nil, score: Float(row.matches), color: nil))
                        }
                    }
                }
                for (rank, r) in ocrUnionHits(t, scope: scope, within: within, topK: topK, classifier: classifier)
                    .filter({ allowed.contains($0.kind) })
                    .enumerated() where !seen.contains(r.refKey) {
                    seen.insert(r.refKey)
                    hits.append(SearchHit(kind: r.kind, refKey: r.refKey, frameIndex: 0,
                                          space: "ocr", title: "含「\(t)」文字", date: nil,
                                          score: Float(1.0 / Double(rank + 1)), color: nil))
                }
                // 人名标签并集(第十七批):裸搜「杨如」靠用户标签(人物归组命名)
                // 命中他的照片,and:/or: 前缀此前丢掉这条通道——中文人名不在
                // 词典、语义通道对人名无效、核酸截图之外的照片又不含这两个字,
                // and:杨如 男 只能出文字截图,他本人的照片一张进不了交集
                // 第三十九批:人名标签是照片侧数据,视频范围下不再并入
                if allowed.contains(.photo) {
                    // 第七十二批:标签繁→简变体并查(与主管线用户标签通道同规)
                    for vt in QueryUnderstanding.scriptVariants(of: t) {
                        for r in ((try? store.searchUserTags(query: vt)) ?? [])
                            .filter({ within?.contains($0) ?? true }) where !seen.contains(r) {
                            seen.insert(r)
                            hits.append(SearchHit(kind: .photo, refKey: r, frameIndex: 0,
                                                  space: "userTag", title: nil, date: nil,
                                                  score: 0.9, color: nil))
                        }
                    }
                }
                perTerm.append(hits)
            }
        }
        var combined = combine(perTerm, connector: spec.connector)
        // 批146仪器:裸搜多词词分流的结果构成(画面词几个、精确词几个、整句命中
        // 几个、逐词求交后几个)——装机核对「猫咪 小狗」这类查询走了哪条路
        if phraseRecall, !visualIndexes.isEmpty {
            IndexingCoordinator.DiagLog.shared.event(
                "多词整句[\(spec.body)] 画面词=\(visualIndexes.count) 精确词=\(terms.count - visualIndexes.count) 整句命中=\(phraseCount) 结果=\(combined.count)")
        }
        // 批96二改(用户拍板按契约返回空,与上方 .text 分支同规)
        let ignored = spec.connector == .and
            ? zip(terms, perTerm).filter { $0.1.isEmpty }.map(\.0) : []
        if !ignored.isEmpty { return ([], [], ignored) }
        // AND 模式逐照片合成标题(第十七批):combine 去重只保留第一个词的命中
        // 条目,and:杨如 男 的卡片全部显示「含「杨如」文字」——第二个词的
        // 命中只字不提,用户看不出交集凭什么成立(照片明明同时含「男」)。
        // 逐照片列出每词的命中方式(文字/标签/语义)
        if spec.connector == .and, terms.count > 1 {
            var info: [String: [String]] = [:]
            for (t, list) in zip(terms, perTerm) {
                for h in list {
                    // 第六十五批:space=="label"(视频帧标签通道)标「帧标签」,
                    // 与 userTag 的「标签」区分——命中方式来源不可错标(验收拦下)
                    // 批97:space=="browse"(地点 GPS 通道)标「拍摄地」同规
                    // 批146:裸搜多词的画面词证据来自整句,标「整句相似」(标签牌须
                    // 全部画面词命中,照实标出),不冒充逐词语义命中
                    let way = Self.hitWayLabel(h, phraseRecall: phraseRecall)
                    info[h.refKey, default: []].append("\(t)·\(way)")
                }
            }
            combined = combined.map { h in
                guard let parts = info[h.refKey], parts.count > 1 else { return h }
                return SearchHit(kind: h.kind, refKey: h.refKey, frameIndex: h.frameIndex,
                                 space: h.space,
                                 title: "同时命中:" + parts.joined(separator: " "),
                                 date: h.date, score: h.score, color: h.color)
            }
        }
        let textIDs = Set(combined.filter { $0.space == "ocr" }
            .map { "\($0.kind.rawValue)-\($0.refKey)" })
        return (resolve(combined, dateRange: dateRange), textIDs, ignored)
    }

    /// 多词结果卡上的命中方式标签(逐词列出每张照片凭什么命中)。
    /// 批146:原为四层嵌套三目,改为函数;裸搜多词里画面词的语义证据来自整句
    /// (标「整句相似」),标签牌要求全部画面词都命中(照实标出)
    private static func hitWayLabel(_ h: SearchHit, phraseRecall: Bool) -> String {
        if h.space == "ocr" { return "文字" }
        if h.space == "browse" { return "拍摄地" }
        if h.space == "userTag" { return "标签" }
        if h.space == "label" {
            if phraseRecall { return "标签牌(全部命中)" }
            return h.kind == .videoFrameLabel ? "帧标签" : "标签牌"
        }
        return phraseRecall ? "整句相似" : "语义"
    }

    /// 范围允许的命中 kind(第三十九批):文字/自动通道统一按范围过滤,
    /// 防跨范围泄漏(视频范围混入照片命中)
    private static func scopeAllowedKinds(_ scope: SearchScope) -> Set<ItemKind> {
        switch scope {
        case .all: return [.photo, .videoFrame, .file]
        case .photo: return [.photo]
        case .video: return [.videoFrame]
        case .file: return [.file]
        }
    }

    /// OCR 命中并集(词本身+证件类字段别名,第十六批):与主流程 OCR 层同口径。
    /// 此前只有主流程做别名扩展,前缀路径(文字:身份证 / and:身份证)漏掉
    /// 正面照(正面不印「身份证」,只有「公民身份号码」等字段)。OCR 命中的
    /// ref 按 files/videoFrame 表归类身份;结果内模式只在基数集合里查
    /// 批177:includeAppSelf —— App 自身的截图默认不进文字通道(用户 2026-11-29 认同),
    /// 只有显式「文字:」前缀的那条路传 true;其余调用点(裸搜 / 语义: / 地名)保持默认
    private func ocrUnionHits(_ t: String, scope: SearchScope,
                              within: Set<String>?, topK: Int,
                              classifier: OCRRefClassifier,
                              includeAppSelf: Bool = false)
        -> [(kind: ItemKind, refKey: String, text: String)] {
        var out: [(kind: ItemKind, refKey: String, text: String)] = []
        var seen = Set<String>()
        // 第六十九批:英文证件桥同规(主管线 OCR 通道注释)——纯加法
        // 第七十二批:繁→简转换词同规追加(与主管线一致,文字:/and:/or: 共用此处);
        // 拆步构造防类型推断爆炸(同主管线注释)
        // 批132(用户确认):OCR 通道去掉 bridgedVariants(与主管线同改)
        let conv = QueryUnderstanding.simplified(t)
        var variantTerms: [String] = [t] + (QueryUnderstanding.ocrAliases[t] ?? [])
        if conv != t {
            variantTerms.append(conv)
            variantTerms.append(contentsOf: QueryUnderstanding.ocrAliases[conv] ?? [])
        }
        for term in variantTerms {
            let rows: [(String, String)]
            if let among = within {
                // 结果内分支:直接在结果集里查,带原文(排序要用)。
                // 批131修(验收 low):此前 text 恒空导致排序 no-op。
                // 批148(批131验收 medium 的余账):批131 的改法是「全库检索
                // (LIMIT 4000)再按结果集过滤」——常见词的全库命中超过 4000 行
                // 时后面的行看不到,其中可能正是结果集里的 → 结果内会漏。
                // 改用 searchOCRText(query:among:):与全表扫描同序,命中不超过
                // 4000 行时两种做法的结果完全一致,差的只是超限那一截
                rows = ((try? store.searchOCRText(query: term, among: Array(among), includeAppSelf: includeAppSelf)) ?? [])
                    .map { ($0.refKey, $0.text) }
            } else {
                // 批131修(验收 low):去掉 per-variant prefix(topK) 截断——
                // 与主管线批129 全量收集同构,全局排序后由调用方限量;
                // per-variant 截断会在排序前丢掉全局最短行
                rows = ((try? store.searchOCR(query: term, includeAppSelf: includeAppSelf)) ?? [])
                    .map { ($0.refKey, $0.text) }
            }
            let kinds = classifier.classify(rows.map(\.0))
            for r in rows where !seen.contains(r.0) {
                seen.insert(r.0)
                out.append((kinds[r.0] ?? .photo, r.0, r.1))
            }
        }
        // 批132:排序同主管线(PASSPORT 优先→文本长度)+ 全局排序后限 topK
        // 批132补修(验收 medium):PASSPORT 大小写敏感(与主管线同改,原 uppercased() 抵消判别力)
        let sorted = out.sorted { a, b in
            let ma = a.text.contains("PASSPORT"), mb = b.text.contains("PASSPORT")
            if ma != mb { return ma }
            return a.text.count < b.text.count
        }
        return Array(sorted.prefix(topK * 2))
    }

    /// OCR 命中身份归类器(第四十三批):文件表→.file;有帧向量行→.videoFrame;
    /// 含糊身份(既非文件也无帧行,如帧全被 isTooDark 跳过的纯语音视频)问
    /// PHAsset 媒体类型兜底。**一次搜索共用一个实例**:files/videoFrame 全表
    /// 查询与 PHAsset 批查都只按需做一次并逐 ref 缓存——验收 low 实锤逐词
    /// 变体各建一套会把扫描 IO 放大数倍(多词×别名×常见词数千命中)
    final class OCRRefClassifier {
        private let fileIds: Set<String>
        private let videoRefs: Set<String>
        private var cache: [String: ItemKind] = [:]
        init(store: VectorStore) {
            fileIds = (try? store.fileIds()) ?? []
            videoRefs = (try? store.refKeys(kinds: [.videoFrame])) ?? []
        }
        func classify(_ refs: [String]) -> [String: ItemKind] {
            var ambiguous: [String] = []
            for r in refs {
                if cache[r] != nil { continue }
                if fileIds.contains(r) { cache[r] = .file }
                else if videoRefs.contains(r) { cache[r] = .videoFrame }
                else { ambiguous.append(r) }
            }
            if !ambiguous.isEmpty {
                let fetch = PHAsset.fetchAssets(withLocalIdentifiers: ambiguous, options: nil)
                fetch.enumerateObjects { a, _, _ in
                    self.cache[a.localIdentifier] = a.mediaType == .video ? .videoFrame : .photo
                }
                for r in ambiguous where self.cache[r] == nil { self.cache[r] = .photo }
            }
            var out: [String: ItemKind] = [:]
            for r in refs { out[r] = cache[r] ?? .photo }
            return out
        }
    }

    /// SigLIP2 官方零样本模板("This is a photo of X.")对短语类查询更友好;
    /// 词典命中的精选英文描述套模板,未命中(长句/自由文本)保持原文。
    /// ⚠️ 提示词集成(多模板平均)虽是通行做法,但会平移全库语义分数、
    /// 现有门槛按单模板分布标定——要上必须先在设备上 A/B 单独验证
    /// (批93/批106 的 averagedQuery 平均向量已被批107 交集路径替代删除,
    /// 259 装机实测熔合概念与 AND 意图错位;配方与教训见 git 历史 d7f520d)
    /// 批150:private → internal,供 ThresholdCalibration 用同一条查询串做门槛测量
    static func siglipQuery(_ concept: String, nativeZh: Bool = false) -> String {
        if let en = QueryUnderstanding.english(for: concept) {
            // 批95:so400m 激活时中文词直用原文模板壳(原生路径,依据与边界
            // 见 ModelManager.preferNativeZhQuery);标准版仍走词典英译。
            // 2.0:标准版已停用,唯一模型 so400m 下 nativeZh 恒为 true(ASCII 键
            // 与下方「身份证」例外照旧);形参与各调用点原样保留
            // ⚠️ 复核修正:词典含少量 ASCII 键(pdf→document/qq),「词典命中
            // 必是中文」不成立——nativeZh 只对含非 ASCII 字符的词生效,
            // ASCII 键保持英译(document 泛词是文档截图的刻意选择)
            // 批127:身份证例外——nativeZh 的中文嵌入「This is a photo of 身份证.」
            // 不匹配证件照(278 装机实锤视觉全是扑克,0 证件);英文 license 嵌入
            // 匹配卡形照(用户确认 licence 搜出的全是身份证)——强制走英文模板
            if nativeZh, !concept.unicodeScalars.allSatisfy(\.isASCII),
               concept != "身份证" {
                return QueryUnderstanding.nativeSiglipQuery(concept)
            }
            return "This is a photo of \(en)."
        }
        // 第六十九批英文证件桥:表内词(id/identity→身份证 族)套对应词的
        // 词典英文——身份证族统一 "id card" 模板,比裸 "identity"/"id" 的
        // 弱嵌入强(218 实测裸 id 语义 15 条全是噪声)
        if let zh = QueryUnderstanding.chineseCounterpart(for: concept),
           let en = QueryUnderstanding.english(for: zh) {
            return "This is a photo of \(en)."
        }
        // 第四十四批:裸英文单词/短语(词典没收的,如直接打 woman/man/beach)
        // 同样套官方零样本模板——短裸词分数系统性偏低,照片通道 0.30/0.18
        // 档几乎全灭(2026-10-21 用户实测 woman 仅 2 张;中文「女人」因词典
        // 命中带模板反而正常)。长句(>3 词)保持原文,与词典路径同规
        let isAscii = concept.unicodeScalars.allSatisfy(\.isASCII)
        let wordCount = concept.split(separator: " ").count
        if isAscii, wordCount >= 1, wordCount <= 3 {
            return "This is a photo of \(concept)."
        }
        // 批98+批102:落空的中文词(so400m 原生路径)套原生壳。批98 只给
        // 「的」短语开壳;253 装机实锤「阳光/骑车」(词典未收的普通词)裸搜
        // 与 AND 组合双死——落空裸嵌弱带全灭。扩到全部非 ASCII 落空词:
        // 能走到此处的词已经过专名闸(run≥2 华研机器人类)/人名闸/数字闸
        // 三道筛,剩下正是该救的普通词;财报专名类被闸挡在前面,噪声面
        // 可控,地板/尾线照旧兜底。标准版 nativeZh=false 走原裸嵌路径
        if nativeZh, !isAscii {
            return QueryUnderstanding.nativeSiglipQuery(concept)
        }
        return concept
    }

    /// 照片标签牌一览(refKey → 牌面)。语义:多词交集块里「精选」做截图抑制、交集证据
    /// 日志都查它;一次搜索里按需读一次(全表读,一万多行量级,只在交集路径上用)
    private static func plateMap(_ store: VectorStore) -> [String: String] {
        var plates: [String: String] = [:]
        for r in (try? store.allPhotoLabels()) ?? [] where plates[r.refKey] == nil {
            plates[r.refKey] = r.title
        }
        return plates
    }

    /// 逐词语义通道不跑 SigLIP 的两类词(入参须已繁→简归一,与 semanticHits 同):
    /// ①专名词(第六十二批):整词原文兜底=品类语义噪声带捞全库,只走文字通道;
    /// ②人名(第六十四批):零命中+命中用户标签,且非性别词——名字→脸的绑定只在
    /// 标签与 OCR 文字里,语义对人名只有噪声。
    /// 批146 抽成一处:semanticHits 用它早退,裸搜多词的词分流用同一判据决定
    /// 「哪些词是画面词」——两处各写一遍会漂移
    private func siglipSkipped(_ term: String) -> Bool {
        if QueryUnderstanding.isProperNoun(term) { return true }
        if QueryUnderstanding.isDictionaryUnknown(term),
           QueryUnderstanding.genderOpposite(of: term) == nil,
           !((try? store.searchUserTags(query: term)) ?? []).isEmpty {
            return true
        }
        return false
    }

    /// 单词语义命中(SigLIP 视觉,门槛 0.14 + 0.08 弱信号兜底 + 相对尾部截断)。
    /// gateScale=激活模型的门槛缩放系数(so400m 0.87,第六十一批校准)
    private func semanticHits(_ rawTerm: String, siglip: SigLIPEmbedder?, topK: Int,
                              within: Set<String>? = nil,
                              scope: SearchScope = .all,
                              gateScale: Float = 1.0,
                              nativeZh: Bool = false,
                              andRecall: Bool = false,
                              vettedPhrase: Bool = false) -> [SearchHit] {
        guard let siglip else { return [] }
        // 第七十二批:繁→简归一(在通道入口自守,调用方无须预处理)——内部
        // 专名闸/词典模板/证件豁免/性别逻辑全按简体键运转,繁体原串会绕过
        // 校准裸嵌入(駕駛證 254 文档噪声实测);幂等,简体词零变化
        // 批181 续:归一之后再做单字「男 / 女」→「男人 / 女人」(QueryUnderstanding.visualTerm)——这里管着
        // and: / or: 的逐词、裸搜多词的整句、结果内三条路,单字从此走性别深潜(低地板 + 英文对比边距),
        // 不再是普通阶梯(3 (41) 装机「杨如 男」语义 76 张 vs 「杨如 男人」179 张)。「先得有人 / 中文第二意见」
        // 两道关仍只在单词径(runMainSearch)
        let term = QueryUnderstanding.visualTerm(rawTerm)
        // 第七十一批:文件范围早退(与 searchScoped 守卫收窄配套)——文件
        // 只有 Gemma 空间向量,SigLIP 通道无文件数据;此前靠 searchScoped
        // 顶部守卫兜着,守卫删后这里必须自守(顺带免去空 kinds 的 SQL IN())
        if scope == .file { return [] }
        // 第六十二批:专名词整词跳过视觉(与主管线 semanticTerms 同规)——
        // 整词原文兜底=SigLIP 品类语义噪声带捞全库,只走文字通道
        // 第六十四批人名闸:零命中(isDictionaryUnknown)+命中用户标签=人名,
        // 且非性别词 → 跳过视觉(标签/OCR 照常;依据与判据边界见主管线
        // semanticTerms 注释);无标签零命中词(财报类)不受影响,照走多语言
        // (批146:两道闸抽成 siglipSkipped,与裸搜多词判「画面词」共用一处判据)
        // 批174:vettedPhrase = 裸搜多词拼出来的整句(调用方已逐词过闸),这里不再过——
        // 拼起来的整句会被专名闸误判(阳光 沙滩 / 人 火车),判据与依据见 searchScoped 整句分支
        if !vettedPhrase, siglipSkipped(term) { return [] }
        // 第六十三批性别词深潜(与主管线 genderDive 同规):第三档地板+豁免
        // 尾线,性别裁决交给下方对比边距(低分段实测依据见主管线注释)
        let genderDive = QueryUnderstanding.genderContrast(of: term) != nil
        guard let q = try? siglip.embedQuery(Self.siglipQuery(term, nativeZh: nativeZh)) else { return [] }
        // 第三十九批:按范围取 kinds(与主管线 imageKinds 同构,.file→[] 空)——
        // 此前全部写死 [.photo],视频范围下视频帧向量从不被查询
        let searchKinds: [ItemKind] = scope == .all ? [.photo, .videoFrame]
            : (scope == .photo ? [.photo] : (scope == .video ? [.videoFrame] : []))
        // 结果内核验:分数只在基数集合内算,门槛放宽、相对截断以集合内最佳为基准——
        // 否则全局排名的尾部截断会在取交集前把候选砍光(「行情图 ∩ 语义:电脑屏幕=0」事故:
        // 全库最高分是实拍屏幕,行情截图全被 85% 线砍掉,交集自然为空)
        if let within, !within.isEmpty {
            var hits: [SearchHit]
            if genderDive {
                // 深潜:结果内第三档地板直取(0.03),性别裁决交对比边距
                hits = Self.dedupByRef((try? store.search(
                    space: siglip.space, kinds: searchKinds, query: q, limit: topK,
                    minScore: 0.03 * gateScale, among: within)) ?? [])
            } else {
            hits = Self.dedupByRef((try? store.search(
                space: siglip.space, kinds: searchKinds, query: q, limit: topK,
                minScore: 0.20 * gateScale, among: within)) ?? [])
            // 降档=薄判(tierMinResults,第六十二批,与主流程阶梯同规)
            if hits.count < Self.tierMinResults {
                hits = Self.dedupByRef((try? store.search(
                    space: siglip.space, kinds: searchKinds, query: q, limit: topK,
                    minScore: 0.10 * gateScale, among: within)) ?? [])
            }
            if hits.count < Self.tierMinResults {
                // 结果内第三档:0.20/0.10 在命中带上悬空 → 结果内语义词恒空;
                // 地板 0.03(结果内=点名小集合,相对排名优先,与主流程照片第三档同规),
                // 尾部由 best×0.95 低置信尾线截断
                hits = Self.dedupByRef((try? store.search(
                    space: siglip.space, kinds: searchKinds, query: q, limit: topK,
                    minScore: 0.03 * gateScale, among: within)) ?? [])
            }
            }
            let best = hits.first?.score ?? 0
            // 第五十批:性别词对比过滤(结果内同规,见 QueryUnderstanding.genderOpposites;
            // 第五十五批:对比串=文献标准形式,正反向对称打分,线 0.010 见标定注释)
            if let pair = QueryUnderstanding.genderContrast(of: term),
               let qFwd = try? siglip.embedQuery(pair.fwd),
               let qOpp = try? siglip.embedQuery(pair.opp) {
                let cands = Set(hits.map(\.refKey))
                func litScores(_ query: [Float]) -> [String: Float] {
                    Dictionary(((try? store.search(space: siglip.space, kinds: searchKinds, query: query,
                                        limit: max(topK, cands.count * 8), minScore: 0, among: cands)) ?? [])
                        .map { ($0.refKey, $0.score) },
                    uniquingKeysWith: { max($0, $1) })   // 视频多帧同 refKey,保最高分
                }
                let fwdScores = litScores(qFwd)
                let oppScores = litScores(qOpp)
                hits = Self.dedupByRef(hits.filter {
                    ((fwdScores[$0.refKey] ?? $0.score) - (oppScores[$0.refKey] ?? 0)) >= 0.010
                })
            }
            // 批104⑤:语义查询摘要行(逐词路径·结果内分支)
            // 批105②:移到尾线切割前——原记在切割后,常规路径 min=幸存集
            // 最小值,被砍分数不可见且与主管线(切割前记录)口径不一致;
            // 对比/尾线两个滤子交换顺序,集合等价,行为零变化
            IndexingCoordinator.DiagLog.shared.event(
                String(format: "语义[%@] 路径=%@(结果内) 命中=%d best=%.3f min=%.3f",
                       term, andRecall ? "AND宽召回" : "常规",
                       hits.count, hits.first?.score ?? 0, hits.map(\.score).min() ?? 0))
            // 深潜豁免尾线(低分段真命中会被 best×0.85 一刀砍光,与主管线同规);
            // 批104②:AND 宽召回在结果内分支同享免尾线(与全局路径同规,交集即精度)
            // 批144:免尾线只留给捞得少的词(判据见 andRecallTailApplies)
            if best > 0, !genderDive, (!andRecall || Self.andRecallTailApplies(hits.count)) {
                hits = hits.filter { $0.score >= best * 0.85 }
            }
            return videoFrameGuard(hits, term: term, gateScale: gateScale)
        }
        var hits: [SearchHit]
        if genderDive {
            // 深潜:第三档地板直取(0.08),性别裁决交对比边距
            hits = Self.dedupByRef((try? store.search(
                space: siglip.space, kinds: searchKinds, query: q, limit: topK,
                minScore: 0.08 * gateScale)) ?? [])
        } else if andRecall {
            // 批103:AND 逐词宽召回——交集即精度,逐词不再各自收紧(阶梯+尾线
            // 都是单词查询的防噪工具,组合查询里它们抢交集的活,把弱向量词
            // (阳光:裸搜语义仅9张)砍到交集饿死——254 装机 马尔代夫 阳光=1)。
            // 第三档地板直取+免尾线;证件豁免同规;OR 模式不走此路(并集
            // 仍需逐词精度)
            let exempt = QueryUnderstanding.floorExemptWords.contains(term)
                || QueryUnderstanding.chineseCounterpart(for: term) != nil
            let floor: Float = exempt ? 0.04 : 0.08 * gateScale
            hits = Self.dedupByRef((try? store.search(
                space: siglip.space, kinds: searchKinds, query: q, limit: topK,
                minScore: floor)) ?? [])
        } else {
        hits = Self.dedupByRef((try? store.search(
            space: siglip.space, kinds: searchKinds, query: q, limit: topK,
            minScore: 0.25 * gateScale)) ?? [])
        // 降档=薄判(tierMinResults,第六十二批,与主流程阶梯同规)
        if hits.count < Self.tierMinResults {
            hits = Self.dedupByRef((try? store.search(
                space: siglip.space, kinds: searchKinds, query: q, limit: topK,
                minScore: 0.15 * gateScale)) ?? [])
        }
        if hits.count < Self.tierMinResults,
           // 第六十八批:改反空兜底(与主流程照片第三档同规,判据见
           // floorTierPermitted);and:/or: 每词必并 OCR 命中(第十六批),
           // 文字覆盖探测与该通道同源。第六十九批:表内英文证件词经桥
           // 享有与中文证件类同等的第三档豁免
           // 第七十二批二修(验收 medium):探测与 ocrUnionHits 同口径扩为
           // 原词+繁→简转换词——繁体词只有原词命中 OCR 时(月结单印繁体),
           // 只探测归一后的简体词会误判未覆盖,批68 要挡的底网噪声被放进
           // 批91:证件豁免词的地板固定不随模型缩放(so400m 0.070
           // 捞不到真卡,与主流程同改;双通道对称面);批92:0.05→0.04
           // 给 ANE 嵌入抖动留余量(见 SigLIPEmbedder.queryVecCache)
           Self.floorTierPermitted(
               among: nil, semanticOnly: false, upperTierEmpty: hits.isEmpty,
               aliasExempt: QueryUnderstanding.floorExemptWords.contains(term)
                   || QueryUnderstanding.chineseCounterpart(for: term) != nil,
               textCovered: !QueryUnderstanding.scriptVariants(of: rawTerm).allSatisfy {
                   ((try? store.searchOCR(query: $0)) ?? []).isEmpty }) {
            let exempt = QueryUnderstanding.floorExemptWords.contains(term)
                || QueryUnderstanding.chineseCounterpart(for: term) != nil
            let floor: Float = exempt ? 0.04 : 0.08 * gateScale
            hits = Self.dedupByRef((try? store.search(
                space: siglip.space, kinds: searchKinds, query: q, limit: topK,
                minScore: floor)) ?? [])
        }
        }
        let best = hits.first?.score ?? 0
        // 第五十批:性别词对比过滤(与主管线视觉通道同规;第五十五批:对比串
        // =文献标准「a photo of a woman/man」形式+正反向对称打分+线0.010,
        // 真实照片标定见 QueryUnderstanding.genderEnglish 注释)
        if let pair = QueryUnderstanding.genderContrast(of: term),
           let qFwd = try? siglip.embedQuery(pair.fwd),
           let qOpp = try? siglip.embedQuery(pair.opp) {
            let cands = Set(hits.map(\.refKey))
            func litScores(_ query: [Float]) -> [String: Float] {
                Dictionary(((try? store.search(space: siglip.space, kinds: searchKinds, query: query,
                                    limit: max(topK, cands.count * 8), minScore: 0, among: cands)) ?? [])
                    .map { ($0.refKey, $0.score) },
                uniquingKeysWith: { max($0, $1) })   // 视频多帧同 refKey,保最高分
            }
            let fwdScores = litScores(qFwd)
            let oppScores = litScores(qOpp)
            hits = Self.dedupByRef(hits.filter {
                ((fwdScores[$0.refKey] ?? $0.score) - (oppScores[$0.refKey] ?? 0)) >= 0.010
            })
        }
        // 批104⑤:语义查询摘要行(逐词路径·全局分支)
        // 批105②:移到尾线切割前(与主管线/结果内分支同口径,被砍分数可见;
        // 对比/尾线两个滤子交换顺序,集合等价,行为零变化)
        IndexingCoordinator.DiagLog.shared.event(
            String(format: "语义[%@] 路径=%@ 命中=%d best=%.3f min=%.3f",
                   term, andRecall ? "AND宽召回" : "常规",
                   hits.count, hits.first?.score ?? 0, hits.map(\.score).min() ?? 0))
        // 低置信收紧与主流程同规:最佳 <0.13 = 无真匹配,只留贴近最佳的一小撮;
        // 深潜豁免(性别词的噪声闸=对比边距,与主管线同规);
        // 批103:AND 宽召回免尾线(交集即精度);
        // 批144:免尾线只留给捞得少的词(判据见 andRecallTailApplies)
        let andWide = hits.count
        let tailFactor: Float = best >= 0.13 * gateScale ? 0.85 : 0.95
        let tailInAnd = andRecall && Self.andRecallTailApplies(andWide)
        if best > 0, !genderDive, (!andRecall || tailInAnd) {
            hits = hits.filter { $0.score >= best * tailFactor }
        }
        // 批144仪器:AND 宽召回里收了尾线的词,记收尾线前后的数量与尾线值
        if tailInAnd, !genderDive {
            IndexingCoordinator.DiagLog.shared.event(
                String(format: "AND尾线[%@] 宽召回=%d 收尾线后=%d 线=%.3f",
                       term, andWide, hits.count, best * tailFactor))
        }
        return videoFrameGuard(hits, term: term, gateScale: gateScale)
    }

    /// 视频帧实据护栏(第四十批,与主管线 392-400 同规):SigLIP 对视频帧
    /// 区分度不足,0.08-0.15 是噪声带(2026-10-12 马尔代夫实测)——帧标签
    /// 与查询词有交集或分数 ≥0.15 强信号才入场,否则剔除视频帧命中
    /// gateScale=SigLIP 门槛缩放(so400m 0.87,验收拦下强信号线 0.15 漏缩)
    private func videoFrameGuard(_ hits: [SearchHit], term: String,
                                  gateScale: Float = 1.0) -> [SearchHit] {
        guard hits.contains(where: { $0.kind == .videoFrame }) else { return hits }
        let tokens = QueryUnderstanding.labelTokens(term)
        var labelRefs = Set<String>()
        if !tokens.isEmpty, let rows = try? store.allVideoFrameLabels() {
            for row in rows {
                // 批126:复合牌精确匹配
                if QueryUnderstanding.labelTokensMatchCount(tokens, row.title) > 0 {
                    labelRefs.insert(row.refKey)
                }
            }
        }
        return hits.filter { $0.kind != .videoFrame
            || labelRefs.contains($0.refKey) || $0.score >= 0.15 * gateScale }
    }

    /// 按连接词合并各词命中列表:and=交集,or/无=并集(去重保序),最后相对化显示分
    private func combine(_ perTerm: [[SearchHit]], connector: QuerySpec.Connector) -> [SearchHit] {
        let lists = perTerm.filter { !$0.isEmpty }
        guard !lists.isEmpty else { return [] }
        var out: [SearchHit] = []
        var placed = Set<String>()
        if connector == .and {
            var common = Set(lists[0].map(\.refKey))
            for l in lists.dropFirst() { common.formIntersection(Set(l.map(\.refKey))) }
            guard !common.isEmpty else { return [] }
            for l in lists {
                for h in l where common.contains(h.refKey) && !placed.contains(h.refKey) {
                    placed.insert(h.refKey)
                    out.append(h)
                }
            }
        } else {
            for l in lists {
                for h in l where !placed.contains(h.refKey) {
                    placed.insert(h.refKey)
                    out.append(h)
                }
            }
        }
        return normalized(out)
    }

    /// 相对化显示分(第一名 100%)
    private func normalized(_ hits: [SearchHit]) -> [SearchHit] {
        let maxS = hits.map(\.score).max() ?? 1
        guard maxS > 0 else { return hits }
        return hits.map {
            SearchHit(kind: $0.kind, refKey: $0.refKey, frameIndex: $0.frameIndex,
                      space: $0.space, title: $0.title, date: $0.date,
                      score: $0.score / maxS, color: $0.color)
        }
    }

    /// 批143仪器:牌词计数排成「词=数」一行(按数降序、同数按词序,最多 limit 个),
    /// 空则「-」
    private static func countsLine(_ counts: [String: Int], _ limit: Int) -> String {
        if counts.isEmpty { return "-" }
        let ordered = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        return ordered.prefix(limit).map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    }

    /// 通道内按 refKey 去重(视频多帧/文件多块),供 RRF 按名次计分
    private static func dedupByRef(_ hits: [SearchHit]) -> [SearchHit] {
        var best: [String: SearchHit] = [:]
        for hit in hits {
            if let cur = best[hit.refKey] {
                if hit.score > cur.score { best[hit.refKey] = hit }
            } else {
                best[hit.refKey] = hit
            }
        }
        return best.values.sorted { $0.score > $1.score }
    }

    private static func assetPasses(_ asset: PHAsset, dateRange: QueryDateRange?,
                                    place: CLCircularRegion?) -> Bool {
        if let dateRange {
            guard let d = asset.creationDate, d >= dateRange.start, d < dateRange.end else { return false }
        }
        if let place {
            guard let loc = asset.location, place.contains(loc.coordinate) else { return false }
        }
        return true
    }

    /// 文件时间过滤:优先文件系统的修改/创建时间,拿不到退回导入时间
    private func fileMatchesFilters(_ record: ImportedFile, dateRange: QueryDateRange?) -> Bool {
        guard let dateRange else { return true }
        if let url = try? imports.resolveURL(record) {
            defer { url.stopAccessingSecurityScopedResource() }
            if let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey]) {
                let d = v.contentModificationDate ?? v.creationDate ?? record.addedAt
                return d >= dateRange.start && d < dateRange.end
            }
        }
        return record.addedAt >= dateRange.start && record.addedAt < dateRange.end
    }

    private func resolve(_ hits: [SearchHit], dateRange: QueryDateRange? = nil,
                         place: CLCircularRegion? = nil) -> [DisplayHit] {
        let assetIDs = Set(hits.filter {
            $0.kind == .photo || $0.kind == .videoFrame || $0.kind == .photoLabel || $0.kind == .videoFrameLabel
        }.map { $0.refKey })

        var assets: [String: PHAsset] = [:]
        if !assetIDs.isEmpty {
            let fetch = PHAsset.fetchAssets(withLocalIdentifiers: Array(assetIDs), options: nil)
            fetch.enumerateObjects { asset, _, _ in assets[asset.localIdentifier] = asset }
        }

        var out: [DisplayHit] = []
        // 颜色一次批量查回(第六十八批):逐条 colorForRef 是每条一次全表扫,
        // 大结果集线性放大(id 实测 1,690 条/22s);文件分支不走颜色,不参与
        let colorMap = store.colors(for: hits.filter {
            $0.kind != .face && $0.kind != .file && $0.kind != .fileChunk
        }.map { $0.refKey })
        // 批130仪器/批131修(验收 medium):颜色缺失=请求数-colorMap.count
        // —colorMap 的 SQL 带 color IS NOT NULL,values 里永远没有空串,
        // 旧写法 values.filter{isEmpty} 恒为 0;正确口径:请求了色的照片中
        // 有多少没查回来(色数据空洞)
        let colorEligible = hits.filter {
            $0.kind != .face && $0.kind != .file && $0.kind != .fileChunk
        }.count
        let colorMissing = colorEligible - colorMap.count
        if colorMissing > 0 {
            IndexingCoordinator.DiagLog.shared.event(
                "颜色[\(colorMap.count)/\(colorEligible)命中] 缺失=\(colorMissing)")
        }
        for hit in hits {
            switch hit.kind {
            // 批170:photoTile(截图分块向量)只给语义:多词的截图复核查,不进搜索结果
            case .face, .photoTile:
                continue   // 人脸向量只做归组数据源,不进搜索结果
            case .photo, .photoLabel, .userTag, .videoFrame, .videoFrameLabel:
                guard let asset = assets[hit.refKey] else { continue }
                guard Self.assetPasses(asset, dateRange: dateRange, place: place) else { continue }
                let name = asset.mediaType == .video ? "视频" : "照片"
                out.append(DisplayHit(id: "\(hit.kind.rawValue)-\(hit.refKey)",
                                      refKey: hit.refKey,
                                      target: .asset(asset),
                                      kind: hit.kind,
                                      title: hit.title ?? name,
                                      score: hit.score,
                                      date: asset.creationDate,
                                      color: hit.color ?? colorMap[hit.refKey]))
            case .file, .fileChunk:
                guard let file = try? store.file(id: hit.refKey) else { continue }
                guard fileMatchesFilters(file, dateRange: dateRange) else { continue }
                out.append(DisplayHit(id: "\(hit.kind.rawValue)-\(hit.refKey)",
                                      refKey: hit.refKey,
                                      target: .file(file),
                                      kind: hit.kind,
                                      title: hit.title ?? file.name,
                                      score: hit.score,
                                      date: hit.date,
                                      color: hit.color))
            }
        }
        return out
    }
}
