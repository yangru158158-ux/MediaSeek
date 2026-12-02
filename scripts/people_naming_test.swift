import Foundation

// 批184~186:人物起名收尾规则(PeopleNaming)的断言——Windows 本机 swiftc 可跑。
// 批184:没有锚时的兜底——同名只留照片最多的一组。
// 批185 / 186:用户亲自命名过的组记「锚」;**给几个组起同一个名字 = 它们是同一个人,保留并整簇合并**;
//   没有锚的同名认领者(自动补的 / 旧标签)只留照片多的。用户 2026-11-30 在 3 (46) 上:
//   给两组都起「刚出生的球球」(第二个命名把第一个顶掉了)、把 8 张那组改名「程玉婷」(锚没生效)。
// 数字取自取证:程玉婷主体 1640 张、真·汉堡 7 张、顶着「汉堡」的 8 张那组、刚出生的球球 13 / 15 张。
// 批193:去锚 / 改名搬锚按**完整照片集合**比对(以前按 60 个样本,大组里夹着的小锚碰不到 → 改名后小组名字丢了);
//   改名离开某个名字时顺手清残留标签(`residualTagRefs`:带着这个名字标签、却不属于改名后仍顶着这个名字的组)——
//   「汉堡」事故的换路复发:原主人改名走后,只是带着自动补的标签的那组成了唯一认领者,旧名字跳回错的组。

@main
enum PeopleNamingTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    static func main() {
        // ---- 批184:没有锚时的兜底规则 ----
        let two = PeopleNaming.keepLargestClaimOnly(names: [0: "程玉婷", 7: "程玉婷"], photoCounts: [0: 1640, 7: 28])
        expect(two.kept == [0: "程玉婷"] && two.dropped.count == 1 && two.dropped[0].cluster == 7, "兜底:1640 张的簇保留,28 张的改回未命名")
        let tie = PeopleNaming.keepLargestClaimOnly(names: [3: "甲", 1: "甲"], photoCounts: [3: 20, 1: 20])
        expect(tie.kept == [1: "甲"] && tie.dropped.map(\.cluster) == [3], "兜底:打平留簇号小的")
        let distinct = PeopleNaming.keepLargestClaimOnly(names: [0: "程玉婷", 1: "杨如"], photoCounts: [0: 1640, 1: 490])
        expect(distinct.kept == [0: "程玉婷", 1: "杨如"] && distinct.dropped.isEmpty, "兜底:名字各不相同全部保留")
        let blanks = PeopleNaming.keepLargestClaimOnly(names: [0: "", 2: "丁"], photoCounts: [0: 9, 2: 4])
        expect(blanks.kept == [2: "丁"] && blanks.dropped.isEmpty, "兜底:空名字忽略")

        // ---- 锚的样本与编解码 ----
        let big = (0..<1000).map { String(format: "L%04d", $0) }
        let sampled = PeopleNaming.sampleAnchor(big.reversed())
        expect(sampled.count == PeopleNaming.anchorSample && sampled.first == "L0000" && sampled.last == "L0999" && sampled == sampled.sorted(),
               "样本:1000 张抽 \(PeopleNaming.anchorSample) 张,首尾都留、有序")
        expect(sampled == PeopleNaming.sampleAnchor(big), "样本:与传入顺序无关,每次一样")
        let roundTrip = PeopleNaming.decodeAnchors(PeopleNaming.encodeAnchors(["汉堡": [["a", "b"]], "球球": [["c"], ["d", "e"]]]))
        expect(roundTrip == ["汉堡": [["a", "b"]], "球球": [["c"], ["d", "e"]]], "编解码:多份格式原样回来")
        // 批185 的单份格式([名字: [照片]])也要能读:每个名字包成一份
        let legacyData = try? JSONEncoder().encode(["汉堡": ["a", "b"], "程玉婷": ["c"]])
        expect(PeopleNaming.decodeAnchors(legacyData) == ["汉堡": [["a", "b"]], "程玉婷": [["c"]]], "编解码:兼容批185 的单份格式")
        expect(PeopleNaming.decodeAnchors(nil).isEmpty && PeopleNaming.decodeAnchors(Data([0xFF, 0x00, 0x7B])).isEmpty, "编解码:空数据 / 坏数据都当没有")
        expect(PeopleNaming.overlap(of: ["a", "b", "c"], in: ["b", "c", "d", "e"]) == 2, "重合数:数的是锚里落在簇照片集里的张数")

