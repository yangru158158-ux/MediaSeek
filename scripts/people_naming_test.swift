import Foundation

// 批184/185:人物起名收尾规则(PeopleNaming)的断言——Windows 本机 swiftc 可跑。
// 批184:同名只留照片最多的一组(用户 2026-11-30 在程玉婷的组里找到一张诊所网页截图;同名并组改成逐脸核验后,
//   不像的碎片留在自己的簇,照片上却带着同一个名字的标签)。
// 批185:名字归用户亲自命名的那一组(用户:「原来汉堡组可能都是与人合影的」「以前这几张我就随便命名汉堡」——
//   合影里存下来的脸是旁边那个人的,名字跟着照片走到了那个人脸上;按张数裁决 8 > 7 把名字搬到了错的组)。
// 数字取 3 (44)/3 (45) 取证:程玉婷簇 1640 张照片;真·汉堡 7 张照片、抢了名字的那组 8 张。

@main
enum PeopleNamingTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    static func main() {
        // ---- 批184:没有锚时的兜底规则 ----
        let two = PeopleNaming.keepLargestClaimOnly(names: [0: "程玉婷", 7: "程玉婷"], photoCounts: [0: 1640, 7: 28])
        expect(two.kept == [0: "程玉婷"], "同名:1640 张的簇保留「程玉婷」")
        expect(two.dropped.count == 1 && two.dropped[0].cluster == 7 && two.dropped[0].name == "程玉婷", "同名:28 张的簇改回未命名")

        let distinct = PeopleNaming.keepLargestClaimOnly(names: [0: "程玉婷", 1: "杨如", 2: "青青"], photoCounts: [0: 1640, 1: 490, 2: 189])
        expect(distinct.kept == [0: "程玉婷", 1: "杨如", 2: "青青"] && distinct.dropped.isEmpty, "名字各不相同:全部保留")

        let tie = PeopleNaming.keepLargestClaimOnly(names: [3: "甲", 1: "甲"], photoCounts: [3: 20, 1: 20])
        expect(tie.kept == [1: "甲"] && tie.dropped.count == 1 && tie.dropped[0].cluster == 3, "打平:簇号小的保留")

        let three = PeopleNaming.keepLargestClaimOnly(names: [5: "乙", 2: "乙", 9: "乙"], photoCounts: [5: 12, 2: 40, 9: 3])
        expect(three.kept == [2: "乙"], "三个同名:40 张的保留")
        expect(three.dropped.map(\.cluster) == [5, 9] && three.dropped.allSatisfy { $0.name == "乙" }, "三个同名:其余两个按簇号升序去掉")

        let missing = PeopleNaming.keepLargestClaimOnly(names: [0: "丙", 4: "丙"], photoCounts: [0: 5])
        expect(missing.kept == [0: "丙"] && missing.dropped.map(\.cluster) == [4], "缺照片数:按 0 张算,输给有数的")

        let blanks = PeopleNaming.keepLargestClaimOnly(names: [0: "", 1: "", 2: "丁"], photoCounts: [0: 9, 1: 9, 2: 4])
        expect(blanks.kept == [2: "丁"] && blanks.dropped.isEmpty, "空名字:忽略")

        let empty = PeopleNaming.keepLargestClaimOnly(names: [:], photoCounts: [:])
        expect(empty.kept.isEmpty && empty.dropped.isEmpty, "空输入:空输出")

        // ---- 批185:锚 ----
        // 记锚的样本:去重排序;不超过 60 张原样返回,超过就等距抽 60 张(首尾都留),每次一样
        let small = PeopleNaming.sampleAnchor(["B", "A", "B"])
        expect(small == ["A", "B"], "样本:去重并排序")
        let big = (0..<1000).map { String(format: "L%04d", $0) }
        let sampled = PeopleNaming.sampleAnchor(big.reversed())
        expect(sampled.count == PeopleNaming.anchorSample && sampled.first == "L0000" && sampled.last == "L0999" && sampled == sampled.sorted(),
               "样本:1000 张抽 \(PeopleNaming.anchorSample) 张,首尾都留、有序")
        expect(sampled == PeopleNaming.sampleAnchor(big), "样本:与传入顺序无关,每次一样")

        // 锚的编解码往返;空 / 坏数据当没有
        let roundTrip = PeopleNaming.decodeAnchors(PeopleNaming.encodeAnchors(["汉堡": ["a", "b"], "程玉婷": ["c"]]))
        expect(roundTrip == ["汉堡": ["a", "b"], "程玉婷": ["c"]], "锚:编码再解码原样回来")
        expect(PeopleNaming.decodeAnchors(nil).isEmpty && PeopleNaming.decodeAnchors(Data([0xFF, 0x00, 0x7B])).isEmpty, "锚:空数据 / 坏数据都当没有")

        expect(PeopleNaming.anchorOverlap(photoSet: ["a", "b", "c"], anchor: ["b", "c", "d", "e"]) == 2, "重合数:数的是锚里落在簇照片集里的张数")

