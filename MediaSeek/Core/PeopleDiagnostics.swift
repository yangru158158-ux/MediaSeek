import Foundation

/// 批182(用户 2026-11-30:「必须有数据支撑,你可以输出更多调试信息」):人物归组的取证——只记录,不改任何归组结果。
/// 「开始归组」跑完后把三张明细表写进「文件」App → 我的 iPhone → 智搜(归组取证-脸 / 人 / 零脸 .tsv),
/// 零脸照片的抽检结果由 PeopleView 在后台补写第四张(归组取证-补检 .tsv),并在 diag.log 留「归组取证[…]」摘要行。
///
/// 要回答的四件事(修法与阈值都得靠这几张表定,不凭感觉):
/// 1. 有多少脸从归组结果里消失了——DuplicateScanner.scan 只返回 ≥2 张脸的簇,够不着任何簇、或合并后被剔除的脸
///    不在任何组里,连「不确定人物」也不进(PeopleView 的不确定组只收「在某个小簇里」的照片)。
/// 2. 同一个人的脸彼此最不像到多少、和别的人最像到多少——现在的线(0.60 / 0.46 / 0.43 / 0.48)只在 CI 的
///    3 个人几张照片上标过,没在用户相册上量过;这几列同时回答「人脸模型够不够用」。
/// 3. 带名字标签、脸却不在那个人簇里的照片(用户手动打过标签的「难认」照,如青青眯眼那张)对本人有多像,或者库里根本没脸。
/// 4. 苹果的牌说「照片里有人」、库里却一张脸都没有的照片有多少(入库闸门 / 漏检的规模)。
///
/// 只依赖 Foundation(Windows 本机 swiftc 可测)。只做向量算术与字符串,不碰数据库 / 相册 / 界面。
enum PeopleDiagnostics {

    struct Input {
        /// 每张脸的键与所在照片(与 flat 的行同序)
        var keys: [String]
        var refs: [String]
        var flat: [Float]
        var dim: Int
        /// mergeGroups(含同名合并)之后的簇;下标即簇号
        var clusters: [[(index: Int, score: Float)]]
        /// 够格叫「人物」的簇(覆盖 ≥ personMinPhotos 张照片)
        var persons: Set<Int>
        /// deriveNames 的结果(簇号 → 名字)
        var names: [Int: String]
        /// 照片 → 用户标签
        var tagsByRef: [String: [String]]
        /// 照片 → Vision 牌(全牌;只有有牌的照片)
        var plates: [String: String]
        /// 名字 → 带这个名字标签的全部照片(按名字反查 store.searchUserTags,含库里没脸的照片)。
        /// 批183:之前标签只从「有脸的照片」读,「带名字标签却没脸、牌上也没写有人」的照片四张表里都找不到
        var taggedRefsByName: [String: [String]] = [:]
        /// 贪心聚类时还在某个组里的脸(mergeGroups 之前)——用来数「合并后被剔除」
        var rawGrouped: Set<Int>
        var personMinPhotos: Int
        /// 单例吸收线(PeopleView:link − 0.03),只用来给落单的脸分档
        var absorbLine: Float
        /// 人脸模型字节数(0 = 未知)
        var modelBytes: Int
        /// 零脸照片抽检的上限
        var sampleCap: Int = 200
    }

    struct Report {
        /// diag.log 摘要行
        var lines: [String] = []
        /// 归组取证-脸.tsv(含表头):每张脸一行
        var faceTSV = ""
        /// 归组取证-人.tsv(含表头):每个人物一行
        var personTSV = ""
        /// 归组取证-零脸.tsv(含表头):牌上有人、库里没脸的照片
        var zeroFaceTSV = ""
        /// 零脸照片的抽检候选(带名字标签的排最前,其余按 ref 稳定排序), PeopleView 拿去做重新检测
        var zeroFaceSample: [String] = []
    }

