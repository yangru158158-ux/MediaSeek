import Accelerate

/// 向量贪心聚类(照片查重/人脸归组共用):全量载入归一化向量,
/// 每轮取首个存活向量为锚,与全部存活向量做点积(即余弦),≥ threshold 归入同组。
/// 返回组内为 (keys 下标, 对锚相似度) 的分组列表(锚自身恒为 1.0)——
/// 查重 UI 用分数区分「完全相同 0.99+」与「只是相似 0.92 档」。
enum DuplicateScanner {
    static func scan(keys: [String], flat: [Float], dim: Int, threshold: Float,
                     progress: (Int, Int) -> Void) -> [[(index: Int, score: Float)]] {
        let n = keys.count
        guard n > 1, dim > 0, flat.count == n * dim else { return [] }
        var alive = [Bool](repeating: true, count: n)
        var groups: [[(index: Int, score: Float)]] = []
        var done = 0
        while true {
            guard let a = alive.firstIndex(of: true) else { break }
            var group: [(index: Int, score: Float)] = []
            flat.withUnsafeBufferPointer { fb in
                let base = fb.baseAddress!
                let anchor = base + a * dim
                for j in 0..<n where alive[j] {
                    // 逐行 vDSP_dotpr(锚点向量·第 j 行),不用整行 vDSP_mmul:
                    // 132 实测人脸矩阵(n=4687×dim=512)mmul 段错误且 far 恰为 B 基址
                    // (合法堆地址整页未映射),巨型矩阵单次调用对形状敏感;
                    // 逐行点积 FLOPs 相同、性能不变,无矩阵形状/步长敏感性
                    var dot: Float = 0
                    vDSP_dotpr(anchor, 1, base + j * dim, 1, &dot, vDSP_Length(dim))
                    if j == a { group.append((j, 1)) }
                    else if dot >= threshold { group.append((j, dot)) }
                }
            }
            if group.count > 1 { groups.append(group) }
            for (j, _) in group { alive[j] = false }
            done += group.count
            progress(done, n)
        }
        return groups
    }

