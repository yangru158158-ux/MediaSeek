import Foundation

/// 批172:「精确∩语义」形态里 SigLIP 词的卡线(用户 2026-11-29:「人与火车最明显的错误就是排最前面的
/// 两张,没有什么价值的结果,可以修的掉吗?」)。
///
/// 背景:语义:多词里一个词靠硬证据(牌 / 命名)、另一个词靠图片模型时,图片模型那个词原先只要 ≥ 地板
/// (0.08×gate)就算(批114 的设计,为的是「阳光 沙滩」那 17 张)——大池子里放进的全是弱命中
/// (3 (30) 装机:身份证 杨如 池 650 → 165,鱼 花 池 44 → 28)。3 (31) 取证版按显示顺序逐张记了
/// 「相对分 z」(这个词在该照片自己的 66 个参照分里有多突出),用户按序号给了裁决,对出来的规律:
/// 每句里对的和错的在 z 上都分得开,**但线随词变**:
/// - 身份证 / 鱼:全库有几十张 z ≥ 2.9 的真命中(66 / 38)= 模型认得清;身份证 杨如 用户说对的
///   前 20 张 z ≥ 2.2、错的(本人、没有证件)≤ 1.5;鱼 花 28 张全 < 1(应为 0)。
/// - 人 / 江:全库一张 z ≥ 2.9 的都没有(参照词里有 女人 / 男人 / 人群 / 河流 / 湖 这些近亲,z 天然压低)
///   = 说不清;人 火车 对的 ≥ 1.1、错的 ≤ 0.9(证件打印页 / App 截图 / 没人的铁轨站台);
///   桥 江 去 15 留 136(牌坊那张 z 2.0 留下,分不开)。
/// 所以先按「全库 z ≥ 2.9 的命中数」把词分成认得清 / 说不清,再各用一条线。阈值与两条线都是用这四个词
/// 定的(66 / 38 / 0 / 0;对的最低 2.2 / 2.2 / 1.1,错的最高 1.5 / 0.8 / 0.9)——「人」那句余量很薄;
/// 阳光 这类气氛词没量过(多半 N_z = 0 → 走 1.0 线)。改这里之前先拿装机日志的「交集卡线」行对一遍。
enum SiglipWordGate {
    /// 全库「z ≥ relativeZ」的命中数达到它 = 模型认得清这个词
    static let trustedZCountLine = 10
    /// 认得清的词:池内命中要这么突出才算
    static let hardLine: Float = 2.0
    /// 说不清的词:有一点突出就算
    static let softLine: Float = 1.0

    static func isHard(trustedCount: Int) -> Bool { trustedCount >= trustedZCountLine }

    static func line(trustedCount: Int) -> Float { isHard(trustedCount: trustedCount) ? hardLine : softLine }

    /// 池内一张命中过没过
    static func passes(z: Float, trustedCount: Int) -> Bool { z >= line(trustedCount: trustedCount) }
}