    /// 抽检一行(PeopleView 对零脸照片重新检测后交给 sampleReport)
    struct SampleRow {
        var ref: String
        /// 关键点检测器检出的脸数(不加任何闸门)
        var landmarks: Int
        /// 数人头检测器检出的脸数(≥30px,不加任何闸门)
        var rectangles: Int
        var afterSize: Int
        var afterYaw: Int
        var afterQuality: Int
        var widthsPct: [Int]
        var yawsDeg: [Int]
        var qualities: [Int]
    }

    static let faceHeader = ["ref", "face", "status", "cluster", "clusterFaces", "name", "simCentroid",
                             "bestPerson", "bestSim", "secondPerson", "secondSim", "bestSmall", "bestSmallSim", "tags"]
        .joined(separator: "\t")
    static let personHeader = ["cluster", "name", "faces", "photos", "minCentroid", "p5Centroid", "medianCentroid",
                               "pairSample", "minPair", "p1Pair", "medianPair", "maxOther", "maxOtherName"]
        .joined(separator: "\t")
    static let zeroFaceHeader = ["ref", "plates", "tags"].joined(separator: "\t")
    static let sampleHeader = ["ref", "landmarks", "rectangles", "afterSize", "afterYaw", "afterQuality",
                               "widthsPct", "yawsDeg", "qualities"].joined(separator: "\t")

    // MARK: - 主入口

