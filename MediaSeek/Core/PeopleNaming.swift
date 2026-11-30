import Foundation

/// 人物组起名的收尾规则(批184~186;只依赖 Foundation,本机与 CI 都能直接跑断言)。
/// 起名本身(`PeopleView.deriveNames`:该人照片里 ≥3 票且过半的标签众数)与
/// 「哪些簇算同名」(`FaceRecoveryPolicy.sameNameMergePlan`)都在别处。
enum PeopleNaming {

    /// 兜底规则(没有任何锚时用):同一个名字只留给照片最多的那个簇,其余同名簇不显示名字(回「未命名」)。
    ///
    /// - Parameters:
    ///   - names: 簇号 → 推出来的名字
    ///   - photoCounts: 簇号 → 该簇的照片数(归组完成与快照水化两条路径都取 nameScope 的张数)
    /// - Returns: kept = 去重后的名字;dropped = 被去掉名字的簇(按簇号升序,给 diag 用)
    static func keepLargestClaimOnly(names: [Int: String], photoCounts: [Int: Int])
        -> (kept: [Int: String], dropped: [(cluster: Int, name: String)]) {
        var best: [String: (cluster: Int, photos: Int)] = [:]
        for (ci, n) in names where !n.isEmpty {
            let count = photoCounts[ci] ?? 0
            if let b = best[n] {
                if count > b.photos || (count == b.photos && ci < b.cluster) {
                    best[n] = (ci, count)
                }
            } else {
                best[n] = (ci, count)
            }
        }
        var kept: [Int: String] = [:]
        var dropped: [(cluster: Int, name: String)] = []
        for (ci, n) in names where !n.isEmpty {
            if best[n]?.cluster == ci { kept[ci] = n } else { dropped.append((ci, n)) }
        }
        return (kept, dropped.sorted { $0.cluster < $1.cluster })
    }

    // MARK: - 锚:用户亲自给哪些组起了这个名字(批185 / 186)

    /// UserDefaults 里的键:名字 → [照片样本](同一个名字可以有多份)
    static let anchorsKey = "peopleNameAnchors"
    /// 每份锚里最多留多少张照片(按 ref 排序后等距抽,确定;不随组的增大而无限变大)
    static let anchorSample = 60
    /// 旧认领者(没有锚)的照片数至少是这个名字里最大主人的多少倍,才保留并合并
    /// (程玉婷主体 1640 张 vs 用户刚命名的小组 8 张;汉堡的 8 张 vs 7 张不满足 → 被换掉)
    static let legacyKeepRatio = 3

    /// 用户 2026-11-30 的用法:给合影打上「汉堡」,照片里存下来的脸却是旁边那个人的;
    /// 又给两个组都起「刚出生的球球」、把 8 张那组改名「程玉婷」——
    /// **给几个组起同一个名字 = 它们是同一个人,应该并到一起**;给 7 张那组命名「汉堡」= 纠正
    /// (8 张那组只是带着旧的「汉堡」标签,不是他命名的)。
    /// 所以:锚每个名字可以有多份,匹配锚的簇(主人)都保留这个名字并整簇合并;
    /// 不匹配锚的同名认领者(自动补的 / 旧标签)只做逐脸核验,核验不过就改回未命名。

    /// 记锚用的照片样本:去重排序后等距抽(首尾都留),同一组每次得到同一份
    static func sampleAnchor(_ refs: [String]) -> [String] {
        let sorted = Array(Set(refs)).sorted()
        guard sorted.count > anchorSample else { return sorted }
        var out: [String] = []
        for i in 0..<anchorSample {
            out.append(sorted[i * (sorted.count - 1) / (anchorSample - 1)])
        }
        return out
    }

    /// 锚的编解码单独拿出来,断言不用碰 UserDefaults。兼容批185 的单份格式([名字: [照片]])
    static func encodeAnchors(_ anchors: [String: [[String]]]) -> Data? {
        try? JSONEncoder().encode(anchors)
    }

    static func decodeAnchors(_ data: Data?) -> [String: [[String]]] {
        guard let data else { return [:] }
        if let many = try? JSONDecoder().decode([String: [[String]]].self, from: data) { return many }
        if let one = try? JSONDecoder().decode([String: [String]].self, from: data) {
            return one.mapValues { [$0] }
        }
        return [:]
    }

    static func loadAnchors(_ defaults: UserDefaults = .standard) -> [String: [[String]]] {
        decodeAnchors(defaults.data(forKey: anchorsKey))
    }

