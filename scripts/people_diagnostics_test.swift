import Foundation

// 批182:人物归组取证(PeopleDiagnostics,只记录)的确定性断言——Windows 本机 swiftc 可跑。
// 背景见 MediaSeek/Core/PeopleDiagnostics.swift 的文件注释:用户 2026-11-30「必须有数据支撑,你可以输出更多调试信息」。
// 合成数据复现审查里实验证实的情形:同一个人的一张「难认」照(对平均脸 0.39,够不着吸收线 0.43)从归组结果里消失。

@main
enum PeopleDiagnosticsTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    // —— 合成向量小工具(32 维,确定性随机)——
    struct Rng {
        var s: UInt64
        mutating func next() -> Float {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Float((s >> 11) & 0xFFFFFF) / Float(0x1000000)
        }
    }
    static let dim = 32
    static var rng = Rng(s: 20261130)
    static func rand() -> [Float] { (0..<dim).map { _ in rng.next() * 2 - 1 } }
    static func dot(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
    static func unit(_ v: [Float]) -> [Float] { let n = sqrt(dot(v, v)); return v.map { $0 / n } }
    static func orthogonalized(_ v: [Float], _ c: [Float]) -> [Float] {
        let d = dot(v, c)
        return unit(v.enumerated().map { $0.element - d * c[$0.offset] })
    }
    static func atSim(_ c: [Float], _ s: Float, _ u: [Float]) -> [Float] {
        c.enumerated().map { s * $0.element + (1 - s * s).squareRoot() * u[$0.offset] }
    }
    static func around(_ c: [Float], _ noise: Float) -> [Float] {
        let u = orthogonalized(rand(), c)
        return unit(c.enumerated().map { $0.element + noise * u[$0.offset] })
    }

    static func main() {
        // —— 数据:甲 4 张普通 + 丙 2 张(小簇)+ 甲的难认照(对甲平均脸 0.39)+ 一个只出现一次的人 ——
        let cA = unit(rand())
        let cC = orthogonalized(orthogonalized(rand(), cA), orthogonalized(rand(), cA))
        var vectors: [[Float]] = []
        var refs: [String] = []
        for i in 0..<4 { vectors.append(around(cA, 0.30)); refs.append("A-photo-\(i)-LOCALID") }
        let uC = orthogonalized(rand(), cC)
        vectors.append(unit(cC.enumerated().map { $0.element + 0.20 * uC[$0.offset] })); refs.append("C-photo-1-LOCALID")
        vectors.append(unit(cC.enumerated().map { $0.element - 0.20 * uC[$0.offset] })); refs.append("C-photo-2-LOCALID")
        vectors.append(atSim(cA, 0.39, orthogonalized(rand(), cA))); refs.append("A-hard-LOCALID")
        vectors.append(unit(orthogonalized(rand(), cA))); refs.append("R-once-LOCALID")
        var flat = [Float]()
        for v in vectors { flat.append(contentsOf: v) }
        let input = PeopleDiagnostics.Input(
            keys: (0..<8).map { "k\($0)" }, refs: refs, flat: flat, dim: dim,
            clusters: [[(0, 1), (1, 0.9), (2, 0.9), (3, 0.9)], [(4, 1), (5, 0.9)]],
            persons: [0], names: [0: "甲", 1: "青青"],
            tagsByRef: ["A-hard-LOCALID": ["甲"], "C-photo-2-LOCALID": ["青青"],
                        "ZZ-tagged-LOCALID": ["青青"], "Z2-plain-LOCALID": []],
            // 批183:按名字反查(含库里没脸的照片)。Q1 牌上有人、Q2 牌上没写有人——两张都没脸,
            // 之前(只从有脸的照片读标签)四张表里都找不到它们
            plates: ["ZZ-tagged-LOCALID": "people, adult, indoor", "Z2-plain-LOCALID": "People, structure",
                     "C-photo-1-LOCALID": "people, adult", "R-once-LOCALID": "outdoor, sky",
                     "X-doc-LOCALID": "document, screenshot",
                     "Q1-people-LOCALID": "people, adult, indoor", "Q2-noplate-LOCALID": "indoor, table"],
            taggedRefsByName: ["青青": ["C-photo-2-LOCALID", "ZZ-tagged-LOCALID", "Q2-noplate-LOCALID"],
                               "甲": ["A-hard-LOCALID", "Q1-people-LOCALID", "Q2-noplate-LOCALID"]],
            rawGrouped: [0, 1, 2, 3, 4, 5, 6], personMinPhotos: 3, absorbLine: 0.43, modelBytes: 174_000_000)
        let report = PeopleDiagnostics.make(input)

        // 1. 计数行:消失的脸、合并后被剔的、落单脸分档
        let faceLine = report.lines.first { $0.hasPrefix("归组取证[脸]") } ?? ""
        expect(faceLine.contains("脸=8 有脸照片=8 簇=2(人物 1 个)"), "脸 / 照片 / 簇 / 人物个数(实际:\(faceLine))")
        expect(faceLine.contains("人物脸=4 小簇脸=2 不在任何簇=2(其中合并后被剔=1)"),
               "4 张进人物、2 张在小簇、2 张不在任何簇(难认照在原始组里被剔 = 1)")
        expect(faceLine.contains("≥0.43 0 张 / 0.30~0.43 1 张 / <0.30 1 张"),
               "落单脸分档:难认照 0.39 落在 0.30~0.43,陌生人 <0.30")
        expect(faceLine.contains("模型=174000000B"), "模型字节数记在行里")

        // 2. 每个人物:两行(人物按脸数降序:甲 4 张在前)
        let personLines = report.lines.filter { $0.hasPrefix("归组取证[人]") }
        expect(personLines.count == 1 && personLines[0].hasPrefix("归组取证[人] 甲 脸=4 照片=4"),
               "只有够格的人物才有「人」行(小簇的青青没有);甲 4 张脸 4 张照片(实际 \(personLines.count) 行)")
        expect(personLines[0].contains("两两(4 张抽样)"), "两两相似度用全部 4 张(≤200 不抽样)")
        let lineLine = report.lines.first { $0.hasPrefix("归组取证[线]") } ?? ""
        expect(lineLine.contains("有名字的人物 1 个、脸 4 张"), "「线」行只数够格的人物:甲 1 个共 4 张脸(小簇的青青不算;实际:\(lineLine))")

        // 3. 标签外:带名字标签、脸却不在本人簇里的照片
        let tagLines = report.lines.filter { $0.hasPrefix("归组取证[标签外]") }
        let jia = tagLines.first { $0.contains(" 甲: ") } ?? ""
        expect(jia.contains("带标签照片 3 张, 脸在本人簇里 0 张, 库里没脸 2 张:Q1-peopl Q2-nopla, 脸不在本人簇里 1 张"),
               "甲:反查到 3 张——难认照带标签但脸不在本人簇里、Q1 / Q2 库里没脸(实际:\(jia))")
        expect(jia.contains("A-hard-L 对平均脸 0.40 对最近的脸 0.44(最像别人 - -2.00)"),
               "难认照对本人平均脸 0.40(合成时 0.39,质心带噪声),对最近的一张甲的脸 0.44;没有别的人物可混(实际:\(jia))")
        let qing = tagLines.first { $0.contains(" 青青: ") } ?? ""
        expect(qing.contains("带标签照片 3 张, 脸在本人簇里 1 张, 库里没脸 2 张:Q2-nopla ZZ-tagge, 脸不在本人簇里 0 张"),
               "青青:一张在本人簇里、两张库里没脸(含牌上没写有人的 Q2;实际:\(qing))")

        // 4. 零脸:牌上有人、库里没脸 + 带名字标签而没脸(大小写不敏感;有脸的照片不算;没人的牌不算)
        let zeroLine = report.lines.first { $0.hasPrefix("归组取证[零脸]") } ?? ""
        expect(zeroLine.contains("牌上有人的照片=4, 其中库里一张脸都没有=3; 另有牌上没写有人、但带名字标签而没脸的 1 张 → 零脸表共 4 张(带名字标签的 3 张)"),
               "牌上有人的照片 4 张(people/adult、People/structure、有脸的那张、Q1),没脸的 3 张;牌上没写有人但带标签没脸的 Q2 也进表(实际:\(zeroLine))")
        let noFaceLine = report.lines.first { $0.hasPrefix("归组取证[标签没脸]") } ?? ""
        expect(noFaceLine == "归组取证[标签没脸] 带名字标签却库里没脸的照片 = 3 张, 其中牌上没写有人的 1 张 | 甲 2 张:Q1-peopl Q2-nopla | 青青 2 张:Q2-nopla ZZ-tagge",
               "标签没脸行:按名字计数(Q2 两个名字都带,各记一次)、牌上没写有人的单列(实际:\(noFaceLine))")
        expect(report.zeroFaceSample == ["Q1-people-LOCALID", "Q2-noplate-LOCALID", "ZZ-tagged-LOCALID", "Z2-plain-LOCALID"],
               "抽检候选:带名字标签的排最前(甲 → 青青 → 没标签的)(实际:\(report.zeroFaceSample))")

        // 5. 三张表的形状
        func columns(_ tsv: String) -> [Int] { tsv.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).count } }
        expect(columns(report.faceTSV).count == 9 && Set(columns(report.faceTSV)) == [14],
               "脸表:表头 + 8 行,每行 14 列(实际:\(columns(report.faceTSV)))")
        let faceRows = report.faceTSV.split(separator: "\n").map(String.init)
        expect(faceRows[7].hasPrefix("A-hard-L\t6\tnone\t-1\t0\t-\t-\t0\t0.40\t") && faceRows[7].hasSuffix("\t1\t-0.21\t甲"),
               "难认照那一行:状态 none、不在簇里、最像的人物 = 0(甲)0.40、最像的小簇 = 1(实际:\(faceRows[7]))")
        expect(faceRows[5].hasPrefix("C-photo-\t4\tsmall\t1\t2\t青青\t"), "小簇的脸:状态 small、带着小簇的名字(实际:\(faceRows[5]))")
        expect(columns(report.personTSV).count == 2 && Set(columns(report.personTSV)) == [13],
               "人表:表头 + 1 行,每行 13 列(实际:\(columns(report.personTSV)))")
        let personCols = (report.personTSV.split(separator: "\n").last ?? "").split(separator: "\t").map(String.init)
        expect(personCols.count == 13 && personCols[1] == "甲" && personCols[2] == "4" && personCols[3] == "4" && personCols[7] == "4"
               && personCols[11] == "-2.00",
               "人表那一行:名字、4 张脸、4 张照片、两两用 4 张、没有别的人物所以对别人最高 = -2.00(实际:\(personCols))")
        expect(report.zeroFaceTSV.split(separator: "\n").count == 5
               && report.zeroFaceTSV.contains("ZZ-tagge\tpeople, adult, indoor\t青青")
               && report.zeroFaceTSV.contains("Z2-plain\tPeople, structure\t")
               && report.zeroFaceTSV.contains("Q1-peopl\tpeople, adult, indoor\t甲")
               && report.zeroFaceTSV.contains("Q2-nopla\tindoor, table\t甲|青青"),
               "零脸表:表头 + 4 行,带牌与标签,没标签的末列留空(实际:\(report.zeroFaceTSV))")

        // 6. 抽检汇总
        let (sLines, sTsv) = PeopleDiagnostics.sampleReport([
            .init(ref: "P1-LOCALID", landmarks: 1, rectangles: 1, afterSize: 1, afterYaw: 1, afterQuality: 0,
                  widthsPct: [9], yawsDeg: [3], qualities: [21]),
            .init(ref: "P2-LOCALID", landmarks: 0, rectangles: 1, afterSize: 0, afterYaw: 0, afterQuality: 0,
                  widthsPct: [], yawsDeg: [], qualities: []),
            .init(ref: "P3-LOCALID", landmarks: 1, rectangles: 1, afterSize: 1, afterYaw: 1, afterQuality: 1,
                  widthsPct: [12], yawsDeg: [-4], qualities: [88]),
        ], total: 4)
        expect(sLines[0].contains("抽检 4 张零脸照片(取不到图 1 张): 重新检测能检出脸的 3 张 | 过尺寸关 2 张 | 过姿态关 2 张 | 被质量分(<0.25)挡掉 1 张 | 三道关都过 1 张"),
               "抽检行:3 张里 1 张被质量分挡掉、1 张三关都过(实际:\(sLines[0]))")
        expect(sTsv.split(separator: "\n").count == 4 && sTsv.contains("P1-LOCAL\t1\t1\t1\t1\t0\t9\t3\t21"),
               "补检表:表头 + 3 行(实际:\(sTsv))")

        // 7. 小工具
        expect(PeopleDiagnostics.strideSample(Array(0...199), cap: 200).count == 200
               && PeopleDiagnostics.strideSample(Array(0..<1000), cap: 200).count == 200
               && PeopleDiagnostics.strideSample(Array(0..<1000), cap: 200).prefix(4).map { $0 } == [0, 5, 10, 15],
               "等距抽样:不超过上限原样返回;超过时每隔 stride 取一个(0,5,10,…)")
        expect(abs(PeopleDiagnostics.pct([0.1, 0.2, 0.3, 0.4], 0.5) - 0.3) < 1e-6
               && PeopleDiagnostics.pct([0.1, 0.2, 0.3, 0.4], 0) == 0.1
               && PeopleDiagnostics.pct([0.1, 0.2, 0.3, 0.4], 1) == 0.4 && PeopleDiagnostics.pct([], 0.5) == 0,
               "分位数:两端、正中、空表")
        expect(PeopleDiagnostics.f2(Float.nan) == "-" && PeopleDiagnostics.f2(0.391) == "0.39"
               && PeopleDiagnostics.f2(0.456) == "0.46", "两位小数;NaN 写 -")
        expect(PeopleDiagnostics.ref8("ABCDEFGHIJKLMNOP") == "ABCDEFGH", "照片标识只留前 8 位")

        // 8. 空库:不崩,三张表只有表头
        let empty = PeopleDiagnostics.make(.init(keys: [], refs: [], flat: [], dim: dim, clusters: [], persons: [],
                                                 names: [:], tagsByRef: [:], plates: [:], rawGrouped: [],
                                                 personMinPhotos: 3, absorbLine: 0.43, modelBytes: 0))
        expect(empty.lines.count == 1 && empty.lines[0].contains("跳过") && empty.faceTSV == PeopleDiagnostics.faceHeader + "\n"
               && empty.zeroFaceSample.isEmpty, "库里没有脸向量:一行说明,表只有表头")

        // 9. 落盘:三张表写进指定目录,文件名与表头对得上
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mediaseek_people_diag_\(UInt64.random(in: 0..<UInt64.max))")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let written = (try? PeopleDiagnostics.write(report, directory: tmp)) ?? []
        expect(written == ["归组取证-脸.tsv", "归组取证-人.tsv", "归组取证-零脸.tsv"]
               && (try? String(contentsOf: tmp.appendingPathComponent("归组取证-人.tsv"), encoding: .utf8))?.hasPrefix(PeopleDiagnostics.personHeader) == true,
               "写出三张表,内容带表头(实际:\(written))")
        expect((try? PeopleDiagnostics.writeSample(sTsv, directory: tmp)) != nil
               && FileManager.default.fileExists(atPath: tmp.appendingPathComponent("归组取证-补检.tsv").path),
               "补检表单独写")

        // 10. 「人物归组」页的组列表(批185):头一行总数,摘要每 6 个组一行;表 = 表头 + 每组一行(6 列)
        func groupRow(_ order: Int, _ title: String, _ photos: Int, members: [Int], others: Bool = false) -> PeopleDiagnostics.GroupRow {
            .init(order: order, title: title, photos: photos, members: members, withOthers: others,
                  samples: ["ABCDEFGH 2020-06-18", "ZZZZZZZZ ?"])
        }
        let page: [PeopleDiagnostics.GroupRow] = [
            groupRow(1, "程玉婷", 1640, members: [0]), groupRow(2, "杨如", 490, members: [1]),
            groupRow(3, "程玉婷 与其他人", 14, members: [0], others: true), groupRow(4, "杨如 × 程玉婷", 173, members: [0, 1]),
            groupRow(5, "未命名#7", 23, members: [7]), groupRow(6, "默默", 34, members: [6]),
            groupRow(7, "未命名#29", 7, members: [29]), groupRow(8, "不确定人物", 9, members: []),
        ]
        let (gLines, gTsv) = PeopleDiagnostics.groupReport(page, named: 8, persons: 27)
        expect(gLines.count == 3 && gLines[0].contains("人物 27 个、有名字 8 个、页面 8 组"), "组列表:头一行给总数(实际:\(gLines[0]))")
        expect(gLines[1].contains("#1 程玉婷 1640 张") && gLines[1].contains("#3 程玉婷 与其他人 14 张") && gLines[1].contains("| #6 默默 34 张")
               && gLines[2].contains("#7 未命名#29 7 张") && gLines[2].contains("#8 不确定人物 9 张"),
               "组列表:摘要每 6 个组一行,标题与界面一致(未命名带簇号)(实际:\(gLines))")
        let gRows = gTsv.split(separator: "\n").map(String.init)
        expect(gRows.count == 9 && gRows[0] == PeopleDiagnostics.groupHeader
               && gRows[1] == "1\t程玉婷\t1640\t0\t0\tABCDEFGH 2020-06-18 ZZZZZZZZ ?"
               && gRows[3] == "3\t程玉婷 与其他人\t14\t0\t1\tABCDEFGH 2020-06-18 ZZZZZZZZ ?"
               && gRows[4].contains("\t0,1\t0\t") && gRows.allSatisfy { $0.components(separatedBy: "\t").count == 6 },
               "组列表:表头 + 8 行,6 列(序号 / 标题 / 张数 / 成员 / 带其他人 / 样本)(实际:\(gTsv))")
        let (noneLines, noneTsv) = PeopleDiagnostics.groupReport([], named: 0, persons: 0)
        expect(noneLines.count == 1 && noneTsv == PeopleDiagnostics.groupHeader + "\n", "组列表:没有组时只有头一行、表只有表头")
        expect((try? PeopleDiagnostics.writeGroups(gTsv, directory: tmp)) != nil
               && FileManager.default.fileExists(atPath: tmp.appendingPathComponent("归组取证-组.tsv").path),
               "组列表单独写成 归组取证-组.tsv")

        if failed.isEmpty {
            print("PASS: 人物归组取证 \(passed) 项断言全部通过(计数 / 落单分档 / 线 / 标签外 / 零脸 / 三张表 / 抽检 / 小工具 / 空库 / 落盘 / 组列表)")
        } else {
            print("FAIL: 人物归组取证 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
