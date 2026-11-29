import Foundation

/// 批175:搜索取证表的行格式与落盘——只依赖 Foundation(Windows 本机 swiftc / ubuntu CI 可测)。
///
/// 用户 2026-11-29 晚(装 3 (34) 后):「裸搜 27、语义: 227、原生语义: 353,我无法区别哪一种模式更正确,
/// 基本它们有沙滩,都是白天……或许你需要加更多调试信息,我多测试一些词汇语句,才能确定哪种模式最好」。
/// 同一句话的三种写法差在哪,靠肉眼在几百张里比不出来。这张表把每次全局多词搜索的每个结果
/// (显示顺序)连同各词的 SigLIP 绝对分、相对分 z、牌面、证据标签、OCR 开头记下来,追加到
/// 「文件」App → 我的 iPhone → 智搜 → 搜索取证.tsv;离线就能算各模式的交集与差集、差在哪一项
/// 分数上。只记录,不改任何结果。
///
/// 批176 两处(第一份取证表的教训):
/// - 一次搜索几百行、文件只往后追加,而用户是把它当聊天附件发的——64KB 就被截断,第二次发来的
///   还是开头那三段。现在:每次搜索前 featureRowLimit 名写整行,后面的只记标识(汇总行);
///   文件快满(maxBytes)就把旧的挪成「搜索取证-<时间>.tsv」(最多留 3 份),当前文件始终发得动。
/// - 加一列 OCR 开头:截图是什么页面、为什么被(没被)认成 App 自身,离线也看得到。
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
                         "features", "plates", "title", "ocr"].joined(separator: "\t") + "\n"

    static func row(sid: String, rank: Int, mode: String, query: String, n: Int, kind: String,
                    ref: String, disp: String, features: String, plates: String, title: String,
                    ocr: String) -> String {
        [sid, String(rank), mode, query, String(n), kind, ref, disp, features, plates, title, ocr]
            .map(clean).joined(separator: "\t")
    }

    /// 汇总行:第 from 名以后的结果只记标识(逗号分隔),一行一类(kind = photoRefs / videoRefs),
    /// rank 一栏写「61+」;其余列空着,列数不变
    static func bulkRow(sid: String, from: Int, mode: String, query: String, n: Int,
                        kind: String, refs: [String]) -> String {
        [sid, "\(max(from, 1))+", mode, query, String(n), kind, refs.joined(separator: ","),
         "", "", "", "", ""].map(clean).joined(separator: "\t")
    }
}

/// 取证表的落盘:整块一次追加(串行队列,多路并发搜索也不会交错);
/// 当前文件快满就挪走旧的(最多留 rotatedKeep 份),所以当前文件始终装得进聊天附件。
/// 要立刻重新开始记,删掉文件即可
final class SearchFeatureLog: @unchecked Sendable {
    static let shared = SearchFeatureLog()
    /// 当前文件的上限:聊天附件 64KB 截断(3 (35) 实测 65,536 字),留出一块的余量
    static let maxBytes = 30_000
    static let rotatedKeep = 3
    static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("搜索取证.tsv")
    private let ioQueue = DispatchQueue(label: "mediaseek.searchfeaturelog.io", qos: .utility)

    func append(_ block: String) {
        ioQueue.async {
            let u = Self.url
            guard let data = block.data(using: .utf8) else { return }
            if let sz = try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int,
               sz + data.count > Self.maxBytes {
                Self.rotate(u)
            }
            if !FileManager.default.fileExists(atPath: u.path) {
                try? SearchFeatureRow.header.data(using: .utf8)?.write(to: u)
            }
            guard let handle = FileHandle(forWritingAtPath: u.path) else { return }
            handle.seekToEndOfFile()
            handle.write(data)
            handle.closeFile()
        }
    }

    /// 把当前文件挪成「搜索取证-<时间戳>.tsv」;旧的只留 rotatedKeep 份,再早的删掉
    private static func rotate(_ u: URL) {
        let fm = FileManager.default
        let dir = u.deletingLastPathComponent()
        let stamp = Int64(Date().timeIntervalSince1970)
        try? fm.moveItem(at: u, to: dir.appendingPathComponent("搜索取证-\(stamp).tsv"))
        let archived = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix("搜索取证-") && $0.hasSuffix(".tsv") }.sorted()
        for name in archived.dropLast(rotatedKeep) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}