        // 记锚 / 去锚(纯函数):同一组重复命名替换、不越积越多;别的组再起同一个名字才加一份;去锚只去本组的
        let real = (1...7).map { "X\($0)" }          // 真·汉堡 7 张
        let other = (1...8).map { "Y\($0)" }         // 顶着「汉堡」的 8 张那组
        var anchors = PeopleNaming.upserted([:], name: "汉堡", refs: real)
        expect(anchors == ["汉堡": [real]], "记锚:第一份")
        anchors = PeopleNaming.upserted(anchors, name: "汉堡", refs: real + ["NEW1"])
        expect(anchors["汉堡"]?.count == 1 && anchors["汉堡"]?[0].contains("NEW1") == true, "记锚:同一组重复命名 → 替换那一份(不越积越多)")
        anchors = PeopleNaming.upserted(anchors, name: "汉堡", refs: other)
        expect(anchors["汉堡"]?.count == 2, "记锚:别的组也起这个名字 → 两份")
        let afterRemove = PeopleNaming.removed(anchors, name: "汉堡", of: real)
        expect(afterRemove["汉堡"]?.count == 1 && afterRemove["汉堡"]?[0] == other, "去锚:只去本组的那一份,别组的不动")
        let allGone = PeopleNaming.removed(anchors, name: "汉堡", of: real + other)
        expect(allGone["汉堡"] == nil, "去锚:这个名字下的锚都去光了 → 键也去掉")
        expect(PeopleNaming.removed(anchors, name: "汉堡", of: ["ZZZ"]) == anchors, "去锚:与哪一份都不重合 → 不动")
        expect(PeopleNaming.upserted([:], name: "", refs: real).isEmpty && PeopleNaming.upserted([:], name: "汉堡", refs: []).isEmpty, "记锚:空名字 / 空照片不记")
        expect(PeopleNaming.owns(Set(real), name: "汉堡", anchors: anchors) && !PeopleNaming.owns(["ZZ1", "ZZ2"], name: "汉堡", anchors: anchors),
               "是不是主人:盖住一份锚的一半以上才是")

        // ---- 同名裁决 ----
        // 汉堡:用户亲自给 7 张那组命名(锚),8 张那组只是带着旧的「汉堡」标签 → 名字归 7 张那组
        let burger = PeopleNaming.resolveNames(names: [13: "汉堡", 14: "汉堡"],
                                               photoSets: [13: Set(real), 14: Set(other)], anchors: ["汉堡": [real]])
        expect(burger.kept == [13: "汉堡"] && burger.dropped.map(\.cluster) == [14], "汉堡:锚的主人留着,8 张那组改回未命名")
        expect(burger.keepers == ["汉堡": [13]] && burger.reps == ["汉堡": 13] && burger.anchored == ["汉堡"], "汉堡:保留者 = 主人,代表 = 它")

        // 没有锚:兜底,照片多的留着,不整簇合并
        let noAnchor = PeopleNaming.resolveNames(names: [13: "汉堡", 14: "汉堡"],
                                                 photoSets: [13: Set(real), 14: Set(other)], anchors: [:])
        expect(noAnchor.kept == [14: "汉堡"] && noAnchor.keepers.isEmpty && noAnchor.anchored.isEmpty, "没有锚:兜底只留照片多的,不合并")

        // 程玉婷:主体 1640 张(早于锚存在,没有锚)+ 用户刚把 8 张那组改名「程玉婷」(锚)→ 都保留、整簇合并,代表是主体
        let bigSet = Set((1...1640).map { "P\($0)" })
        let wife = PeopleNaming.resolveNames(names: [0: "程玉婷", 29: "程玉婷", 27: "程玉婷"],
                                             photoSets: [0: bigSet, 29: Set(other), 27: Set(["q1", "q2", "q3", "q4", "q5", "q6", "q7", "q8", "q9"])],
                                             anchors: ["程玉婷": [other]])
        expect(wife.kept == [0: "程玉婷", 29: "程玉婷"], "程玉婷:主体与用户刚命名的小组都保留")
        expect(wife.dropped.map(\.cluster) == [27] && wife.keepers == ["程玉婷": [0, 29]] && wife.reps == ["程玉婷": 0],
               "程玉婷:只是带着旧标签的同伴改回未命名;合并时代表是主体")

