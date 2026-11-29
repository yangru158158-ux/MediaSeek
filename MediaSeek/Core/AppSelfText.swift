import Foundation

/// 批173:认「本 App 自己的截图」。只依赖 Foundation——Windows 本机 swiftc 与 ubuntu CI 能跑断言。
///
/// 3 (32) 装机(2026-11-29):用户为了把结果发给我看,截了搜索结果页的图;截图进相册后被当照片索引。
/// 结果页是「命中缩略图的拼贴」,对它自己那句里每个词的 SigLIP 分都比真照片高——「语义:人 火车」里
/// 两张结果页截图排到最前,还把「火车」的精选线(全库最高分 × 0.85)抬高,16 个候选掉出池,
/// 其中 5 张是车厢 / 站台上的真人照。用户定了:「这个 App 自己界面的截图,一律不算画面搜索结果,
/// 也不参与筛选」。
///
/// 判定只看 OCR 正文里读不读得出 App 的名字——搜索页标题栏的「智搜」(SearchView 的 navigationTitle),
/// 结果页 / 资料库 / 设置页顶上都有。排除在 VectorStore 里做(search / searchRelative / 标签牌),
/// 文字通道不动:搜图里的字还能找到它。
enum AppSelfText {
    /// App 的名字;App 改名时这里要跟着改
    static let marker = "智搜"
    /// SQL 预筛用的第一个字(LIKE '%…%',先把绝大多数行挡掉)
    static let markerHead = "智"

    /// 一行 OCR 正文是不是 App 自身的图:去掉所有空白再找 marker——Vision 会把两个字的标题
    /// 读成两行,或中间夹空格。调用方只传 OCR 正文(VectorStore.splitSpeech 的 ocr 段):
    /// 视频的语音转写里提到「智搜」不算
    static func isAppSelf(ocr: String) -> Bool {
        var squashed = ""
        squashed.reserveCapacity(ocr.count)
        for ch in ocr where !ch.isWhitespace { squashed.append(ch) }
        return squashed.contains(marker)
    }
}
