import Foundation

// 批183:人脸入库闸门(FaceGatePolicy)与「一次性补检」开关的确定性断言——Windows 本机 swiftc 可跑。
// 用户 2026-11-30:「好的按你主意做」(A 入库放宽 + 补检 / B 核验线 / C 定向取证)。
// 依据 = 3 (43) 取证:牌上写有人的照片 5037 张里 3469 张(69%)一张脸都没存;抽检 200 张零脸照片,
// 过了小脸关与姿态关的 58 张脸里 50 张被质量分(<0.35)挡掉,质量分多在 0.20~0.35。

@main
enum FaceGatePolicyTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    static func main() {
        // 1. 三道闸门的新值(旧值 0.35 / 45°)
        expect(FaceGatePolicy.minFacePx == 64 && FaceGatePolicy.minQuality == 0.25 && FaceGatePolicy.maxYawDeg == 60,
               "闸门:小脸 64px 不变、质量分 0.35→0.25、偏转 45°→60°")
        expect(FaceGatePolicy.version == "g2-q25-y60" && FaceGatePolicy.backfillVersionKey == "faceGateBackfillVersion",
               "闸门版本串与记账键(改线必须改版本串,否则装机不会补检)")

        // 2. 一次性补检的开关:四个条件各管一头
        expect(FaceGatePolicy.backfillDue(doneVersion: nil, forceAll: false, hasFaceEmbedder: true),
               "从没补检过(记账为空)→ 要做")
        expect(FaceGatePolicy.backfillDue(doneVersion: "g1", forceAll: false, hasFaceEmbedder: true),
               "记的是旧版本 → 要做")
        expect(!FaceGatePolicy.backfillDue(doneVersion: FaceGatePolicy.version, forceAll: false, hasFaceEmbedder: true),
               "已按当前版本补检过 → 不做(只做一次)")
        expect(!FaceGatePolicy.backfillDue(doneVersion: nil, forceAll: true, hasFaceEmbedder: true),
               "全量重建不做(本来就全部重做)")
        expect(!FaceGatePolicy.backfillDue(doneVersion: nil, forceAll: false, hasFaceEmbedder: false),
               "没装人脸模型不做(装上后下一轮同步再补)")
        // 批193:补认时「只有关键点检测器看见」的脸另有质量线,故意比入库线严(幻觉脸多),不跟着入库线放宽
        expect(FaceGatePolicy.landmarkOnlyMinQuality == 0.35 && FaceGatePolicy.landmarkOnlyMinQuality > FaceGatePolicy.minQuality,
               "补认的关键点单路质量线单独一条,比入库线严")

        if failed.isEmpty {
            print("PASS: 人脸入库闸门 \(passed) 项断言全部通过(三道闸门新值 / 版本串 / 一次性补检开关的四个条件)")
        } else {
            print("FAIL: 人脸入库闸门 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
