import Foundation

/// 批167:把一张图切成 rows×cols 块的整数几何。单独成文件、只依赖 Foundation,是为了本机能跑
/// 断言(TileProbe 依赖 CoreGraphics / Photos / CoreML,Windows 上编不了)。边缘除不尽的余数
/// 并进最后一行 / 列,块之间不留缝、不重叠。
enum TileGeometry {
    static let rows = 3
    static let cols = 3

    struct Rect: Equatable {
        var x: Int
        var y: Int
        var w: Int
        var h: Int
    }

    /// 按行优先返回 rows×cols 块(第 0 块在左上,第 r 行第 c 列的下标 = r × cols + c)。
    /// 宽或高比列数 / 行数还小(切不出每块至少 1 像素)时返回空数组,调用方按「不切」处理
    static func tiles(width: Int, height: Int,
                      rows: Int = TileGeometry.rows, cols: Int = TileGeometry.cols) -> [Rect] {
        var out: [Rect] = []
        guard rows >= 1, cols >= 1, width >= cols, height >= rows else { return out }
        let tileW = width / cols
        let tileH = height / rows
        for r in 0..<rows {
            for c in 0..<cols {
                let x = c * tileW
                let y = r * tileH
                out.append(Rect(x: x, y: y,
                                w: c == cols - 1 ? width - x : tileW,
                                h: r == rows - 1 ? height - y : tileH))
            }
        }
        return out
    }

    /// 一维分段(断言用):把 n 切成 k 段,返回每段的起点与长度——与 tiles 的行 / 列切法同一条式子
    static func spans(_ n: Int, _ k: Int) -> [(start: Int, length: Int)] {
        guard k >= 1, n >= k else { return [] }
        let base = n / k
        return (0..<k).map { i in
            let start = i * base
            return (start, i == k - 1 ? n - start : base)
        }
    }

    /// 各块分数里最高的那块(嵌图失败的空块不参与;全空返回 -1)。同分取靠前的块
    static func bestTile(_ scores: [Float?]) -> (index: Int, score: Float) {
        var best = -1
        var bestScore: Float = -1
        for (i, s) in scores.enumerated() {
            if let s, s > bestScore { best = i; bestScore = s }
        }
        return (best, bestScore)
    }

    /// 网格的一行文本:行内用空格、行间用 " / "(第 0 行在最上);嵌图失败的块与越界的位置记占位符。
    /// 分数的格式化由调用方给(真机用 String(format: "%.3f"),本机断言给纯字符串拼法)
    static func gridText(_ scores: [Float?], rows: Int = TileGeometry.rows, cols: Int = TileGeometry.cols,
                         format: (Float) -> String, placeholder: String = "-") -> String {
        var lines: [String] = []
        for r in 0..<rows {
            var cells: [String] = []
            for c in 0..<cols {
                let i = r * cols + c
                if i < scores.count, let s = scores[i] { cells.append(format(s)) } else { cells.append(placeholder) }
            }
            lines.append(cells.joined(separator: " "))
        }
        return lines.joined(separator: " / ")
    }
}
