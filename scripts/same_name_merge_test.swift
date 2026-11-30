import Foundation

// 批184:同名并组逐脸核验的断言(DuplicateScanner.verifiedSameNameMerge)。
// 用户 2026-11-30 在程玉婷的组里找到一张诊所网页截图(5 个医生的脸都算成她):「你确定没有改变想法,就做」。
// 数字取 3 (44) 取证里的真实量级:她簇里的成员对平均脸 ≥0.41,混进来的 51 张别人的脸 0.01~0.30。
// CI(macOS)用真 Accelerate;Windows 本机用 scripts\win_stubs 里的桩(逐元素循环实现点积)。
// 向量都在单位圆上(二维):代表簇两头的脸对称放在 ±5°,质心正好落在 0°,期望值可以手算。

@main
enum SameNameMergeTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    /// 单位圆上 angle 度处的向量
    private static func at(_ deg: Double) -> [Float] {
        let r = deg * Double.pi / 180
        return [Float(cos(r)), Float(sin(r))]
    }
    private static func cosDeg(_ deg: Double) -> Float { Float(cos(deg * Double.pi / 180)) }
    private static func flat(_ vs: [[Float]]) -> [Float] { vs.flatMap { $0 } }

    static func main() {
        let dim = 2
        // 0,1 = 代表簇(本人);2~6 = 碎片 A:诊所网页截图上的 5 个医生(彼此像、对本人 -0.17 ~ 0.17);
        // 7,8 = 碎片 B:本人的真碎片(25° / 30°);9,10 = 碎片 C:一张像(65.5° → 0.41)一张不像(130°);
        // 11,12 = 线上 / 线下(0.41 / 0.39);13,14 = 碎片 D:本人的另一个真碎片(-28° / -22°)
        let vectors: [[Float]] = [at(5), at(-5), at(80), at(88), at(92), at(100), at(95),
                                  at(25), at(30), at(65.5), at(130), at(acos(0.41) * 180 / Double.pi),
                                  at(acos(0.39) * 180 / Double.pi), at(-28), at(-22)]
        let data = flat(vectors)
        func member(_ i: Int, score: Float = 1) -> (index: Int, score: Float) { (i, score) }
        let rep = [member(0), member(1)]
        let clinic = [member(2), member(3), member(4), member(5), member(6)]
        let trueFragment = [member(7, score: 0.99), member(8, score: 0.98)]
        let mixed = [member(9), member(10)]
        let boundary = [member(11), member(12)]
        let trueFragment2 = [member(13), member(14)]
        func indices(_ g: [(index: Int, score: Float)]) -> Set<Int> { Set(g.map(\.index)) }
        func score(_ g: [(index: Int, score: Float)], of i: Int) -> Float { g.first { $0.index == i }?.score ?? -9 }
        func reportIs(_ r: [(frag: Int, rep: Int, moved: Int, stayed: Int)], _ frag: Int, _ rep: Int, _ moved: Int, _ stayed: Int) -> Bool {
            r.count == 1 && r[0].frag == frag && r[0].rep == rep && r[0].moved == moved && r[0].stayed == stayed
        }

        // 1. plan 为空:原样返回,什么都不动
        let none = DuplicateScanner.verifiedSameNameMerge([rep, clinic], plan: [:], flat: data, dim: dim, verifyFloor: 0.40)
        expect(none.merged.count == 2 && indices(none.merged[0]) == [0, 1] && indices(none.merged[1]) == [2, 3, 4, 5, 6] && none.report.isEmpty,
               "plan 为空时原样返回")

        // 2. 用户那张截图:碎片 A 从标签推出来与本人同名,5 张脸没有一张像本人 → 一张都不并,整簇留在原处
        let clinicCase = DuplicateScanner.verifiedSameNameMerge([rep, clinic], plan: [1: 0], flat: data, dim: dim, verifyFloor: 0.40)
        expect(clinicCase.merged.count == 2 && indices(clinicCase.merged[0]) == [0, 1], "诊所截图:代表簇一张不多")
        expect(indices(clinicCase.merged[1]) == [2, 3, 4, 5, 6] && clinicCase.merged[1].count == 5, "诊所截图:5 张脸留在自己的簇里(≥2 张才成簇)")
        expect(clinicCase.report.count == 1 && clinicCase.report[0].frag == 1 && clinicCase.report[0].rep == 0
               && clinicCase.report[0].moved == 0 && clinicCase.report[0].stayed == 5, "诊所截图:报告 并入 0 / 留下 5")

        // 3. 本人的真碎片:全部并入,分数按代表簇平均脸重算(不是碎片自己的旧分数)
        let trueCase = DuplicateScanner.verifiedSameNameMerge([rep, trueFragment], plan: [1: 0], flat: data, dim: dim, verifyFloor: 0.40)
        expect(trueCase.merged.count == 1 && indices(trueCase.merged[0]) == [0, 1, 7, 8], "真碎片:全部并入代表簇,没有剩余簇")
        expect(abs(score(trueCase.merged[0], of: 7) - cosDeg(25)) < 1e-4 && abs(score(trueCase.merged[0], of: 8) - cosDeg(30)) < 1e-4,
               "真碎片:并入后的分数 = 对代表簇平均脸的相似度(25° → 0.906,30° → 0.866)")
        expect(score(trueCase.merged[0], of: 0) == 1 && score(trueCase.merged[0], of: 1) == 1, "真碎片:代表簇原有成员的分数不动")
        expect(reportIs(trueCase.report, 1, 0, 2, 0), "真碎片:报告 并入 2 / 留下 0")

        // 4. 一张像一张不像:像的并入,不像的那张不足 2 张成不了簇 → 回落单(不在任何簇里)
        let mixedCase = DuplicateScanner.verifiedSameNameMerge([rep, mixed], plan: [1: 0], flat: data, dim: dim, verifyFloor: 0.40)
        expect(mixedCase.merged.count == 1 && indices(mixedCase.merged[0]) == [0, 1, 9], "一半像:只并入像的那张,不像的回落单")
        expect(reportIs(mixedCase.report, 1, 0, 1, 1), "一半像:报告 并入 1 / 留下 1(留下但不足 2 张)")

        // 5. 质心取并组前的代表簇:先并入 B 之后质心本会偏向 +27°,再验 D 时仍按 0° 的质心算
        let orderCase = DuplicateScanner.verifiedSameNameMerge([rep, trueFragment, trueFragment2], plan: [1: 0, 2: 0], flat: data, dim: dim, verifyFloor: 0.40)
        expect(orderCase.merged.count == 1 && indices(orderCase.merged[0]) == [0, 1, 7, 8, 13, 14], "两个真碎片:都并进去")
        expect(abs(score(orderCase.merged[0], of: 13) - cosDeg(28)) < 1e-4 && abs(score(orderCase.merged[0], of: 14) - cosDeg(22)) < 1e-4,
               "两个真碎片:第二个碎片按并组前的质心核验(-28° → 0.883,若按并入 B 之后的质心会变成 0.97)")
        expect(orderCase.report.map(\.frag) == [1, 2], "报告按碎片簇号升序")

        // 6. 核验线是「≥」:0.41 过、0.39 不过
        let lineCase = DuplicateScanner.verifiedSameNameMerge([rep, boundary], plan: [1: 0], flat: data, dim: dim, verifyFloor: 0.40)
        expect(lineCase.merged.count == 1 && indices(lineCase.merged[0]) == [0, 1, 11], "线上:0.41 并入,0.39 不并")

        // 7. 不在 plan 里的簇原样、按原顺序排在前面;留下的碎片簇接在后面
        let untouched = DuplicateScanner.verifiedSameNameMerge([clinic, rep, trueFragment], plan: [2: 1], flat: data, dim: dim, verifyFloor: 0.40)
        expect(untouched.merged.count == 2 && indices(untouched.merged[0]) == [2, 3, 4, 5, 6] && indices(untouched.merged[1]) == [0, 1, 7, 8],
               "没参与的簇原样、顺序不变,碎片并进它的代表簇")
        let kept = DuplicateScanner.verifiedSameNameMerge([rep, clinic, trueFragment], plan: [1: 0, 2: 0], flat: data, dim: dim, verifyFloor: 0.40)
        expect(kept.merged.count == 2 && indices(kept.merged[0]) == [0, 1, 7, 8] && indices(kept.merged[1]) == [2, 3, 4, 5, 6],
               "留下的碎片簇接在合并结果后面")

        // 8. 批186:用户给几个组起了同一个名字 = 它们是同一个人 → wholesale 里的碎片整个并入,不看像不像
        let whole = DuplicateScanner.verifiedSameNameMerge([rep, clinic], plan: [1: 0], flat: data, dim: dim, verifyFloor: 0.40, wholesale: [1])
        expect(whole.merged.count == 1 && indices(whole.merged[0]) == [0, 1, 2, 3, 4, 5, 6], "整簇合并:5 张不像的脸也全部并入,没有剩余簇")
        expect(reportIs(whole.report, 1, 0, 5, 0), "整簇合并:报告 并入 5 / 留下 0")
        let halfAndWhole = DuplicateScanner.verifiedSameNameMerge([rep, clinic, trueFragment], plan: [1: 0, 2: 0], flat: data, dim: dim, verifyFloor: 0.40, wholesale: [2])
        expect(halfAndWhole.merged.count == 2 && indices(halfAndWhole.merged[0]) == [0, 1, 7, 8] && indices(halfAndWhole.merged[1]) == [2, 3, 4, 5, 6],
               "同一个代表簇:在 wholesale 里的碎片整簇并,不在的仍逐脸核验(诊所截图留在原簇)")
        let halfWhole = DuplicateScanner.verifiedSameNameMerge([rep, mixed], plan: [1: 0], flat: data, dim: dim, verifyFloor: 0.40, wholesale: [1])
        expect(halfWhole.merged.count == 1 && indices(halfWhole.merged[0]) == [0, 1, 9, 10], "整簇合并:不像的那张(130°)也并进来,不回落单")
        expect(abs(score(whole.merged[0], of: 2) - cosDeg(80)) < 1e-4, "整簇合并:分数仍按代表簇平均脸重算(80° → 0.17)")

        if failed.isEmpty {
            print("PASS: 同名并组 \(passed) 项断言全部通过(诊所截图一张不并 / 真碎片全并且分数重算 / 一半像 / 质心取并组前 / 线上 0.41 / 顺序 / 用户同名整簇合并)")
        } else {
            print("FAIL: 同名并组逐脸核验 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
