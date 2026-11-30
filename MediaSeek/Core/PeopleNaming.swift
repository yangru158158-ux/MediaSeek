import Foundation

/// 人物组起名的收尾规则(批184;只依赖 Foundation,本机与 CI 都能直接跑断言)。
/// 起名本身(`PeopleView.deriveNames`:该人照片里 ≥3 票且过半的标签众数)与
/// 「哪些簇算同名」(`FaceRecoveryPolicy.sameNameMergePlan`)都在别处。
enum PeopleNaming {

    /// 同一个名字只留给照片最多的那个簇,其余同名簇不显示名字(回「未命名」)。
    ///
    /// 同名并组改成逐脸核验之后(`DuplicateScanner.verifiedSameNameMerge`),不像代表簇的
    /// 碎片会留在自己的簇里——而它的照片带着同一个名字的标签(多半是归组后自动补的),
    /// 不去重的话界面上又是「程玉婷」两组(第二十二批要解决的现象)。3 (44) 取证:程玉婷簇里
    /// 51 张别人的脸(含一张 5 个医生的诊所网页截图)就是这样一代代并进来的。
    ///
    /// - Parameters:
    ///   - names: 簇号 → 推出来的名字
    ///   - photoCounts: 簇号 → 该簇的照片数(归组完成与快照水化两条路径都取 nameScope 的张数,
    ///     保证同一份数据两处得到同一个结果)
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

    // MARK: - 锚:用户亲自给哪个组命了名(批185)

    /// UserDefaults 里的键:名字 → 记锚时该组的照片样本
    static let anchorsKey = "peopleNameAnchors"
    /// 锚里最多留多少张照片(按 ref 排序后等距抽,确定;不随组的增大而无限变大)
    static let anchorSample = 60

    /// 用户 2026-11-30:「原来汉堡组可能都是与人合影的」「以前这几张我就随便命名汉堡」——
    /// 他给合影打上「汉堡」,照片里存下来的脸却是旁边那个人的,下一轮那个人的簇就从照片上
    /// 继承了「汉堡」;按张数裁决(8 张 > 7 张)把名字搬到了错的组,真·汉堡变成「未命名」。
    /// 改法:起名时记下「这个名字当时是哪一组」(该组的照片样本 = 锚),之后同名的几个簇里
    /// 与锚重合最多的才是主人;用户把对的组重新命名一次就能纠正。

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

    /// 从 UserDefaults 读锚;没有 / 坏了都当没有
    static func loadAnchors(_ defaults: UserDefaults = .standard) -> [String: [String]] {
        decodeAnchors(defaults.data(forKey: anchorsKey))
    }

    /// 锚的编解码单独拿出来,断言不用碰 UserDefaults
    static func encodeAnchors(_ anchors: [String: [String]]) -> Data? {
        try? JSONEncoder().encode(anchors)
    }

    static func decodeAnchors(_ data: Data?) -> [String: [String]] {
        guard let data, let out = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return out
    }

    static func recordAnchor(name: String, refs: [String], defaults: UserDefaults = .standard) {
        guard !name.isEmpty else { return }
        var anchors = loadAnchors(defaults)
        anchors[name] = sampleAnchor(refs)
        if let data = encodeAnchors(anchors) {
            defaults.set(data, forKey: anchorsKey)
        }
    }

    static func removeAnchor(name: String, defaults: UserDefaults = .standard) {
        var anchors = loadAnchors(defaults)
        guard anchors.removeValue(forKey: name) != nil else { return }
        if let data = encodeAnchors(anchors) {
            defaults.set(data, forKey: anchorsKey)
        }
    }

    static func clearAnchors(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: anchorsKey)
    }

    /// 簇的照片集里有多少张在锚里
    static func anchorOverlap(photoSet: Set<String>, anchor: [String]) -> Int {
        anchor.filter { photoSet.contains($0) }.count
    }

    /// 同名裁决:有锚的名字归「与锚重合最多、且盖住锚一半以上」的簇(并列留簇号小的);
    /// 没有锚、或锚对不上的名字,退回「照片多的留着」(`keepLargestClaimOnly`)。
    /// 只有一个簇认领的名字原样保留。
    ///
    /// - Parameters:
    ///   - names: 簇号 → 推出来的名字(≥3 票且过半)
    ///   - photoSets: 簇号 → 该簇的照片集(两条路径都取 nameScope)
    ///   - anchors: 名字 → 照片样本(`loadAnchors`)
    /// - Returns: kept = 最终的名字;dropped = 被去掉名字的簇;anchored = 靠锚定下主人的名字
    static func resolveOwners(names: [Int: String], photoSets: [Int: Set<String>], anchors: [String: [String]])
        -> (kept: [Int: String], dropped: [(cluster: Int, name: String)], anchored: [String]) {
        var byName: [String: [Int]] = [:]
        for (ci, n) in names where !n.isEmpty { byName[n, default: []].append(ci) }
        var kept: [Int: String] = [:]
        var dropped: [(cluster: Int, name: String)] = []
        var anchored: [String] = []
        for (n, claimants) in byName.sorted(by: { $0.key < $1.key }) {
            if claimants.count == 1 {
                kept[claimants[0]] = n
                continue
            }
            var owner: Int?
            if let anchor = anchors[n], !anchor.isEmpty {
                var best: (cluster: Int, overlap: Int)?
                for c in claimants {
                    let o = anchorOverlap(photoSet: photoSets[c] ?? [], anchor: anchor)
                    if best == nil || o > best!.overlap || (o == best!.overlap && c < best!.cluster) {
                        best = (c, o)
                    }
                }
                if let best, best.overlap * 2 >= anchor.count {
                    owner = best.cluster
                    anchored.append(n)
                }
            }
            if let owner {
                kept[owner] = n
                dropped += claimants.filter { $0 != owner }.map { ($0, n) }
            } else {
                let counts = Dictionary(uniqueKeysWithValues: claimants.map { ($0, photoSets[$0]?.count ?? 0) })
                let fallback = keepLargestClaimOnly(
                    names: Dictionary(uniqueKeysWithValues: claimants.map { ($0, n) }), photoCounts: counts)
                for (ci, nm) in fallback.kept { kept[ci] = nm }
                dropped += fallback.dropped
            }
        }
        return (kept, dropped.sorted { $0.cluster < $1.cluster }, anchored.sorted())
    }
}