        // 旧认领者不够大(照片数不到最大主人的 3 倍)就不保留——8 张 vs 7 张
        let smallLegacy = PeopleNaming.resolveNames(names: [13: "汉堡", 14: "汉堡"],
                                                    photoSets: [13: Set(real), 14: Set((1...8).map { "Y\($0)" })],
                                                    anchors: ["汉堡": [real]])
        expect(smallLegacy.kept == [13: "汉堡"] && smallLegacy.keepers == ["汉堡": [13]], "旧认领者不到主人的 3 倍:不保留")

        // 刚出生的球球:用户给两组都起了这个名字 → 都保留,整簇合并;代表是照片多的那组(打平留簇号小的)
        let babyA = (1...13).map { "A\($0)" }, babyB = (1...15).map { "B\($0)" }
        let baby = PeopleNaming.resolveNames(names: [8: "刚出生的球球", 26: "刚出生的球球"],
                                             photoSets: [8: Set(babyA), 26: Set(babyB)], anchors: ["刚出生的球球": [babyA, babyB]])
        expect(baby.kept == [8: "刚出生的球球", 26: "刚出生的球球"] && baby.dropped.isEmpty, "刚出生的球球:两组都保留")
        expect(baby.keepers == ["刚出生的球球": [8, 26]] && baby.reps == ["刚出生的球球": 26] && baby.anchored == ["刚出生的球球"],
               "刚出生的球球:整簇合并,代表是 15 张那组")
        let tieOwners = PeopleNaming.resolveNames(names: [9: "甲", 4: "甲"], photoSets: [9: ["a", "b"], 4: ["a", "b"]],
                                                  anchors: ["甲": [["a", "b"], ["a", "b"]]])
        expect(tieOwners.reps == ["甲": 4], "两个主人照片数打平:簇号小的当代表")

        // 只有一个认领者的名字原样保留、不合并;锚对不上的名字走兜底
        let single = PeopleNaming.resolveNames(names: [0: "程玉婷", 13: "汉堡"], photoSets: [0: bigSet, 13: Set(real)],
                                               anchors: ["程玉婷": [["ZZ1", "ZZ2"]], "汉堡": [real]])
        expect(single.kept == [0: "程玉婷", 13: "汉堡"] && single.keepers.isEmpty, "只有一个认领者:原样保留,不合并")
        let stale = PeopleNaming.resolveNames(names: [13: "汉堡", 14: "汉堡"], photoSets: [13: Set(real), 14: Set(other)],
                                              anchors: ["汉堡": [["Z1", "Z2", "Z3", "Z4"]]])
        expect(stale.kept == [14: "汉堡"] && stale.anchored.isEmpty, "锚对不上(与哪个簇都不重合):走兜底")

        // 与字典顺序无关
        let a = PeopleNaming.resolveNames(names: [14: "汉堡", 13: "汉堡"], photoSets: [14: Set(other), 13: Set(real)], anchors: ["汉堡": [real]])
        let b = PeopleNaming.resolveNames(names: [13: "汉堡", 14: "汉堡"], photoSets: [13: Set(real), 14: Set(other)], anchors: ["汉堡": [real]])
        expect(a.kept == b.kept && a.dropped.map(\.cluster) == b.dropped.map(\.cluster) && a.reps == b.reps, "两条路径:与字典顺序无关")
        let none = PeopleNaming.resolveNames(names: [:], photoSets: [:], anchors: ["汉堡": [real]])
        expect(none.kept.isEmpty && none.dropped.isEmpty && none.keepers.isEmpty && none.reps.isEmpty, "空输入:空输出")