    static func make(_ input: Input) -> Report {
        var report = Report()
        let n = input.keys.count
        guard n > 0, input.dim > 0, input.flat.count == n * input.dim else {
            report.lines.append("归组取证[脸] 库里没有脸向量,跳过")
            report.faceTSV = faceHeader + "\n"
            report.personTSV = personHeader + "\n"
            report.zeroFaceTSV = zeroFaceHeader + "\n"
            return report
        }
        let dim = input.dim
        let clusters = input.clusters
        let personList = input.persons.sorted()
        let smallList = (0..<clusters.count).filter { !input.persons.contains($0) }.sorted()

        var clusterOf = [Int](repeating: -1, count: n)
        for (ci, g) in clusters.enumerated() {
            for m in g where m.index >= 0 && m.index < n { clusterOf[m.index] = ci }
        }
        let clusterPhotos: [Set<String>] = clusters.map { g in Set(g.map { input.refs[$0.index] }) }
        var centroids = [[Float]]()
        for g in clusters {
            var c = [Float](repeating: 0, count: dim)
            for m in g where m.index >= 0 && m.index < n {
                for d in 0..<dim { c[d] += input.flat[m.index * dim + d] }
            }
            centroids.append(unit(c))
        }

        // —— 逐脸:对本簇质心的相似度、最像 / 次像的人物、最像的小簇 ——
        var simCentroid = [Float](repeating: .nan, count: n)
        var bestCi = [Int](repeating: -1, count: n), bestSim = [Float](repeating: -2, count: n)
        var secondCi = [Int](repeating: -1, count: n), secondSim = [Float](repeating: -2, count: n)
        var bestSmallCi = [Int](repeating: -1, count: n), bestSmallSim = [Float](repeating: -2, count: n)
        input.flat.withUnsafeBufferPointer { fb in
            let base = fb.baseAddress!
            func dotRow(_ i: Int, _ c: [Float]) -> Float {
                var s: Float = 0
                let a = i * dim
                for d in 0..<dim { s += base[a + d] * c[d] }
                return s
            }
            for i in 0..<n {
                if clusterOf[i] >= 0 { simCentroid[i] = dotRow(i, centroids[clusterOf[i]]) }
                for ci in personList {
                    let s = dotRow(i, centroids[ci])
                    if s > bestSim[i] {
                        secondSim[i] = bestSim[i]; secondCi[i] = bestCi[i]
                        bestSim[i] = s; bestCi[i] = ci
                    } else if s > secondSim[i] {
                        secondSim[i] = s; secondCi[i] = ci
                    }
                }
                for ci in smallList {
                    let s = dotRow(i, centroids[ci])
                    if s > bestSmallSim[i] { bestSmallSim[i] = s; bestSmallCi[i] = ci }
                }
            }
        }
        func rowDot(_ i: Int, _ j: Int) -> Float {
            var s: Float = 0
            let a = i * dim, b = j * dim
            for d in 0..<dim { s += input.flat[a + d] * input.flat[b + d] }
            return s
        }
        func nameOf(_ ci: Int) -> String {
            ci < 0 ? "-" : (input.names[ci] ?? "未命名#\(ci)")
        }

        // —— 计数 ——
        var personFaces = 0, smallFaces = 0, none = 0, removed = 0
        var nearLine = 0, near030 = 0, below030 = 0
        for i in 0..<n {
            if clusterOf[i] >= 0 {
                if input.persons.contains(clusterOf[i]) { personFaces += 1 } else { smallFaces += 1 }
            } else {
                none += 1
                if input.rawGrouped.contains(i) { removed += 1 }
                if bestSim[i] >= input.absorbLine { nearLine += 1 }
                else if bestSim[i] >= 0.30 { near030 += 1 }
                else { below030 += 1 }
            }
        }
        let photoSet = Set(input.refs)
        report.lines.append(
            "归组取证[脸] 模型=\(input.modelBytes > 0 ? "\(input.modelBytes)B" : "未知") 脸=\(n) 有脸照片=\(photoSet.count) "
            + "簇=\(clusters.count)(人物 \(personList.count) 个)| 人物脸=\(personFaces) 小簇脸=\(smallFaces) "
            + "不在任何簇=\(none)(其中合并后被剔=\(removed))| 落单脸对最像的人物: "
            + "≥\(f2(input.absorbLine)) \(nearLine) 张 / 0.30~\(f2(input.absorbLine)) \(near030) 张 / <0.30 \(below030) 张")

        // —— 每个人物 ——
        var personRows: [String] = []
        struct PersonStat {
            var ci = 0, name = "", faces = 0, photos = 0, pairSample = 0
            var minC: Float = 0, p5C: Float = 0, medC: Float = 0
            var minPair: Float = 0, p1Pair: Float = 0, medPair: Float = 0
            var maxOther: Float = -2, maxOtherName = "-"
        }
        var stats: [PersonStat] = []
        var namedFacesC: [Float] = [], namedPairs: [Float] = []
        var namedMaxOther: Float = -2, namedMaxOtherName = "-"
        var namedPersons = 0
        for ci in personList {
            var st = PersonStat()
            st.ci = ci; st.name = nameOf(ci)
            let idx = clusters[ci].map(\.index).filter { $0 >= 0 && $0 < n }.sorted()
            st.faces = idx.count
            st.photos = clusterPhotos[ci].count
            let simsC = idx.map { simCentroid[$0] }.sorted()
            st.minC = simsC.first ?? 0
            st.p5C = pct(simsC, 0.05)
            st.medC = pct(simsC, 0.5)
            let sample = strideSample(idx, cap: 200)
            st.pairSample = sample.count
            var pairs: [Float] = []
            for x in 0..<sample.count {
                for y in (x + 1)..<sample.count { pairs.append(rowDot(sample[x], sample[y])) }
            }
            pairs.sort()
            st.minPair = pairs.first ?? 0
            st.p1Pair = pct(pairs, 0.01)
            st.medPair = pct(pairs, 0.5)
            for i in idx {
                let otherIsBest = bestCi[i] != ci
                let s = otherIsBest ? bestSim[i] : secondSim[i]
                let c = otherIsBest ? bestCi[i] : secondCi[i]
                if s > st.maxOther { st.maxOther = s; st.maxOtherName = nameOf(c) }
            }
            stats.append(st)
            if let nm = input.names[ci], !nm.isEmpty {
                namedPersons += 1
                namedFacesC.append(contentsOf: simsC)
                namedPairs.append(contentsOf: pairs)
                if st.maxOther > namedMaxOther { namedMaxOther = st.maxOther; namedMaxOtherName = st.maxOtherName }
            }
        }
        stats.sort { $0.faces > $1.faces }
        for st in stats {
            personRows.append([String(st.ci), st.name, String(st.faces), String(st.photos),
                               f2(st.minC), f2(st.p5C), f2(st.medC), String(st.pairSample),
                               f2(st.minPair), f2(st.p1Pair), f2(st.medPair), f2(st.maxOther), st.maxOtherName]
                .joined(separator: "\t"))
        }
        report.personTSV = personHeader + "\n" + personRows.joined(separator: "\n") + (personRows.isEmpty ? "" : "\n")
        namedFacesC.sort(); namedPairs.sort()
        report.lines.append(
            "归组取证[线] 有名字的人物 \(namedPersons) 个、脸 \(namedFacesC.count) 张: "
            + "对本人平均脸 最低=\(f2(namedFacesC.first ?? 0)) p5=\(f2(pct(namedFacesC, 0.05))) 中位=\(f2(pct(namedFacesC, 0.5))) | "
            + "本人脸两两(每人抽 ≤200) 最低=\(f2(namedPairs.first ?? 0)) p1=\(f2(pct(namedPairs, 0.01))) 中位=\(f2(pct(namedPairs, 0.5))) | "
            + "对别的人物最高=\(f2(namedMaxOther))(\(namedMaxOtherName))")
        for st in stats.prefix(15) {
            report.lines.append(
                "归组取证[人] \(st.name) 脸=\(st.faces) 照片=\(st.photos) | 对平均脸 最低=\(f2(st.minC)) p5=\(f2(st.p5C)) 中位=\(f2(st.medC)) | "
                + "两两(\(st.pairSample) 张抽样) 最低=\(f2(st.minPair)) p1=\(f2(st.p1Pair)) 中位=\(f2(st.medPair)) | "
                + "对别人最高=\(f2(st.maxOther))(\(st.maxOtherName))")
        }

        // —— 标签外:带名字标签、脸却不在本人簇里的照片 ——
        var facesByRef: [String: [Int]] = [:]
        for i in 0..<n { facesByRef[input.refs[i], default: []].append(i) }
        // 按名字反查的标签:ref → 名字集合(含有脸照片上 tagsByRef 没覆盖的)
        var tagNamesByRef: [String: Set<String>] = [:]
        for (nm, rs) in input.taggedRefsByName {
            for r in rs { tagNamesByRef[r, default: []].insert(nm) }
        }
        func tagsOf(_ ref: String) -> String {
            Set((input.tagsByRef[ref] ?? []) + Array(tagNamesByRef[ref] ?? [])).sorted().joined(separator: "|")
        }
        // 要查的名字 = 人物簇的名字 ∪ 反查表里的名字(没成人物、或库里没脸的也查)
        let nameToCIs: [String: [Int]] = Dictionary(
            grouping: input.names.filter { !$0.value.isEmpty }, by: { $0.value })
            .mapValues { $0.map(\.key).sorted() }
        var allNames = Set(nameToCIs.keys)
        for nm in input.taggedRefsByName.keys where !nm.isEmpty { allNames.insert(nm) }
        for name in allNames.sorted() {
            let cis = nameToCIs[name] ?? []
            let memberFaces = Set(cis.flatMap { clusters[$0].map(\.index) })
            let tagged = Set((input.taggedRefsByName[name] ?? [])
                             + input.tagsByRef.filter { $0.value.contains(name) }.map(\.key)).sorted()
            var inside = 0
            var noFace: [String] = []
            var outside: [String] = []
            for ref in tagged {
                let fs = (facesByRef[ref] ?? []).filter { $0 >= 0 && $0 < n }
                if fs.isEmpty { noFace.append(ref8(ref)); continue }
                if fs.contains(where: { memberFaces.contains($0) }) { inside += 1; continue }
                var bestMean: Float = -2, bestKnn: Float = -2
                var otherSim: Float = -2, otherName = "-"
                for f in fs {
                    for ci in cis { bestMean = max(bestMean, rowDotVec(f, centroids[ci], input.flat, dim)) }
                    for m in memberFaces { bestKnn = max(bestKnn, rowDot(f, m)) }
                    let c = cis.contains(bestCi[f]) ? secondCi[f] : bestCi[f]
                    let s = cis.contains(bestCi[f]) ? secondSim[f] : bestSim[f]
                    if s > otherSim { otherSim = s; otherName = nameOf(c) }
                }
                outside.append("\(ref8(ref)) 对平均脸 \(f2(bestMean)) 对最近的脸 \(f2(bestKnn))(最像别人 \(otherName) \(f2(otherSim)))")
            }
            if !noFace.isEmpty || !outside.isEmpty {
                report.lines.append(
                    "归组取证[标签外] \(name): 带标签照片 \(tagged.count) 张, 脸在本人簇里 \(inside) 张, "
                    + "库里没脸 \(noFace.count) 张\(noFace.isEmpty ? "" : ":" + noFace.joined(separator: " ")), "
                    + "脸不在本人簇里 \(outside.count) 张\(outside.isEmpty ? "" : ":" + outside.prefix(6).joined(separator: " | ")))")
            }
        }

        // —— 脸表 ——
        var rows: [String] = []
        rows.reserveCapacity(n + 1)
        for i in 0..<n {
            let ci = clusterOf[i]
            let status = ci < 0 ? "none" : (input.persons.contains(ci) ? "person" : "small")
            let tags = (input.tagsByRef[input.refs[i]] ?? []).joined(separator: "|")
            rows.append([ref8(input.refs[i]), "\(i)", status, "\(ci)",
                         ci < 0 ? "0" : "\(clusters[ci].count)", ci < 0 ? "-" : nameOf(ci),
                         ci < 0 ? "-" : f2(simCentroid[i]),
                         bestCi[i] < 0 ? "-" : "\(bestCi[i])", f2(bestSim[i]),
                         secondCi[i] < 0 ? "-" : "\(secondCi[i])", f2(secondSim[i]),
                         bestSmallCi[i] < 0 ? "-" : "\(bestSmallCi[i])", f2(bestSmallSim[i]), tags]
                .joined(separator: "\t"))
        }
        report.faceTSV = faceHeader + "\n" + rows.joined(separator: "\n") + "\n"

        // —— 零脸:牌上有人、或带名字标签,而库里没脸的照片 ——
        // (批183:原先只看牌;带名字标签却没脸、牌上也没写有人的照片也要进表、进抽检候选)
        var zero: [(ref: String, plate: String, tags: String)] = []
        var peoplePlates = 0
        var zeroSeen = Set<String>()
        for (ref, plate) in input.plates where QueryUnderstanding.plateHasPerson(plate) {
            peoplePlates += 1
            if photoSet.contains(ref) { continue }
            zeroSeen.insert(ref)
            zero.append((ref, plate, tagsOf(ref)))
        }
        let zeroPlateCount = zero.count
        for (name, refs) in input.taggedRefsByName where !name.isEmpty {
            for ref in refs where !photoSet.contains(ref) && !zeroSeen.contains(ref) {
                zeroSeen.insert(ref)
                zero.append((ref, input.plates[ref] ?? "(无牌)", tagsOf(ref)))
            }
        }
        // 带名字标签却没脸的:按名字计数(摘要行用);其中牌上没写有人的单列——它们以前四张表里都没有
        var taggedNoFace: [String: [String]] = [:]
        var taggedNoFaceNoPlate = 0
        for z in zero where !z.tags.isEmpty {
            for nm in z.tags.split(separator: "|").map(String.init) {
                taggedNoFace[nm, default: []].append(ref8(z.ref))
            }
            if !QueryUnderstanding.plateHasPerson(z.plate) { taggedNoFaceNoPlate += 1 }
        }
        zero.sort { a, b in
            let ta = !a.tags.isEmpty, tb = !b.tags.isEmpty
            return ta != tb ? ta : a.ref < b.ref
        }
        var zeroTagged = 0
        let zeroRows = zero.map { z -> String in
            if !z.tags.isEmpty { zeroTagged += 1 }
            return [ref8(z.ref), z.plate, z.tags].joined(separator: "\t")
        }
        report.zeroFaceTSV = zeroFaceHeader + "\n" + zeroRows.joined(separator: "\n") + (zeroRows.isEmpty ? "" : "\n")
        report.zeroFaceSample = Array(zero.prefix(max(0, input.sampleCap)).map(\.ref))
        report.lines.append(
            "归组取证[零脸] 牌上有人的照片=\(peoplePlates), 其中库里一张脸都没有=\(zeroPlateCount); "
            + "另有牌上没写有人、但带名字标签而没脸的 \(zero.count - zeroPlateCount) 张 → 零脸表共 \(zero.count) 张(带名字标签的 \(zeroTagged) 张); "
            + "抽检候选 \(report.zeroFaceSample.count) 张(后台重新检测,结果见 归组取证-补检.tsv)")
        if !taggedNoFace.isEmpty {
            let parts = taggedNoFace.sorted { $0.key < $1.key }
                .map { "\($0.key) \($0.value.count) 张:\($0.value.sorted().prefix(5).joined(separator: " "))" }
            report.lines.append(
                "归组取证[标签没脸] 带名字标签却库里没脸的照片 = \(zeroTagged) 张, 其中牌上没写有人的 \(taggedNoFaceNoPlate) 张 | "
                + parts.joined(separator: " | "))
        }
        return report
    }