    /// 记一份锚:用户给某组起了 `name`。`refs` 必须是该簇**自己的照片**(nameScope),
    /// 不能用含合影的全量 personRefs——3 (46) 上用后者,重合不到一半,锚没生效
    /// 往锚表里加一份(纯函数,断言直接测):同一组重复命名 → 替换重合的那一份,不越积越多;
    /// 别的组也起这个名字 → 再加一份
    static func upserted(_ anchors: [String: [[String]]], name: String, refs: [String]) -> [String: [[String]]] {
        guard !name.isEmpty, !refs.isEmpty else { return anchors }
        var out = anchors
        let fresh = sampleAnchor(refs)
        var list = out[name] ?? []
        if let i = list.firstIndex(where: { overlap(of: Set(fresh), in: $0) * 2 >= $0.count }) {
            list[i] = fresh
        } else {
            list.append(fresh)
        }
        out[name] = list
        return out
    }

    /// 从锚表里去掉这个名字下**属于这一组**的锚(与该组照片重合的那些;纯函数);别的组的不动
    static func removed(_ anchors: [String: [[String]]], name: String, of refs: [String]) -> [String: [[String]]] {
        guard var list = anchors[name], !list.isEmpty, !refs.isEmpty else { return anchors }
        let mine = Set(sampleAnchor(refs))
        list.removeAll { overlap(of: mine, in: $0) * 2 >= $0.count }
        var out = anchors
        if list.isEmpty { out.removeValue(forKey: name) } else { out[name] = list }
        return out
    }

    static func recordAnchor(name: String, refs: [String], defaults: UserDefaults = .standard) {
        let anchors = upserted(loadAnchors(defaults), name: name, refs: refs)
        if let data = encodeAnchors(anchors) {
            defaults.set(data, forKey: anchorsKey)
        }
    }

    static func removeAnchor(name: String, of refs: [String], defaults: UserDefaults = .standard) {
        let before = loadAnchors(defaults)
        let after = removed(before, name: name, of: refs)
        guard after != before else { return }
        if let data = encodeAnchors(after) {
            defaults.set(data, forKey: anchorsKey)
        }
    }

