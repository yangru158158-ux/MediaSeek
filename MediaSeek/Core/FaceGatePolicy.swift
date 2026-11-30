import Foundation

/// 批183(用户 2026-11-30「好的按你主意做」):人脸入库闸门的唯一出处,以及闸门放宽后「一次性补检」的开关。
/// 只依赖 Foundation(Windows 本机 swiftc 可测)。FaceKit.detect 的默认参数、归组取证的抽检
/// (FaceKit.gateProbe)、IndexingCoordinator 的一次性补检都从这里取值——改线只改这一处。
///
/// 依据 = 用户相册的取证(3 (43),2026-11-30 11:11「重新归组」):
/// - 苹果的牌写着「有人」的照片 5037 张,库里只有 1577 张存了脸,3469 张(69%)一张脸都没有;
/// - 归组阶段几乎不丢(1862 张脸里 63 张不在任何簇),大头在入库;
/// - 抽检 200 张零脸照片重新检测:125 张能检出脸,过了小脸关与姿态关的 58 张脸里 50 张被质量分(<0.35)挡掉,
///   质量分多在 0.20~0.35(普通生活照的正常水平);苹果给的偏转角只有 0 / ±45 / ±90 三档,「45」那一档
///   原先被 45° 线整档卡掉。
/// 旧值:质量分 0.35、偏转 45°(154 批为「打印脸巨簇」立的;代价是 69% 的生活照进不了库)。
/// 打印脸 / 截图小头像的防护仍在:归组的逐脸核验(verifyFloor)与簇内内聚守卫(coherenceFloor)没动。
enum FaceGatePolicy {
    /// 入库三道闸门:小脸(外接框宽 < minFacePx)、姿态(|yaw| > maxYawDeg)、质量分(< minQuality)
    static let minFacePx = 64
    static let minQuality: Float = 0.25
    static let maxYawDeg: Double = 60
    /// 归组补认时「只有关键点检测器看见、数人头检测器没看见」的脸要过的质量线(批193 把它从 FaceKit.detectUnion 里
    /// 写死的 0.35 挪到这里)。这类脸大多是树皮 / 纹理上的幻觉拟合(第二十五批),所以**故意比入库线 `minQuality` 严**——
    /// 批183 放宽入库线时这里不跟着放;那边注释里原先写的「与 detect 同规」不再成立,以后要看这条线来这里
    static let landmarkOnlyMinQuality: Float = 0.35

    /// 闸门版本:上面的值一改就改它。库里记着「已按哪个版本补检过」(UserDefaults 的 backfillVersionKey),
    /// 不等于当前版本 → 下一次同步先把被旧闸门挡掉的照片清掉 face_done 记账、卷回人脸补全队列(一次性)
    static let version = "g2-q25-y60"
    static let backfillVersionKey = "faceGateBackfillVersion"

    /// 要不要做一次性补检:全量重建不做(本来就全部重做);没装人脸模型不做;记账版本与当前不同才做
    static func backfillDue(doneVersion: String?, forceAll: Bool, hasFaceEmbedder: Bool) -> Bool {
        !forceAll && hasFaceEmbedder && doneVersion != version
    }
}
