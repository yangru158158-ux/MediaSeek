import Foundation

/// 人物组起名的收尾规则(批184~186;只依赖 Foundation,本机与 CI 都能直接跑断言)。
/// 起名本身(`PeopleView.deriveNames`:该人照片里 ≥3 票且过半的标签众数)与
/// 「哪些簇算同名」(`FaceRecoveryPolicy.sameNameMergePlan`)都在别处。
enum PeopleNaming {

    /// 兜底规则(没有任何锚时用):同一个名字只留给照片最多的那个簇,其余同名簇不显示名字(回「未命名」)。
    ///
    /// - Parameters:
    ///   - names: 簇号 → 推出来的名字
    ///   - photoCounts: 簇号 → 该簇的照片数(归组完成与快照水化两条路径都取 nameScope 的张数)
    /// - Returns: kept = 去重后的名字;dropped = 被去掉名字的簇(按簇号升序,给 diag 用)
    static func keepLargestClaimOnly(names: [Int: String], photoCounts: [Int: Int])
        -> (kept: [Int: String], dropped: [(cluster: Int, name: String)]) {
        var best: [String: (cluster: Int, photos: Int)] = [:]
        for (ci, n) in names where !n.isEmpty {
            let count = photoCounts[ci] ?? 0
            if let b = best[n] {
                if count > b.photos || (count == b.photos && ci < b.cluster) {
                    best[n] = (ci, count)
                }
            } else {
                best[n] = (ci, count)
            }
        }
        var kept: [Int: String] = [:]
        var dropped: [(cluster: Int, name: String)] = []
        for (ci, n) in names where !n.isEmpty {
            if best[n]?.cluster == ci { kept[ci] = n } else { dropped.append((ci, n)) }
        }
        return (kept, dropped.sorted { $0.cluster < $1.cluster })
    }

    // MARK: - 锚:用户亲自给哪些组起了这个名字(批185 / 186)

    /// UserDefaults 里的键:名字 → [照片样本](同一个名字可以有多份)
    static let anchorsKey = "peopleNameAnchors"
    /// 每份锚里最多留多少张照片(按 ref 排序后等距抽,确定;不随组的增大而无限变大)
    static let anchorSample = 60
    /// 旧认领者(没有锚)的照片数至少是这个名字里最大主人的多少倍,才保留并合并
    /// (程玉婷主体 1640 张 vs 用户刚命名的小组 8 张;汉堡的 8 张 vs 7 张不满足 → 被换掉)
    static let legacyKeepRatio = 3

    /// 用户 2026-11-30 的用法:给合影打上「汉堡」,照片里存下来的脸却是旁边那个人的;
    /// 又给两个组都起「刚出生的球球」、把 8 张那组改名「程玉婷」——
    /// **给几个组起同一个名字 = 它们是同一个人,应该并到一起**;给 7 张那组命名「汉堡」= 纠正
    /// (8 张那组只是带着旧的「汉堡」标签,不是他命名的)。
    /// 所以:锚每个名字可以有多份,匹配锚的簇(主人)都保留这个名字并整簇合并;
    /// 不匹配锚的同名认领者(自动补的 / 旧标签)只做逐脸核验,核验不过就改回未命名。

    /// 记锚用的照片样本:去重排序后等距抽(首尾都留),同一组每次得到同一份
    static func sampleAnchor(_ refs: [String]) -> [String] {
        let sorted = Array(Set(refs)).sorted()
        guard sorted.count > anchorSample else { return sorted }
        var out: [String] = []
        for i in 0..<anchorSample {
            out.append(sorted[i * (sorted.count - 1) / (anchorSample - 1)])
        }
        return out
    }

    /// 锚的编解码单独拿出来,断言不用碰 UserDefaults。兼容批185 的单份格式([名字: [照片]])
    static func encodeAnchors(_ anchors: [String: [[String]]]) -> Data? {
        try? JSONEncoder().encode(anchors)
    }

