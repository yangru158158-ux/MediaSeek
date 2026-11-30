import Foundation

// 批188:增量归组(PeopleIncremental)的断言——Windows 本机 swiftc 可跑。
// 用户 2026-11-30:「到底这步做好了没?为什么又说下次,要你设计马上生效,马上做到增量扫描,做完增量再退出」。
// 数字取自取证:程玉婷 1640 张、刚出生的球球 13 / 15 张、未命名#7 22 张(移出 5 张)、抢名字的 8 张那组。

@main
enum PeopleIncrementalTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    private static func photos(_ prefix: String, _ n: Int) -> Set<String> {
        Set((1...n).map { "\(prefix)\($0)" })
    }

    static func main() {
        let wife = photos("p", 1640), babyA = photos("a", 13), babyB = photos("b", 15), seven = photos("n", 22)
        let wifePlus8 = wife.union(photos("y", 8))

        // ---- 第一次运行:没有上一轮 → 什么都对不上,全部重算 ----
        let first = PeopleIncremental.plan(old: [:], new: [0: wife])
        expect(first == PeopleIncremental.Plan(idMap: [:], stable: []), "第一次运行:没有映射、没有稳定的簇")
        let firstSplit = PeopleIncremental.reusable(cached: ["x1": [0]], storedOf: ["x1": [0]], plan: first)
        expect(firstSplit.reuse.isEmpty && firstSplit.recompute == ["x1"], "第一次运行:缓存全部重算")

        // ---- 什么都没变:簇号一一对应、全部稳定、全部复用 ----
        let same = PeopleIncremental.plan(old: [0: wife, 8: babyA], new: [0: wife, 8: babyA])
        expect(same == PeopleIncremental.Plan(idMap: [0: 0, 8: 8], stable: [0, 8]), "没变:映射到自身、都稳定")
        let sameSplit = PeopleIncremental.reusable(cached: ["x1": [0, 8], "x2": []], storedOf: ["x1": [0], "x2": [8]], plan: same)
        expect(sameSplit.reuse == ["x1": [0, 8], "x2": []] && sameSplit.recompute.isEmpty, "没变:缓存全部复用")

        // ---- 给两组起同一个名字(13 + 15)→ 并成一个大簇:不稳定,这两组的照片重算,别人的照旧复用 ----
        let merged = PeopleIncremental.plan(old: [0: wife, 8: babyA, 26: babyB],
                                            new: [0: wife, 30: babyA.union(babyB)])
        expect(merged.idMap[8] == 30 && merged.idMap[26] == 30 && merged.idMap[0] == 0, "合并:两个旧簇号都映射到并起来的簇")
        expect(merged.stable == [0], "合并:并起来的簇不稳定(与旧簇的重合只有一半),程玉婷稳定")
        let mergedSplit = PeopleIncremental.reusable(
            cached: ["wife1": [0], "baby1": [8], "baby2": [26], "combo": [0, 26]],
            storedOf: ["wife1": [0], "baby1": [30], "baby2": [30], "combo": [0, 30]], plan: merged)
        expect(mergedSplit.reuse == ["wife1": [0]], "合并:只碰程玉婷的照片复用")
        expect(mergedSplit.recompute == ["baby1", "baby2", "combo"], "合并:碰到并起来的簇的照片都重算(含同时有程玉婷的合影)")

        // ---- 程玉婷 + 8 张那组:质心几乎不动,算稳定 → 程玉婷的 1640 张不全量重算 ----
        let wifeMerged = PeopleIncremental.plan(old: [0: wife, 29: photos("y", 8)], new: [0: wifePlus8])
        expect(wifeMerged.stable == [0] && wifeMerged.idMap[29] == 0, "并进大簇:重合 ≥ 95% 两侧都满足 → 稳定")
        let wifeSplit = PeopleIncremental.reusable(
            cached: ["wife1": [0], "y1": [29], "c1": [0, 29]], storedOf: ["wife1": [0], "y1": [0], "c1": [0]], plan: wifeMerged)
        expect(wifeSplit.reuse == ["wife1": [0], "y1": [0], "c1": [0]] && wifeSplit.recompute.isEmpty,
               "并进大簇:全部复用,认出的簇号换算成 0")

        // ---- 移出 5 张:小簇(22 → 17)不稳定,它的照片重算;大簇(1640 → 1635)稳定,照旧复用 ----
        let afterRemove = PeopleIncremental.plan(old: [0: wife, 7: seven], new: [0: wife.subtracting(photos("p", 5)), 7: seven.subtracting(photos("n", 5))])
        expect(afterRemove.stable == [0] && afterRemove.idMap[7] == 7, "移出:大簇稳定,22 张的簇掉了 5 张 → 不稳定")
        let removeSplit = PeopleIncremental.reusable(
            cached: ["wife1": [0], "n1": [7], "n2": [], "n3": [0, 7]],
            storedOf: ["wife1": [0], "n1": [7], "n2": [7], "n3": [7]], plan: afterRemove)
        expect(removeSplit.reuse == ["wife1": [0]] && removeSplit.recompute == ["n1", "n2", "n3"],
               "移出:只重算那个小簇的照片(库存脸在里面的、上次认出的,哪怕认出结果是空)")

        // ---- 簇号整体挪位(前面多了一个新簇):按重合对上号,照旧复用 ----
        let shifted = PeopleIncremental.plan(old: [3: photos("q", 50)], new: [2: photos("z", 3), 7: photos("q", 50)])
        expect(shifted.idMap[3] == 7 && shifted.stable == [7], "挪位:旧 3 → 新 7,新 2 是全新的簇(不稳定)")
        let shiftedSplit = PeopleIncremental.reusable(cached: ["q1": [3]], storedOf: ["q1": [7]], plan: shifted)
        expect(shiftedSplit.reuse == ["q1": [7]] && shiftedSplit.recompute.isEmpty, "挪位:复用时簇号换成新的")

        // ---- 被拆成两半:两半都不稳定;旧簇号映射到大的那半 ----
        let big = photos("o", 20)
        let split = PeopleIncremental.plan(old: [5: big], new: [5: photos("o", 12), 6: Set((13...20).map { "o\($0)" })])
        expect(split.idMap[5] == 5 && split.stable.isEmpty, "拆分:两半都不稳定")
        let splitSplit = PeopleIncremental.reusable(cached: ["o1": [5], "o13": [5]], storedOf: ["o1": [5], "o13": [6]], plan: split)
        expect(splitSplit.reuse.isEmpty && splitSplit.recompute == ["o1", "o13"], "拆分:相关照片全部重算")

        // ---- 旧簇号对不上(那个簇没了)→ 重算 ----
        let gone = PeopleIncremental.plan(old: [0: wife], new: [0: wife])
        let goneSplit = PeopleIncremental.reusable(cached: ["x1": [99], "x2": [0, 99]], storedOf: ["x1": [], "x2": [0]], plan: gone)
        expect(goneSplit.reuse.isEmpty && goneSplit.recompute == ["x1", "x2"], "旧簇号对不上:重算")

        // ---- 返回的重算列表有序(日志好读) ----
        let ordered = PeopleIncremental.reusable(cached: ["z": [99], "a": [99]], storedOf: [:], plan: gone)
        expect(ordered.recompute == ["a", "z"], "重算列表按照片排序")

        // ---- 批193:旧快照还能不能用(算法与模型相同就行,脸数据 / 排除数变了由增量归组刷新) ----
        expect(PeopleIncremental.sameAlgorithm(snapshotVer: "a26-m123", saltModel: "a26-m123"), "旧快照:版本串就是算法 + 模型 → 能用")
        expect(PeopleIncremental.sameAlgorithm(snapshotVer: "a26-m123-f2894.77-b16.9", saltModel: "a26-m123"), "旧快照:脸数据 / 排除数变了 → 还能用")
        expect(!PeopleIncremental.sameAlgorithm(snapshotVer: "a25-m123-f2894.77-b16.9", saltModel: "a26-m123"), "旧快照:算法盐换了 → 不能用")
        expect(!PeopleIncremental.sameAlgorithm(snapshotVer: "a26-m1234-f2894.77", saltModel: "a26-m123"), "旧快照:模型大小只差一个字符也不算(a26-m123 不是 a26-m1234 的前缀段)")
        expect(!PeopleIncremental.sameAlgorithm(snapshotVer: nil, saltModel: "a26-m123")
               && !PeopleIncremental.sameAlgorithm(snapshotVer: "a26-m123", saltModel: ""), "旧快照:没有快照 / 没给算法串 → 不能用")

        // ---- 批194:打开面板时要不要自动归组(用户 3 (55):「你的 55 版没有重新跑」——54 上已并过、数据没变,旧条件都不成立) ----
        expect(PeopleIncremental.refreshOnOpen(stale: false, legacySnapshot: false, unmerged: 0) == false,
               "自动归组:新快照、数据没变、没有同名没并到的 → 不跑(每次打开都跑就成了 187 那种「又自动跑了」)")
        expect(PeopleIncremental.refreshOnOpen(stale: false, legacySnapshot: true, unmerged: 0),
               "自动归组:旧快照(没有编号)→ 跑(升级后第一次全量,别落到用户第一次移出 / 命名的时候)")
        expect(PeopleIncremental.refreshOnOpen(stale: true, legacySnapshot: false, unmerged: 0), "自动归组:快照过期 → 跑")
        expect(PeopleIncremental.refreshOnOpen(stale: false, legacySnapshot: false, unmerged: 2), "自动归组:还有同名没并到的簇 → 跑")
        expect(PeopleIncremental.refreshOnOpen(stale: true, legacySnapshot: true, unmerged: 1), "自动归组:几个条件同时成立 → 跑")

        if failed.isEmpty {
            print("PASS: 增量归组 \(passed) 项断言全部通过(第一次运行 / 没变全复用 / 两组同名合并 / 并进大簇 / 移出照片 / 簇号挪位 / 拆分 / 对不上 / 排序 / 旧快照能不能用 / 打开面板要不要自动归组)")
        } else {
            print("FAIL: 增量归组 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
