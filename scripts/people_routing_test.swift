import Foundation

// 批186:照片进哪个组(PeopleRouting.decide)的断言——Windows 本机 swiftc 可跑。
// 用户 2026-11-30「你的代码可以更严密一点吗」:这段判断原来写在视图里,本机编不了、只能靠读;
// 现在抽成纯函数,每种情形都有断言。数字取 3 (46) 取证:0 = 程玉婷、1 = 杨如(有名字),
// 27 / 28 / 7 = 未命名的同伴簇。

@main
enum PeopleRoutingTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    static func main() {
        let persons: Set<Int> = [0, 1, 2, 7, 27, 28]
        let named: Set<Int> = [0, 1, 2]

        // ① 有名字的人物在场
        let solo = PeopleRouting.decide(stored: [0], recovered: nil, reason: nil, unexplained: 0, persons: persons, named: named)
        expect(solo == .init(key: [0], bucket: .combo, withUnnamed: false), "只有程玉婷一张脸:进「程玉婷」")
        let pair = PeopleRouting.decide(stored: [0, 1], recovered: nil, reason: nil, unexplained: 0, persons: persons, named: named)
        expect(pair == .init(key: [0, 1], bucket: .combo, withUnnamed: false), "程玉婷 + 杨如:进「程玉婷 × 杨如」")
        let withUnnamed = PeopleRouting.decide(stored: [0, 27], recovered: nil, reason: nil, unexplained: 0, persons: persons, named: named)
        expect(withUnnamed == .init(key: [0], bucket: .others, withUnnamed: true), "程玉婷 + 没名字的同伴:进「程玉婷 与其他人」,没名字的不进组名")
        let withStranger = PeopleRouting.decide(stored: [0], recovered: nil, reason: nil, unexplained: 1, persons: persons, named: named)
        expect(withStranger == .init(key: [0], bucket: .others, withUnnamed: false), "程玉婷 + 认不出的同行脸:进「程玉婷 与其他人」")
        let recoveredNamed = PeopleRouting.decide(stored: [0], recovered: [1], reason: 1, unexplained: 0, persons: persons, named: named)
        expect(recoveredNamed == .init(key: [0, 1], bucket: .combo, withUnnamed: false), "现场补认出杨如:进「程玉婷 × 杨如」")
        let recoveredUnnamed = PeopleRouting.decide(stored: [0], recovered: [27], reason: 1, unexplained: 0, persons: persons, named: named)
        expect(recoveredUnnamed == .init(key: [0], bucket: .others, withUnnamed: true), "现场补认出的是没名字的人:进「程玉婷 与其他人」")
        let pureStrip = PeopleRouting.decide(stored: [0, 27], recovered: [1], reason: 4, unexplained: 0, persons: persons, named: named)
        expect(pureStrip == .init(key: [1], bucket: .combo, withUnnamed: false), "纯单人确认(reason=4):只按现场认出的主角路由,库存的脸不认")
        let pureStripEmpty = PeopleRouting.decide(stored: [0, 27], recovered: [], reason: 4, unexplained: 0, persons: persons, named: named)
        expect(pureStripEmpty == .init(key: [0], bucket: .others, withUnnamed: true), "reason=4 但现场没认出人:退回按库存的脸路由")

        // ② 没有任何够得上人物的脸
        let unknown = PeopleRouting.decide(stored: [99], recovered: nil, reason: nil, unexplained: 0, persons: persons, named: named)
        expect(unknown == .init(key: [], bucket: .unknown, withUnnamed: false), "脸所在的小簇够不上人物:进「不确定人物」")

        // ③ 只有没名字的人物
        let unnamedSolo = PeopleRouting.decide(stored: [27], recovered: nil, reason: nil, unexplained: 0, persons: persons, named: named)
        expect(unnamedSolo == .init(key: [27], bucket: .combo, withUnnamed: false), "只有未命名#27 一张脸:进他自己的组(方便命名)")
        let unnamedSoloOthers = PeopleRouting.decide(stored: [27], recovered: nil, reason: nil, unexplained: 1, persons: persons, named: named)
        expect(unnamedSoloOthers == .init(key: [27], bucket: .others, withUnnamed: false), "未命名#27 + 认不出的脸:进「未命名#27 与其他人」")
        let twoUnnamed = PeopleRouting.decide(stored: [27, 28], recovered: nil, reason: nil, unexplained: 0, persons: persons, named: named)
        expect(twoUnnamed == .init(key: [], bucket: .unnamedTogether, withUnnamed: true), "未命名#27 × 未命名#28:不再两两成组,统一进「未命名人物的合影」")
        let threeUnnamed = PeopleRouting.decide(stored: [7, 27, 28], recovered: nil, reason: nil, unexplained: 0, persons: persons, named: named)
        expect(threeUnnamed.bucket == .unnamedTogether, "三个未命名的:同上")
        let unnamedPlusNamed = PeopleRouting.decide(stored: [27, 28, 0], recovered: nil, reason: nil, unexplained: 0, persons: persons, named: named)
        expect(unnamedPlusNamed == .init(key: [0], bucket: .others, withUnnamed: true), "两个未命名 + 程玉婷:程玉婷在场就进「程玉婷 与其他人」,不算未命名合影")
        let unnamedRecovered = PeopleRouting.decide(stored: [27], recovered: [28], reason: 1, unexplained: 0, persons: persons, named: named)
        expect(unnamedRecovered.bucket == .unnamedTogether, "库存一个未命名 + 现场补认另一个未命名:进「未命名人物的合影」")

        // ---- 批195:亲手指定的名字优先于人脸识别(用户:「刚才那个就是程玉婷×杨如合影,手动命名它,你该把它放到正确组里去」) ----
        let manualSolo = PeopleRouting.byManualTags(key: [0], unexplained: 0)
        expect(manualSolo == .init(key: [0], bucket: .combo, withUnnamed: false), "亲手打了一个名字:进他的组(不看人脸认出了谁)")
        let manualSoloOthers = PeopleRouting.byManualTags(key: [0], unexplained: 1)
        expect(manualSoloOthers == .init(key: [0], bucket: .combo, withUnnamed: false), "亲手打了一个名字 + 认不出的同行脸:仍进他的组(批199:用户说了是谁就是谁,不拆「与其他人」)")
        let manualPair = PeopleRouting.byManualTags(key: [0, 1], unexplained: 0)
        expect(manualPair == .init(key: [0, 1], bucket: .combo, withUnnamed: false), "亲手打了「程玉婷×杨如」:进「程玉婷 × 杨如」")
        let manualPairOthers = PeopleRouting.byManualTags(key: [2, 0], unexplained: 2)
        expect(manualPairOthers == .init(key: [0, 2], bucket: .combo, withUnnamed: false), "合影名 + 还有认不出的脸:仍进合影组(用户说了算)")
        expect(PeopleRouting.byManualTags(key: [], unexplained: 0).bucket == .unknown, "没有亲手打的名单(不该走到这里):按「不确定人物」")

        if failed.isEmpty {
            print("PASS: 照片路由 \(passed) 项断言全部通过(有名字在场 / 与其他人 / 补认 / 纯单人确认 / 不确定人物 / 未命名单独 / 未命名合影 / 亲手指定的名字优先)")
        } else {
            print("FAIL: 照片路由 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
