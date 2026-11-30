import Foundation

// 批184:人物起名收尾规则(PeopleNaming.keepLargestClaimOnly)的断言——Windows 本机 swiftc 可跑。
// 用户 2026-11-30 在程玉婷的组里找到一张诊所网页截图;同名并组改成逐脸核验后,不像的碎片留在自己的簇里,
// 而它的照片带着同一个名字的标签(归组后自动补的)——不去重界面上又是「程玉婷」两组。
// 数字取 3 (44) 取证:程玉婷簇 1654 张照片,混进来的 51 张别人的脸分布在 28 张照片上。

@main
enum PeopleNamingTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    static func main() {
        // 1. 两个簇推出来同一个名字:照片多的留着,照片少的改回未命名
        let two = PeopleNaming.keepLargestClaimOnly(names: [0: "程玉婷", 7: "程玉婷"], photoCounts: [0: 1654, 7: 28])
        expect(two.kept == [0: "程玉婷"], "同名:1654 张的簇保留「程玉婷」")
        expect(two.dropped.count == 1 && two.dropped[0].cluster == 7 && two.dropped[0].name == "程玉婷", "同名:28 张的簇改回未命名")

        // 2. 名字各不相同:一个都不动
        let distinct = PeopleNaming.keepLargestClaimOnly(names: [0: "程玉婷", 1: "杨如", 2: "青青"], photoCounts: [0: 1654, 1: 490, 2: 189])
        expect(distinct.kept == [0: "程玉婷", 1: "杨如", 2: "青青"] && distinct.dropped.isEmpty, "名字各不相同:全部保留")

        // 3. 照片数打平:簇号小的留着(确定,两条路径一致)
        let tie = PeopleNaming.keepLargestClaimOnly(names: [3: "甲", 1: "甲"], photoCounts: [3: 20, 1: 20])
        expect(tie.kept == [1: "甲"] && tie.dropped.count == 1 && tie.dropped[0].cluster == 3, "打平:簇号小的保留")

        // 4. 三个簇同名:最大的留着,其余两个都去掉,按簇号升序
        let three = PeopleNaming.keepLargestClaimOnly(names: [5: "乙", 2: "乙", 9: "乙"], photoCounts: [5: 12, 2: 40, 9: 3])
        expect(three.kept == [2: "乙"], "三个同名:40 张的保留")
        expect(three.dropped.map(\.cluster) == [5, 9] && three.dropped.allSatisfy { $0.name == "乙" }, "三个同名:其余两个按簇号升序去掉")

        // 5. 没给照片数的簇按 0 张算
        let missing = PeopleNaming.keepLargestClaimOnly(names: [0: "丙", 4: "丙"], photoCounts: [0: 5])
        expect(missing.kept == [0: "丙"] && missing.dropped.map(\.cluster) == [4], "缺照片数:按 0 张算,输给有数的")

        // 6. 空名字不算认领:既不保留也不算「被去掉」(不会给 diag 报一条空名字)
        let blanks = PeopleNaming.keepLargestClaimOnly(names: [0: "", 1: "", 2: "丁"], photoCounts: [0: 9, 1: 9, 2: 4])
        expect(blanks.kept == [2: "丁"] && blanks.dropped.isEmpty, "空名字:忽略")

        // 7. 空输入
        let empty = PeopleNaming.keepLargestClaimOnly(names: [:], photoCounts: [:])
        expect(empty.kept.isEmpty && empty.dropped.isEmpty, "空输入:空输出")

        // 8. 归组完成与快照水化两条路径:同一份数据,字典里的顺序不同,结果相同
        let a = PeopleNaming.keepLargestClaimOnly(names: [0: "程玉婷", 7: "程玉婷", 1: "杨如"], photoCounts: [7: 28, 1: 490, 0: 1654])
        let b = PeopleNaming.keepLargestClaimOnly(names: [7: "程玉婷", 1: "杨如", 0: "程玉婷"], photoCounts: [0: 1654, 7: 28, 1: 490])
        expect(a.kept == b.kept && a.dropped.map(\.cluster) == b.dropped.map(\.cluster), "两条路径:与字典顺序无关")

        if failed.isEmpty {
            print("PASS: 人物起名收尾 \(passed) 项断言全部通过(同名只留最大组 / 各不相同不动 / 打平留小号 / 三个同名 / 缺数按 0 / 空名字 / 与顺序无关)")
        } else {
            print("FAIL: 人物起名收尾 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