        // ---- 批192:用户亲自命名的簇不看票数 ----
        // 「未命名#14」:这一组里 9 张(命名时打过标签),簇里另有 12 张和别的人合影(归在别人的组里,没打标签)
        // → 票选 9/21 过不了半,名字推不出来;锚记的是这 9 张
        let shown = (1...9).map { "S\($0)" }
        let hidden = (1...12).map { "H\($0)" }
        let all14 = Set(shown + hidden)
        var tags14 = [String: [String]]()
        for r in shown { tags14[r] = ["程玉婷"] }
        let viaAnchor = PeopleNaming.withAnchoredNames([0: "程玉婷"], photoSets: [0: bigSet, 14: all14], tags: tags14, anchors: ["程玉婷": [shown]])
        expect(viaAnchor.names == [0: "程玉婷", 14: "程玉婷"] && viaAnchor.applied.count == 1 && viaAnchor.applied[0].cluster == 14
               && viaAnchor.applied[0].name == "程玉婷" && viaAnchor.conflicts.isEmpty,
               "按锚认定:票选没推出名字,盖住用户命名的锚就算这个名字")
        // 接到同名裁决上:主体(票选)+ 14(锚)→ 都是主人,整簇合并,代表是主体;不会落进「改回未命名」
        let merge14 = PeopleNaming.resolveNames(names: viaAnchor.names, photoSets: [0: bigSet, 14: all14], anchors: ["程玉婷": [shown]])
        expect(merge14.kept == [0: "程玉婷", 14: "程玉婷"] && merge14.dropped.isEmpty && merge14.keepers == ["程玉婷": [0, 14]] && merge14.reps == ["程玉婷": 0],
               "按锚认定之后:14 并进主体,不改回未命名")
        // 票选是别的名字(归组后自动补的「杨如」,12 张),锚是用户亲自起的「程玉婷」(9 张带标签)→ 以锚为准
        var mixed = tags14
        for r in hidden { mixed[r] = ["杨如"] }
        let otherName = PeopleNaming.withAnchoredNames([14: "杨如"], photoSets: [14: all14], tags: mixed, anchors: ["程玉婷": [shown]])
        expect(otherName.names == [14: "程玉婷"] && otherName.applied.count == 1, "按锚认定:票选是别的名字时也以用户亲自起的为准")
        // 旧锚不算数:给合并后的组改名时旧标签已从照片上删掉——簇盖住旧名字的锚、但一张照片都不带旧名字 → 不认定,照票选
        let renamed = PeopleNaming.withAnchoredNames([14: "新名"], photoSets: [14: all14], tags: [:], anchors: ["旧名": [shown]])
        expect(renamed.names == [14: "新名"] && renamed.applied.isEmpty && renamed.conflicts.isEmpty,
               "按锚认定:没有标签的旧锚不作数(改名后小组不会带着旧名字回来)")
        // 盖不到锚的一半 → 不认定
        let wide = shown + (1...11).map { "Z\($0)" }      // 锚 20 张,簇里只有 9 张
        let notOwned = PeopleNaming.withAnchoredNames([:], photoSets: [14: all14], tags: tags14, anchors: ["程玉婷": [wide]])
        expect(notOwned.names.isEmpty && notOwned.applied.isEmpty, "按锚认定:盖不到一半不算")
        // 一个簇同时盖住两个名字的锚(都带标签)→ 不裁决,照票选,记冲突
        var twoNames = tags14
        twoNames["S1", default: []] += ["甲", "乙"]
        let both = PeopleNaming.withAnchoredNames([14: "杨如"], photoSets: [14: all14], tags: twoNames, anchors: ["甲": [shown], "乙": [shown]])
        expect(both.names == [14: "杨如"] && both.applied.isEmpty && both.conflicts.map(\.cluster) == [14] && both.conflicts[0].names == ["乙", "甲"],
               "按锚认定:两个名字的锚都盖住 → 不裁决、照票选")
        // 票选本来就一致:名字不变,applied 仍记(调用方据此过滤出「靠锚才认定的」)
        let same = PeopleNaming.withAnchoredNames([14: "程玉婷"], photoSets: [14: all14], tags: tags14, anchors: ["程玉婷": [shown]])
        expect(same.names == [14: "程玉婷"] && same.applied.map(\.cluster) == [14], "按锚认定:票选一致时名字不变")
        // 没有锚 / 空照片集:原样返回
        let noAnchors = PeopleNaming.withAnchoredNames([0: "程玉婷"], photoSets: [0: bigSet, 3: Set<String>()], tags: tags14, anchors: [:])
        expect(noAnchors.names == [0: "程玉婷"] && noAnchors.applied.isEmpty, "按锚认定:没有锚时原样返回")

