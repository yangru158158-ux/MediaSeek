import Foundation

// 批202:认定后锁定(PeopleLocking)的断言——Windows 本机 swiftc 可跑。
// 用户 2026-12-01:「认定完除非用户改名或者排除才能修改,否则这个归组内容不能变,模型只能往里加内容,不能重新生成,
// 重新归组也不能变,也只能把新相片加到目前组里」「其他人起名了,就按程玉婷×新名字创建新组啊」。
// 数字与编号取自他的日志(2026-12-01 12:53~13:35):程玉婷 1178 张、程玉婷 × 杨如 297 张、刚出生的球球 27 → 31 张。

@main
enum PeopleLockingTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    static func main() {
        let nameOf: [Int: String] = [0: "程玉婷", 1: "杨如", 8: "刚出生的球球"]
        let a = PeopleLocking.Key(names: ["刚出生的球球"], withOthers: false)
        let aOthers = PeopleLocking.Key(names: ["刚出生的球球"], withOthers: true)
        let ab = PeopleLocking.Key(names: ["程玉婷", "杨如"], withOthers: false)

        // ---- 存库用的串能还原 ----
        expect(PeopleLocking.Key(joined: a.joined, withOthers: false) == a
               && PeopleLocking.Key(joined: ab.joined, withOthers: false) == ab
               && PeopleLocking.Key(joined: "", withOthers: false) == nil,
               "锁定键:名字集合 + 是否与其他人 编码后能还原;没有名字的不算")

        // ---- ① 模型把锁定的照片挪去了别的组 → 放回锁定的组 ----
        let moved = PeopleLocking.apply(
            locks: ["P1": a],
            to: [.init(members: [0], refs: ["P1", "X1"], scores: [0.9, 0.8], withOthers: false),      // 模型把 P1 放进了程玉婷
                 .init(members: [8], refs: ["P2"], scores: [0.7], withOthers: false)],
            nameOf: nameOf, routed: ["P1": .init(named: [0], withOthers: false)])
        expect(moved.kept == 1 && moved.promoted.isEmpty && moved.skipped == 0
               && moved.buckets.first { $0.members == [8] }?.refs == ["P2", "P1"]
               && moved.buckets.first { $0.members == [0] }?.refs == ["X1"],
               "锁定:模型把刚出生的球球的照片挪进程玉婷 → 放回刚出生的球球(模型只能往里加,不能改已认定的)")

        // ---- ② 锁定的「与其他人」:其他人在这一轮有了名字 → 跟模型进「A × B」,锁定改成新的 ----
        let promoted = PeopleLocking.apply(
            locks: ["P3": aOthers],
            to: [.init(members: [0, 8], refs: ["P3", "Q1"], scores: [0.9, 0.9], withOthers: false),
                 .init(members: [8], refs: ["P2"], scores: [0.7], withOthers: true)],
            nameOf: nameOf, routed: ["P3": .init(named: [0, 8], withOthers: false)])
        expect(promoted.kept == 0 && promoted.promoted["P3"] == PeopleLocking.Key(names: ["程玉婷", "刚出生的球球"], withOthers: false)
               && promoted.buckets.first { $0.members == [0, 8] }?.refs == ["P3", "Q1"],
               "例外:锁定在「刚出生的球球 与其他人」,这一轮程玉婷有名字了、模型认出两人 → 留在「程玉婷 × 刚出生的球球」,锁定改成新的")

        // ---- ③ 锁定是单人照,模型这回说「与其他人」→ 不动 ----
        let still = PeopleLocking.apply(
            locks: ["P4": a],
            to: [.init(members: [8], refs: ["P4", "P2"], scores: [0.9, 0.7], withOthers: true)],
            nameOf: nameOf, routed: ["P4": .init(named: [8], withOthers: true)])
        expect(still.kept == 1 && still.promoted.isEmpty
               && still.buckets.first { $0.members == [8] && !$0.withOthers }?.refs == ["P4"]
               && still.buckets.first { $0.members == [8] && $0.withOthers }?.refs == ["P2"],
               "锁定是单人照:模型这回多了张认不出的脸 → 仍在单人组(「与其他人」那组只留模型自己的照片);组不存在就建")

        // ---- ④ 模型认出的人物不是锁定人物的超集 → 不算例外 ----
        let other = PeopleLocking.apply(
            locks: ["P5": aOthers],
            to: [.init(members: [0, 1], refs: ["P5"], scores: [0.9], withOthers: false)],
            nameOf: nameOf, routed: ["P5": .init(named: [0, 1], withOthers: false)])
        expect(other.kept == 1 && other.promoted.isEmpty
               && other.buckets.first { $0.members == [8] && $0.withOthers }?.refs == ["P5"]
               && !other.buckets.contains { $0.members == [0, 1] },
               "模型把照片认成「程玉婷 × 杨如」、里面没有刚出生的球球 → 还是按锁定放回「刚出生的球球 与其他人」;空组去掉")

        // ---- ④b 批207:锁是单人照,模型这回说它是「A × B」(多认出一个人)→ 不动,不跟着进合影
        let soloStays = PeopleLocking.apply(
            locks: ["P11": a],
            to: [.init(members: [0, 8], refs: ["P11"], scores: [0.9], withOthers: false)],
            nameOf: nameOf, routed: ["P11": .init(named: [0, 8], withOthers: false)])
        expect(soloStays.kept == 1 && soloStays.promoted.isEmpty
               && soloStays.buckets.first { $0.members == [8] }?.refs == ["P11"]
               && !soloStays.buckets.contains { $0.members == [0, 8] },
               "批207:单人照的锁定不因模型多认出一个人而变(只有锁在「与其他人」的才有例外);腾空的合影组去掉")

