import Foundation

/// 增量归组(批188;只依赖 Foundation,本机与 CI 直接跑断言)。
/// 用户 2026-11-30:「要你设计马上生效,马上做到增量扫描,做完增量再退出」。
///
/// 归组里慢的只有一步:合影补认——对每张有脸的照片重新取 2048px 图、无闸门检脸、嵌入、与人物质心比对,
/// 2,400 多张照片要跑几分钟;聚类本身只要一两秒。补认的结果按照片缓存在库里,以前缓存的版本号里
/// 带着排除数和用户标签,于是移出几张照片、给两组起同一个名字,缓存都整份作废,只好全量重跑。
///
/// 这里把它改成按「簇稳不稳定」决定复用:
/// - 用上一轮每个簇的照片(nameScope)与这一轮重聚类后的簇按照片重合对上号 → 旧簇号到新簇号的映射;
/// - 一个新簇若与它最大的旧簇照片重合都在 `stableFraction` 以上,就算稳定(移出几张、并进一个小组、
///   几乎不改质心);由两个簇并成、被拆开、全新的簇不稳定;
/// - 照片里库存的脸所在的簇、上次被认出的簇都稳定 → 缓存换算簇号后复用;其余照片才重新补认。
enum PeopleIncremental {

    /// 照片重合达到这个比例才算稳定(双向)
    static let stableFraction: Float = 0.95

    /// 取补认缓存时用的两个「对不上任何行」的编号(批193):没有上一轮(第一次 / 换过算法)、上一轮是旧快照(没有编号)。
    /// 缓存行的编号不是 UUID 就是空串,这两个值永远对不上 → 整份作废、全量重算
    static let noRunId = "\u{1}none"
    static let legacyRunId = "\u{1}legacy"

    struct Plan: Equatable {
        /// 旧簇号 → 新簇号(按照片重合最多的那个新簇;对不上的旧簇号不在这里)
        var idMap: [Int: Int]
        /// 稳定的新簇号
        var stable: Set<Int>
    }

    /// - Parameters:
    ///   - old: 上一轮每个簇的照片(快照里的 nameScope;第一次运行时为空)
    ///   - new: 这一轮重聚类后每个簇的照片
    static func plan(old: [Int: Set<String>], new: [Int: Set<String>]) -> Plan {
        var idMap: [Int: Int] = [:]
        var stable = Set<Int>()
        guard !old.isEmpty, !new.isEmpty else { return Plan(idMap: [:], stable: []) }
        for (o, oldPhotos) in old {
            var best: (cluster: Int, overlap: Int)?
            for (n, newPhotos) in new {
                let overlap = oldPhotos.intersection(newPhotos).count
                if overlap > 0, best == nil || overlap > best!.overlap { best = (n, overlap) }
            }
            if let best { idMap[o] = best.cluster }
        }
        for (n, newPhotos) in new {
            // 这个新簇最大的旧簇
            var best: (cluster: Int, overlap: Int)?
            for (o, oldPhotos) in old {
                let overlap = oldPhotos.intersection(newPhotos).count
                if overlap > 0, best == nil || overlap > best!.overlap { best = (o, overlap) }
            }
            guard let best else { continue }   // 全新的簇:不稳定
            let kept = Float(best.overlap)
            if kept >= stableFraction * Float(old[best.cluster]!.count) && kept >= stableFraction * Float(newPhotos.count) {
                stable.insert(n)
            }
        }
        return Plan(idMap: idMap, stable: stable)
    }

    /// 每张照片的补认缓存能不能复用。
    /// - Parameters:
    ///   - cached: 上一轮的缓存:照片 → 上次认出的人物簇(旧簇号)
    ///   - storedOf: 这一轮照片里库存的脸所在的新簇
    /// - Returns: reuse = 可复用的照片与换算成新簇号的认出结果;recompute = 要重新补认的照片
    static func reusable(cached: [String: Set<Int>], storedOf: [String: Set<Int>], plan: Plan)
        -> (reuse: [String: Set<Int>], recompute: [String]) {
        var reuse: [String: Set<Int>] = [:]
        var recompute: [String] = []
        for (ref, oldIds) in cached {
            var translated = Set<Int>()
            var mapped = true
            for o in oldIds {
                if let n = plan.idMap[o] { translated.insert(n) } else { mapped = false }
            }
            let touched = translated.union(storedOf[ref] ?? [])
            // 旧簇号对不上(那个簇没了)→ 重算;沾到不稳定的簇 → 重算;其余复用
            let ok: Bool
            if !mapped { ok = false }
            else if touched.isEmpty { ok = true }
            else { ok = touched.allSatisfy { plan.stable.contains($0) } }
            if ok { reuse[ref] = translated } else { recompute.append(ref) }
        }
        return (reuse: reuse, recompute: recompute.sorted())
    }

    /// 旧快照还能不能接着用(批193):快照的版本串以「算法盐 + 模型」开头才算同一套算法——后面跟着的
    /// 「-f 脸数据 -b 排除数」变了不要紧(先显示旧结果,再增量归组刷新);算法 / 模型换了就不能用,必须全量重做
    static func sameAlgorithm(snapshotVer: String?, saltModel: String) -> Bool {
        guard let v = snapshotVer, !saltModel.isEmpty else { return false }
        return v == saltModel || v.hasPrefix(saltModel + "-")
    }

    /// 打开面板时要不要自动做一次归组(批194)。三种情形任一成立就要:
    /// - `stale`:快照过期(人脸数据 / 排除数变了)——先显示旧结果,再增量刷新;
    /// - `legacySnapshot`:快照是旧的(没有编号)——旧缓存行不沿用,升级后第一次得跑一遍(全量 2~3 分钟);
    ///   不在打开页面时做掉,就会落到用户第一次移出 / 命名的时候(用户 3 (55):「你的 55 版没有重新跑」);
    /// - `unmerged > 0`:快照里还有同名却没并到一起的簇(旧版本命名后没并成)。
    static func refreshOnOpen(stale: Bool, legacySnapshot: Bool, unmerged: Int) -> Bool {
        stale || legacySnapshot || unmerged > 0
    }
}