        // ---- 批195:命名写成「A×B」是合影名(用户 2026-11-30 夜:「你该识别这是一个合并组名字」) ----
        expect(PeopleNaming.comboParts("程玉婷×杨如") == ["程玉婷", "杨如"], "合影名:「程玉婷×杨如」拆成两个人名")
        expect(PeopleNaming.comboParts(" 程玉婷 × 杨如 ") == ["程玉婷", "杨如"], "合影名:两边空格不算")
        expect(PeopleNaming.comboParts("A*B") == ["A", "B"] && PeopleNaming.comboParts("A＊B") == ["A", "B"]
               && PeopleNaming.comboParts("A✕B") == ["A", "B"] && PeopleNaming.comboParts("A✖B") == ["A", "B"],
               "合影名:分隔符认 × * ＊ ✕ ✖")
        expect(PeopleNaming.comboParts("A×B×C") == ["A", "B", "C"] && PeopleNaming.comboParts("A××B") == ["A", "B"], "合影名:三个人也行;连着的分隔符忽略")
        expect(PeopleNaming.comboParts("汉堡").isEmpty && PeopleNaming.comboParts("×").isEmpty
               && PeopleNaming.comboParts("A×").isEmpty && PeopleNaming.comboParts(" × ").isEmpty, "不是合影名:普通人名 / 只有分隔符 / 只有一边 → 空(按普通人名处理)")
        expect(PeopleNaming.comboParts("Max").isEmpty && PeopleNaming.comboParts("iPhone X").isEmpty
               && PeopleNaming.comboParts("小x").isEmpty, "不是合影名:字母 x / X 不当分隔符")

        // ---- 批196:用户写的名字该归到哪些人物(给勾选的照片命名;用户 2026-12-01:「所见即所得命名、可以复选照片命名直到所有照片回到正确分组」) ----
        let known: Set<String> = ["程玉婷", "杨如", "刚出生的球球"]
        let soloTarget = PeopleNaming.assignmentTargets("程玉婷", known: known)
        expect(soloTarget.targets == ["程玉婷"] && soloTarget.unknown.isEmpty, "指定:一个已有的人名 → 就归到那个人")
        let comboTarget = PeopleNaming.assignmentTargets("程玉婷×杨如", known: known)
        expect(comboTarget.targets == ["程玉婷", "杨如"] && comboTarget.unknown.isEmpty, "指定:合影名 → 两个人")
        let newTarget = PeopleNaming.assignmentTargets("汉堡", known: known)
        expect(newTarget.targets == ["汉堡"] && newTarget.unknown == ["汉堡"], "指定:还不是人物名字的 → 列进 unknown(由界面提示,不建假人)")
        let halfKnown = PeopleNaming.assignmentTargets("程玉婷×汉堡", known: known)
        expect(halfKnown.targets == ["程玉婷", "汉堡"] && halfKnown.unknown == ["汉堡"], "指定:合影名里有一个不是人物名字 → 只列出那个")
        let emptyTarget = PeopleNaming.assignmentTargets("   ", known: known)
        expect(emptyTarget.targets.isEmpty && emptyTarget.unknown.isEmpty, "指定:什么都没写 → 空")

        // ---- 批200:打错字的提醒(用户:「可能用户输错名字了」) ----
        expect(PeopleNaming.closeMatch("刚出生的球秋", among: ["刚出生的球球", "程玉婷"]) == "刚出生的球球",
               "打错字:差一个字 → 提醒是不是「刚出生的球球」")
        expect(PeopleNaming.closeMatch("程玉停", among: ["程玉婷", "杨如"]) == "程玉婷"
               && PeopleNaming.closeMatch(" 杨如 ", among: ["杨如", "青青"]) == nil,
               "打错字:差一个字 → 提醒;只差空格 = 同一个名字,不提醒")
        expect(PeopleNaming.closeMatch("球球", among: ["球球", "程玉婷"]) == nil
               && PeopleNaming.closeMatch("汉堡", among: ["程玉婷", "杨如", "青青"]) == nil,
               "打错字:完全一样的不提醒;完全不像的新名字不提醒")
        expect(PeopleNaming.closeMatch("刚出生的球球球球", among: ["刚出生的球球"]) == "刚出生的球球"
               && PeopleNaming.closeMatch("青青青", among: ["青青", "青青青青"]) == "青青",
               "打错字:长名字差两个字也算;一样近取字典序小的")
        expect(PeopleNaming.editDistance("程玉婷", "程玉停") == 1 && PeopleNaming.editDistance("", "ab") == 2
               && PeopleNaming.editDistance("abc", "abc") == 0, "编辑距离:替换 / 空串 / 相同")

