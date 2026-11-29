import Foundation

/// 批173:认「本 App 自己的截图」。只依赖 Foundation——Windows 本机 swiftc 与 ubuntu CI 能跑断言。
///
/// 3 (32) 装机(2026-11-29):用户为了把结果发给我看,截了搜索结果页的图;截图进相册后被当照片索引。
/// 结果页是「命中缩略图的拼贴」,对它自己那句里每个词的 SigLIP 分都比真照片高——「语义:人 火车」里
/// 两张结果页截图排到最前,还把「火车」的精选线(全库最高分 × 0.85)抬高,16 个候选掉出池,
/// 其中 5 张是车厢 / 站台上的真人照。用户定了:「这个 App 自己界面的截图,一律不算画面搜索结果,
/// 也不参与筛选」。
///
/// 判定看 OCR 正文里读不读得出本 App 界面的固定文字(去空白后找):
/// - 搜索页标题栏的「智搜」(SearchView 的 navigationTitle);
/// - 每页底部页签栏的「搜索」「资料库」「设置」三个都在(RootView 的 TabView)——批176 补:
///   3 (35) 装机裸搜「人 火车」第一名是「人物归组」页的截图,那一页标题是「人物归组」不是「智搜」,
///   只认「智搜」就漏了(资料库 / 人物归组 / 设置页同理);
/// - 照片详情页(弹层)里的「我的标签」——批178 补,那一页标题栏和页签栏都拍不到。
/// 排除在 VectorStore 里做(search / searchRelative / 标签牌);文字通道自批177 起也不进(「文字:」前缀除外)。
enum AppSelfText {
    /// App 的名字;App 改名时这里要跟着改
    static let marker = "智搜"
    /// SQL 预筛用的第一个字(LIKE '%…%',先把绝大多数行挡掉)
    static let markerHead = "智"
    /// 底部页签栏的三个标签,三个都读到才算(App 改页签名时这里要跟着改)
    static let tabBarMarkers = ["搜索", "资料库", "设置"]
    /// 页签栏三个词里最少见的一个,SQL 预筛用
    static let tabBarKey = "资料库"
    /// 照片详情页(批178 补:3 (36) 取证表里「人 火车」还有一张它的截图——用户发我看的那张放大图)是一个
    /// 弹层,标题栏和页签栏都拍不到,只有页面里「我的标签(人名/主题,可用于搜索)」这一行(Components.swift)
    static let detailMarker = "我的标签"
    /// SQL 预筛用的词:命中任何一个才进 Swift 侧判定(三支 LIKE)
    static let sqlKeys = ["智", "资料库", "我的标签"]

    /// 一行 OCR 正文是不是 App 自身的图:去掉所有空白再找——Vision 会把两个字的标题读成两行,
    /// 或中间夹空格。调用方只传 OCR 正文(VectorStore.splitSpeech 的 ocr 段):视频的语音转写里
    /// 提到「智搜」不算
    static func isAppSelf(ocr: String) -> Bool {
        let squashed = squash(ocr)
        if squashed.contains(marker) || squashed.contains(detailMarker) { return true }
        return tabBarMarkers.allSatisfy { squashed.contains($0) }
    }

    /// 这行 OCR 能不能过 SQL 预筛(isAppSelf 为真的串一定能过——断言守着这一点)
    static func passesSqlPrefilter(ocr: String) -> Bool {
        let squashed = squash(ocr)
        return sqlKeys.contains { squashed.contains($0) }
    }

    /// 去掉所有空白(空格 / 换行 / 制表符 / 全角空格……)
    static func squash(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text where !ch.isWhitespace { out.append(ch) }
        return out
    }
}