    // MARK: - 零脸抽检(PeopleView 重新检测后调用)

    /// total = 抽检候选的总数(含取不到图的);缺省 = 行数
    static func sampleReport(_ rows: [SampleRow], total: Int? = nil) -> (lines: [String], tsv: String) {
        var detected = 0, sized = 0, yawked = 0, qualityKilled = 0, passed = 0
        for r in rows {
            if r.landmarks > 0 || r.rectangles > 0 { detected += 1 }
            if r.afterSize > 0 { sized += 1 }
            if r.afterYaw > 0 { yawked += 1 }
            if r.afterYaw > r.afterQuality { qualityKilled += 1 }
            if r.afterQuality > 0 { passed += 1 }
        }
        let unfetched = max(0, (total ?? rows.count) - rows.count)
        let lines = [
            "归组取证[补检] 抽检 \(total ?? rows.count) 张零脸照片(取不到图 \(unfetched) 张): 重新检测能检出脸的 \(detected) 张 | 过尺寸关 \(sized) 张 | 过姿态关 \(yawked) 张 | "
                + "被质量分(<\(FaceGatePolicy.minQuality))挡掉 \(qualityKilled) 张 | 三道关都过 \(passed) 张(这些照片入库时本该有脸——漏检或入库分辨率更低)",
        ]
        let body = rows.map { r in
            [ref8(r.ref), String(r.landmarks), String(r.rectangles), String(r.afterSize), String(r.afterYaw),
             String(r.afterQuality), list(r.widthsPct), list(r.yawsDeg), list(r.qualities)].joined(separator: "\t")
        }
        return (lines, sampleHeader + "\n" + body.joined(separator: "\n") + (body.isEmpty ? "" : "\n"))
    }

