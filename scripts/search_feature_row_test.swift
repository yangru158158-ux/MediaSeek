import Foundation

// 批175:搜索取证表的行格式断言——Windows 本机 swiftc 可跑(只依赖 Foundation)。
// 取证表是给离线分析用的 TSV:字段里不能混进制表符 / 换行,否则一张表就错列;
// 数字取自 TestFlight 3 (34) 装机日志里「阳光 沙滩」三种写法的真实读数。

@main
enum SearchFeatureRowTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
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
        let headerCols = SearchFeatureRow.header.split(separator: "\t").count
        let row = SearchFeatureRow.row(sid: "1700000000000", rank: 1, mode: "原生语义", query: "阳光 沙滩", n: 353,
                                       kind: "photo", ref: "2B93EE45", disp: "46",
                                       features: "阳光=0.143/1.3;沙滩=0.152/0.8",
                                       plates: "people,adult", title: "标签牌(全部命中)\t夹了制表符")
        let cols = row.split(separator: "\t", omittingEmptySubsequences: false)
        expect(cols.count == headerCols && headerCols == 11, "一行 11 列,与表头一致(实际 \(cols.count) / \(headerCols))")
        expect(cols[0] == "1700000000000" && cols[1] == "1" && cols[2] == "原生语义" && cols[3] == "阳光 沙滩"
               && cols[4] == "353" && cols[5] == "photo" && cols[6] == "2B93EE45" && cols[7] == "46"
               && cols[8] == "阳光=0.143/1.3;沙滩=0.152/0.8" && cols[9] == "people,adult"
               && cols[10] == "标签牌(全部命中) 夹了制表符",
               "各列内容与顺序: sid rank mode query n kind ref disp features plates title")
        expect(!row.contains("\n") && SearchFeatureRow.header.hasSuffix("\n"), "行内不带换行,表头以换行结尾")
        // features 为空(没有图片模型 / 不是照片)时这一列是空串,列数不变
        let bare = SearchFeatureRow.row(sid: "1", rank: 2, mode: "裸搜", query: "阳光 沙滩", n: 27, kind: "file",
                                        ref: "F", disp: "3", features: "", plates: "", title: "文件")
        expect(bare.split(separator: "\t", omittingEmptySubsequences: false).count == 11, "空列也算一列(文件 / 视频结果)")

        if failed.isEmpty {
            print("PASS: 搜索取证表行格式 \(passed) 项断言全部通过(单词特征 / 字段清洗 / 牌面 / 百分数 / 列数)")
        } else {
            print("FAIL: 搜索取证表行格式 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
