import Foundation

/// 批178:不带前缀的多词搜索合并「且」与补充结果时的显示分算法——只依赖 Foundation(本机 swiftc / ubuntu CI 可测)。
///
/// 用户 2026-11-29 看了三句的取证数据后定了(「做吧」):裸搜多词 =
///   ①「且」的结果在前(与「语义:」前缀同一套算法)
///   ②视频(帧的牌命中任一画面词,或整句很像的视频帧)
///   ③「整句很像、且每个画面词都过得了自己那条线」的照片
///   ④文字命中。
/// 四组按顺序排,显示分(第一名 100%)跟着压:每组的最高分 = 上一组最低分的 stepDown,组内保持原来的相对比例。
enum BareMergeScale {
    static let stepDown: Float = 0.9

    /// 一组的分数拉直到最高 = top(保持相对比例)。空组、最高分 ≤ 0 或 top ≤ 0 时原样返回
    static func rescale(_ scores: [Float], top: Float) -> [Float] {
        guard let highest = scores.max(), highest > 0, top > 0 else { return scores }
        return scores.map { top * $0 / highest }
    }

    /// 下一组的最高分:上一组的最低分 × stepDown;上一组为空(传 nil)或最低分 ≤ 0 就是 1.0
    static func nextTop(previousMin: Float?) -> Float {
        guard let previousMin, previousMin > 0 else { return 1.0 }
        return previousMin * stepDown
    }
}