    static func clearAnchors(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: anchorsKey)
    }

    /// `photoSet` 里有几张在锚 `anchor` 里
    static func overlap(of photoSet: Set<String>, in anchor: [String]) -> Int {
        anchor.filter { photoSet.contains($0) }.count
    }

    /// 簇是不是锚的主人:盖住锚的一半以上
    static func owns(_ photoSet: Set<String>, name: String, anchors: [String: [[String]]]) -> Bool {
        (anchors[name] ?? []).contains { overlap(of: photoSet, in: $0) * 2 >= $0.count }
    }

    struct AnchorNaming {
        /// 最终的名字
        var names: [Int: String]
        /// 按锚认定的(簇,名字),按照簇号升序(票选本来就一致的也在里面)
        var applied: [(cluster: Int, name: String)]
        /// 一个簇同时盖住两个以上名字的锚:不裁决、照票选(名字升序)
        var conflicts: [(cluster: Int, names: [String])]
    }

    /// 用户亲自命名过的簇不看票数(批192;用户 2026-11-30 夜:「命名程玉婷,我搞了 n 次…就没有合并」)。
    /// 票选(`PeopleView.deriveNames`)的口径是「该簇照片里 ≥3 票且过半」,分母是这个簇**全部**照片;
    /// 而命名只给这一组里显示出来的照片打标签——和别的人物合影的照片归在别人的「与其他人」或
    /// 「未命名人物的合影」里,既不在这一组里、也没被打上标签。这种簇票数永远过不了半,名字推不出来,
    /// 锚也就轮不到出场(`resolveNames` 只在已经推出这个名字的簇之间裁决主人):3 (50) 上用户两次给
    /// 「未命名#14」命名「程玉婷」,日志写「两组是同一个人,马上增量归组」,那一轮的同名并组里却没有第 14 簇。
    /// 这里把锚提前:簇盖住某个名字的锚一半以上(与 `owns` 同一定义)、**且簇里至少有一张照片带着这个名字的标签**
    ///(用户命名时一定写过标签)= 用户亲自给这个簇起过这个名字,直接算这个名字的认领者;票选是别的名字时也以锚为准
    ///(照片上的名字标签多半是归组后自动补的,锚 + 标签同时成立才是用户亲手写的)。
    /// 「至少一票」是为了挡住旧锚:给合并后的组改名时,旧标签从所有照片上删掉了,可小组那份旧锚可能删不干净
    ///(`removed` 按 60 个样本比对)——没有标签的旧锚不再作数,免得改名后小组带着旧名字又冒出来。
    /// 一个簇同时盖住两个不同名字的锚(都带标签)时不裁决(照票选),记在 `conflicts` 里给 diag 用。
    static func withAnchoredNames(_ names: [Int: String], photoSets: [Int: Set<String>],
                                  tags: [String: [String]], anchors: [String: [[String]]]) -> AnchorNaming {
        var out = names
        var applied: [(cluster: Int, name: String)] = []
        var conflicts: [(cluster: Int, names: [String])] = []
        for ci in photoSets.keys.sorted() {
            guard let photos = photoSets[ci], !photos.isEmpty else { continue }
            var votes: [String: Int] = [:]
            for r in photos { for t in tags[r] ?? [] { votes[t, default: 0] += 1 } }
            var owned = Set<String>()
            for (name, list) in anchors where !name.isEmpty && !list.isEmpty {
                if (votes[name] ?? 0) >= 1, owns(photos, name: name, anchors: anchors) { owned.insert(name) }
            }
            if owned.count == 1, let n = owned.first {
                out[ci] = n
                applied.append((ci, n))
            } else if owned.count > 1 {
                conflicts.append((ci, owned.sorted()))
            }
        }
        return AnchorNaming(names: out, applied: applied, conflicts: conflicts)
    }

    struct Resolution {
        /// 最终的名字
        var kept: [Int: String]
        /// 被去掉名字的簇(按簇号升序)
        var dropped: [(cluster: Int, name: String)]
        /// 每个名字里要整簇合并的簇(主人,以及保留下来的旧认领者)
        var keepers: [String: Set<Int>]
        /// 每个名字合并时的代表簇(保留者里照片最多的,打平留簇号小的)
        var reps: [String: Int]
        /// 靠锚定下主人(或因此保留旧认领者)的名字
        var anchored: [String]
    }

    /// 同名裁决。
    /// - 没有任何认领者匹配锚:兜底 `keepLargestClaimOnly`(只留照片多的,不整簇合并);
    /// - 有主人:主人们都保留这个名字;照片最多的认领者若不是主人、但照片数 ≥ `legacyKeepRatio` ×
    ///   最大主人(程玉婷主体这种早于锚存在的组),也保留;其余认领者去掉名字。
    /// - 只有一个认领者的名字原样保留(不合并)。
    static func resolveNames(names: [Int: String], photoSets: [Int: Set<String>], anchors: [String: [[String]]])
        -> Resolution {
        var byName: [String: [Int]] = [:]
        for (ci, n) in names where !n.isEmpty { byName[n, default: []].append(ci) }
        var kept: [Int: String] = [:]
        var dropped: [(cluster: Int, name: String)] = []
        var keepers: [String: Set<Int>] = [:]
        var reps: [String: Int] = [:]
        var anchored: [String] = []
        func photos(_ c: Int) -> Int { photoSets[c]?.count ?? 0 }
        // 认领者里照片最多的(打平留簇号小的)
        func largest(_ cs: [Int]) -> Int {
            var best = cs[0]
            for c in cs.dropFirst() where photos(c) > photos(best) || (photos(c) == photos(best) && c < best) {
                best = c
            }
            return best
        }
        for (n, claimants) in byName.sorted(by: { $0.key < $1.key }) {
            if claimants.count == 1 {
                kept[claimants[0]] = n
                continue
            }
            let owners = claimants.filter { owns(photoSets[$0] ?? [], name: n, anchors: anchors) }
            if owners.isEmpty {
                let counts = Dictionary(uniqueKeysWithValues: claimants.map { ($0, photos($0)) })
                let fallback = keepLargestClaimOnly(
                    names: Dictionary(uniqueKeysWithValues: claimants.map { ($0, n) }), photoCounts: counts)
                for (ci, nm) in fallback.kept { kept[ci] = nm }
                dropped += fallback.dropped
                continue
            }
            anchored.append(n)
            var keep = Set(owners)
            let top = largest(claimants)
            if !keep.contains(top), photos(top) >= legacyKeepRatio * (owners.map(photos).max() ?? 0) {
                keep.insert(top)
            }
            for c in keep { kept[c] = n }
            dropped += claimants.filter { !keep.contains($0) }.map { ($0, n) }
            keepers[n] = keep
            reps[n] = largest(Array(keep))
        }
        return Resolution(kept: kept, dropped: dropped.sorted { $0.cluster < $1.cluster },
                          keepers: keepers, reps: reps, anchored: anchored.sorted())
    }
}
