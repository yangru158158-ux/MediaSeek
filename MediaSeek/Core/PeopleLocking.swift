import Foundation

/// 认定后锁定(批202;只依赖 Foundation,本机与 CI 直接跑断言)。
/// 用户 2026-12-01:「模型能力有限只能初筛靠模型,最后形成靠用户自己认定,认定完除非用户改名或者排除才能修改,
/// 否则这个归组内容不能变,模型只能往里加内容,不能重新生成,重新归组也不能变,也只能把新相片加到目前组里」;
/// 「其他人起名了,就按程玉婷×新名字创建新组啊」。
///
/// 做法:用户每认定一次(给组命名 / 点名字并进去 / 选照片命名 / 给「不确定人物」命名),这些照片当时所在的组记进
/// `people_lock`(人物名字的集合 + 是不是「与其他人」)。之后每一轮归组,模型照旧给所有照片找位置,最后再套锁定:
/// 锁定的照片放回锁定的组;只有一种情况跟着模型走——锁定时认不出的「其他人」这回有名字了(模型在这张照片里认出的
/// 有名字人物 ⊇ 锁定的人物,且不再是「与其他人」),进新的合影组、锁定改成新的。能改锁定内容的只有用户:改名(整组跟着改)、
/// 排除、拆出、给所选重新命名。没锁定的照片(新同步进来的、用户没认定过的组)照旧由模型放,也就是「只能往里加」
enum PeopleLocking {

    /// 一张照片锁定在哪个组:人物名字的集合 + 是不是「与其他人」(「程玉婷」/「程玉婷 × 杨如」/「程玉婷 与其他人」)
    struct Key: Equatable, Hashable {
        var names: Set<String>
        var withOthers: Bool
        init(names: Set<String>, withOthers: Bool) {
            self.names = names
            self.withOthers = withOthers
        }

        static let separator = "\u{1F}"
        /// 存库用:名字排序后用 U+001F 隔开
        var joined: String { names.sorted().joined(separator: Self.separator) }
        init?(joined: String, withOthers: Bool) {
            let parts = joined.split(separator: "\u{1F}", omittingEmptySubsequences: true).map(String.init)
            guard !parts.isEmpty else { return nil }
            names = Set(parts)
            self.withOthers = withOthers
        }
    }

    /// 归组时的一个组(路由之后、套锁定之前的样子)
    struct Bucket: Equatable {
        var members: [Int]        // 有名字的人物簇;空 = 不确定人物 / 未命名人物的合影
        var refs: [String]
        var scores: [Float]
        var withOthers: Bool
    }

    /// 模型对一张照片的裁决(套锁定之前):认出的有名字的人物簇、是不是「与其他人」
    struct Routed: Equatable {
        var named: Set<Int>
        var withOthers: Bool
    }

    struct Outcome: Equatable {
        var buckets: [Bucket]
        /// 「其他人」有了名字、跟着模型进了合影组的照片:照片编号 → 新的锁定
        var promoted: [String: Key]
        var kept: Int      // 按锁定放回(或留在)原组的张数
        var skipped: Int   // 锁定里的名字这一轮对不上任何簇,锁定管不了:照片留在模型放的组
    }

    /// 套锁定。`locks[ref]` = 用户认定时这张照片所在的组;`routed[ref]` = 模型这次的裁决(没记录 = 模型没处理到这张照片)。
    /// 结果与字典遍历顺序无关(按照片编号排好再处理)。
    /// 批207:例外只对锁在「X 与其他人」的照片成立——单人 / 合影的锁定一律不动(模型多认出一个人也不能把单人照拖进合影);
    /// 以前单人 / 合影锁定与模型裁决相同的也算成「例外」,日志里每轮报 2000 多张
    static func apply(locks: [String: Key], to buckets: [Bucket], nameOf: [Int: String],
                      routed: [String: Routed]) -> Outcome {
        var clusterOfName: [String: Int] = [:]
        for (ci, n) in nameOf where !n.isEmpty { clusterOfName[n] = ci }
        func nameSet(_ clusters: Set<Int>) -> Set<String> {
            Set(clusters.compactMap { nameOf[$0] }.filter { !$0.isEmpty })
        }

        var out = buckets
        var place: [String: Int] = [:]      // 照片 → 现在在哪个桶
        for (i, b) in out.enumerated() { for r in b.refs where place[r] == nil { place[r] = i } }
        var promoted: [String: Key] = [:]
        var kept = 0, skipped = 0
        for (ref, key) in locks.sorted(by: { $0.key < $1.key }) {
            let resolved = key.names.compactMap { clusterOfName[$0] }
            // 名字里有一个这一轮没有簇(那个人的照片都没了)→ 这个组建不出来,锁定管不了
            guard resolved.count == key.names.count, !resolved.isEmpty else { skipped += 1; continue }
            let members = resolved.sorted()
            // 例外(只对锁在「与其他人」的照片):锁定时认不出的「其他人」这回有名字了——
            // 模型认出的有名字人物 ⊇ 锁定的人物,且不再是「与其他人」
            if key.withOthers, let r = routed[ref], !r.withOthers, !r.named.isEmpty,
               key.names.isSubset(of: nameSet(r.named)) {
                promoted[ref] = Key(names: nameSet(r.named), withOthers: false)
                continue
            }
            var score: Float = 1
            if let i = place[ref], let j = out[i].refs.firstIndex(of: ref) {
                if j < out[i].scores.count { score = out[i].scores[j] }
                out[i].refs.remove(at: j)
                if j < out[i].scores.count { out[i].scores.remove(at: j) }
                place[ref] = nil
            }
            if let t = out.firstIndex(where: { Set($0.members) == Set(members) && $0.withOthers == key.withOthers }) {
                out[t].refs.append(ref)
                out[t].scores.append(score)
                place[ref] = t
            } else {
                out.append(Bucket(members: members, refs: [ref], scores: [score], withOthers: key.withOthers))
                place[ref] = out.count - 1
            }
            kept += 1
        }
        out.removeAll { $0.refs.isEmpty }
        return Outcome(buckets: out, promoted: promoted, kept: kept, skipped: skipped)
    }

    /// 改名(批213):锁定里带着 `old` 的照片,名字换成 `new`(合影「程弟 × X」→「程家 × X」);别的不动。
    /// 只返回换过的那些照片的新锁定;`old` / `new` 为空或相同 → 空。不改名字的话,下一轮归组旧名字没有簇顶着,
    /// 按锁定又立出一个旧名字的组(批207 的机制反过来咬改名一口)
    static func renamed(locks: [String: Key], from old: String, to new: String) -> [String: Key] {
        guard !old.isEmpty, !new.isEmpty, old != new else { return [:] }
        var out: [String: Key] = [:]
        for (ref, key) in locks.sorted(by: { $0.key < $1.key }) where key.names.contains(old) {
            var names = key.names
            names.remove(old)
            names.insert(new)
            out[ref] = Key(names: names, withOthers: key.withOthers)
        }
        return out
    }
}