    static func decodeAnchors(_ data: Data?) -> [String: [[String]]] {
        guard let data else { return [:] }
        if let many = try? JSONDecoder().decode([String: [[String]]].self, from: data) { return many }
        if let one = try? JSONDecoder().decode([String: [String]].self, from: data) {
            return one.mapValues { [$0] }
        }
        return [:]
    }

    static func loadAnchors(_ defaults: UserDefaults = .standard) -> [String: [[String]]] {
        decodeAnchors(defaults.data(forKey: anchorsKey))
    }

    /// 记一份锚:用户给某组起了 `name`。`refs` 必须是该簇**自己的照片**(nameScope),
    /// 不能用含合影的全量 personRefs——3 (46) 上用后者,重合不到一半,锚没生效
    /// 往锚表里加一份(纯函数,断言直接测):同一组重复命名 → 替换重合的那一份,不越积越多;
    /// 别的组也起这个名字 → 再加一份
    static func upserted(_ anchors: [String: [[String]]], name: String, refs: [String]) -> [String: [[String]]] {
        guard !name.isEmpty, !refs.isEmpty else { return anchors }
        var out = anchors
        let fresh = sampleAnchor(refs)
        var list = out[name] ?? []
        if let i = list.firstIndex(where: { overlap(of: Set(fresh), in: $0) * 2 >= $0.count }) {
            list[i] = fresh
        } else {
            list.append(fresh)
        }
        out[name] = list
        return out
    }

    /// 从锚表里去掉这个名字下**属于这一组**的锚(纯函数);别的组的不动。
    /// 批193:归属按这一组的**完整照片集合**比对(`refs` 传这一组自己的全部照片,即 nameScope),不抽样:
    /// 以前拿 60 个样本去比,大组(上千张)里夹着的小组锚(只有几张)一张都碰不到、删不掉。
    /// 改名时小组那份锚留在旧名字下,新名字下又只有大组自己的样本、小组盖不住——
    /// 下一轮归组小组裂出来,谁也不是新名字的主人,名字丢了、变回「未命名」。
    /// (改名本身走 `renamed` / `renameAnchor`:属于这一组的锚整份**搬**到新名字下,不是删掉。)
    static func removed(_ anchors: [String: [[String]]], name: String, of refs: [String]) -> [String: [[String]]] {
        guard var list = anchors[name], !list.isEmpty, !refs.isEmpty else { return anchors }
        let mine = Set(refs)
        list.removeAll { overlap(of: mine, in: $0) * 2 >= $0.count }
        var out = anchors
        if list.isEmpty { out.removeValue(forKey: name) } else { out[name] = list }
        return out
    }

    /// 改名(批193):用户把照片集合为 `refs` 的组从 `old` 改名为 `new`(纯函数)。
    /// 以前是「给新名字记一份这一组的样本」+「`removed(旧名字)`」两步。大组并进来过小组 F(F 的锚只有 8 张)时:
    /// 旧名字下 F 那份锚删不干净(见 `removed`),新名字下又只有大组自己的样本、F 盖不住——
    /// 下一轮 F 裂出来名字就丢了。所以归属改按**完整照片集合**判断,属于这一组的锚整份搬过去:
    /// - 新名字下记 / 替换这一组的样本(`upserted`);
    /// - `old` 下属于这一组的锚(这一组盖住那份锚的一半以上)搬到 `new` 下;`old` 下去光了就把键删掉,
    ///   不属于这一组的锚原地不动;
    /// - 搬过去时 `new` 下已经有一份与它重合「较小那份的一半以上」的锚 → 不重复加;
    /// - `old == new`、`old` 为空(没有离开任何名字)时只做 upsert;`new` 为空或 `refs` 为空时什么都不动。
    /// 只按键取值、不遍历字典:结果与字典遍历顺序无关。
    static func renamed(_ anchors: [String: [[String]]], from old: String, to new: String, refs: [String]) -> [String: [[String]]] {
        var out = upserted(anchors, name: new, refs: refs)
        guard !new.isEmpty, !old.isEmpty, old != new, !refs.isEmpty,
              let list = anchors[old], !list.isEmpty else { return out }
        let mine = Set(refs)
        func belongs(_ a: [String]) -> Bool { overlap(of: mine, in: a) * 2 >= a.count }
        // 两份锚算同一组:重合部分盖住**较小那份**的一半以上
        func same(_ x: [String], _ y: [String]) -> Bool { overlap(of: Set(x), in: y) * 2 >= min(x.count, y.count) }
        let moving = list.filter(belongs)
        let staying = list.filter { !belongs($0) }
        if staying.isEmpty { out.removeValue(forKey: old) } else { out[old] = staying }
        var carried = out[new] ?? []
        for a in moving where !carried.contains(where: { same(a, $0) }) {
            carried.append(a)
        }
        out[new] = carried
        return out
    }