        // 汉堡:真·汉堡 13(7 张)与抢名字的 14(8 张)都认领「汉堡」;用户亲自命名过 13 → 13 是主人
        let real = (1...7).map { "X\($0)" }
        let other = (1...8).map { "Y\($0)" }
        let anchored = PeopleNaming.resolveOwners(names: [13: "汉堡", 14: "汉堡"],
                                                  photoSets: [13: Set(real), 14: Set(other)],
                                                  anchors: ["汉堡": real])
        expect(anchored.kept == [13: "汉堡"], "汉堡:有锚 → 归用户命名的 7 张那组(尽管另一组 8 张更多)")
        expect(anchored.dropped.count == 1 && anchored.dropped[0].cluster == 14 && anchored.anchored == ["汉堡"], "汉堡:8 张那组改回未命名,并记下是靠锚定的")

        // 没有锚:退回照片多的(3 (45) 上实际发生的)
        let noAnchor = PeopleNaming.resolveOwners(names: [13: "汉堡", 14: "汉堡"],
                                                  photoSets: [13: Set(real), 14: Set(other)], anchors: [:])
        expect(noAnchor.kept == [14: "汉堡"] && noAnchor.dropped.map(\.cluster) == [13] && noAnchor.anchored.isEmpty,
               "汉堡:没有锚 → 照片多的 8 张那组留着")

        // 锚对不上(与哪个簇都不重合):也退回照片多的
        let stale = PeopleNaming.resolveOwners(names: [13: "汉堡", 14: "汉堡"],
                                               photoSets: [13: Set(real), 14: Set(other)],
                                               anchors: ["汉堡": ["Z1", "Z2", "Z3", "Z4"]])
        expect(stale.kept == [14: "汉堡"] && stale.anchored.isEmpty, "汉堡:锚对不上 → 退回照片多的")

        // 锚只要盖住一半就算:锚 4 张、簇里有两张 → 是主人
        let half = PeopleNaming.resolveOwners(names: [1: "甲", 2: "甲"], photoSets: [1: ["a", "b", "x"], 2: ["c", "d", "e", "f"]],
                                              anchors: ["甲": ["a", "b", "c", "d"]])
        expect(half.kept == [1: "甲"], "一半:锚 4 张盖住 2 张即为主人")

        // 锚不足一半:不算,退回照片多的
        let quarter = PeopleNaming.resolveOwners(names: [1: "甲", 2: "甲"], photoSets: [1: ["a", "b", "x"], 2: ["c", "d", "e", "f"]],
                                                 anchors: ["甲": ["a", "Z", "Y", "X"]])
        expect(quarter.kept == [2: "甲"] && quarter.anchored.isEmpty, "不足一半:退回照片多的")

        // 并列时簇号小的当主人
        let tieAnchor = PeopleNaming.resolveOwners(names: [9: "甲", 4: "甲"], photoSets: [9: ["a", "b"], 4: ["a", "b"]],
                                                   anchors: ["甲": ["a", "b", "c", "d", "e", "f"]])
        expect(tieAnchor.kept == [4: "甲"], "并列:簇号小的当主人")

        // 只有一个簇认领的名字原样保留;别的名字的锚不干扰
        let single = PeopleNaming.resolveOwners(names: [0: "程玉婷", 13: "汉堡", 14: "汉堡"],
                                                photoSets: [0: ["p1", "p2", "p3"], 13: Set(real), 14: Set(other)],
                                                anchors: ["程玉婷": ["q1", "q2", "q3"], "汉堡": real])
        expect(single.kept == [0: "程玉婷", 13: "汉堡"], "只有一个认领者的名字原样保留(锚对不上也不动它)")
        expect(single.dropped.map(\.cluster) == [14], "去掉的按簇号升序")

        // 两条路径同一份数据、字典顺序不同,结果相同
        let a = PeopleNaming.resolveOwners(names: [13: "汉堡", 14: "汉堡", 0: "程玉婷"],
                                           photoSets: [14: Set(other), 0: ["p1", "p2", "p3"], 13: Set(real)], anchors: ["汉堡": real])
        let b = PeopleNaming.resolveOwners(names: [14: "汉堡", 0: "程玉婷", 13: "汉堡"],
                                           photoSets: [13: Set(real), 0: ["p1", "p2", "p3"], 14: Set(other)], anchors: ["汉堡": real])
        expect(a.kept == b.kept && a.dropped.map(\.cluster) == b.dropped.map(\.cluster) && a.anchored == b.anchored, "两条路径:与字典顺序无关")

        // 空输入
        let noneIn = PeopleNaming.resolveOwners(names: [:], photoSets: [:], anchors: ["汉堡": real])
        expect(noneIn.kept.isEmpty && noneIn.dropped.isEmpty && noneIn.anchored.isEmpty, "空输入:空输出")

        if failed.isEmpty {
            print("PASS: 人物起名收尾 \(passed) 项断言全部通过(同名只留最大组 / 锚的样本与编解码 / 有锚归用户命名的组 / 没锚或对不上退回照片多的 / 一半 / 并列 / 单个认领 / 与顺序无关)")
        } else {
            print("FAIL: 人物起名收尾 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
