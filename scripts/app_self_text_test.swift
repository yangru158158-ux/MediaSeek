import Foundation

// 批173:认「本 App 自己的截图」的判定断言——Windows 本机 swiftc 可跑(只依赖 Foundation)。
// 文字样本取自 TestFlight 3 (30) / 3 (32) 装机日志里真实的 OCR 开头(diag 的「文=」)。
// 用户 2026-11-29 定的规矩:「这个 App 自己界面的截图,一律不算画面搜索结果,也不参与筛选」。

@main
enum AppSelfTextTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    /// VectorStore 那边「去掉所有空白」的同款:判定为真的串,预筛首字一定还在(SQL 的 LIKE 才不会把它挡掉)
    private static func squashed(_ s: String) -> String {
        var out = ""
        for ch in s where !ch.isWhitespace { out.append(ch) }
        return out
    }

    static func main() {
        // 1. 真 OCR:3 (30) 日志里 F931F33E 的文字开头——本 App「语义:桥美女」结果页的截图
        let real = "10:23 智搜 Q 语义：桥美女 全部 照片 视频 全部1,022 文字0 找"
        expect(AppSelfText.isAppSelf(ocr: real), "本 App 结果页截图的 OCR(日志原文)认得出")
        // 3 (32) 日志里别的图的 OCR 开头,一张都不能中招
        expect(!AppSelfText.isAppSelf(ocr: "3:42 ！！ 心） X 为你推荐 正在关注 AI 股票 政治 商＋ ① 89"),
               "别的 App 的截图(鹈鹕骑自行车那张)不算")
        expect(!AppSelfText.isAppSelf(ocr: "%EL <Q侣 如侣 H： %18 O 往米台湾通行证 L11857203 YA"),
               "证件打印页不算")
        expect(!AppSelfText.isAppSelf(ocr: "9:22 9 品. 5G < Q 搜索上海景点 ••• 推荐排序、 景点类型、"),
               "旅游 App 的截图不算(里面只有「搜索」)")

        // 2. 名字两个字被 Vision 拆开读也算;只是字面相近的不算
        expect(AppSelfText.isAppSelf(ocr: "智搜"), "只有名字两个字")
        expect(AppSelfText.isAppSelf(ocr: "智 搜") && AppSelfText.isAppSelf(ocr: "智\n搜")
               && AppSelfText.isAppSelf(ocr: " 9:41 \n 智 \t 搜 \n") && AppSelfText.isAppSelf(ocr: "智\r\n搜"),
               "两个字被拆成两行 / 中间夹空格或制表符也算")
        expect(!AppSelfText.isAppSelf(ocr: "") && !AppSelfText.isAppSelf(ocr: "智慧 搜索")
               && !AppSelfText.isAppSelf(ocr: "搜智") && !AppSelfText.isAppSelf(ocr: "智者乐水")
               && !AppSelfText.isAppSelf(ocr: "智 慧 搜 索 引擎"),
               "空 / 只是字相同或相近 / 顺序反了都不算")
        // 全角空格、不换行空格也是空白
        expect(AppSelfText.isAppSelf(ocr: "智\u{3000}搜") && AppSelfText.isAppSelf(ocr: "智\u{00A0}搜"),
               "全角空格 / 不换行空格夹在中间也算")

        // 3. 名字与 SQL 预筛首字一致
        expect(AppSelfText.marker == "智搜" && AppSelfText.markerHead == "智"
               && AppSelfText.marker.hasPrefix(AppSelfText.markerHead),
               "预筛首字必须是名字的第一个字,否则 SQL 会把它挡掉")
        for sample in ["智搜", "a 智搜 b", "智\t搜", "10:23 智搜 Q"] {
            expect(AppSelfText.isAppSelf(ocr: sample) && squashed(sample).contains(AppSelfText.markerHead),
                   "判定为真的串一定过得了 SQL 预筛:\(sample)")
        }

        // 4. 批176(3 (35) 装机:裸搜「人 火车」第一名是「人物归组」页的截图——那一页的标题不是「智搜」,
        //    只认「智搜」就漏了):底部页签栏「搜索」「资料库」「设置」三个都读到也算;只读到其中两个不算
        let peoplePage = "7:38 人物归组\n杨如 × 汉美 与其他人\n人火車 × 1 個影片 · 與其他人 85%\n搜索 资料库 设置"
        expect(AppSelfText.isAppSelf(ocr: peoplePage), "人物归组页的截图:标题没有「智搜」,靠页签栏认出")
        expect(AppSelfText.isAppSelf(ocr: "搜索 资料库 设置") && AppSelfText.isAppSelf(ocr: "搜 索\n资 料 库\n设 置"),
               "只有页签栏三个词 / 三个词被拆开读也算")
        expect(!AppSelfText.isAppSelf(ocr: "设置 无线局域网 蓝牙 搜索") && !AppSelfText.isAppSelf(ocr: "搜索 设置")
               && !AppSelfText.isAppSelf(ocr: "资料库 设置"),
               "三个里缺一个不算(系统设置页只有「设置」「搜索」)")
        expect(AppSelfText.tabBarMarkers.contains(AppSelfText.tabBarKey) && AppSelfText.marker.hasPrefix(AppSelfText.markerHead),
               "SQL 预筛的两个词各自是名字的首字 / 页签栏的一个词——否则 SQL 会把它挡掉")
        expect(AppSelfText.squash(" 智\t搜 \n设 置") == "智搜设置", "去空白:空格 / 制表符 / 换行都去掉")
        for sample in [peoplePage, "搜索 资料库 设置"] {
            let q = AppSelfText.squash(sample)
            expect(AppSelfText.isAppSelf(ocr: sample) && (q.contains(AppSelfText.markerHead) || q.contains(AppSelfText.tabBarKey)),
                   "判定为真的串一定过得了 SQL 预筛:\(sample)")
        }

        // 5. 批178(3 (36) 取证表:「人 火车」里还有一张照片详情页的截图——用户发我看的那张放大图):
        //    详情页是弹层,标题栏和页签栏都拍不到,靠页面里「我的标签(人名/主题,可用于搜索)」那一行认
        let detailPage = "5:44 拍摄日期：2018年6月24日 13:24 香港迪士尼乐园 大嶼山 尺寸:3,024 × 4,032 在「照片」App 中打开 我的标签(人名/主题,可用于搜索) 添加"
        expect(AppSelfText.isAppSelf(ocr: detailPage), "照片详情页的截图靠「我的标签」认出")
        expect(!AppSelfText.isAppSelf(ocr: "拍摄日期：2018年6月24日 在「照片」App 中打开"),
               "系统相册也会有的字(拍摄日期 / 在「照片」App 中打开)单独不算")
        expect(AppSelfText.sqlKeys == ["智", "资料库", "我的标签"],
               "SQL 预筛的词与 VectorStore 里的三支 LIKE 一致")
        for sample in [detailPage, peoplePage, "我的标签"] {
            expect(AppSelfText.isAppSelf(ocr: sample) && AppSelfText.passesSqlPrefilter(ocr: sample),
                   "判定为真的串一定过得了 SQL 预筛:\(sample.prefix(12))")
        }

        if failed.isEmpty {
            print("PASS: App 自身截图判定 \(passed) 项断言全部通过(真 OCR / 拆开的两个字 / 相近字不算 / 预筛词一致 / 页签栏三个词 / 详情页「我的标签」)")
        } else {
            print("FAIL: App 自身截图判定 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
