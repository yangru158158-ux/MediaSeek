import Foundation

/// 照片进哪个组(批186;只依赖 Foundation,本机与 CI 直接跑断言)。
/// 归组完成时对每张有脸的照片裁决一次,PeopleView 只按结果分桶——判断本身在这里,
/// 用户 2026-11-30「你的代码可以更严密一点吗」之后把这段从视图里抽出来,每种情形都有断言。
enum PeopleRouting {

    enum Bucket: Equatable {
        /// 有名字的人物(可以不止一个)的合影:「A」「A × B」
        case combo
        /// 有名字的人物 + 认不出 / 没名字的同行脸:「A 与其他人」
        case others
        /// 没有任何够得上「人物」的脸:「不确定人物」
        case unknown
        /// 照片里只有没名字的人物、且不止一个:统一的「未命名人物的合影」
        case unnamedTogether
    }

    struct Decision: Equatable {
        /// 这张照片的主角(有名字的人物)簇号;进 unknown / unnamedTogether 时为空
        var key: Set<Int>
        var bucket: Bucket
        /// 照片里有没有没名字的人物(库存的脸 / 现场补认出来的)
        var withUnnamed: Bool
    }

    /// - Parameters:
    ///   - stored: 照片里在人物簇里的脸所属的簇(库存)
    ///   - recovered: 现场补认出来的人物簇;nil = 这张照片没做补认
    ///   - reason: 补认理由码;4 = 纯单人确认(只按现场认出的主角路由)
    ///   - unexplained: 认不出的主角级同行脸张数
    ///   - persons: 够得上「人物」的簇
    ///   - named: 有名字的人物簇
    static func decide(stored: Set<Int>, recovered: Set<Int>?, reason: Int?, unexplained: Int,
                       persons: Set<Int>, named: Set<Int>) -> Decision {
        let libKey = stored.intersection(persons)
        var key = libKey
        if let recovered {
            key.formUnion(recovered)
            // 纯单人确认剥离(第二十六批):reason=4 时入库期存下的远景/幻影脸簇资格一律不认,
            // 照片只按现场复检认出的主角路由
            if reason == 4, !recovered.isEmpty { key = recovered }
        }
        let unexplainedFaces = unexplained >= 1
        let namedKey = key.intersection(named)
        if !namedKey.isEmpty {
            // 批185:照片里有有名字的人物时,没名字的人物算「其他人」,不再各自拆出「A × 未命名#n」
            let withUnnamed = !key.subtracting(named).isEmpty
            return Decision(key: namedKey, bucket: (unexplainedFaces || withUnnamed) ? .others : .combo,
                            withUnnamed: withUnnamed)
        }
        if key.isEmpty {
            return Decision(key: [], bucket: .unknown, withUnnamed: false)
        }
        // 批186:照片里只有没名字的人物——一个人的照片仍归他自己的组(方便用户看了再命名);
        // 不止一个人时不再两两组合出「未命名#a × 未命名#b」的零碎小组,统一进一组
        if key.count >= 2 {
            return Decision(key: [], bucket: .unnamedTogether, withUnnamed: true)
        }
        return Decision(key: key, bucket: unexplainedFaces ? .others : .combo, withUnnamed: false)
    }

    /// 亲手指定的名字优先(批195;用户 2026-11-30 夜:「不可能靠人脸识别正确划分、只能我手动」):
    /// 照片上带着用户亲手打的人物名字(key = 这些人物簇)——归组时不再看人脸识别认出了谁。
    /// 一个名字 → 他的组;不止一个 → 这些人的合影组。
    /// 批199(用户 2026-12-01:「我已经命名刚出生的球球,而且选择了全部相片,你就该取消这个组,把所有人物合并到刚出生的球球」):
    /// 亲手打了一个名字的照片**一律进他的组**,不再因为「还有认不出的同行脸」拆进「与其他人」——
    /// 用户说了这几张是谁就是谁(医院里球球 + 医生护士那 4 张,他全选点名「刚出生的球球」,却落回了「刚出生的球球 与其他人」)。
    /// 自动认出来的「与其他人」照旧不动(「其他人可能认错,杨如 / 程玉婷的侧脸出现时就被当成其他人」,所以不能自动并进本人组)。
    /// `unexplained` 留着是调用方顺手传的,这里不再用。key 为空不该走到这里,按「不确定人物」
    static func byManualTags(key: Set<Int>, unexplained: Int) -> Decision {
        guard !key.isEmpty else { return Decision(key: [], bucket: .unknown, withUnnamed: false) }
        return Decision(key: key, bucket: .combo, withUnnamed: false)
    }
}