    /// 组间合并:贪心聚类「一锚定终身」会把同一人拆成多组(锚若是侧脸/油画,
    /// 正脸够不到阈值就另起一组,且组一旦成形永不复合)。
    ///
    /// **组质心连接 + 垃圾剔除**(v3,校准模拟验证:15 子组 120 张的大人物全并
    /// 一组、跨人零串组;141 单连接版会把 A B 经「模糊脸桥」串通成 79% 纯度
    /// 巨组,142 平均连接版又保守到把大人物拆散——用户 142 实测同一人又分
    /// 好几组,「照片特别多的人一组近 2000 张本来就可能是对的」):
    /// ① 两组相似度 = **质心(全组向量均值)的余弦**——质心即「平均脸」,
    ///    同人的各子组质心都逼近本人均值、必然相近;个别模糊/误检脸在几百张
    ///    里被平均掉,拦不住正确合并(142 的教训:代表样本挑最低分几张,
    ///    平均被最难看的样本拖低,大组正确合并全被卡死)。
    /// ② 每轮按质心相似度**降序**贪心合并(最像的先并),逐轮收敛——不设
    ///    「互为最佳」限制,大人物的十几个子组就是靠连续合并聚拢的。
    /// ③ **离群照片吸收(143 用户实测同一人散在 1/2/3 张的小组里)**——
    ///    贪心聚类里够不到任何锚的照片一直是"单例",从没资格参与合并;
    ///    v4 让单例并入质心最像的组(≥absorbThreshold)。真实数据同人最低
    ///    0.48/跨人最高 0.16,中间 0.2~0.45 是空带——连接/吸收阈值放在
    ///    空带下段,跨人不可能串组,同人的跨年代子组与离群照全能并拢。
    /// ④ **垃圾剔除**——合并完成后,与组锚相似 < expelFloor 的成员移出组
    ///    (成为单例):模糊/误检脸混进大组拉低「最弱」显示(141 的 -6%),
    ///    该剔的是它们,而不是拦整个合并。
    ///
    /// - Parameters:
    ///   - linkThreshold: 两组质心相似度达到该值才合并
    ///   - expelFloor: 成员对组锚的相似度下限,低于则剔除
    ///   - verifyFloor: 逐脸核验底线(0=关)。对簇质心(平均脸)相似度低于它
    ///     的成员一律移出组——这是「精确优先」的核心(153 用户定稿:拿不准
    ///     哪个人就不归属,进不确定组)。定值 = 真实同人相似度下限 0.484
    ///     (CI 多人实测)取整 0.48:低于它 = 比最难的真同人样本还不像,
    ///     只能是别人/打印脸/误检。中位数守卫杀不掉「扫描阶段 0.60 自凝」
    ///     的打印脸小堆(堆核互相真像),成员级核验才救得了
    ///   - coherenceFloor: 簇内内聚底线(0=关)。合并完成后每簇计算质心
    ///     (归一化平均向量),成员对质心的**平均**相似度低于它 → 整簇解散
    ///     (成员回落单例)。148 用户实测「第三组人物众多不知为何合并一组」:
    ///     截图小脸/影视剧照/模糊脸在嵌入空间互相靠近(打印脸效应),质心
    ///     连接把它们链式串成「假人物」巨组(154 张里婴儿/明星/界面截屏全有)。
    ///     真人物的成员围绕平均脸紧密分布(同人中位 ~0.7),假簇平均相似度
    ///     显著偏低——解散比逐个剔除更对,因为错在「簇本身不是一个人」
    static func mergeGroups(_ groups: [[(index: Int, score: Float)]],
                            flat: [Float], dim: Int, linkThreshold: Float, expelFloor: Float,
                            singletons: [Int] = [], absorbThreshold: Float? = nil,
                            maxRounds: Int = 25, coherenceFloor: Float = 0, verifyFloor: Float = 0,
                            splitFloor: Float = 0,
                            progress: (Int, Int) -> Void = { _, _ in }) -> [[(index: Int, score: Float)]] {
        guard groups.count > 1, dim > 0 else { return groups }

        // 每组维护:成员下标、向量逐维和(质心=归一化后的和)、锚(成员最多原组的锚)
        var out: [[(index: Int, score: Float)]] = []
        var memberIdx: [[Int]] = groups.map { $0.map(\.index) }
        var anchors: [Int] = groups.map { $0[0].index }
        var sums: [[Float]] = memberIdx.map { idx in
            var s = [Float](repeating: 0, count: dim)
            for i in idx {
                for d in 0..<dim { s[d] += flat[i * dim + d] }
            }
            return s
        }

        flat.withUnsafeBufferPointer { fb in
            guard let base = fb.baseAddress else { return }
            func dot(_ a: Int, _ b: Int) -> Float {
                var d: Float = 0
                vDSP_dotpr(base + a * dim, 1, base + b * dim, 1, &d, vDSP_Length(dim))
                return d
            }
            func centroidDot(_ i: Int, _ j: Int) -> Float {
                var d: Float = 0
                vDSP_dotpr(sums[i], 1, sums[j], 1, &d, vDSP_Length(dim))
                return d   // 未归一化,仅用于同轮内排序与阈值比较前先归一化
            }

            for round in 0..<maxRounds {
                progress(round, maxRounds)
                let n = memberIdx.count
                if n < 2 { break }
                // 归一化质心两两余弦(同轮内公平可比)
                var norms = [Float](repeating: 0, count: n)
                for i in 0..<n {
                    var ss: Float = 0
                    vDSP_dotpr(sums[i], 1, sums[i], 1, &ss, vDSP_Length(dim))
                    norms[i] = max(ss.squareRoot(), 1e-8)
                }
                var pairs: [(i: Int, j: Int, sim: Float)] = []
                for i in 0..<n {
                    for j in (i + 1)..<n {
                        let sim = centroidDot(i, j) / (norms[i] * norms[j])
                        if sim >= linkThreshold { pairs.append((i, j, sim)) }
                    }
                }
                if pairs.isEmpty { break }
                pairs.sort { $0.sim > $1.sim }

                var used = Set<Int>()
                var nextIdx: [[Int]] = []
                var nextAnchors: [Int] = []
                var nextSums: [[Float]] = []
                for p in pairs {
                    guard !used.contains(p.i), !used.contains(p.j) else { continue }
                    used.insert(p.i); used.insert(p.j)
                    nextIdx.append(memberIdx[p.i] + memberIdx[p.j])
                    // 锚沿用成员较多一侧的(大组锚更代表「平均脸」)
                    nextAnchors.append(memberIdx[p.i].count >= memberIdx[p.j].count ? anchors[p.i] : anchors[p.j])
                    var s = [Float](repeating: 0, count: dim)
                    vDSP_vadd(sums[p.i], 1, sums[p.j], 1, &s, 1, vDSP_Length(dim))
                    nextSums.append(s)
                }
                guard !nextIdx.isEmpty else { break }
                for i in 0..<n where !used.contains(i) {
                    nextIdx.append(memberIdx[i])
                    nextAnchors.append(anchors[i])
                    nextSums.append(sums[i])
                }
                memberIdx = nextIdx
                anchors = nextAnchors
                sums = nextSums
            }

            // 离群照片吸收:单例并入质心最像的组。
            // 单例与单例之间不合并——模糊脸互相抱团成"混合桥"的通道就是它
            if !singletons.isEmpty {
                let absorb = absorbThreshold ?? (linkThreshold - 0.03)
                var norms = sums.map { s -> Float in
                    var ss: Float = 0
                    vDSP_dotpr(s, 1, s, 1, &ss, vDSP_Length(dim))
                    return max(ss.squareRoot(), 1e-8)
                }
                for s in singletons {
                    var bestG = -1
                    var bestSim: Float = -2
                    for g in 0..<memberIdx.count {
                        var d: Float = 0
                        vDSP_dotpr(sums[g], 1, base + s * dim, 1, &d, vDSP_Length(dim))
                        let sim = d / norms[g]
                        if sim > bestSim { bestSim = sim; bestG = g }
                    }
                    if bestG >= 0, bestSim >= absorb {
                        memberIdx[bestG].append(s)
                        for d in 0..<dim { sums[bestG][d] += flat[s * dim + d] }
                        var ss: Float = 0
                        vDSP_dotpr(sums[bestG], 1, sums[bestG], 1, &ss, vDSP_Length(dim))
                        norms[bestG] = max(ss.squareRoot(), 1e-8)
                    }
                }
            }

            // 垃圾剔除 + 按锚重算分数
            out = memberIdx.enumerated().compactMap { gi, idx in
                let anchor = anchors[gi]
                var scored: [(index: Int, score: Float)] = []
                for i in idx where i != anchor {
                    let d = dot(anchor, i)
                    if d >= expelFloor { scored.append((i, d)) }
                }
                guard !scored.isEmpty else { return nil }   // 剔完只剩锚=单例,不算组
                scored.sort { $0.score > $1.score }
                return [(index: anchor, score: Float(1))] + scored
            }

            // 逐脸核验(成员级,精确优先):对簇质心相似度 <verifyFloor 的成员
            // 移出组(见 verifyFloor 文档)。少于 2 张存活的簇整组消亡。
            // 核验后重算显示分=对「幸存成员平均脸」的相似度——与核验同一标尺,
            // 角标数字 ≥verifyFloor 一眼可验(此前显示的是对锚的相似度,
            // 0% 的成员可能对质心 48%+,数字与核验对不上,154 用户截图实证)
            if verifyFloor > 0 {
                out = out.compactMap { g -> [(index: Int, score: Float)]? in
                    func centroid(_ members: [(index: Int, score: Float)]) -> [Float] {
                        var c = [Float](repeating: 0, count: dim)
                        for m in members {
                            for d in 0..<dim { c[d] += flat[m.index * dim + d] }
                        }
                        var ss: Float = 0
                        vDSP_dotpr(c, 1, c, 1, &ss, vDSP_Length(dim))
                        let n = max(ss.squareRoot(), 1e-8)
                        for d in 0..<dim { c[d] /= n }
                        return c
                    }
                    let c0 = centroid(g)
                    let kept = g.filter { m -> Bool in
                        var d: Float = 0
                        vDSP_dotpr(c0, 1, base + m.index * dim, 1, &d, vDSP_Length(dim))
                        return d >= verifyFloor
                    }
                    guard kept.count >= 2 else { return nil }
                    let c1 = centroid(kept)
                    var rescored = kept.map { m -> (index: Int, score: Float) in
                        var d: Float = 0
                        vDSP_dotpr(c1, 1, base + m.index * dim, 1, &d, vDSP_Length(dim))
                        return (m.index, d)
                    }
                    rescored.sort { $0.score > $1.score }
                    return rescored
                }
            }

            // 簇内内聚守卫:假人物簇整簇解散(见 coherenceFloor 文档)。
            // 每簇质心 = 成员向量和归一化;双判据:均值 <floor 或中位数
            // <floor+0.10 都解散。149 只用均值没杀掉打印脸巨簇(它被 ≥0.60
            // 扫描阈值预凝过,均值恰好压线)——中位数抓「半数成员都不像
            // 平均脸」的拼凑簇,对长尾不敏感,真人物(成员紧密围绕平均脸)
            // 中位通常 0.7 上下,分得开
            if coherenceFloor > 0 {
                out = out.filter { g in
                    var c = [Float](repeating: 0, count: dim)
                    for m in g { for d in 0..<dim { c[d] += flat[m.index * dim + d] } }
                    var norm: Float = 0
                    vDSP_dotpr(c, 1, c, 1, &norm, vDSP_Length(dim))
                    norm = max(norm.squareRoot(), 1e-8)
                    var sims: [Float] = []
                    sims.reserveCapacity(g.count)
                    for m in g {
                        var d: Float = 0
                        vDSP_dotpr(c, 1, base + m.index * dim, 1, &d, vDSP_Length(dim))
                        sims.append(d / norm)
                    }
                    sims.sort()
                    let mean = sims.reduce(0, +) / Float(sims.count)
                    let median = sims[sims.count / 2]
                    return mean >= coherenceFloor && median >= coherenceFloor + 0.10
                }
            }

            // 簇内双峰拆分(splitFloor>0 时,第十二批):两个长相相近的人
            // (174 用户实测:28 张「未命名」组里两个从未同框的小孩)被质心
            // 连接并成一簇——混合质心落在两人中间,各自的脸对它都有
            // 0.5-0.65,verify/coherence 全放行(均值类守卫对「两个相近的
            // 人」天然免疫;小孩脸跨人相似度比成人高,link 空带的成人标定
            // 不适用)。对每簇(≥6 张脸)做余弦 2-均值:两半质心相似度
            // < splitFloor 且两半各 ≥3 张脸 → 拆成两簇,各自重核验+重算分
            // (对各自质心 <verifyFloor 的成员移出;半簇 <2 张存活则消亡,
            // 成员回落未识别)。循环到无拆分(≤3 轮,防三人混合簇拆不完)。
            // 同人簇不受影响:按姿态/年代分的两半质心都逼近本人平均脸
            // (相似度 ≥0.65+),到不了 0.58 线。
            if splitFloor > 0 {
                func centroidOf(_ members: [(index: Int, score: Float)]) -> [Float] {
                    var c = [Float](repeating: 0, count: dim)
                    for m in members {
                        for d in 0..<dim { c[d] += flat[m.index * dim + d] }
                    }
                    var ss: Float = 0
                    vDSP_dotpr(c, 1, c, 1, &ss, vDSP_Length(dim))
                    let n = max(ss.squareRoot(), 1e-8)
                    for d in 0..<dim { c[d] /= n }
                    return c
                }
                func reverified(_ members: [(index: Int, score: Float)])
                    -> [(index: Int, score: Float)]? {
                    let c0 = centroidOf(members)
                    let kept = verifyFloor > 0
                        ? members.filter { m -> Bool in
                            var d: Float = 0
                            vDSP_dotpr(c0, 1, base + m.index * dim, 1, &d, vDSP_Length(dim))
                            return d >= verifyFloor
                        }
                        : members
                    guard kept.count >= 2 else { return nil }
                    let c1 = centroidOf(kept)
                    var rescored = kept.map { m -> (index: Int, score: Float) in
                        var d: Float = 0
                        vDSP_dotpr(c1, 1, base + m.index * dim, 1, &d, vDSP_Length(dim))
                        return (m.index, d)
                    }
                    rescored.sort { $0.score > $1.score }
                    return rescored
                }
                for _ in 0..<3 {
                    var splitAgain = false
                    var next: [[(index: Int, score: Float)]] = []
                    next.reserveCapacity(out.count + 4)
                    for g in out {
                        var didSplit = false
                        if g.count >= 6 {
                            var vectors: [[Float]] = []
                            vectors.reserveCapacity(g.count)
                            for m in g {
                                vectors.append(Array(flat[(m.index * dim)..<m.index * dim + dim]))
                            }
                            if let halves = FaceRecoveryPolicy.bimodalHalves(vectors),
                               halves.centroidSim < splitFloor,
                               halves.a.count >= 3, halves.b.count >= 3 {
                                for halfIdx in [halves.a, halves.b] {
                                    let members = halfIdx.map { g[$0] }
                                    if let verified = reverified(members) { next.append(verified) }
                                }
                                didSplit = true
                                splitAgain = true
                            }
                        }
                        if !didSplit { next.append(g) }
                    }
                    out = next
                    if !splitAgain { break }
                }
            }
        }
        return out.sorted { $0.count > $1.count }
    }