    static func recordAnchor(name: String, refs: [String], defaults: UserDefaults = .standard) {
        let anchors = upserted(loadAnchors(defaults), name: name, refs: refs)
        if let data = encodeAnchors(anchors) {
            defaults.set(data, forKey: anchorsKey)
        }
    }

    static func removeAnchor(name: String, of refs: [String], defaults: UserDefaults = .standard) {
        let before = loadAnchors(defaults)
        let after = removed(before, name: name, of: refs)
        guard after != before else { return }
        if let data = encodeAnchors(after) {
            defaults.set(data, forKey: anchorsKey)
        }
    }

    /// 改名(用户把照片集合为 `refs` 的组从 `old` 改名为 `new`):锚按 `renamed` 搬(读 → 应用 → 存)。
    /// 只管锚;旧名字下的残留标签由调用方用 `residualTagRefs` 算出来再删。
    static func renameAnchor(from old: String, to new: String, refs: [String], defaults: UserDefaults = .standard) {
        let before = loadAnchors(defaults)
        let after = renamed(before, from: old, to: new, refs: refs)
        guard after != before else { return }
        if let data = encodeAnchors(after) {
            defaults.set(data, forKey: anchorsKey)
        }
    }

    /// 改名离开某个名字时，哪些照片上的这个名字标签是残留、该删（批193）。
    /// 背景：某个组只是带着以前归组后自动补的名字标签（「汉堡」那 8 张），并不是用户亲自起的；原主人改名走后，
    /// 它成了这个名字唯一的认领者，旧名字就跳回了错的组。所以在改名那一刻把残留清掉：
    /// 带着这个名字标签、却不属于「改名之后仍然顶着这个名字的组」（keepers 的照片集合）的照片，就是残留。
    /// 返回按照片编号排序、去重的列表。
    /// `tag` 为空 → 空。`keepers` 取并集后为空(改名之后没有哪一组还顶着这个名字)→ `taggedRefs` 全部算残留,
    /// 原主人自己照片上还没删掉的标签也算。所以调用方必须把**仍然顶着这个名字的组**都放进 `keepers`,
    /// 漏传会把它们照片上的标签当残留删掉。这里只算该删哪些、不动存储,删除由调用方做。
    static func residualTagRefs(tag: String, taggedRefs: [String], keepers: [Set<String>]) -> [String] {
        guard !tag.isEmpty else { return [] }
        var kept = Set<String>()
        for keeper in keepers { kept.formUnion(keeper) }
        return Array(Set(taggedRefs).subtracting(kept)).sorted()
    }

