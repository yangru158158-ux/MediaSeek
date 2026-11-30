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
}