    // MARK: - 落盘

    /// 写三张表到「文件」App → 智搜(每次归组覆盖);返回写成功的文件名。directory 参数给测试用
    @discardableResult
    static func write(_ report: Report, directory: URL? = nil) throws -> [String] {
        let dir = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var written: [String] = []
        for (name, text) in [("归组取证-脸.tsv", report.faceTSV), ("归组取证-人.tsv", report.personTSV),
                             ("归组取证-零脸.tsv", report.zeroFaceTSV)] {
            try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
            written.append(name)
        }
        return written
    }

    /// 追加写抽检表(后台补一张)
    static func writeSample(_ tsv: String, directory: URL? = nil) throws {
        let dir = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try tsv.write(to: dir.appendingPathComponent("归组取证-补检.tsv"), atomically: true, encoding: .utf8)
    }

    // MARK: - 「人物归组」页实际显示的组(批185)

    /// 页面上的一个组(按照片数排好的显示顺序):标题与界面一致,未命名的人物带簇号(未命名#29),
    /// 另给头尾各几张照片的 ref 与拍摄日期——那一页太长截不了图,对着这张表就能知道屏幕上是什么
    struct GroupRow {
        var order: Int
        var title: String
        var photos: Int
        var members: [Int]
        var withOthers: Bool
        var samples: [String]
    }