    static func clearAnchors(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: anchorsKey)
    }

    /// `photoSet` 里有几张在锚 `anchor` 里
    static func overlap(of photoSet: Set<String>, in anchor: [String]) -> Int {
        anchor.filter { photoSet.contains($0) }.count
    }

    /// 簇是不是锚的主人:盖住锚的一半以上
    static func owns(_ photoSet: Set<String>, name: String, anchors: [String: [[String]]]) -> Bool {
        (anchors[name] ?? []).contains { overlap(of: photoSet, in: $0) * 2 >= $0.count }
    }

    struct AnchorNaming {
        /// 最终的名字
        var names: [Int: String]
        /// 按锚认定的(簇,名字),按照簇号升序(票选本来就一致的也在里面)
        var applied: [(cluster: Int, name: String)]
        /// 一个簇同时盖住两个以上名字的锚:不裁决、照票选(名字升序)
        var conflicts: [(cluster: Int, names: [String])]
    }

    /// 用户亲自命名过的簇不看票数(批192;用户 2026-11-30 夜:「命名程玉婷,我搞了 n 次…就没有合并」)。
    /// 票选(`PeopleView.deriveNames`)的口径是「该簇照片里 ≥3 票且过半」,分母是这个簇**全部**照片;
    /// 而命名只给这一组里显示出来的照片打标签——和别的人物合影的照片归在别人的「与其他人」或
    /// 「未命名人物的合影」里,既不在这一组里、也没被打上标签。这种簇票数永远过不了半,名字推不出来,
    /// 锚也就轮不到出场(`resolveNames` 只在已经推出这个名字的簇之间裁决主人):3 (50) 上用户两次给
    /// 「未命名#14」命名「程玉婷」,日志写「两组是同一个人,马上增量归组」,那一轮的同名并组里却没有第 14 簇。
    /// 这里把锚提前:簇盖住某个名字的锚一半以上(与 `owns` 同一定义)、**且簇里至少有一张照片带着这个名字的标签**
    ///(用户命名时一定写过标签)= 用户亲自给这个簇起过这个名字,直接算这个名字的认领者;票选是别的名字时也以锚为准
    ///(照片上的名字标签多半是归组后自动补的,锚 + 标签同时成立才是用户亲手写的)。
    /// 「至少一票」是为了挡住旧锚:给合并后的组改名时,旧标签从所有照片上删掉了,可小组那份旧锚可能还在
    ///(以前 `removed` 按 60 个样本比对,大组里夹着的小锚删不掉;现在 `removed` / `renamed` 按完整照片集合比对,
    /// 新产生的旧锚删得干净,但此前已经存在锚表里的删不干净)——没有标签的旧锚不再作数,免得改名后小组带着旧名字又冒出来。
    /// 一个簇同时盖住两个不同名字的锚(都带标签)时不裁决(照票选),记在 `conflicts` 里给 diag 用。
    static func withAnchoredNames(_ names: [Int: String], photoSets: [Int: Set<String>],
                                  tags: [String: [String]], anchors: [String: [[String]]]) -> AnchorNaming {
        var out = names
        var applied: [(cluster: Int, name: String)] = []
        var conflicts: [(cluster: Int, names: [String])] = []
        for ci in photoSets.keys.sorted() {
            guard let photos = photoSets[ci], !photos.isEmpty else { continue }
            var votes: [String: Int] = [:]
            for r in photos { for t in tags[r] ?? [] { votes[t, default: 0] += 1 } }
            var owned = Set<String>()
            for (name, list) in anchors where !name.isEmpty && !list.isEmpty {
                if (votes[name] ?? 0) >= 1, owns(photos, name: name, anchors: anchors) { owned.insert(name) }
            }
            if owned.count == 1, let n = owned.first {
                out[ci] = n
                applied.append((ci, n))
            } else if owned.count > 1 {
                conflicts.append((ci, owned.sorted()))
            }
        }
        return AnchorNaming(names: out, applied: applied, conflicts: conflicts)
    }

    struct Resolution {
        /// 最终的名字
        var kept: [Int: String]
        /// 被去掉名字的簇(按簇号升序)
        var dropped: [(cluster: Int, name: String)]
        /// 每个名字里要整簇合并的簇(主人,以及保留下来的旧认领者)
        var keepers: [String: Set<Int>]
        /// 每个名字合并时的代表簇(保留者里照片最多的,打平留簇号小的)
        var reps: [String: Int]
        /// 靠锚定下主人(或因此保留旧认领者)的名字
        var anchored: [String]
    }

    /// 同名裁决。
    /// - 没有任何认领者匹配锚:兜底 `keepLargestClaimOnly`(只留照片多的,不整簇合并);
    /// - 有主人:主人们都保留这个名字;照片最多的认领者若不是主人、但照片数 ≥ `legacyKeepRatio` ×
    ///   最大主人(程玉婷主体这种早于锚存在的组),也保留;其余认领者去掉名字。
    /// - 只有一个认领者的名字原样保留(不合并)。
    static func resolveNames(names: [Int: String], photoSets: [Int: Set<String>], anchors: [String: [[String]]])
        -> Resolution {
        var byName: [String: [Int]] = [:]
        for (ci, n) in names where !n.isEmpty { byName[n, default: []].append(ci) }
        var kept: [Int: String] = [:]
        var dropped: [(cluster: Int, name: String)] = []
        var keepers: [String: Set<Int>] = [:]
        var reps: [String: Int] = [:]
        var anchored: [String] = []
        func photos(_ c: Int) -> Int { photoSets[c]?.count ?? 0 }
        // 认领者里照片最多的(打平留簇号小的)
        func largest(_ cs: [Int]) -> Int {
            var best = cs[0]
            for c in cs.dropFirst() where photos(c) > photos(best) || (photos(c) == photos(best) && c < best) {
                best = c
            }
            return best
        }
        for (n, claimants) in byName.sorted(by: { $0.key < $1.key }) {
            if claimants.count == 1 {
                kept[claimants[0]] = n
                continue
            }
            let owners = claimants.filter { owns(photoSets[$0] ?? [], name: n, anchors: anchors) }
            if owners.isEmpty {
                let counts = Dictionary(uniqueKeysWithValues: claimants.map { ($0, photos($0)) })
                let fallback = keepLargestClaimOnly(
                    names: Dictionary(uniqueKeysWithValues: claimants.map { ($0, n) }), photoCounts: counts)
                for (ci, nm) in fallback.kept { kept[ci] = nm }
                dropped += fallback.dropped
                continue
            }
            anchored.append(n)
            var keep = Set(owners)
            let top = largest(claimants)
            if !keep.contains(top), photos(top) >= legacyKeepRatio * (owners.map(photos).max() ?? 0) {
                keep.insert(top)
            }
            for c in keep { kept[c] = n }
            dropped += claimants.filter { !keep.contains($0) }.map { ($0, n) }
            keepers[n] = keep
            reps[n] = largest(Array(keep))
        }
        return Resolution(kept: kept, dropped: dropped.sorted { $0.cluster < $1.cluster },
                          keepers: keepers, reps: reps, anchored: anchored.sorted())
    }

    // MARK: - 合影名(批195)

    /// 合影名的分隔符:只认 ×、*、＊、✕、✖——不认字母 x / X,免得「Max」「iPhone X」这种名字被拆开
    static let comboSeparators: [Character] = ["×", "*", "＊", "✕", "✖"]

    /// 命名写成「A×B」= 这些照片是 A 和 B 的合影(用户 2026-11-30 夜:「刚才那个就是程玉婷×杨如合影,手动命名它,
    /// 你该把它放到正确组里去,不是造成混乱,你该识别这是一个合并组名字」)。拆成几个人名;各段去首尾空白;
    /// 少于两个非空段就不算合影名,返回空(调用方按普通人名处理)
    static func comboParts(_ raw: String) -> [String] {
        let parts = raw.split(whereSeparator: { comboSeparators.contains($0) })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.count >= 2 ? parts : []
    }

    /// 给勾选的照片命名时要指定哪些人物(批213;用户 2026-12-02 10:34 截图:「我就选程家,结果还是给我搞成程弟」)
    struct SelectionTargets: Equatable {
        /// 最终要指定的人物(他坚持的新名字 / 跟谁都不像的新名字也在里面,调用方给这几张照片建成新人物)
        var targets: [String]
        /// 要先问一句的:他写的整串、建议改成的整串
        struct Ask: Equatable {
            var typed: String
            var suggestion: String
        }
        var ask: Ask?
    }

    /// 批196 / 200 / 213:`raw` 是他写的整串(人名 或「A×B」),`known` 是已经起过名字的人物。
    /// 已经起过的原样要;没起过的:跟某个人物只差一两个字的,先问一句——除非他已经在确认框里答过话(`insisted`),
    /// 答「不是,就叫程家」就是要这个新名字,不许再按像的名字改(以前这里悄悄换成「程弟」,用户:「我就选程家,
    /// 结果还是给我搞成程弟」);跟谁都不像的、或他坚持的 → 按新名字要
    static func selectionTargets(_ raw: String, known: Set<String>, insisted: Bool) -> SelectionTargets {
        let parts = comboParts(raw)
        let list = parts.count >= 2 ? parts : [raw.trimmingCharacters(in: .whitespacesAndNewlines)].filter { !$0.isEmpty }
        var targets: [String] = []
        for t in list {
            if known.contains(t) { targets.append(t); continue }
            if !insisted, let close = closeMatch(t, among: known.sorted()) {
                let fixed = list.map { $0 == t ? close : $0 }.joined(separator: " × ")
                return SelectionTargets(targets: [], ask: SelectionTargets.Ask(typed: raw, suggestion: fixed))
            }
            targets.append(t)
        }
        var uniq: [String] = []
        for t in targets where !uniq.contains(t) { uniq.append(t) }
        return SelectionTargets(targets: uniq, ask: nil)
    }

    /// 用户写的一个名字该归到哪些人物(批195;给人物簇命名时拆合影名用。批213 起给勾选的照片命名走 selectionTargets):
    /// 合影名「A×B」拆成几个,普通人名就是它自己。`unknown` = 其中还不是人物名字的那些(调用方据此提示,不建假人)。
    /// 给人物簇起新名字不走这里(那条路允许新名字)
    static func assignmentTargets(_ raw: String, known: Set<String>) -> (targets: [String], unknown: [String]) {
        let parts = comboParts(raw)
        let targets = parts.count >= 2 ? parts : [raw.trimmingCharacters(in: .whitespacesAndNewlines)].filter { !$0.isEmpty }
        let unknown = targets.filter { !known.contains($0) }
        return (targets, unknown)
    }

    // MARK: - 打错字的提醒(批200)

    /// 用户打的名字不在人物名单里、却跟其中某个很像(多半是打错字)→ 返回那个名字;完全一样的不算。
    /// 用户 2026-12-01:「如果用户命名系统已经有类似名,可以提醒啦、可能用户输错名字了」。
    /// 像 = 去掉空白之后编辑距离 ≤ 1;两边都 ≥ 5 个字时 ≤ 2。几个都像取最近的,一样近取字典序小的
    static func closeMatch(_ input: String, among names: [String]) -> String? {
        let a = squeeze(input)
        guard !a.isEmpty else { return nil }
        var best: (name: String, d: Int)?
        for n in names {
            let b = squeeze(n)
            guard !b.isEmpty, b != a else { continue }
            let d = editDistance(a, b)
            let allowed = min(a.count, b.count) >= 5 ? 2 : 1
            guard d <= allowed else { continue }
            if let cur = best {
                if d < cur.d || (d == cur.d && n < cur.name) { best = (n, d) }
            } else {
                best = (n, d)
            }
        }
        return best?.name
    }

    /// 去掉首尾与中间的空白
    static func squeeze(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).filter { !$0.isWhitespace }
    }

    /// 编辑距离(Levenshtein),按字符算
    static func editDistance(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &cur)
        }
        return prev[y.count]
    }
}
