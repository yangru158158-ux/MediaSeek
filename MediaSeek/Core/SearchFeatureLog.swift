import Foundation

/// 批175:搜索取证表的行格式与落盘——只依赖 Foundation(Windows 本机 swiftc / ubuntu CI 可测)。
///
/// 用户 2026-11-29 晚(装 3 (34) 后):「裸搜 27、语义: 227、原生语义: 353,我无法区别哪一种模式更正确,
/// 基本它们有沙滩,都是白天……或许你需要加更多调试信息,我多测试一些词汇语句,才能确定哪种模式最好」。
/// 同一句话的三种写法差在哪,靠肉眼在几百张里比不出来。这张表把每次全局多词搜索的每个结果
/// (显示顺序)连同各词的 SigLIP 绝对分、相对分 z、牌面、证据标签记下来,追加到
/// 「文件」App → 我的 iPhone → 智搜 → 搜索取证.tsv;离线就能算各模式的交集与差集、差在哪一项
/// 分数上。只记录,不改任何结果。
enum SearchFeatureRow {
    /// 制表符与换行不能进字段
    static func clean(_ field: String) -> String {
        field.replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    /// 一个词在该结果上的「绝对分/相对分 z」;缺哪一项哪一项写 -
    static func feature(_ term: String, abs: Float?, z: Float?) -> String {
        let a = abs.map { String(format: "%.3f", $0) } ?? "-"
        let zz = z.map { String(format: "%.1f", $0) } ?? "-"
        return "\(term)=\(a)/\(zz)"
    }

    /// 牌面只留前 limit 个标签(Vision 的牌是 "people, adult, sky" 这样逗号分隔的串)
    static func plateHead(_ plate: String, limit: Int) -> String {
        plate.components(separatedBy: ", ").filter { !$0.isEmpty }.prefix(limit).joined(separator: ",")
    }

    /// 显示分(第一名的融合分算 100)写成百分数
    static func percent(_ score: Float) -> String {
        String(format: "%.0f", score * 100)
    }

    static let header = ["sid", "rank", "mode", "query", "n", "kind", "ref", "disp",
                         "features", "plates", "title"].joined(separator: "\t") + "\n"

    static func row(sid: String, rank: Int, mode: String, query: String, n: Int, kind: String,
                    ref: String, disp: String, features: String, plates: String, title: String) -> String {
        [sid, String(rank), mode, query, String(n), kind, ref, disp, features, plates, title]
            .map(clean).joined(separator: "\t")
    }
}

/// 取证表的落盘:整块一次追加(串行队列,多路并发搜索也不会交错);
/// 超过 maxBytes 不再追加(防极端长测把磁盘写满)——要重新开始记,删掉文件即可
final class SearchFeatureLog: @unchecked Sendable {
    static let shared = SearchFeatureLog()
    static let maxBytes = 20_000_000
    static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("搜索取证.tsv")
    private let ioQueue = DispatchQueue(label: "mediaseek.searchfeaturelog.io", qos: .utility)

    func append(_ block: String) {
        ioQueue.async {
            let u = Self.url
            if !FileManager.default.fileExists(atPath: u.path) {
                try? SearchFeatureRow.header.data(using: .utf8)?.write(to: u)
            }
            if let sz = try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int,
               sz > Self.maxBytes {
                return
            }
            guard let data = block.data(using: .utf8),
                  let handle = FileHandle(forWritingAtPath: u.path) else { return }
            handle.seekToEndOfFile()
            handle.write(data)
            handle.closeFile()
        }
    }
}