    /// 同名并组的逐脸核验(批184,用户 2026-11-30 在程玉婷的组里找到一张诊所网页截图:
    /// 5 个医生的脸都算成她)。同名并组(第二十二批,PeopleView)把「从标签推出同一个人名」
    /// 的碎片簇**整个**并进代表簇,不看像不像。而标签是照片级的:归组完成后 App 给已命名
    /// 人物的照片自动补名字标签,合影里同伴的脸(低质量的脸互相像,自成一小簇)下一轮就从
    /// 照片上继承了主人的名字,连同没标签的照片上的脸一起被拉进主人的簇。3 (44) 取证:
    /// 程玉婷簇里对平均脸 <0.30 的脸 51 张(28 张照片,含那张 5 个医生的截图)——
    /// mergeGroups 的逐脸核验之后不可能留下 <0.40 的成员,唯一的后门就是同名并组。
    ///
    /// 改法:碎片簇的成员对**代表簇**平均脸 ≥ verifyFloor 才并入(分数按代表簇重算),
    /// 没过的留在碎片簇(不足 2 张回落单,与 mergeGroups 同约定)。代表簇的质心取并组前的
    /// 成员,与碎片的处理顺序无关。plan 为空时原样返回。
    /// 批186:`wholesale` 里的碎片**整个**并入(不看像不像)——那是用户亲自给几个组起了同一个名字
    /// (「刚出生的球球」两组),他的意思就是它们是同一个人;自动补的 / 旧标签带来的同名才逐脸核验。
    static func verifiedSameNameMerge(
        _ groups: [[(index: Int, score: Float)]], plan: [Int: Int],
        flat: [Float], dim: Int, verifyFloor: Float, wholesale: Set<Int> = []
    ) -> (merged: [[(index: Int, score: Float)]],
          report: [(frag: Int, rep: Int, moved: Int, stayed: Int)]) {
        guard dim > 0 else { return (groups, []) }
        var repIdx: [Int: Int] = [:]
        var out: [[(index: Int, score: Float)]] = []
        var leftover: [[(index: Int, score: Float)]] = []
        for (ci, g) in groups.enumerated() {
            guard plan[ci] == nil else { continue }   // 碎片:成员逐张核验后并入代表
            repIdx[ci] = out.count
            out.append(g)
        }
        var centroids: [Int: [Float]] = [:]
        var report: [(frag: Int, rep: Int, moved: Int, stayed: Int)] = []
        flat.withUnsafeBufferPointer { fb in
            guard let base = fb.baseAddress else { return }
            for (frag, rep) in plan.sorted(by: { $0.key < $1.key }) {
                guard let i = repIdx[rep] else { continue }
                let c: [Float]
                if let have = centroids[rep] {
                    c = have
                } else {
                    // 质心只用代表簇并组前的成员(经 base 指针读:闭包期间不能再直接下标 flat)
                    var v = [Float](repeating: 0, count: dim)
                    for m in out[i] { for d in 0..<dim { v[d] += base[m.index * dim + d] } }
                    var ss: Float = 0
                    vDSP_dotpr(v, 1, v, 1, &ss, vDSP_Length(dim))
                    let n = max(ss.squareRoot(), 1e-8)
                    for d in 0..<dim { v[d] /= n }
                    centroids[rep] = v
                    c = v
                }
                var moved: [(index: Int, score: Float)] = []
                var stayed: [(index: Int, score: Float)] = []
                let whole = wholesale.contains(frag)
                for m in groups[frag] {
                    var d: Float = 0
                    vDSP_dotpr(c, 1, base + m.index * dim, 1, &d, vDSP_Length(dim))
                    if whole || d >= verifyFloor { moved.append((m.index, d)) } else { stayed.append(m) }
                }
                out[i].append(contentsOf: moved)
                if stayed.count >= 2 { leftover.append(stayed) }
                report.append((frag, rep, moved.count, stayed.count))
            }
        }
        return (out + leftover, report)
    }
}
