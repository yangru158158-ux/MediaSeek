import Foundation

// 批167:TileGeometry(分块取证用的整数切块)的确定性断言——Windows 本机 swiftc 可跑,
// 只依赖 Foundation(入口与 query_understanding_test.swift 同一种 @main 写法)。
// 不变量:块数固定、恰好铺满(面积和 = 整图、任意两块不重叠)、每块非空、余数并进最后一块、
// 行优先编号、切不出时返回空。断言数口径见末尾 print。

@main
enum TileGeometryTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    private static func area(_ r: TileGeometry.Rect) -> Int { r.w * r.h }

    private static func overlaps(_ a: TileGeometry.Rect, _ b: TileGeometry.Rect) -> Bool {
        a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
    }

    /// 任意尺寸下的整套不变量
    private static func checkTiling(_ w: Int, _ h: Int, rows: Int = 3, cols: Int = 3) -> Bool {
        let tiles = TileGeometry.tiles(width: w, height: h, rows: rows, cols: cols)
        guard tiles.count == rows * cols else { return false }
        var sum = 0
        for t in tiles {
            if t.w <= 0 || t.h <= 0 { return false }
            if t.x < 0 || t.y < 0 || t.x + t.w > w || t.y + t.h > h { return false }
            sum += area(t)
        }
        if sum != w * h { return false }
        for i in 0..<tiles.count {
            for j in (i + 1)..<tiles.count where overlaps(tiles[i], tiles[j]) { return false }
        }
        // 行优先:第 0 块在左上;同一行内 y、h 相同且 x 首尾相接;下一行的起点 y = 上一行底边
        if tiles[0].x != 0 || tiles[0].y != 0 { return false }
        for r in 0..<rows {
            let row = Array(tiles[(r * cols)..<((r + 1) * cols)])
            if Set(row.map { $0.y }).count != 1 || Set(row.map { $0.h }).count != 1 { return false }
            for c in 1..<cols where row[c].x != row[c - 1].x + row[c - 1].w { return false }
            if row[row.count - 1].x + row[row.count - 1].w != w { return false }
        }
        for r in 1..<rows where tiles[r * cols].y != tiles[(r - 1) * cols].y + tiles[(r - 1) * cols].h { return false }
        let last = tiles[tiles.count - 1]
        if last.y + last.h != h { return false }
        return true
    }

    static func main() {
        // 1. 用户相册里的真实尺寸(iPhone 截图 1320×2868):9 块、铺满
        let phone = TileGeometry.tiles(width: 1320, height: 2868)
        expect(phone.count == 9 && checkTiling(1320, 2868), "1320×2868 切 9 块且恰好铺满")
        // 2. 1320 / 3 = 440,2868 / 3 = 956——这个尺寸恰好整除
        expect(phone[0].w == 440 && phone[0].h == 956 && phone[8].w == 440 && phone[8].h == 956,
               "1320×2868 每块 440×956")
        // 3. 除不尽的尺寸:1321×2869 → 列宽 440 440 441,行高 956 956 957
        let odd = TileGeometry.tiles(width: 1321, height: 2869)
        expect(odd.map { $0.w } == [440, 440, 441, 440, 440, 441, 440, 440, 441]
               && odd.map { $0.h } == [956, 956, 956, 956, 956, 956, 957, 957, 957]
               && checkTiling(1321, 2869), "1321×2869 余数并进最后一列 / 行")
        // 4. 行优先编号:第 r 行第 c 列 = r×3+c;起点 = (c×列宽, r×行高)
        expect(odd[4].x == 440 && odd[4].y == 956, "下标 4 = 第 1 行第 1 列,起点 (440, 956)")
        expect(odd[7].x == 440 && odd[7].y == 1912, "下标 7 = 第 2 行第 1 列,起点 (440, 1912)")
        // 5. 横图(2048×1152)
        let landscape = TileGeometry.tiles(width: 2048, height: 1152)
        expect(landscape.count == 9 && landscape[0].w == 682 && landscape[0].h == 384 && checkTiling(2048, 1152),
               "2048×1152 横图:首块 682×384,铺满")
        // 6. 正方形
        expect(checkTiling(1000, 1000)
               && TileGeometry.tiles(width: 1000, height: 1000)[0] == TileGeometry.Rect(x: 0, y: 0, w: 333, h: 333),
               "1000×1000 正方形:首块 333×333,铺满")
        // 7. 最小可切:宽高恰好等于行列数 → 每块 1×1
        let minimal = TileGeometry.tiles(width: 3, height: 3)
        expect(minimal.count == 9 && minimal.allSatisfy { $0.w == 1 && $0.h == 1 } && checkTiling(3, 3),
               "3×3 切成九个 1×1")
        // 8. 切不出:宽或高小于行列数 → 空
        expect(TileGeometry.tiles(width: 2, height: 300).isEmpty && TileGeometry.tiles(width: 300, height: 2).isEmpty,
               "宽 2 或高 2 切不出三列 / 三行,返回空")
        // 9. 2×2 网格(以后要改行列数时不用动几何)
        expect(checkTiling(1320, 2868, rows: 2, cols: 2)
               && TileGeometry.tiles(width: 1320, height: 2868, rows: 2, cols: 2)[3]
                    == TileGeometry.Rect(x: 660, y: 1434, w: 660, h: 1434),
               "2×2 网格:右下块起点 (660, 1434)")
        // 10. 一维分段与二维切块同一条式子
        let spans = TileGeometry.spans(1321, 3)
        let spans3 = TileGeometry.spans(3, 3)
        expect(spans.map { $0.start } == [0, 440, 880] && spans.map { $0.length } == [440, 440, 441]
               && spans.reduce(0) { $0 + $1.length } == 1321
               && TileGeometry.spans(2, 3).isEmpty
               && spans3.map { $0.start } == [0, 1, 2] && spans3.map { $0.length } == [1, 1, 1],
               "spans 与切块同式:1321 → 440 / 440 / 441")
        // 11. 批量穷举:边长 3...400 的全部尺寸 × 3×3,不变量逐一成立(398×398 个尺寸)
        var bad: [(Int, Int)] = []
        for w in 3...400 {
            for h in 3...400 where !checkTiling(w, h) { bad.append((w, h)) }
        }
        expect(bad.isEmpty, "边长 3...400 全部尺寸 × 3×3 穷举铺满(失败:\(bad.prefix(5)))")
        // 12. 大数(取图上限 1536 的两倍)
        expect(checkTiling(3072, 3072) && checkTiling(1536, 3072) && checkTiling(3071, 1535),
               "3072 级别的大图三种形状铺满")
        // 13. 最高块:空块不参与,同分取靠前
        let best = TileGeometry.bestTile([0.11, nil, 0.135, 0.09, 0.135, nil, 0.10, 0.08, 0.12])
        expect(best.index == 2 && best.score == 0.135, "最高块 = 下标 2(同分取靠前),空块不参与")
        // 14. 全空 / 没有块时最高块 = -1
        expect(TileGeometry.bestTile([nil, nil, nil]).index == -1 && TileGeometry.bestTile([]).index == -1,
               "全空 / 没有块时最高块 = -1")
        // 15. 网格文本:行内空格、行间 " / ",空块与越界位置记 "-"
        let grid = TileGeometry.gridText([0.11, nil, 0.135, 0.09, 0.135, nil, 0.10, 0.08],
                                         format: { String(Int(($0 * 1000).rounded())) })
        expect(grid == "110 - 135 / 90 135 - / 100 80 -", "网格文本 3 行,空块与越界位置都是 -(实际:\(grid))")
        // 16. 行列数可变:1×4 一行
        expect(TileGeometry.gridText([1, 2, 3, 4], rows: 1, cols: 4, format: { "\($0)" }) == "1.0 2.0 3.0 4.0",
               "行列数可变:1×4 一行")
        // 17. 网格文本里的空白块记「空」,嵌图失败的块仍是 "-"
        expect(TileGeometry.gridText([0.11, nil, 0.135, 0.09, 0.135, nil, 0.10, 0.08, 0.12],
                                     blank: [false, true, false, false, false, true, false, false, false],
                                     format: { String(Int(($0 * 1000).rounded())) })
               == "110 空 135 / 90 135 空 / 100 80 120", "空白块记「空」,与嵌图失败的「-」区分")
        // 18. 空白判定:纯白 / 纯黑标准差 0;缓冲不是 4 的倍数按空白;alpha 不参与
        let white = [UInt8](repeating: 255, count: 1024 * 4)
        let black = [UInt8](repeating: 0, count: 1024 * 4)
        var alphaOnly = [UInt8](repeating: 0, count: 1024 * 4)
        for p in 0..<1024 {
            alphaOnly[p * 4] = 200; alphaOnly[p * 4 + 1] = 200; alphaOnly[p * 4 + 2] = 200
            alphaOnly[p * 4 + 3] = p % 2 == 0 ? 0 : 255
        }
        let sWhite = TileGeometry.blankStats(white), sBlack = TileGeometry.blankStats(black)
        let sAlpha = TileGeometry.blankStats(alphaOnly)
        expect(sWhite.maxStd == 0 && sWhite.isBlank && sBlack.isBlank && sAlpha.isBlank
               && TileGeometry.blankStats([1, 2, 3]).isBlank && TileGeometry.blankStats([]).isBlank,
               "纯白 / 纯黑 / 只有 alpha 在变 / 坏缓冲 → 空白")
        // 19. 只差 1 级灰阶、缓升 7 级 → 仍算空白(标准差 < 2.5)
        var oneOff = white
        oneOff[0] = 254
        let sOne = TileGeometry.blankStats(oneOff)
        var ramp = [UInt8](repeating: 0, count: 1024 * 4)
        for p in 0..<1024 {
            ramp[p * 4] = UInt8(128 + p % 8); ramp[p * 4 + 1] = 128; ramp[p * 4 + 2] = 128; ramp[p * 4 + 3] = 255
        }
        let sRamp = TileGeometry.blankStats(ramp)
        expect(sOne.isBlank && sOne.maxStd < 0.05 && sRamp.isBlank && sRamp.maxStd > 2.2 && sRamp.maxStd < 2.4,
               "差 1 级(标准差 ≈0.03)与缓升 7 级(≈2.29,128→135)都算空白(实际:\(sOne.maxStd) / \(sRamp.maxStd))")
        // 20. 16 像素宽的一条品红线压在白底上 → 不算空白;黑白棋盘 → 不算空白
        var line = white
        for p in 0..<16 { line[p * 4] = 255; line[p * 4 + 1] = 0; line[p * 4 + 2] = 255 }
        var checker = [UInt8](repeating: 0, count: 1024 * 4)
        for p in 0..<1024 {
            let v: UInt8 = (p / 16 + p % 16) % 2 == 0 ? 255 : 0
            checker[p * 4] = v; checker[p * 4 + 1] = v; checker[p * 4 + 2] = v; checker[p * 4 + 3] = 255
        }
        let sLine = TileGeometry.blankStats(line), sChecker = TileGeometry.blankStats(checker)
        expect(!sLine.isBlank && sLine.maxStd > 25 && sLine.maxStd < 35 && !sChecker.isBlank && sChecker.maxStd > 127,
               "一条 16 像素的红线(标准差 ≈31.6)与黑白棋盘(127.5)都不算空白(实际:\(sLine.maxStd) / \(sChecker.maxStd))")

        // —— 批170:截图复核的线表(TileRule)——数字全是 3 (29) 装机取证实测的最高块 ——
        // 22. 线表只有汽车 / 海滩两个词;族成员与线
        expect(TileRule.members(for: "汽车") == [TileRule.Member(prompt: "汽车", line: 0.135),
                                                 TileRule.Member(prompt: "车辆", line: 0.135),
                                                 TileRule.Member(prompt: "自行车", line: 0.145)]
               && TileRule.members(for: "海滩") == [TileRule.Member(prompt: "海滩", line: 0.13)]
               && TileRule.members(for: "厨房") == nil && TileRule.members(for: "猫") == nil,
               "线表:汽车三成员、海滩一成员;厨房 / 猫不在表里(不验)")
        // 23. 用用户那句「语义:汽车 海滩」的四张截图算:左留、鹈鹕留、中去、旅游截图去(用户的裁决)
        let leftCar = TileRule.verdict(word: "汽车", best: ["汽车": 0.143, "车辆": 0.146, "自行车": 0.148])
        let leftBeach = TileRule.verdict(word: "海滩", best: ["海滩": 0.142])
        let pelicanCar = TileRule.verdict(word: "汽车", best: ["汽车": 0.121, "车辆": 0.125, "自行车": 0.170])
        let pelicanBeach = TileRule.verdict(word: "海滩", best: ["海滩": 0.137])
        let midCar = TileRule.verdict(word: "汽车", best: ["汽车": 0.123, "车辆": 0.126, "自行车": 0.134])
        let midBeach = TileRule.verdict(word: "海滩", best: ["海滩": 0.147])
        let tripCar = TileRule.verdict(word: "汽车", best: ["汽车": 0.127, "车辆": 0.126, "自行车": 0.131])
        let tripBeach = TileRule.verdict(word: "海滩", best: ["海滩": 0.123])
        expect(leftCar?.passed == true && leftBeach?.passed == true, "左(有汽车的截图):汽车过、海滩过 → 留")
        expect(pelicanCar?.passed == true && pelicanBeach?.passed == true,
               "鹈鹕骑自行车:汽车靠「自行车」0.170 过、海滩过 → 留(用户口径:自行车算车)")
        expect(midCar?.passed == false && midBeach?.passed == true,
               "中(没有汽车):汽车不过(三个成员都不过)、海滩过 → 去")
        expect(tripCar?.passed == false && tripBeach?.passed == false, "旅游截图:两个词都不过 → 去")
        // 24. 真照片的数字(搜索端只验有块记录的截图,真照片不会被验;这里核对线对真东西站得住)
        expect(TileRule.verdict(word: "汽车", best: ["汽车": 0.152])?.passed == true
               && TileRule.verdict(word: "汽车", best: ["汽车": 0.167, "车辆": 0.161])?.passed == true
               && TileRule.verdict(word: "汽车", best: ["汽车": 0.148])?.passed == true
               && TileRule.verdict(word: "汽车", best: ["汽车": 0.109, "车辆": 0.116, "自行车": 0.150])?.passed == true,
               "真汽车照片 ×3 过;真自行车照片靠「自行车」0.150 过")
        // 25. 线上 / 线下与缺项:等于线算过;提示语查不到按 0 分;词不在表里返回 nil(不验)
        expect(TileRule.verdict(word: "汽车", best: ["汽车": 0.135])?.passed == true
               && TileRule.verdict(word: "汽车", best: ["汽车": 0.134])?.passed == false
               && TileRule.verdict(word: "汽车", best: [:])?.passed == false
               && TileRule.verdict(word: "汽车", best: ["自行车": 0.144])?.passed == false
               && TileRule.verdict(word: "海滩", best: ["海滩": 0.13])?.passed == true
               && TileRule.verdict(word: "海滩", best: ["海滩": 0.129])?.passed == false
               && TileRule.verdict(word: "厨房", best: ["厨房": 0.2]) == nil,
               "等于线算过;缺项按 0;不在表里的词不验")
        // 26. 明细文本:每个成员的分数与 ✓ / ✗ 都在(写进 diag 的「截图复核」行)
        let detail = midCar?.detail ?? ""
        expect(detail == "汽车 0.123✗ 车辆 0.126✗ 自行车 0.134✗", "明细文本(实际:\(detail))")
        // 27. 分块算法的常量(取证与线表所依赖的链路,改了必须加 algoVersion)
        expect(TileGeometry.tileSide == 320 && TileGeometry.loadMaxPixel == 1536 && TileGeometry.rows == 3
               && TileGeometry.cols == 3 && TileGeometry.algoVersion == 1,
               "分块链路常量:320 降采样、1536 取图、3×3、算法版本 1")

        if failed.isEmpty {
            print("PASS: 分块几何与截图复核线表 \(passed) 项断言全部通过(块数 / 铺满 / 不重叠 / 余数 / 行优先 / 最小与不可切 / 最高块 / 网格文本 / 空白判定 / 线表)")
        } else {
            print("FAIL: 分块几何 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
