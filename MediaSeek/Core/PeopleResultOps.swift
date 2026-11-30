import Foundation

/// 对「当前归组结果」的即时编辑(批187;只依赖 Foundation,本机与 CI 直接跑断言)。
/// 用户 2026-11-30:「未命名#7 移除 5 张相片,还是失败」「第二次移除,又一次重新归组,自动的,我没有点」——
/// 以前「移出」只是把照片记进排除表,然后自动重新归组;排除数一变,合影补认的缓存就作废,要重跑几分钟,
/// 跑完之前照片还在组里,看起来像失败。现在直接在当前结果上改、立即存快照,重新聚类留到下一次手动归组。
/// 给两组起同一个名字的合并同理。
enum PeopleResultOps {

    struct Group: Equatable {
        var members: [Int]
        var refs: [String]
        var scores: [Float]
        var withOthers: Bool
    }

    /// 从所有组里去掉这些照片:一张不剩的组整组去掉,其余组保持原顺序,分数与照片一一对应
    static func removingRefs(_ refs: Set<String>, from groups: [Group]) -> [Group] {
        guard !refs.isEmpty else { return groups }
        var out: [Group] = []
        for g in groups {
            var keptRefs: [String] = []
            var keptScores: [Float] = []
            for (i, r) in g.refs.enumerated() where !refs.contains(r) {
                keptRefs.append(r)
                if i < g.scores.count { keptScores.append(g.scores[i]) }
            }
            if keptRefs.isEmpty { continue }
            out.append(Group(members: g.members, refs: keptRefs, scores: keptScores, withOthers: g.withOthers))
        }
        return out
    }

    /// 组的归类键:成员集合 + 是否「与其他人」——「A」与「A 与其他人」是两组,不能并;
    /// 成员为空的两组(「不确定人物」与「未命名人物的合影」)也靠它区分
    private struct Key: Hashable {
        var members: [Int]
        var bucket: Int
    }

    /// 把簇 `from` 并进簇 `into`(用户给两组起了同一个名字):所有组里的成员号替换;
    /// 成员与「与其他人」标记都变得相同的组合并成一组(照片与分数拼接);照旧按照片数降序、打平保持原顺序
    static func mergingCluster(_ from: Int, into target: Int, groups: [Group]) -> [Group] {
        guard from != target else { return groups }
        var merged: [Key: Group] = [:]
        var order: [Key] = []
        for g in groups {
            let members = Array(Set(g.members.map { $0 == from ? target : $0 })).sorted()
            let key = Key(members: members, bucket: g.withOthers ? 1 : 0)
            if order.contains(key) {
                merged[key]!.refs += g.refs
                merged[key]!.scores += g.scores
                merged[key]!.withOthers = merged[key]!.withOthers || g.withOthers
            } else {
                order.append(key)
                merged[key] = Group(members: members, refs: g.refs, scores: g.scores, withOthers: g.withOthers)
            }
        }
        return order.enumerated()
            .map { (index: $0.offset, group: merged[$0.element]!) }
            .sorted { a, b in
                a.group.refs.count != b.group.refs.count ? a.group.refs.count > b.group.refs.count : a.index < b.index
            }
            .map(\.group)
    }
}
