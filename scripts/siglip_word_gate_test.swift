import Foundation

// 批172:「精确∩语义」形态里 SigLIP 词的卡线(SiglipWordGate)的确定性断言——Windows 本机 swiftc 可跑。
// 数字全是 TestFlight 3 (31) 取证版装机日志里的真实值 + 用户的裁决(2026-11-29):
//   「测试三问第一前 20 肯定是没有问题都是我的证件,后面很多是本人,没有证件,第二鱼与花一起的相片该是零张,
//    第三…人与火车最明显得错误就是排最前面的两张,没有什么价值的结果,可以修的掉吗?」

@main
enum SiglipWordGateTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    static func main() {
        // 1. 词的分档与线:全库 z ≥ 2.9 的命中数 ≥ 10 = 认得清 → 2.0;否则 → 1.0
        expect(SiglipWordGate.isHard(trustedCount: 66) && SiglipWordGate.isHard(trustedCount: 38)
               && SiglipWordGate.isHard(trustedCount: 10) && !SiglipWordGate.isHard(trustedCount: 9)
               && !SiglipWordGate.isHard(trustedCount: 0),
               "认得清的分档:身份证 66 / 鱼 38 / 恰好 10 是;9 / 0 不是")
        expect(SiglipWordGate.line(trustedCount: 66) == 2.0 && SiglipWordGate.line(trustedCount: 38) == 2.0
               && SiglipWordGate.line(trustedCount: 0) == 1.0 && SiglipWordGate.line(trustedCount: 9) == 1.0,
               "线:认得清 2.0,说不清 1.0")
        expect(SiglipWordGate.passes(z: 2.0, trustedCount: 66) && !SiglipWordGate.passes(z: 1.99, trustedCount: 66)
               && SiglipWordGate.passes(z: 1.0, trustedCount: 0) && !SiglipWordGate.passes(z: 0.99, trustedCount: 0),
               "等于线算过;差一点不过")

        // 2. 身份证 杨如:取证版记的前 40 张(按显示顺序)的「身份证」z 值;用户裁决 = 前 20 张全对
        let idCardZ: [Float] = [2.4, 2.7, 2.7, 2.4, 2.6, 3.8, 3.8, 3.0, 3.9, 3.6,
                                4.0, 2.2, 3.9, 2.8, 4.0, 2.7, 2.7, 2.6, 2.2, 2.5,
                                3.1, 3.1, 4.1, 2.9, 3.4, 4.2, 4.1, 3.1, 3.4, 3.2,
                                3.3, 2.9, 3.2, 4.1, 3.6, 1.4, 1.5, 0.6, 3.3, 1.4]
        expect(idCardZ.prefix(20).allSatisfy { SiglipWordGate.passes(z: $0, trustedCount: 66) },
               "身份证 杨如:用户说全对的前 20 张一张不丢")
        let idKept = idCardZ.filter { SiglipWordGate.passes(z: $0, trustedCount: 66) }.count
        expect(idKept == 36, "前 40 张里过线 36 张(#36 / #37 / #38 / #40 四张 z 1.4~1.5 / 0.6 去掉;实际 \(idKept))")
        expect(!SiglipWordGate.passes(z: 1.5, trustedCount: 66) && SiglipWordGate.passes(z: 2.2, trustedCount: 66),
               "对的最低 2.2 留、错的最高 1.5 去(全池口径 165 → 38 由装机日志核对)")

        // 3. 鱼 花:28 张的「鱼」z 值全在 1 以下;正确答案 0
        let fishZ: [Float] = [0.8, 0.6, -0.3, 0.0, 0.4, 0.2, 0.2, 0.8, -0.6, 0.2,
                               0.1, 0.6, 0.1, 0.1, 0.1, -0.2, 0.3, 0.2, -0.1, 0.1,
                               -0.3, 0.1, -0.0, -0.1, -0.1, -0.1, -0.2, 0.3]
        expect(fishZ.filter { SiglipWordGate.passes(z: $0, trustedCount: 38) }.isEmpty,
               "鱼 花:28 张一张都不过(正确答案 0)")
        // 全库真鱼照的 z(批152 校准表):水族馆 3.47、鱼缸 3.27、鱼菜 2.34——都在线上
        expect(SiglipWordGate.passes(z: 3.47, trustedCount: 38) && SiglipWordGate.passes(z: 3.27, trustedCount: 38)
               && SiglipWordGate.passes(z: 2.34, trustedCount: 38),
               "真鱼照(z 2.3~3.5)过线")

        // 4. 人 火车:28 张的「人」z 值(按显示顺序);排最前的两张(#1 证件截图、#3 证件打印页)都是 0.9
        let personZ: [Float] = [0.9, 2.2, 0.9, 1.7, 1.7, 1.4, 0.5, 1.3, 1.5, 1.2,
                                0.8, 1.3, 1.4, 1.4, 1.7, 1.5, 0.2, 1.4, 1.1, 0.6,
                                1.3, 0.2, 1.5, 0.2, 1.4, 0.4, 1.3, 0.1]
        expect(!SiglipWordGate.passes(z: personZ[0], trustedCount: 0)
               && !SiglipWordGate.passes(z: personZ[2], trustedCount: 0),
               "人 火车:排最前的两张(#1 App 截图、#3 证件打印页,z 0.9)去掉")
        let personKeptIdx = personZ.indices.filter { SiglipWordGate.passes(z: personZ[$0], trustedCount: 0) }
        expect(personKeptIdx.count == 18 && personKeptIdx.first == 1 && personKeptIdx.count > 1 && personKeptIdx[1] == 3,
               "人 火车:28 → 18;过线后最前面是原来的 #2(车厢人群)和 #4(实际 \(personKeptIdx.count) 张)")
        let personCut = Set(personZ.indices).subtracting(personKeptIdx)
        expect(personCut == [0, 2, 6, 10, 16, 19, 21, 23, 25, 27],
               "去掉的 10 张 = 证件截图 / 打印页 / App 截图 / 空座椅 / 夜空铁轨站台外景那 10 张")

        // 5. 桥 江:全库 z ≥ 2.9 为 0 → 说不清 → 1.0 线;牌坊那张 z 2.0 分不开(已知取舍)
        expect(SiglipWordGate.line(trustedCount: 0) == 1.0 && SiglipWordGate.passes(z: 2.0, trustedCount: 0)
               && !SiglipWordGate.passes(z: 0.8, trustedCount: 0),
               "桥 江:App 结果页截图(z 0.8)去掉;牌坊(z 2.0)留下——它在这套量上和真桥分不开")

        if failed.isEmpty {
            print("PASS: SigLIP 词卡线 \(passed) 项断言全部通过(分档 / 两条线 / 身份证 杨如 前 20 张不丢 / 鱼 花 归零 / 人 火车 前两张去掉 / 桥 江)")
        } else {
            print("FAIL: SigLIP 词卡线 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
