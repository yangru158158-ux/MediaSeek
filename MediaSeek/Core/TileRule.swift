import Foundation

/// 批170:语义:多词里的截图复核规则。用户 2026-11-29 在做法 A / B 里选了 B(「还是 b」):建索引时给每张
/// 截图算好 3×3 块向量(IndexingCoordinator 截图分块相位,存 photoTile 行),搜索时查——有块记录的截图,
/// 每个「只靠精选进来」的词(没有牌 / 命名硬证据)都要有一块过线,不过的不进交集。
///
/// 线从哪来(三轮取证,TestFlight 3 (27) / 3 (28) / 3 (29),块向量与本相位同一条链路:
/// 1536 取图 → 3×3 → 空白块跳过 → 320 降采样 → SigLIP so400m 图像塔 → 归一化点积):
/// - 「汽车」最高块:真汽车照片 0.148 / 0.152 / 0.167,有汽车缩略图的截图 0.143;
///   没有汽车但带字的截图 0.123 / 0.127,鹈鹕骑自行车的插画 0.121,真海滩 / 真自行车照片 ≤ 0.109
///   → 线 0.135(上下各留 0.008 / 0.008)。「车辆」同档:0.146~0.161 对 ≤ 0.126 → 0.135。
/// - 「自行车」最高块:鹈鹕那块 0.170、真自行车照片 0.150;没有自行车的截图 ≤ 0.134 → 线 0.145。
///   用户口径「鹈鹕骑自行车就是车啦」——搜「汽车」时自行车算车;vehicle / 车辆都不认它(0.099 / 0.125),
///   只有直接问「自行车」才行。
/// - 「海滩」最高块:有海滩 / 海面的截图 0.137~0.147,文字页截图 0.123 → 线 0.13。
///   真海滩照片的块只有 0.131 / 0.135——所以**复核只对截图做**(真照片没有块记录,搜不到 photoTile 行)。
/// - 不做的事:「30 个以『车』结尾的词任一过线」——截图块对很多词都有 0.13~0.15 的底(无汽车截图对
///   「跑车」0.146、旅游截图对「购物车」0.153,而真跑车照片对「跑车」也只有 0.149),问的词越多噪声越高。
///   只有量过线的词才进表;不在表里的词不验。
/// 改这张表前先拿装机日志块分数对一遍;余量只有 0.01~0.02,别凭感觉挪线。
enum TileRule {
    /// 一个族成员:提示语原文(走 QueryUnderstanding.nativeSiglipQuery)与它的线
    struct Member: Equatable {
        let prompt: String
        let line: Float
    }

    /// 词 → 族成员(任一成员的最高块 ≥ 它自己的线即过)。只有表里的词会被验
    static let table: [String: [Member]] = [
        "汽车": [Member(prompt: "汽车", line: 0.135),
                Member(prompt: "车辆", line: 0.135),
                Member(prompt: "自行车", line: 0.145)],
        "海滩": [Member(prompt: "海滩", line: 0.13)],
    ]

    static func members(for word: String) -> [Member]? { table[word] }

    /// 某个词过没过。best = 各提示语的最高块分数(查不到的提示语不在字典里 = 0 分处理)。
    /// 返回 (过没过, 明细文本);词不在表里返回 nil(= 不验)
    static func verdict(word: String, best: [String: Float]) -> (passed: Bool, detail: String)? {
        guard let ms = table[word] else { return nil }
        var passed = false
        var parts: [String] = []
        for m in ms {
            let score = best[m.prompt] ?? 0
            let ok = score >= m.line
            if ok { passed = true }
            parts.append("\(m.prompt) \(String(format: "%.3f", Double(score)))\(ok ? "✓" : "✗")")
        }
        return (passed, parts.joined(separator: " "))
    }
}
