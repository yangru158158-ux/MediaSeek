import Foundation

// 批187:对「当前归组结果」的即时编辑(PeopleResultOps)的断言——Windows 本机 swiftc 可跑。
// 用户 2026-11-30:「未命名#7 移除 5 张相片,还是失败」「第二次移除,又一次重新归组,自动的,我没有点」。
// 以前移出只是记进排除表再自动重新归组(要跑几分钟),跑完之前照片还在组里;现在直接在结果上改。
// 数字取 3 (46) 的页面:0 = 程玉婷、1 = 杨如、8 / 26 = 用户起同一个名字的两组、27 = 未命名的同伴。

@main
enum PeopleResultOpsTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    private static func group(_ members: [Int], _ refs: [String], others: Bool = false) -> PeopleResultOps.Group {
        .init(members: members, refs: refs, scores: refs.enumerated().map { Float(100 - $0.offset) }, withOthers: others)
    }

    static func main() {
        let page: [PeopleResultOps.Group] = [
            group([0], ["p1", "p2", "p3", "x1"]),                 // 程玉婷(含一张要移出的 x1)
            group([0, 1], ["q1", "q2", "x2", "x3"]),               // 程玉婷 × 杨如(含两张要移出的)
            group([27], ["n1", "n2", "n3", "n4", "n5"]),           // 未命名#27(5 张全要移出)
            group([27], ["n6", "n7"], others: true),               // 未命名#27 与其他人
            group([], ["u1"]),                                     // 不确定人物
        ]

        // ---- 移出照片 ----
        let removed = PeopleResultOps.removingRefs(["x1", "x2", "x3", "n1", "n2", "n3", "n4", "n5"], from: page)
        expect(removed.count == 4, "移出:未命名#27 那 5 张全移出后整组去掉,其余 4 组保留(实际 \(removed.count) 组)")
        expect(removed[0] == group([0], ["p1", "p2", "p3"]), "移出:程玉婷组少 1 张,分数与照片仍一一对应(100 / 99 / 98)")
        expect(removed[1] == group([0, 1], ["q1", "q2"]), "移出:合影组少 2 张")
        expect(removed[2] == group([27], ["n6", "n7"], others: true) && removed[3] == group([], ["u1"]),
               "移出:「与 具他人」与「不确定人物」原样保留,顺序不变")
        expect(PeopleResultOps.removingRefs([], from: page) == page, "移出:没有照片要移出时原样返回")
        expect(PeopleResultOps.removingRefs(["zzz"], from: page) == page, "移出:不在任何组里的照片,原样返回")
        let shortScores = PeopleResultOps.removingRefs(["b"], from: [.init(members: [3], refs: ["a", "b"], scores: [0.9], withOthers: false)])
        expect(shortScores == [.init(members: [3], refs: ["a"], scores: [0.9], withOthers: false)], "移出:分数比照片少时不越界")

        // ---- 两组起同一个名字 → 合并 ----
        let before: [PeopleResultOps.Group] = [
            group([0], ["p1", "p2", "p3", "p4", "p5", "p6"]),      // 程玉婷 6 张
            group([8], ["b1", "b2", "b3"]),                        // 刚出生的球球 3 张
            group([26], ["c1", "c2", "c3", "c4"]),                 // 另一组 4 张(用户也起「刚出生的球球」)
            group([8, 26], ["d1", "d2"]),                          // 两组的合影
            group([26], ["c5"], others: true),                     // 另一组 与其他人
            group([8], ["b4"], others: true),                      // 刚出生的球球 与其他人
            group([0, 1], ["q1", "q2", "q3", "q4", "q5", "q6", "q7"]), // 程玉婷 × 杨如 7 张
            group([], ["u1", "u2"]),                               // 不确定人物
        ]
        let merged = PeopleResultOps.mergingCluster(26, into: 8, groups: before)
        expect(merged.count == 5, "合并:两组各自的单人组并成一组、两张「与其他人」并成一组,合影组并进单人组(实际 \(merged.count) 组)")
        expect(merged[0].members == [8] && merged[1].members == [0, 1] && merged[1].refs.count == 7 && merged[2].members == [0],
               "合并:并起来的那组 9 张排第一,其后是程玉婷 × 杨如(7)、程玉婷(6)")
        let baby = merged.first { $0.members == [8] && !$0.withOthers }
        expect(baby?.refs == ["b1", "b2", "b3", "c1", "c2", "c3", "c4", "d1", "d2"] && baby?.scores.count == 9,
               "合并:8 的 3 张 + 26 的 4 张 + 两组合影 2 张 = 9 张,分数跟着拼接")
        let babyOthers = merged.first { $0.members == [8] && $0.withOthers }
        expect(babyOthers?.refs == ["c5", "b4"], "合并:两张「与其他人」并成一组,照片拼接")
        expect(!merged.contains { $0.members.contains(26) }, "合并:26 这个簇号不再出现在任何组里")
        expect(merged.last?.members == [] && merged.last?.refs == ["u1", "u2"], "合并:「不确定人物」不受影响")

        // 「A」与「A 与其他人」不会被并到一起
        let samePerson: [PeopleResultOps.Group] = [group([7], ["a1"]), group([7], ["a2"], others: true)]
        expect(PeopleResultOps.mergingCluster(99, into: 98, groups: samePerson) == samePerson, "合并:无关的簇号 → 原样返回(单人组与「与其他人」仍是两组)")
        expect(PeopleResultOps.mergingCluster(8, into: 8, groups: before) == before, "合并:from 与 into 相同 → 原样返回")

        // 成员为空的两组(不确定人物 / 未命名人物的合影)互不混淆——照旧按照片数排,但仍是两组
        let buckets: [PeopleResultOps.Group] = [group([], ["u1"]), group([], ["t1", "t2"], others: true)]
        let afterMerge = PeopleResultOps.mergingCluster(26, into: 8, groups: buckets)
        expect(afterMerge.count == 2 && afterMerge[0] == group([], ["t1", "t2"], others: true) && afterMerge[1] == group([], ["u1"]),
               "合并:「不确定人物」与「未命名人物的合影」不会被并成一组(2 张的排前面)")

        // 打平时保持原顺序
        let ties: [PeopleResultOps.Group] = [group([1], ["a", "b"]), group([2], ["c", "d"]), group([3], ["e"])]
        let mergedTies = PeopleResultOps.mergingCluster(9, into: 10, groups: ties)
        expect(mergedTies.map(\.members) == [[1], [2], [3]], "合并:照片数打平的组保持原顺序")

        if failed.isEmpty {
            print("PASS: 归组结果即时编辑 \(passed) 项断言全部通过(移出照片 / 整组去掉 / 分数对齐 / 两组同名合并 / 与其他人分开 / 空成员两组区分 / 打平顺序)")
        } else {
            print("FAIL: 归组结果即时编辑 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
