import Foundation

// 批178:裸搜多词合并(且 → 视频 → 尾巴照片 → 文字)时显示分的算法断言——Windows 本机 swiftc 可跑。
// 用户 2026-11-29 看了三句的取证数据后定了「做吧」;数字取自 3 (35) / 3 (36) 取证表里的真实读数。

@main
enum BareMergeScaleTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    private static func close(_ a: Float, _ b: Float) -> Bool { abs(a - b) < 0.0005 }

    private static func close(_ xs: [Float], _ ys: [Float]) -> Bool {
        xs.count == ys.count && zip(xs, ys).allSatisfy { close($0, $1) }
    }

    static func main() {
        // 1. 拉直:最高 = top,组内相对比例不变
        let r = BareMergeScale.rescale([0.17, 0.17, 0.16, 0.15], top: 1.0)
        expect(close(r, [1.0, 1.0, 0.9412, 0.8824]), "且的那份拉到最高 100%,其余按比例(实际 \(r))")
        expect(close(BareMergeScale.rescale([0.17, 0.15], top: 0.5), [0.5, 0.4412]), "top 不是 1 时同样按比例压到 top 以下")
        // 2. 空组 / 零分 / top 不为正:原样返回,不出负数或 NaN
        expect(BareMergeScale.rescale([], top: 1.0).isEmpty, "空组原样")
        expect(BareMergeScale.rescale([0, 0], top: 1.0) == [0, 0] && BareMergeScale.rescale([0.2, 0.1], top: 0) == [0.2, 0.1],
               "最高分 ≤ 0 或 top ≤ 0 时原样")
        // 3. 下一组的最高分
        expect(BareMergeScale.nextTop(previousMin: nil) == 1.0 && close(BareMergeScale.nextTop(previousMin: 0.8), 0.72)
               && BareMergeScale.nextTop(previousMin: 0) == 1.0,
               "上一组最低分 × 0.9;上一组为空(或 0)就是 1.0")

        // 4. 整条链(人 火车的读数):且 18 张(拉到 100%)→ 视频 3 条 → 尾巴 3 张 → 文字 3 张
        //    每组都排在前一组后面、组内顺序不变、全部 > 0
        let head = BareMergeScale.rescale([Float](repeating: 0.12, count: 18), top: BareMergeScale.nextTop(previousMin: nil))
        let videos = BareMergeScale.rescale([3, 3, 2], top: BareMergeScale.nextTop(previousMin: head.min()))
        let afterVideos = min(head.min() ?? 1, videos.min() ?? 1)
        let tail = BareMergeScale.rescale([0.92, 0.87, 0.86], top: BareMergeScale.nextTop(previousMin: afterVideos))
        let text = BareMergeScale.rescale([1.0, 0.9, 0.8], top: BareMergeScale.nextTop(previousMin: tail.min()))
        let all = head + videos + tail + text
        expect(head.first == 1.0 && close(videos, [0.9, 0.9, 0.6]) && close(tail, [0.54, 0.5107, 0.5048]),
               "且 100% → 视频最高 90% → 尾巴最高 54%(实际 \(videos) / \(tail))")
        expect(zip(all, all.dropFirst()).allSatisfy { $0.0 >= $0.1 } && all.allSatisfy { $0 > 0 },
               "整条链从高到低(允许相等)、全部为正")
        expect(close(text, [0.4543, 0.4089, 0.3634]), "文字压在尾巴之下(实际 \(text))")

        // 5. 且为空(汽车 海滩 那种只有补充项时):第一组从 100% 起
        let noHead = BareMergeScale.rescale([0.55, 0.55, 0.52], top: BareMergeScale.nextTop(previousMin: nil))
        expect(close(noHead, [1.0, 1.0, 0.9455]), "没有「且」时第一组就是 100%(实际 \(noHead))")

        if failed.isEmpty {
            print("PASS: 裸搜合并显示分 \(passed) 项断言全部通过(拉直 / 空组 / 下一组上限 / 整条链 / 且为空)")
        } else {
            print("FAIL: 裸搜合并显示分 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