    static let groupHeader = ["order", "title", "photos", "members", "withOthers", "samples"].joined(separator: "\t")

    /// 摘要行每 6 个组一行(整页几十个组,一行放不下)
    static func groupReport(_ rows: [GroupRow], named: Int, persons: Int) -> (lines: [String], tsv: String) {
        var lines: [String] = []
        let head = "归组取证[组] 人物 \(persons) 个、有名字 \(named) 个、页面 \(rows.count) 组(不足 10 张的默认折叠)"
        lines.append(head)
        var chunk: [String] = []
        for r in rows {
            chunk.append("#\(r.order) \(r.title) \(r.photos) 张")
            if chunk.count == 6 {
                lines.append("归组取证[组] " + chunk.joined(separator: " | "))
                chunk = []
            }
        }
        if !chunk.isEmpty { lines.append("归组取证[组] " + chunk.joined(separator: " | ")) }
        var tsv = groupHeader + "\n"
        for r in rows {
            tsv += [String(r.order), r.title, String(r.photos), r.members.map(String.init).joined(separator: ","),
                    r.withOthers ? "1" : "0", r.samples.joined(separator: " ")].joined(separator: "\t") + "\n"
        }
        return (lines, tsv)
    }

    static func writeGroups(_ tsv: String, directory: URL? = nil) throws {
        let dir = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try tsv.write(to: dir.appendingPathComponent("归组取证-组.tsv"), atomically: true, encoding: .utf8)
    }

