import Foundation

// 批175 / 176:搜索取证表的行格式断言——Windows 本机 swiftc 可跑(只依赖 Foundation)。
// 取证表是给离线分析用的 TSV:字段里不能混进制表符 / 换行,否则一张表就错列;
// 数字取自 TestFlight 3 (34) / 3 (35) 装机日志与取证表里「汽车 海滩」「阳光 沙滩」的真实读数。

@main
enum SearchFeatureRowTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    private static func cols(_ row: String) -> [Substring] {
        row.split(separator: "\t", omittingEmptySubsequences: false)
    }

    static func main() {
        // 1. 单词特征:绝对分三位小数 / 相对分一位小数;缺哪项哪项写 -
        expect(SearchFeatureRow.feature("阳光", abs: 0.143, z: 1.3) == "阳光=0.143/1.3",
               "有分数有 z:词=绝对分/z")
        expect(SearchFeatureRow.feature("阳光", abs: nil, z: 0.84) == "阳光=-/0.8"
               && SearchFeatureRow.feature("沙滩", abs: 0.15, z: nil) == "沙滩=0.150/-"
               && SearchFeatureRow.feature("沙滩", abs: nil, z: nil) == "沙滩=-/-",
               "缺的项写 -")
        expect(SearchFeatureRow.feature("阳光", abs: -0.004, z: -1.25) == "阳光=-0.004/-1.2"
               || SearchFeatureRow.feature("阳光", abs: -0.004, z: -1.25) == "阳光=-0.004/-1.3",
               "负数照样写(格式化取整不报错)")

        // 2. 字段清洗:制表符 / 换行 / 回车都换成空格——OCR 片段做证据标签时可能带这些
        expect(SearchFeatureRow.clean("含「人 火车」文字:\t10:23\n智搜\r") == "含「人 火车」文字: 10:23 智搜 ",
               "制表符 / 换行 / 回车换成空格")
        expect(SearchFeatureRow.clean("整句相似") == "整句相似", "没有特殊字符的原样")

        // 3. 牌面:只留前几个标签,空串不出逗号
        expect(SearchFeatureRow.plateHead("people, adult, crowd, container, luggage", limit: 4)
               == "people,adult,crowd,container", "牌面留前 4 个标签,逗号分隔")
        expect(SearchFeatureRow.plateHead("people, adult", limit: 4) == "people,adult"
               && SearchFeatureRow.plateHead("", limit: 4) == "", "牌面不足 4 个 / 没有牌")

        // 4. 显示分写成百分数(第一名 100)
        expect(SearchFeatureRow.percent(1.0) == "100" && SearchFeatureRow.percent(0.061) == "6"
               && SearchFeatureRow.percent(0.0) == "0", "显示分 → 百分数")

        // 5. 整行:列数固定(与表头一致)、每个字段都清洗过
        let headerCols = cols(SearchFeatureRow.header)
        let headerText = SearchFeatureRow.header
        expect(headerCols.count == 12 && headerText.hasSuffix("\tocr\n"),
               "表头 12 列,最后一列是 ocr(实际 \(headerCols.count))")
        let row = SearchFeatureRow.row(sid: "1700000000000", rank: 1, mode: "原生语义", query: "阳光 沙滩", n: 353,
                                       kind: "photo", ref: "2B93EE45", disp: "46",
                                       features: "阳光=0.143/1.3;沙滩=0.152/0.8",
                                       plates: "people,adult", title: "标签牌(全部命中)\t夹了制表符",
                                       ocr: "7:38 人物归组\n搜索 资料库 设置")
        let c = cols(row)
        expect(c.count == headerCols.count, "一行与表头列数相同(实际 \(c.count) / \(headerCols.count))")
        expect(c[0] == "1700000000000" && c[1] == "1" && c[2] == "原生语义" && c[3] == "阳光 沙滩"
               && c[4] == "353" && c[5] == "photo" && c[6] == "2B93EE45" && c[7] == "46"
               && c[8] == "阳光=0.143/1.3;沙滩=0.152/0.8" && c[9] == "people,adult"
               && c[10] == "标签牌(全部命中) 夹了制表符" && c[11] == "7:38 人物归组 搜索 资料库 设置",
               "各列内容与顺序: sid rank mode query n kind ref disp features plates title ocr")
        expect(!row.contains("\n") && headerText.hasSuffix("\n"), "行内不带换行,表头以换行结尾")
        // features / plates / ocr 为空(没有图片模型 / 不是照片)时这些列是空串,列数不变
        let bare = SearchFeatureRow.row(sid: "1", rank: 2, mode: "裸搜", query: "阳光 沙滩", n: 27, kind: "file",
                                        ref: "F", disp: "3", features: "", plates: "", title: "文件", ocr: "")
        expect(cols(bare).count == 12, "空列也算一列(文件 / 视频结果)")

        // 6. 批176 汇总行:第 from 名以后只记标识,一行一类;rank 一栏写「61+」,其余列空着、列数不变
        let bulk = SearchFeatureRow.bulkRow(sid: "1795949708431", from: 61, mode: "原生语义", query: "汽车 海滩",
                                            n: 677, kind: "photoRefs", refs: ["1EDC46E9", "A2", "B3"])
        let b = cols(bulk)
        expect(b.count == 12 && b[1] == "61+" && b[2] == "原生语义" && b[3] == "汽车 海滩" && b[4] == "677"
               && b[5] == "photoRefs" && b[6] == "1EDC46E9,A2,B3" && b[7] == "" && b[11] == "",
               "汇总行 12 列:rank=61+、kind=photoRefs、ref=逗号分隔的标识,其余列空")
        expect(cols(SearchFeatureRow.bulkRow(sid: "1", from: 0, mode: "裸搜", query: "x y", n: 3,
                                             kind: "videoRefs", refs: ["V1"]))[1] == "1+",
               "from 不会写成 0+")

        if failed.isEmpty {
            print("PASS: 搜索取证表行格式 \(passed) 项断言全部通过(单词特征 / 字段清洗 / 牌面 / 百分数 / 列数 / 汇总行)")
        } else {
            print("FAIL: 搜索取证表行格式 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
