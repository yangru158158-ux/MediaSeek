import Foundation

/// 批167:把一张图切成 rows×cols 块的整数几何。单独成文件、只依赖 Foundation,是为了本机能跑
/// 断言(索引端的分块相位依赖 CoreGraphics / Photos / CoreML,Windows 上编不了)。边缘除不尽的余数
/// 并进最后一行 / 列,块之间不留缝、不重叠。
enum TileGeometry {
    static let rows = 3
    static let cols = 3
    /// 块送进图像塔前降采样到的边长(与索引时整图的降采样同尺寸:IndexingCoordinator.downscaled(to: 320))
    static let tileSide = 320
    /// 取图上限(像素):块要够 320 用,1536 够了——批167~169 三轮取证与线表都是在这条链路上量的,别改
    static let loadMaxPixel: Int = 1536
    /// 空白判定用的小缓冲边长
    static let probeSide = 16
    /// 分块算法版本:块数 / 取图上限 / 降采样 / 空白判定任一改了就加一——planLibrarySync 见到库里记的
    /// 版本不同,清掉全部块行,下一轮同步按「没有记账行」全量重算(旧块向量与新线表不可比)
    static let algoVersion = 1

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
    /// 分数的格式化由调用方给(真机用 String(format: "%.3f"),本机断言给纯字符串拼法)。
    /// blank(i) 为真的块记「空」(批168:空白块不嵌图——3 (27) 实测纯白块对任何词都是 0.040)
    static func gridText(_ scores: [Float?], rows: Int = TileGeometry.rows, cols: Int = TileGeometry.cols,
                         blank: [Bool] = [], format: (Float) -> String,
                         placeholder: String = "-", blankText: String = "空") -> String {
        var lines: [String] = []
        for r in 0..<rows {
            var cells: [String] = []
            for c in 0..<cols {
                let i = r * cols + c
                if i < blank.count, blank[i] {
                    cells.append(blankText)
                } else if i < scores.count, let s = scores[i] {
                    cells.append(format(s))
                } else {
                    cells.append(placeholder)
                }
            }
            lines.append(cells.joined(separator: " "))
        }
        return lines.joined(separator: " / ")
    }

    /// 「空白块」的线:小缓冲(每像素 RGBA 各 1 字节,0~255)三个颜色通道标准差的最大值低于它就算空白。
    /// 取 2.5 的依据:纯色 = 0;只差 1 级灰阶的缓冲 ≈ 0.03;128→135 的缓升 ≈ 2.29(算空白,肉眼也是一片);
    /// 16 像素宽的一条品红线压在白底上 ≈ 31.6(不算);黑白棋盘 127.5(不算)。
    /// 3 (27) 实测纯白块对任何词都是 0.040,嵌了也是白嵌
    static let blankStd: Float = 2.5

    /// 空白块判定(纯函数,本机可测):返回三通道标准差的最大值与是否空白。缓冲不是 4 的倍数按空白处理
    static func blankStats(_ rgba: [UInt8]) -> (maxStd: Float, isBlank: Bool) {
        guard rgba.count >= 4, rgba.count % 4 == 0 else { return (0, true) }
        let n = rgba.count / 4
        var sum = [Double](repeating: 0, count: 3)
        var sumsq = [Double](repeating: 0, count: 3)
        for p in 0..<n {
            for c in 0..<3 {
                let v = Double(rgba[p * 4 + c])
                sum[c] += v
                sumsq[c] += v * v
            }
        }
        var maxStd: Float = 0
        for c in 0..<3 {
            let mean = sum[c] / Double(n)
            let variance = sumsq[c] / Double(n) - mean * mean
            maxStd = max(maxStd, Float(max(0, variance).squareRoot()))
        }
        return (maxStd, maxStd < blankStd)
    }
}