        // ---- 批213:给所选照片命名的名单(用户 2026-12-02 10:34 截图:「我就选程家,结果还是给我搞成程弟」) ----
        // 以前:确认框里答「不是,就叫程家」之后,下一步又拿它跟人物比一遍,像「程弟」就按程弟算——他说了不算
        let family: Set<String> = ["程弟", "程玉婷", "杨如"]
        let asked = PeopleNaming.selectionTargets("程家", known: family, insisted: false)
        expect(asked.targets.isEmpty && asked.ask == PeopleNaming.SelectionTargets.Ask(typed: "程家", suggestion: "程弟"),
               "所选命名:新名字跟「程弟」只差一个字 → 先问(还不指定)")
        let kept = PeopleNaming.selectionTargets("程家", known: family, insisted: true)
        expect(kept.targets == ["程家"] && kept.ask == nil, "所选命名:他答「不是,就叫程家」→ 就要「程家」,不再按像的名字改")
        let brandNew = PeopleNaming.selectionTargets("路飞", known: family, insisted: false)
        expect(brandNew.targets == ["路飞"] && brandNew.ask == nil, "所选命名:跟谁都不像的新名字 → 不问,直接按新人物要")
        let comboTypo = PeopleNaming.selectionTargets("程玉婷×杨乳", known: family, insisted: false)
        expect(comboTypo.targets.isEmpty && comboTypo.ask == PeopleNaming.SelectionTargets.Ask(typed: "程玉婷×杨乳", suggestion: "程玉婷 × 杨如"),
               "所选命名:合影名里有一个人名打错一个字 → 整串问「是不是指 程玉婷×杨如」")
        let comboKept = PeopleNaming.selectionTargets("程玉婷×杨乳", known: family, insisted: true)
        expect(comboKept.targets == ["程玉婷", "杨乳"] && comboKept.ask == nil, "所选命名:合影名里他坚持的新名字 → 照他要的")
        let exactSel = PeopleNaming.selectionTargets("程弟", known: family, insisted: false)
        expect(exactSel.targets == ["程弟"] && exactSel.ask == nil
               && PeopleNaming.selectionTargets("   ", known: family, insisted: false).targets.isEmpty,
               "所选命名:已经起过的人物原样要、不问;什么都没写 → 空")

        // ---- 批193:去锚 / 改名搬锚:按完整照片集合比对 ----
        // 以前按 60 个样本比对:大组(上千张)里夹着的小组锚(几张)一张都碰不到 → 改名时旧名字下删不干净,
        // 新名字下又只有大组自己的样本、小组盖不住 → 下一轮小组裂出来,名字丢了
        let bigSample = PeopleNaming.sampleAnchor(big)
        let buried = ["L0001", "L0002", "L0003"]          // 夹在 1000 张大组里的 3 张小锚
        let stranger = ["Q1", "Q2", "Q3", "Q4"]           // 别的组的锚,与大组无关
        expect(buried.allSatisfy { Set(big).contains($0) } && PeopleNaming.overlap(of: Set(bigSample), in: buried) == 0,
               "去锚(完整集合):这 3 张确实在大组里、又一张都不在 60 个样本里(按样本比对碰不到)")
        let buriedTable = ["甲": [buried, stranger], "乙": [["Q1", "Q2"]]]
        expect(PeopleNaming.removed(buriedTable, name: "甲", of: big) == ["甲": [stranger], "乙": [["Q1", "Q2"]]],
               "去锚(完整集合):拿整个大组去比对,夹着的 3 张小锚被去掉;不属于这个组的锚、别的名字不动")
        expect(PeopleNaming.removed(["甲": [bigSample, buried], "乙": [["Q1", "Q2"]]], name: "甲", of: big) == ["乙": [["Q1", "Q2"]]],
               "去锚(完整集合):这个名字下属于这个组的锚(大组自己的样本 + 夹着的小锚)都去光了 → 键也去掉")
        expect(PeopleNaming.removed(buriedTable, name: "甲", of: buried) == ["甲": [stranger], "乙": [["Q1", "Q2"]]]
               && PeopleNaming.removed(buriedTable, name: "乙", of: big) == buriedTable,
               "去锚(完整集合):拿小组自己的 3 张去比对只去掉小组那份;别的名字下没有属于这个组的锚 → 不动")