        // ---- ⑤ 名字对不上任何簇 → 锁定管不了,照片留在模型放的组 ----
        let gone = PeopleLocking.apply(
            locks: ["P6": PeopleLocking.Key(names: ["汉堡"], withOthers: false)],
            to: [.init(members: [8], refs: ["P6"], scores: [0.9], withOthers: false)],
            nameOf: nameOf, routed: ["P6": .init(named: [8], withOthers: false)])
        expect(gone.skipped == 1 && gone.kept == 0 && gone.buckets.first?.refs == ["P6"],
               "锁定里的人物这一轮没有簇 → 这条锁定管不了,照片留在模型放的组")
        let half = PeopleLocking.apply(
            locks: ["P7": ab],
            to: [.init(members: [0], refs: ["P7"], scores: [0.9], withOthers: false)],
            nameOf: [0: "程玉婷"], routed: ["P7": .init(named: [0], withOthers: false)])
        expect(half.skipped == 1 && half.kept == 0, "合影锁定里有一个人没有簇 → 整条管不了(不能悄悄降成单人组)")

        // ---- ⑥ 这一轮模型没处理到这张照片(库里没它的脸)→ 也放进锁定的组 ----
        let noFace = PeopleLocking.apply(
            locks: ["P8": ab],
            to: [.init(members: [8], refs: ["P2"], scores: [0.7], withOthers: false)],
            nameOf: nameOf, routed: [:])
        expect(noFace.kept == 1 && noFace.buckets.first { Set($0.members) == [0, 1] }?.refs == ["P8"], "模型没处理到的锁定照片:放进锁定的组,组不存在就建")

        // ---- ⑦ 没锁定的照片一张不动 ----
        let untouched = PeopleLocking.apply(
            locks: [:],
            to: [.init(members: [8], refs: ["P2", "NEW"], scores: [0.7, 0.6], withOthers: false)],
            nameOf: nameOf, routed: [:])
        expect(untouched.kept == 0 && untouched.buckets.count == 1 && untouched.buckets[0].refs == ["P2", "NEW"],
               "没有锁定:模型放的新照片原样不动(只能往里加)")

        // ---- ⑧ 两张照片锁在同一个组、模型把它们拆散了 → 都放回去,顺序按照片编号 ----
        let two = PeopleLocking.apply(
            locks: ["P9": a, "P10": a],
            to: [.init(members: [0], refs: ["P10"], scores: [0.9], withOthers: false),
                 .init(members: [1], refs: ["P9"], scores: [0.9], withOthers: false)],
            nameOf: nameOf, routed: [:])
        expect(two.kept == 2 && two.buckets.first { $0.members == [8] }?.refs == ["P10", "P9"]
               && two.buckets.allSatisfy { !$0.refs.isEmpty },
               "两张锁在同一组、被模型分到不同的人 → 都放回「刚出生的球球」;腾空的组去掉")

        // ---- ⑨ 改名(批213):锁定里带着旧名字的照片换成新名字 ----
        // 用户 2026-12-02 10:34:「我就选程家,结果还是给我搞成程弟」——给人物改名时锁定表里的旧名字不换,
        // 下一轮归组旧名字没有簇顶着,按锁定又立出一个旧名字的组
        let cd = PeopleLocking.Key(names: ["程弟"], withOthers: false)
        let renamed = PeopleLocking.renamed(
            locks: ["P1": ab, "P2": a, "P3": PeopleLocking.Key(names: ["程弟", "杨如"], withOthers: false),
                    "P4": PeopleLocking.Key(names: ["程弟"], withOthers: true), "P5": cd],
            from: "程弟", to: "程家")
        expect(renamed.count == 3
               && renamed["P3"] == PeopleLocking.Key(names: ["程家", "杨如"], withOthers: false)
               && renamed["P4"] == PeopleLocking.Key(names: ["程家"], withOthers: true)
               && renamed["P5"] == PeopleLocking.Key(names: ["程家"], withOthers: false),
               "改名:锁在「程弟 × 杨如」→「程家 × 杨如」、「程弟 与其他人」→「程家 与其他人」、「程弟」→「程家」;不带旧名字的不在结果里")
        expect(PeopleLocking.renamed(locks: ["P1": ab], from: "程玉婷", to: "程玉婷").isEmpty
               && PeopleLocking.renamed(locks: ["P1": ab], from: "", to: "程家").isEmpty
               && PeopleLocking.renamed(locks: ["P1": a], from: "程弟", to: "程家").isEmpty,
               "改名:新旧一样 / 旧名字为空 / 锁定里没有旧名字 → 什么都不动")

        if failed.isEmpty {
            print("PASS: 认定后锁定 \(passed) 项断言全部通过(编码 / 放回原组 / 其他人有了名字 / 单人照不动 / 不是超集 / 单人照不进合影 / 名字没簇 / 没处理到 / 没锁定不动 / 两张同组 / 改名)")
        } else {
            print("FAIL: 认定后锁定 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