    // MARK: - 小工具

    static func ref8(_ ref: String) -> String { String(ref.prefix(8)) }

    static func f2(_ v: Float) -> String {
        v.isNaN || v.isInfinite ? "-" : String(format: "%.2f", v)
    }

    static func pct(_ sorted: [Float], _ q: Float) -> Float {
        guard !sorted.isEmpty else { return 0 }
        let pos = min(sorted.count - 1, max(0, Int((Float(sorted.count - 1) * q).rounded())))
        return sorted[pos]
    }

    /// 等距抽样(下标小的在前,确定性)
    static func strideSample(_ idx: [Int], cap: Int) -> [Int] {
        guard idx.count > cap, cap > 0 else { return idx }
        let stride = Double(idx.count) / Double(cap)
        return (0..<cap).map { idx[min(idx.count - 1, Int(Double($0) * stride))] }
    }

    private static func unit(_ v: [Float]) -> [Float] {
        let n = sqrt(zip(v, v).reduce(0) { $0 + $1.0 * $1.1 })
        return n > 1e-8 ? v.map { $0 / n } : v
    }

    private static func rowDotVec(_ i: Int, _ c: [Float], _ flat: [Float], _ dim: Int) -> Float {
        var s: Float = 0
        let a = i * dim
        for d in 0..<dim { s += flat[a + d] * c[d] }
        return s
    }

    private static func list(_ v: [Int]) -> String { v.map(String.init).joined(separator: ",") }
}