        // 改名:小组 F(8 张)被用户起「甲」后并进 1000 张的大组;之后用户把合并后的大组改名「乙」
        let groupF = (1...8).map { "F\($0)" }
        let merged = big + groupF                                  // 合并后的大组(含 F 的 8 张)
        let otherOwner = (1...5).map { "O\($0)" }                   // 别的组在「甲」下的锚,与这个组无关
        let beforeRename = ["甲": [PeopleNaming.sampleAnchor(merged), groupF, otherOwner]]
        let afterRename = PeopleNaming.renamed(beforeRename, from: "甲", to: "乙", refs: merged)
        expect(afterRename == ["乙": [PeopleNaming.sampleAnchor(merged), groupF], "甲": [otherOwner]],
               "改名搬锚:大组样本与 F 的 8 张都搬到新名字下,旧名字下只剩别人的锚")
        let splitAgain = PeopleNaming.resolveNames(names: [1: "乙", 2: "乙"], photoSets: [1: Set(merged), 2: Set(groupF)], anchors: afterRename)
        expect(splitAgain.kept == [1: "乙", 2: "乙"] && splitAgain.dropped.isEmpty && splitAgain.keepers == ["乙": [1, 2]] && splitAgain.reps == ["乙": 1],
               "改名搬锚:下一轮 F 重新裂出来仍是新名字的主人,名字不丢、照旧整簇合并")
        // 对照:锚不搬过去的话(F 那份留在旧名字下),裂出来的 F 盖不住新名字的锚 → 被去掉名字
        let oldShape = PeopleNaming.resolveNames(names: [1: "乙", 2: "乙"], photoSets: [1: Set(merged), 2: Set(groupF)],
                                                 anchors: ["乙": [PeopleNaming.sampleAnchor(merged)], "甲": [groupF]])
        expect(oldShape.kept == [1: "乙"] && oldShape.dropped.map(\.cluster) == [2],
               "改名搬锚(对照):F 的锚不搬过去的话,裂出来的 F 被改回未命名")
        let table1: [String: [[String]]] = ["甲": [PeopleNaming.sampleAnchor(merged), groupF, otherOwner], "乙": [["Q1", "Q2"]], "丁": []]
        var table2: [String: [[String]]] = [:]
        table2["丁"] = []
        table2["乙"] = [["Q1", "Q2"]]
        table2["甲"] = [PeopleNaming.sampleAnchor(merged), groupF, otherOwner]
        let moved1 = PeopleNaming.renamed(table1, from: "甲", to: "乙", refs: merged)
        let moved2 = PeopleNaming.renamed(table2, from: "甲", to: "乙", refs: merged.reversed())
        expect(moved1 == moved2 && moved1 == ["乙": [["Q1", "Q2"], PeopleNaming.sampleAnchor(merged), groupF], "甲": [otherOwner], "丁": []],
               "改名搬锚:两种字典构造顺序、照片倒着传,结果相同;别的名字下的锚原地不动")
        expect(PeopleNaming.renamed(["甲": [PeopleNaming.sampleAnchor(merged), groupF], "乙": [groupF]], from: "甲", to: "乙", refs: merged)
               == ["乙": [groupF, PeopleNaming.sampleAnchor(merged)]],
               "改名搬锚:新名字下已有与搬来的锚重合的那份(F)→ 不重复加;与刚记的样本相同的那份 → 也不重复")
        expect(PeopleNaming.renamed(beforeRename, from: "甲", to: "甲", refs: merged + ["NEW1"]) == PeopleNaming.upserted(beforeRename, name: "甲", refs: merged + ["NEW1"])
               && PeopleNaming.renamed(beforeRename, from: "", to: "乙", refs: groupF) == PeopleNaming.upserted(beforeRename, name: "乙", refs: groupF),
               "改名搬锚:新旧名字相同 / 旧名字为空 → 只 upsert,旧名字下的锚一份不少")
        expect(PeopleNaming.renamed(beforeRename, from: "甲", to: "", refs: merged) == beforeRename
               && PeopleNaming.renamed(beforeRename, from: "甲", to: "乙", refs: []) == beforeRename,
               "改名搬锚:新名字为空 / 照片为空 → 什么都不动")

        // renameAnchor 是薄封装(读 → renamed → 存,断言不碰 UserDefaults):它调用的纯函数就是上面这些
        // 旧名字下只有小组那一份锚(没有大组样本):新名字下 = 刚记的大组样本 + 小组那份
        expect(PeopleNaming.renamed(["甲": [groupF]], from: "甲", to: "乙", refs: merged) == ["乙": [PeopleNaming.sampleAnchor(merged), groupF]],
               "改名搬锚:旧名字下只有 F 那份锚 → 新名字下是刚记的样本 + F 那份")

        // ---- 批193:改名清残留标签(「汉堡」事故的换路复发) ----
        // X(real 7 张)是用户亲自命名的「汉堡」,Y(other 8 张)只是带着归组后自动补的「汉堡」标签;
        // 用户把 X 改名「汉堡哥」后 Y 成了「汉堡」唯一的认领者——「只有一个认领者的名字原样保留」,旧名字跳回了错的组。
        // 现在在改名那一刻把残留清掉:带着这个名字标签、却不属于改名之后仍顶着这个名字的组(keepers)的照片;不留任何登记
        expect(PeopleNaming.residualTagRefs(tag: "汉堡", taggedRefs: ["a", "b", "c", "d"], keepers: [["a", "b"]]) == ["c", "d"],
               "残留标签:不在任何 keeper(仍顶着这个名字的组)里的照片是残留")
        expect(PeopleNaming.residualTagRefs(tag: "汉堡", taggedRefs: ["a", "b", "c"], keepers: [["x"], ["b"]]) == ["a", "c"],
               "残留标签:在某个 keeper 里(哪怕是第二个集合)的不算")
        expect(PeopleNaming.residualTagRefs(tag: "汉堡", taggedRefs: ["b", "a", "c"], keepers: []) == ["a", "b", "c"],
               "残留标签:keepers 为空(改名后没有哪组还顶着这个名字)→ 全部算残留")
        expect(PeopleNaming.residualTagRefs(tag: "汉堡", taggedRefs: ["b", "a", "b", "a"], keepers: []) == ["a", "b"],
               "残留标签:taggedRefs 有重复 → 去重")
        expect(PeopleNaming.residualTagRefs(tag: "汉堡", taggedRefs: ["d", "b", "c", "a"], keepers: [["b"]]) == ["a", "c", "d"],
               "残留标签:结果按照片编号升序")
        expect(PeopleNaming.residualTagRefs(tag: "", taggedRefs: ["a"], keepers: []).isEmpty, "残留标签:tag 为空 → 空")
        expect(PeopleNaming.residualTagRefs(tag: "汉堡", taggedRefs: [], keepers: []).isEmpty, "残留标签:taggedRefs 为空 → 空")
        // 串起来(只断言函数口径):X 改名「汉堡哥」→ 锚搬到新名字下。改名之后没有哪一组还顶着「汉堡」,keepers 为空
        // → 此刻还带着「汉堡」标签的照片(X 自己 7 张 + Y 8 张)全算残留,连原主人自己照片上的也算。
        // 所以调用方必须把**仍然顶着这个名字的组**当 keepers 传进来;漏传就会把它们照片上的标签当残留删掉
        let xAnchors = PeopleNaming.renamed(["汉堡": [real]], from: "汉堡", to: "汉堡哥", refs: real)
        expect(xAnchors == ["汉堡哥": [real]]
               && PeopleNaming.residualTagRefs(tag: "汉堡", taggedRefs: real + other, keepers: []) == (real + other).sorted(),
               "汉堡换路:X 改名「汉堡哥」后锚搬走;keepers 为空时残留 = 还带着「汉堡」标签的全部照片(含原主人 X 自己的)")
        expect(PeopleNaming.residualTagRefs(tag: "汉堡", taggedRefs: real + other, keepers: [Set(real)]) == other.sorted(),
               "汉堡换路:把仍顶着「汉堡」的组(这里拿 X 的照片示意)当 keepers 传进来 → 它照片上的标签不算残留")

        if failed.isEmpty {
            print("PASS: 人物起名收尾 \(passed) 项断言全部通过(兜底 / 锚的样本编解码 / 记锚去锚 / 主人保留 / 旧认领者 3 倍 / 两组同名合并 / 打平 / 单个 / 对不上 / 与顺序无关 / 用户亲自命名的不看票数 / 去锚按完整集合 / 改名搬锚 / 改名清残留标签 / 合影名拆分 / 指定名字归到哪些人物)")
        } else {
            print("FAIL: 人物起名收尾 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
