import SwiftUI
import Photos
import Accelerate
import UIKit

/// 人物组合分组:①人脸向量聚类确定「总共几个人」;②每张照片按检出脸
/// 归出「主角是哪几个人」的集合;③照片归入且只归入该集合对应的组——
/// abc 三个不同的人,至多 {a}{b}{c}{a×b}{a×c}{b×c}{a×b×c} 七组(用户定稿
/// 的本体论;146 的「人物为组+组内分节」把合影同时算进主角组和分节,
/// 照片被重复归属,用户实测推翻)。
/// 防碎机制:只出现过一两次的路人脸/误检脸不成「人物」,不参与组合键
/// (「判断一张照片主角是哪几个人」——路人不是主角),组合数因此有界。
/// 命名 = 给「这个人」出现的全部照片(含合照)写同名标签,搜索名字即命中
struct ComboGroup: Identifiable {
    let id: Int
    let members: [Int]        // 主角人物簇 id;空 = 全是路人/未识别脸
    let refs: [String]
    let scores: [Float]       // 每张照片在其主角簇内的最高相似度
    /// 该组照片都有「主角级但认不出是谁」的同行脸(侧脸/模糊,身份匹配不可行)。
    /// 单人组只放真单人照(用户三轮定稿:认出的进组合组,认不出的进「与其他人」,
    /// 纯背景小脸不算)。157 教训:必须逐张分流,不能组级打标
    var withOthers: Bool = false
}

/// 归组结果快照(落库 people_results 表)。人名不存——水化时按当前标签重推,
/// 重命名/清标签后重开面板即自动生效;指纹随快照存,人脸数据一变作废
private struct PeopleSnapshot: Codable {
    struct Group: Codable {
        var members: [Int]
        var refs: [String]
        var scores: [Float]
        var withOthers: Bool
    }
    var groups: [Group]
    var personRefs: [Int: [String]]
    var totalPersons: Int
    var unknownCount: Int
    var savedAt: Date?   // 旧快照无此字段,可选保证可解码
    /// 每张keyed照片的归类理由 [ref: [reason, note]](165 起;旧快照无此字段=nil,
    /// 单人组详情页据此标注「为什么算单人」)
    var reasons: [String: [Int]]?
    /// 逐脸匹配明细(166 起):ref → 「共N脸: c3@0.65>c7@0.21S | …」,
    /// 长按照片可读,把每张合影漏进单人组的裁决依据摆到台面上
    var details: [String: String]?
    /// 名字判定的分母口径(第四十二批起):名字过半判据在入库簇照片上算
    /// (标签历史上写在簇命中照片上,含补认的全量 personRefs 会稀释判据);
    /// 水化重推名字必须用同口径,否则补标签失败过的会话重启后人物变「未命名」。
    /// 旧快照无此字段=nil → 退回 personRefs
    var nameScope: [Int: [String]]?
    /// 产出这份快照的那一轮归组的编号(批193;旧快照无此字段=nil):补认缓存行只有出自这一轮的才能接着用——
    /// 中途被掐死的那一轮写的行,簇号是那一轮的,和这份快照的簇对不上
    var runId: String?
}

/// 归组扫描共享状态:挂在 AppModel 一份,视图只观察。
/// 160 的教训:结果放在 sheet 的 @State 里,用户长扫描期间关面板等全局弹窗
/// (两轮实测都是这个习惯),完成时结果写进已销毁的视图,重开面板=全新空视图,
/// 「扫描完没有结果生成」。搬进共享对象后:关了再开照常显示进度/结果;
/// 跨视图实例的防重复扫描守卫也才真正生效(@State 私有,守不住新实例)
@MainActor
final class PeopleModel: ObservableObject {
    @Published var scanning = false
    @Published var progress: (done: Int, total: Int)?
    @Published var groups: [ComboGroup] = []
    @Published var personNames: [Int: String] = [:]   // 簇 → 显示名(标签覆盖达标)
    @Published var personRefs: [Int: [String]] = [:]  // 簇 → 该人全部照片(命名打标签范围)
    @Published var assets: [String: PHAsset] = [:]
    @Published var totalPersons = 0
    @Published var unknownCount = 0
    /// 当前结果的产生时间(扫描完成/快照水化),结果页顶部标注——
    /// 没有它,自动恢复的结果看起来像"凭空冒出"(163 用户反馈)
    @Published var lastScanAt: Date?
    /// 每张照片的归类理由(165 起):单人组详情页标注「为什么算单人」——
    /// 0 全部强匹配 / 1 弱分回退(note=被吞脸最低分×100) / 2 iCloud取图失败 /
    /// 3 复检未检出人脸。用户报"合影还在单人组"时一眼定位到哪条路径
    @Published var reasons: [String: (reason: Int, note: Int)] = [:]
    /// 逐脸匹配明细(166 起,与 reasons 同源):长按照片显示每张脸的匹配分与裁决
    @Published var details: [String: String] = [:]
    /// 每个人物簇**自己的**照片(名字判定的分母;批186 起也用来记名字的锚——
    /// 命名时「这组是哪几张照片」要取它,不能用含合影的 personRefs)
    @Published var nameScope: [Int: [String]] = [:]
    /// 归组跑着的时候又有人要求重算(剔除照片 / 恢复 / 命名要合并):记下来,
    /// 这一跑结束立刻补跑一次——以前直接丢掉,界面停在旧结果上(用户 2026-11-30
    /// 「在一组里剔除不相关相片也失败」)
    var rerunRequested = false
    /// 批192 / 193:打开面板时自动做一次增量归组(快照里还有同名没并到的簇,或快照的人脸数据 / 排除数已经变了)——
    /// 每次启动只做一次
    var autoRefreshedThisLaunch = false
    /// 上一轮**做完的**归组的编号(批193):补认缓存行只有出自这一轮的才能用(与快照的簇号同一套);
    /// 空串只出现在还没水化 / 还没做完过归组的时候,取缓存前会被换成 `PeopleIncremental.noRunId`。
    /// 批197:@Published——组详情页靠「编号变了」知道这一轮归组做完了(做完才按剩下的照片找回正在看的那一组)
    @Published var runId: String = ""
    /// 批197:页面里的一句话状态(已移出 N 张、已归到「X」、补认认出 N 张…)。人物归组页开着的时候不再弹全局「完成」框——
    /// 每处理一步都要点一次「好」,打断「选完一组马上处理下一组」;写在这里,6 秒后自动消失
    @Published var statusNote = ""
    private var statusNoteToken = UUID()
    /// 人物归组页(弹层)现在开着吗:归组做完的汇总,开着写页面里,关着才弹全局框
    var panelVisible = false
    /// 批200:一次操作要报的结果(用户 2026-12-01:「用户做完都没有任何信心合并成功了,提醒啦,现在多少张,
    /// 合并完多少张啦」)——归组做完时按它算出「原来 M 张 → 现在 K 张」。
    /// 批201:按人物名字的**集合**找组,不按标题——标题里人物的顺序是簇号顺序,他写「青青×红扬×杨如」对不上「红扬 × 杨如 × 青青」
    var pendingReport: (names: Set<String>, moved: Int, before: Int)?
    /// 批202:用户刚认定过的人物(点名字并进去 / 命名后合并)——这一轮归组做完,把他的照片按归组出来的组锁定
    var pendingLockPersons: Set<String> = []
    /// 批212:升级后第一次进归组页清掉的残留旧名字标签(那句话)——紧接着的自动归组做完时并进页面里的话,别被盖掉
    var sweptNote: String?
    /// 批214:上一轮没写完的名字标签正在后台补(进归组页触发)——别重复补
    var tagSyncRetrying = false
    /// sticky = 不自动消失(操作结果要留到他看到;批200);普通状态句 6 秒后消失
    func note(_ text: String, sticky: Bool = false) {
        statusNote = text
        statusNoteToken = UUID()
        guard !sticky else { return }
        let token = statusNoteToken
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if statusNoteToken == token { statusNote = "" }
        }
    }
}

/// 批197:正在打开的那一组(人物归组页 → 组详情)。`id` 是打开时生成的固定编号:归组之后簇号、标题都会变,
/// 只有照片不会变——归组做完,PeoplePanel 按这一组**剩下的照片**在最新结果里找回它、重写下面的数据;
/// 详情页的编号不变,就不会被换成别的组或弹回上一层
/// 一句话状态 / 操作结果(批197 写在列表里;批201 钉在导航栏下面——列表一滚就看不到,他以为没有提示)
struct StatusBanner: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.footnote)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background(Color(.systemBackground))
    }
}

struct OpenGroup: Identifiable, Hashable {
    let id = UUID()
    var members: [Int]
    var refs: [String]
    var scores: [Float]
    var title: String
    var withOthers: Bool
}

struct PeopleView: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        PeoplePanel(m: app.people)
            // 批197:记下人物归组页开没开着(归组做完的汇总:开着写页面里,关着才弹全局框);
            // 批199:开 / 关各记一行——用户报「归组页自己退出」,以前日志里看不出页面是什么时候没的
            .onAppear {
                app.people.panelVisible = true
                IndexingCoordinator.DiagLog.shared.event("人物归组页: 打开")
            }
            .onDisappear {
                app.people.panelVisible = false
                IndexingCoordinator.DiagLog.shared.event("人物归组页: 关闭")
            }
    }
}

struct PeoplePanel: View {
    @ObservedObject var m: PeopleModel
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var faceTotal = 0
    @State private var showingSmall = false
    @State private var confirmClearTags = false
    @State private var blockedCount = 0
    /// 已隐藏的排除照片数(批191:照片照样不参与归组,只是不在名单里)
    @State private var hiddenBlockedCount = 0
    /// 「已排除照片」页(批190)
    @State private var showingExcluded = false
    /// 批197:正在看的那一组(组详情页)。归组之后由 refreshOpenGroup 按剩下的照片找回、重写
    @State private var openGroup: OpenGroup?
    /// 批198:正在把某个小组认定成某个人(期间名字按钮不可点)
    @State private var assigningSmall = false
    /// 批198:上一步并进去的是哪一组、哪个名字——点错了能马上撤回
    @State private var lastMerge: LastMerge?
    /// 批204:「把小组划到大组」里点开看大图的那一张
    @State private var stripHit: DisplayHit?
    private struct LastMerge {
        var name: String
        var refs: [String]       // 打了名字标签的照片(personRefs)
        var coreRefs: [String]   // 这个簇自己的照片(nameScope),记锚用的
        var shown: String        // 并进去之前的组名,如「未命名#14」
    }
    /// 有名字的人物(同一个名字只列一次)
    private struct NamedPerson: Identifiable {
        var name: String
        var photos: Int
        var id: String { name }
    }
    /// 批193:归组取证表的开关(默认关)。以前每次归组——包括移出 / 命名后几秒的增量——都重算诊断、写 4~5 张表,
    /// 归组完还在后台对 200 张零脸照片取图检测;现在排查问题时才打开
    @AppStorage("peopleDiagnostics") private var diagnosticsOn = false
    /// 批205:设置区要显示的人脸统计——以前每画一次界面就查一次库(主线程),排在同步的写事务后面就卡;改成进页面 / 归组做完时后台查一次
    @State private var faceStats = (photos: 0, done: 0)

    // 精确档固定参数(153 用户定稿:去掉三档,只要精确;拿不准一律进不确定组)。
    // r50 ArcFace 尺度,CI 真实照片实测:同人最低 0.484、跨人最高 0.162,
    // 中间 0.2~0.45 是空带
    private let threshold: Float = 0.60                     // 入组(对锚)
    private var link: Float { max(threshold - 0.14, 0.28) } // 组间质心连接(空带下段)
    /// 垃圾剔除线:合并完成后与组锚相似低于它的成员移出组(成为单例);
    /// 模糊/误检脸(141 的「最弱 -6%」)由此清出大组
    private let expelFloor: Float = 0.18
    /// 逐脸核验底线(对簇质心/平均脸)= 真实同人下限 0.484 取整:
    /// 低于它 = 比最难的真同人样本还不像,只能是别人/打印脸/误检 → 不确定组。
    /// 批183 0.48 → 0.40(用户 2026-11-30「好的按你主意做」):3 (43) 取证——不在任何簇的 63 张脸里,
    /// 对某个人物 ≥0.43 的 14 张全是被这条线剔掉的本人(程玉婷 0.45~0.48 十张、杨如 0.43~0.47 四张,
    /// 其中两张带「杨如」标签作证);家人之间最高 0.41~0.58(青青↔红扬 0.44 / 0.46、杨如↔红扬 0.41 / 0.46、
    /// 球球↔默默 0.51 / 0.58),0.40 放在家人带之下、真本人带之内——球球↔默默 是例外,装机时要看
    private let verifyFloor: Float = 0.40
    /// 「人物」门槛:簇至少覆盖 3 张不同照片。更小的簇是一次性路人/海报误检,
    /// 不参与组合键——这是组合数不被噪声撑爆的关键(145 组合分组的教训)
    private let personMinPhotos = 3
    /// 簇内内聚底线:成员对簇质心(平均脸)的平均相似度过低 → 整簇解散
    /// (簇级兜底;148 实测打印脸被质心连接链式串成「假人物」巨组的教训)
    private let coherenceFloor: Float = 0.45
    /// 簇内双峰拆分线(第十二批):两个长相相近的人(实测两个从未同框的
    /// 小孩)被质心连接并成一簇,混合质心落在两人中间、verify/coherence
    /// 全放行——对每簇做余弦 2-均值,两半质心相似度低于该线才拆。
    /// 同人按姿态/年代分的两半质心都逼近本人平均脸(≥0.65+);两个相近的
    /// 人各为一半约 0.5。误拆(一个真人被撕成两簇)→升 0.60~0.62;相近的
    /// 人仍并在一起 → 降 0.55。**第二十二批 0.58→0.62:用户实测程玉婷被
    /// 撕成 3+ 碎片(三个「程玉婷 与其他人」组并存 434/25/21),收紧**
    private let splitFloor: Float = 0.62
    /// 人名认定门槛(≥3 票且过半)在 deriveNames 里:扫描完成与快照水化
    /// 共用同一判据。148 教训:只看覆盖率时,小簇带 1 张污染标签=覆盖率 100%

    var body: some View {
        NavigationStack {
            Form {
                // 结果置顶:扫完当场/重开面板,第一屏就是结果列表——结果排在
                // 设置区下面时,完成后停在设置区视角的用户会以为"没有结果"
                if !m.groups.isEmpty {
                    resultsSection
                    // 批198:有没名字的人物、也有起了名字的人物时才有东西可划
                    if !assignable.isEmpty, !namedPersons.isEmpty { assignSection }
                } else if !m.scanning, faceTotal == 0 {
                    Section {
                        Text(emptyHint).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if m.scanning, let p = m.progress, p.total > 0 {
                    Section {
                        ProgressView(value: Double(p.done) / Double(p.total))
                        Text("已处理 \(p.done)/\(p.total)")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                setupSection
            }
            .navigationTitle("人物归组")
            .navigationBarTitleDisplayMode(.inline)
            // 批197 / 201:刚处理完的那一步 / 归组做完的结果钉在导航栏下面,不随列表滚走
            .safeAreaInset(edge: .top, spacing: 0) {
                if !m.statusNote.isEmpty { StatusBanner(text: m.statusNote) }
            }
            .onAppear {
                refreshFaceStats()
                refreshBlockedCounts()
                hydrateIfNeeded()
                retryPendingTagSyncIfIdle()   // 批214:上一轮没写完的名字标签,进页补上(重复进页只补一次)
                rerunAfterScanIfRequested()
            }
            // 批186:扫描期间收到的重算请求(剔除照片 / 恢复 / 命名要合并)在扫描结束时补跑
            .onChange(of: m.scanning) { _, scanning in
                if !scanning {
                    refreshFaceStats()
                    rerunAfterScanIfRequested()
                }
            }
            // 批197:归组做完(编号变了)/ 有人改名 → 按剩下的照片在最新结果里找回正在看的那一组、重写它的数据;
            // 这一组没了(照片全移出 / 全指给了别的人)才回到列表
            .onChange(of: m.runId) { _, _ in
                refreshOpenGroup()
                reportResult()
            }
            .onChange(of: m.personNames) { _, _ in refreshOpenGroup() }
            .navigationDestination(item: $openGroup) { item in
                ClusterDetailView(group: item, personNames: $m.personNames, people: m,
                                  onExclude: { refs in excludeNow(refs) },
                                  onMerge: { from, into in mergeNow(from, into: into) },
                                  onDetach: { refs, name in detachNow(refs, name: name) },
                                  onNamed: { mi in lockPersonNow(mi) },
                                  onConfirm: { g in confirmGroupNow(g) },
                                  onCombo: { refs, target in comboNow(refs, target: target) })
            }
            .sheet(item: $stripHit) { hit in DetailSheet(hit: hit) }
            .confirmationDialog("确定清除全部人名标签?", isPresented: $confirmClearTags,
                                titleVisibility: .visible) {
                Button("清除全部人名标签", role: .destructive) { clearTags() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除现有的人物命名(分组结构不受影响,组名全部变回「未命名」);确认单人分组无误后再重新命名")
            }
            // 批190 / 191(用户 2026-11-30:「16 张做一个入口支持恢复或者删除」→「从相册删除,或者别再出现在名单,
            // 除非选择恢复,两种方式兼而有之」):已排除的照片能看、能单张恢复 / 隐藏 / 删除。
            // 在这一页里恢复过的,关掉它时做一次增量归组(照片回到聚类里,相关的簇重算);隐藏不触发归组
            .sheet(isPresented: $showingExcluded) {
                ExcludedPhotosView(
                    onRestored: {
                        refreshBlockedCounts()
                        start()
                    },
                    onChanged: { refreshBlockedCounts() })
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") {
                        IndexingCoordinator.DiagLog.shared.event("人物归组页: 用户点「关闭」")
                        dismiss()
                    }
                }
            }
        }
    }

    // MARK: - 设置区

    private var emptyHint: String {
        if app.models.state(for: .face) != .ready {
            return "人脸模型未安装:请先在「设置」导入包含人脸模型(FaceEmbedder)的新模型包,再回资料库点「同步新增内容」补人脸数据。"
        }
        return "库内还没有人脸数据:回资料库点「同步新增内容」补全(约 30-60 分钟,可中断可续)。"
    }

    private var setupSection: some View {
        Section("归组设置") {
            let stats = faceStats
            Text(faceTotal > 0
                 ? "已入库人脸 \(faceTotal) 张(\(stats.photos) 张照片)"
                 : "覆盖已索引照片(\(stats.done) 张已做人脸处理)")
                .font(.caption2).foregroundStyle(.secondary)
            Button {
                IndexingCoordinator.DiagLog.shared.event("人物归组: 用户点「开始归组」")
                start()
            } label: {
                if m.scanning {
                    HStack { ProgressView(); Text("扫描中…") }
                } else {
                    Label(faceTotal < 2 ? "人脸数据不足,先同步补全" : "开始归组",
                          systemImage: "person.2")
                }
            }
            .disabled(m.scanning || faceTotal < 2 || app.models.state(for: .face) != .ready)
            if blockedCount > 0 || hiddenBlockedCount > 0 {
                Button {
                    showingExcluded = true
                } label: {
                    Label("已排除 \(blockedCount) 张照片(查看 / 恢复 / 删除)"
                          + (hiddenBlockedCount > 0 ? ",另有 \(hiddenBlockedCount) 张已隐藏" : ""),
                          systemImage: "tray")
                }
            }
            // 批193:取证表改成开关(默认关)——每次归组都写表、归组完再抽检 200 张,费电也让手机在「几秒完事」后还在转
            Toggle("输出归组取证表(排查问题时才开)", isOn: $diagnosticsOn)
            Button(role: .destructive) {
                confirmClearTags = true
            } label: {
                Label("清除全部人名标签", systemImage: "tag.slash")
            }
            Text("合影会自动补认同行者:认得出的进组合组,认不出的进「与某人 与其他人」,纯单人照留在单人组。组内可排除错误照片;命名后搜索名字即命中全部照片。移出的照片在「已排除的照片」里可以查看、恢复、隐藏或删除(隐藏的照样不参与归组,只是不在名单里)。给两个组起同一个名字会先问一句「是不是同一个人」,确认后才整簇合并;要拆开:进那个人的组点「排除」、选照片、点「拆出所选」。人脸认不准时以你为准:合影认不出来,就把那一组命名成「A×B」(A、B 是起过名字的人物),照片归到「A × B」;在单张照片的「我的标签」里打的人名也一样算数。一组里混了几种照片时,点「排除」进入勾选,选中几张后点「给所选 N 张命名」,一轮一轮把它们分回对的组。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    // MARK: - 结果区

    private var resultsSection: some View {
        Section {
            if let t = m.lastScanAt {
                HStack {
                    Text("上次归组 \(Self.timeFmt.string(from: t))——结果已存库,重开不需要重扫")
                        .font(.caption2).foregroundStyle(.tertiary)
                    Spacer()
                    // 常驻重扫入口:结果已水化时也一眼能找到(165 教训:水化旧结果
                    // 置顶+文案「不需要重扫」,用户找不到重扫机会,以为问题没修)
                    Button("重新归组") {
                        IndexingCoordinator.DiagLog.shared.event("人物归组: 用户点「重新归组」")
                        start()
                    }
                        .font(.caption2)
                        .disabled(m.scanning || faceTotal < 2 || app.models.state(for: .face) != .ready)
                }
            }
            ForEach(majorGroups) { g in
                row(g)
            }
            if !minorGroups.isEmpty {
                Button {
                    showingSmall.toggle()
                } label: {
                    Label(showingSmall ? "收起更小的组"
                                       : "还有 \(minorGroups.count) 个不足 \(foldThreshold) 张的小组",
                          systemImage: showingSmall ? "chevron.up" : "chevron.down")
                        .font(.subheadline)
                }
            }
            if showingSmall {
                ForEach(minorGroups) { g in
                    row(g)
                }
            }
        } header: {
            Text("人物 \(m.totalPersons) 人 · \(m.groups.count) 组")
        } footer: {
            Text(m.unknownCount > 0
                 ? "截图/低质量/大侧脸不入库;每张脸都与平均脸核验达标才归属,拿不准的 \(m.unknownCount) 张在「不确定人物」。角标=与平均脸的相似度。不足 \(foldThreshold) 张的组默认折叠。归组含合影第二人现场补认(2048px 复检,约多花几分钟);认不出的同行人照片归「与其他人」;合影里没名字的人也算「与其他人」,只有没名字的人的合影统一在「未命名人物的合影」。给几个组起同一个名字,它们马上并成一组;移出照片也马上生效(都只做增量归组,几秒钟)。"
                 : "截图/低质量/大侧脸不入库;每张脸都与平均脸核验达标才归属,拿不准的进「不确定人物」。角标=与平均脸的相似度。不足 \(foldThreshold) 张的组默认折叠。归组含合影第二人现场补认(2048px 复检,约多花几分钟);认不出的同行人照片归「与其他人」;合影里没名字的人也算「与其他人」,只有没名字的人的合影统一在「未命名人物的合影」。给几个组起同一个名字,它们马上并成一组;移出照片也马上生效(都只做增量归组,几秒钟)。")
        }
    }

    /// 少于 10 张的组默认折叠隐藏(用户指定),主列表只看大组
    private let foldThreshold = 10
    /// 路由规则版本(批199):改了「照片进哪个组」的判据就升一位——升级后第一次打开归组页自动增量归组一次
    private static let routingVersion = "2"
    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
    private var majorGroups: [ComboGroup] { m.groups.filter { $0.refs.count >= foldThreshold } }
    private var minorGroups: [ComboGroup] { m.groups.filter { $0.refs.count < foldThreshold } }

    private func personDisplay(_ ci: Int) -> String {
        let n = m.personNames[ci] ?? ""
        // 批185:未命名的人物带上簇号——与取证表(未命名#29)和屏幕对得上
        //(用户 2026-11-30:「你说的未命名#29我没找到」)
        return n.isEmpty ? "未命名#\(ci)" : n
    }

    private func groupTitle(_ g: ComboGroup) -> String {
        // 成员为空的两组用 withOthers 区分:「不确定人物」(没有任何够得上人物的脸)与
        // 「未命名人物的合影」(批186:照片里只有没名字的人物、且不止一个,不再两两拆成零碎小组)
        guard !g.members.isEmpty else { return g.withOthers ? "未命名人物的合影" : "不确定人物" }
        let parts = g.members.map(personDisplay)
        let base = parts.count == 1 ? parts[0] : parts.joined(separator: " × ")
        return g.withOthers ? "\(base) 与其他人" : base
    }

    private func row(_ g: ComboGroup) -> some View {
        // 缩略图取组内相似度最高的一张(最标准的正面脸)
        let bestIdx = g.scores.indices.max(by: { g.scores[$0] < g.scores[$1] }) ?? 0
        let thumbRef = g.refs.indices.contains(bestIdx) ? g.refs[bestIdx] : g.refs.first
        let weakest = g.scores.filter { $0 < 0.999 }.min()
        // 批197:不用 NavigationLink——它的身份是这一行在列表里的序号,归组之后组的顺序一变,
        // 推开着的详情页就被换成另一组的数据。改成记下「正在看哪一组」+ navigationDestination(item:),
        // 身份是打开时生成的编号,数据由 refreshOpenGroup 归组后重写
        return Button {
            openGroup = OpenGroup(members: g.members, refs: g.refs, scores: g.scores,
                                  title: groupTitle(g), withOthers: g.withOthers)
        } label: {
            HStack(spacing: 12) {
                Group {
                    if let a = thumbRef.flatMap({ m.assets[$0] }) {
                        AssetThumbView(asset: a, pixel: 160)
                    } else {
                        Rectangle().fill(Color(.systemGray5))
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 3) {
                    Text(groupTitle(g))
                        .font(.subheadline)
                        .fontWeight(g.members.count == 1 ? .semibold : .regular)
                        .foregroundStyle(g.members.count == 1 ? .primary : .secondary)
                    Text("\(g.members.count > 1 ? "\(g.members.count) 人合影 · " : "")\(g.refs.count) 张照片\(weakest.map { String(format: " · 最弱 %.0f%%", $0 * 100) } ?? "")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - 扫描

    // MARK: - 把小组划到大组(批198)

    /// 可以认定的组:组里有没名字的人物,或者整组是「不确定人物」(批200:没有人物簇,名字直接打在整组照片上——
    /// 用户 2026-12-01:「不确定人物不能重命名,实际上都是程玉婷,模型认不出罢了」);按照片数从多到少。
    /// 「未命名人物的合影」不列(里面不止一个人,得进组里按照片挑)
    private var assignable: [ComboGroup] {
        m.groups
            .filter { g in
                g.members.contains { (m.personNames[$0] ?? "").isEmpty } || (g.members.isEmpty && !g.withOthers)
            }
            .sorted { $0.refs.count > $1.refs.count }
    }

    /// 有名字的人物,同一个名字只列一次,按照片数从多到少——最可能划到的排在前面
    private var namedPersons: [NamedPerson] {
        var photos: [String: Int] = [:]
        for (ci, n) in m.personNames where !n.isEmpty {
            photos[n, default: 0] += m.personRefs[ci]?.count ?? 0
        }
        return photos.map { NamedPerson(name: $0.key, photos: $0.value) }
            .sorted { $0.photos != $1.photos ? $0.photos > $1.photos : $0.name < $1.name }
    }

    /// 组里相似度最高那张(最标准的脸)的缩略图资产
    private func thumbAsset(_ g: ComboGroup) -> PHAsset? {
        let bestIdx = g.scores.indices.max(by: { g.scores[$0] < g.scores[$1] }) ?? 0
        let thumbRef = g.refs.indices.contains(bestIdx) ? g.refs[bestIdx] : g.refs.first
        return thumbRef.flatMap { m.assets[$0] }
    }

    private var assignSection: some View {
        Section {
            ForEach(assignable) { g in
                VStack(alignment: .leading, spacing: 8) {
                    // 批204(用户 2026-12-01 20:30:「都看不了相片哪知道有没有误报?」):标题那一行点开 = 进这一组的页面
                    //(全部照片 + 命名 / 排除);下面横着排出这一组的照片,点一张看大图——先看清是谁、有没有混,再点名字
                    Button {
                        openGroup = OpenGroup(members: g.members, refs: g.refs, scores: g.scores,
                                              title: groupTitle(g), withOthers: g.withOthers)
                    } label: {
                        HStack(spacing: 12) {
                            Group {
                                if let a = thumbAsset(g) {
                                    AssetThumbView(asset: a, pixel: 160)
                                } else {
                                    Rectangle().fill(Color(.systemGray5))
                                }
                            }
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(groupTitle(g)).font(.subheadline).foregroundStyle(.primary)
                                Text("\(g.refs.count) 张照片 · 点这一行进组里看全部").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    photoStrip(g)
                    ForEach(g.members.filter { (m.personNames[$0] ?? "").isEmpty }, id: \.self) { mi in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(g.members.count > 1 ? "\(personDisplay(mi)) 是:" : "这一组是:")
                                .font(.caption2).foregroundStyle(.secondary)
                            nameChips { assignSmallMember(mi, as: $0, in: g) }
                        }
                    }
                    if g.members.isEmpty {
                        // 批200:「不确定人物」——没有人物簇可命名,名字直接打在这一组的照片上
                        VStack(alignment: .leading, spacing: 6) {
                            Text("这一组的照片都是:")
                                .font(.caption2).foregroundStyle(.secondary)
                            nameChips { assignPhotos(g.refs, as: $0, shown: groupTitle(g)) }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            HStack {
                Text("把小组划到大组:点一个名字,这一组就并进那个人的组(「不确定人物」:整组照片都算那个人)")
                Spacer()
                if m.scanning || assigningSmall {
                    ProgressView()
                } else if lastMerge != nil {
                    Button("撤销上一步") { undoLastMerge() }
                }
            }
        } footer: {
            Text("并进去之后不看像不像,以你点的为准;点错了马上点「撤销上一步」。合影组里有两个人没名字的,分开认。")
        }
    }

    /// 这一组的照片横着排(批204):点一张看大图。缩略图资产用的是归组时取好的那份(m.assets),不用再取
    private func photoStrip(_ g: ComboGroup) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 6) {
                ForEach(g.refs, id: \.self) { ref in
                    if let a = m.assets[ref] {
                        Button {
                            stripHit = DisplayHit(id: "face-\(ref)", refKey: ref, target: .asset(a),
                                                  kind: .photo, title: "人物:\(groupTitle(g))", score: 1,
                                                  date: a.creationDate, color: nil)
                        } label: {
                            AssetThumbView(asset: a, pixel: 160)
                                .frame(width: 76, height: 76)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    /// 名字按钮:按最长的名字定格子宽度,名字不被截成「…」
    private var chipMinWidth: CGFloat {
        let longest = namedPersons.map { $0.name.count }.max() ?? 0
        return max(76, CGFloat(longest) * 16 + 24)
    }

    private func nameChips(action: @escaping (String) -> Void) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: chipMinWidth), spacing: 8, alignment: .leading)],
                  alignment: .leading, spacing: 8) {
            ForEach(namedPersons) { p in
                Button {
                    action(p.name)
                } label: {
                    Text(p.name)
                        .font(.subheadline)
                        .lineLimit(1)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }
                // 列表行里有好几个按钮:默认样式会让点行触发全部,borderless 才各点各的
                .buttonStyle(.borderless)
                .disabled(m.scanning || assigningSmall)
            }
        }
    }

    /// 把小组认定成某个人(用户 2026-12-01:「小组可以手工认定人物,划到大组里去啦」「点一下名字就进去可以做」):
    /// 等同于在组里点「命名」写这个名字(这个簇现在没有名字,所以没有改名那段)——给它的全部照片打上名字标签(来源 name)、
    /// 撤别的有名人物在这些照片上的残留标签(不是亲手指定的、也不在那些人物自己的组里;与 ClusterDetailView.commitName 同一套)、
    /// 记锚;马上增量归组,与同名的大组整簇并进(不看像不像)。不弹确认:点错了「撤销上一步」
    private func assignSmallMember(_ mi: Int, as name: String, in g: ComboGroup) {
        guard !m.scanning, !assigningSmall else { return }
        let refs = m.personRefs[mi] ?? []
        guard !refs.isEmpty, (m.personNames[mi] ?? "").isEmpty else { return }
        assigningSmall = true
        let coreRefs = m.nameScope[mi] ?? refs
        let refSet = Set(refs)
        let shown = personDisplay(mi)
        let others = self.othersRouted(exclude: [name])
        // 批202:他点名字的这一组是「X 与其他人」→ 这一组的照片就锁定为这些人、不再带「与其他人」
        //(用户 14:29:「命名做完不需要调用模型判断…就生成新组名,而不是…又被生成路人与其他人」)
        if g.withOthers {
            let names = Set(g.members.map { $0 == mi ? name : (m.personNames[$0] ?? "") }.filter { !$0.isEmpty })
            try? app.store.setPeopleLocks(g.refs.map { (ref: $0, key: PeopleLocking.Key(names: names, withOthers: false)) })
        }
        Task {
            do {
                try await app.addUserTag(name, toRefs: refs, origin: VectorStore.TagOrigin.name)
                let othersRemoved = try removeStaleTags(of: others, from: refSet)
                PeopleNaming.recordAnchor(name: name, refs: coreRefs)
                IndexingCoordinator.DiagLog.shared.event(
                    "人物归组: 把小组「\(shown)」(\(refs.count) 张照片)认定成「\(name)」→ 马上增量归组,与同名的组并进"
                    + (othersRemoved > 0 ? ",撤掉 \(othersRemoved) 个别的名字的残留标签" : ""))
                await MainActor.run {
                    assigningSmall = false
                    m.personNames[mi] = name
                    lastMerge = LastMerge(name: name, refs: refs, coreRefs: coreRefs, shown: shown)
                    m.pendingReport = (names: [name], moved: refs.count, before: groupCount(names: [name]))
                    m.pendingLockPersons.insert(name)   // 批202:并完之后按归组出来的组锁定这个人物
                    m.note("正在把「\(shown)」(\(refs.count) 张)并进「\(name)」…")
                    start()
                }
            } catch {
                await MainActor.run { assigningSmall = false; app.fail(error) }
            }
        }
    }

    /// 撤销上一步(批198):去掉这些照片上的这个名字、去掉记下的锚,马上增量归组——这个簇回到「未命名」
    private func undoLastMerge() {
        guard !m.scanning, !assigningSmall, let last = lastMerge else { return }
        lastMerge = nil
        m.pendingReport = nil
        try? app.store.clearPeopleLocks(refs: last.refs)   // 批202:撤回时这个小组的锁定也去掉
        Task {
            do {
                try app.store.deleteUserTag(last.name, refs: last.refs)
                PeopleNaming.removeAnchor(name: last.name, of: last.coreRefs)
                IndexingCoordinator.DiagLog.shared.event(
                    "人物归组: 撤销上一步——把「\(last.shown)」从「\(last.name)」里拆回来 → 马上增量归组")
                await MainActor.run {
                    m.note("已把「\(last.shown)」从「\(last.name)」里拆回来,正在归组…")
                    start()
                }
            } catch {
                await MainActor.run { app.fail(error) }
            }
        }
    }

    /// 清除全部人名标签(取消命名):聚类只看 face 向量,组结构不变,
    /// 本地组名清空即回到「未命名」;重新归组也不受影响
    private func clearTags() {
        do {
            try app.store.deleteAllUserTags()
            // 批202:锁定一并清掉
            try app.store.clearAllPeopleLocks()
            // 批185:名字的锚(用户亲自命名过哪些组)一并清掉,否则下次起名还会被旧锚定回去
            PeopleNaming.clearAnchors()
            m.personNames = [:]
            app.notify("已清除全部人名标签;确认单人分组无误后,再逐组重新命名")
        } catch {
            app.fail(error)
        }
    }

    // MARK: - 移出照片 / 两组同名 → 马上增量归组(批187 / 188)

    /// 人脸统计放到 @State(批205):查库在后台,主线程只赋值
    private func refreshFaceStats() {
        let store = app.store
        Task.detached(priority: .userInitiated) {
            let s = store.faceStats()
            await MainActor.run {
                faceTotal = s.faces
                faceStats = (s.photos, s.done)
            }
        }
    }

    /// 排除照片的两个数:名单里显示的、已隐藏的(批191)
    private func refreshBlockedCounts() {
        blockedCount = app.store.blockedFacePhotoCount()
        hiddenBlockedCount = app.store.hiddenFacePhotoCount()
    }

    /// 移出照片:排除表已经记好(详情页核对过),马上做一次增量归组——重聚类只要一两秒,
    /// 补认只重算与被改动的簇有关的那几十张照片,做完才回到这里。
    /// 用户 2026-11-30:「第二次移除,又一次重新归组,自动的,我没有点」「要你设计马上生效,
    /// 马上做到增量扫描,做完增量再退出」——批187 只在显示层把照片去掉、把重算推到「下次」,他不接受
    private func excludeNow(_ refs: [String]) {
        refreshBlockedCounts()
        let shown = refs.sorted().prefix(8).map { String($0.prefix(8)) }.joined(separator: " ")
        IndexingCoordinator.DiagLog.shared.event(
            "人物归组: 移出 \(refs.count) 张照片(\(shown))→ 马上增量归组")
        try? app.store.clearPeopleLocks(refs: refs)   // 批202:排除的照片不再锁定
        dropFromOpenGroup(refs)
        start()
    }

    /// 用户在这一组页面给人物认定之后(批202;用户 14:29:「命名路人做完不需要调用模型判断…就生成新组名,而不是…又被生成
    /// 路人与其他人…用户操作不要再被模型修改这是原则」):这一组的照片锁定为这些人、不再带「与其他人」;
    /// 是「X 与其他人」的话界面上马上并进同名的不带「与其他人」的组,并把快照存一遍(没有归组跟着跑的那种命名)
    private func confirmGroupNow(_ g: OpenGroup) {
        let names = Set(g.members.compactMap { m.personNames[$0] }.filter { !$0.isEmpty })
        guard !names.isEmpty else { return }
        try? app.store.setPeopleLocks(g.refs.map { (ref: $0, key: PeopleLocking.Key(names: names, withOthers: false)) })
        guard g.withOthers, let live = m.groups.first(where: { Set($0.members) == Set(g.members) && $0.withOthers && !Set($0.refs).isDisjoint(with: Set(g.refs)) }) else { return }
        foldGroupNow(live)
        persistGroups()
    }

    /// 把一个「与其他人」组并进同人物的不带「与其他人」的组(只在界面上;m.groups 换一份新的,编号沿用)
    private func foldGroupNow(_ g: ComboGroup) {
        let names = Set(g.members.compactMap { m.personNames[$0] }.filter { !$0.isEmpty })
        let gone = Set(g.refs)
        var out: [ComboGroup] = []
        for x in m.groups {
            if x.withOthers && Set(x.members) == Set(g.members) && Set(x.refs) == gone { continue }
            let kept = x.refs.enumerated().filter { !gone.contains($0.element) }
            let refs = kept.map { $0.element }
            guard !refs.isEmpty else { continue }
            let scores = kept.map { x.scores.indices.contains($0.offset) ? x.scores[$0.offset] : Float(1) }
            out.append(ComboGroup(id: x.id, members: x.members, refs: refs, scores: scores, withOthers: x.withOthers))
        }
        if let i = out.firstIndex(where: { Set($0.members) == Set(g.members) && !$0.withOthers }) {
            out[i] = ComboGroup(id: out[i].id, members: out[i].members, refs: out[i].refs + g.refs,
                                scores: out[i].scores + g.scores, withOthers: false)
        } else {
            out.append(ComboGroup(id: (out.map { $0.id }.max() ?? -1) + 1, members: g.members,
                                  refs: g.refs, scores: g.scores, withOthers: false))
        }
        out.sort { $0.refs.count > $1.refs.count }
        m.groups = out
        refreshOpenGroup()   // 正在看的那一页跟着变成「路人」
        IndexingCoordinator.DiagLog.shared.event(
            "人物归组: 「\(names.sorted().joined(separator: " × "))」这一组(\(g.refs.count) 张,与其他人)并进同名的不带「与其他人」的组(用户认定,不再带「与其他人」)")
    }

    /// 把现在界面上的结果存成快照(与归组结束时存的同一格式;没有归组跟着跑的改动也要活得过重启)
    private func persistGroups() {
        let saltModel = "a26-m\(UserDefaults.standard.integer(forKey: "faceModelSize"))"
        let ver = app.store.peopleFingerprint(extra: saltModel)
        let snap = PeopleSnapshot(
            groups: m.groups.map { .init(members: $0.members, refs: $0.refs, scores: $0.scores, withOthers: $0.withOthers) },
            personRefs: m.personRefs, totalPersons: m.totalPersons, unknownCount: m.unknownCount, savedAt: m.lastScanAt,
            reasons: m.reasons.mapValues { [$0.reason, $0.note] }, details: m.details, nameScope: m.nameScope,
            runId: m.runId.isEmpty ? nil : m.runId)
        if let data = try? JSONEncoder().encode(snap) {
            try? app.store.savePeopleResults(json: String(decoding: data, as: UTF8.self), ver: ver)
        }
    }

    /// 给人物起名 / 改名之后(没有归组的那种;批202):把他现在各个组里的照片按现在的组锁定。
    /// 改名时旧名字的锁定被新的覆盖(同一张照片以最后一次为准)
    private func lockPersonNow(_ mi: Int) {
        var entries: [(ref: String, key: PeopleLocking.Key)] = []
        for g in m.groups where g.members.contains(mi) {
            let gn = Set(g.members.compactMap { m.personNames[$0] }.filter { !$0.isEmpty })
            guard !gn.isEmpty else { continue }
            for r in g.refs { entries.append((r, PeopleLocking.Key(names: gn, withOthers: g.withOthers))) }
        }
        do {
            if !entries.isEmpty { try app.store.setPeopleLocks(entries) }
        } catch { app.fail(error) }
        IndexingCoordinator.DiagLog.shared.event(
            "认定后锁定: 用户给簇 \(mi) 起名「\(m.personNames[mi] ?? "")」,按现在的组锁定 \(entries.count) 张照片")
    }

    /// 升级后第一次打开(批202):已命名的人物现在各个组里的照片,按现在的组锁定——他之前认定的也要「不能变」。
    /// 没名字的人物、「不确定人物」「未命名人物的合影」不锁(模型照旧给它们找位置)
    private func lockNamedNow() {
        var entries: [(ref: String, key: PeopleLocking.Key)] = []
        for g in m.groups {
            let gn = Set(g.members.compactMap { m.personNames[$0] }.filter { !$0.isEmpty })
            guard !gn.isEmpty, gn.count == g.members.count else { continue }
            for r in g.refs { entries.append((r, PeopleLocking.Key(names: gn, withOthers: g.withOthers))) }
        }
        do {
            if !entries.isEmpty { try app.store.setPeopleLocks(entries) }
        } catch { app.fail(error) }
        IndexingCoordinator.DiagLog.shared.event(
            "认定后锁定: 升级后第一次打开,已命名人物的照片按现在的组锁定 \(entries.count) 张")
    }

    /// 批212:按「一张照片只留所在组的名字」清一遍残留(升级后第一次进归组页做一次;归组结束的那段清理同一规则)。
    /// 单人组只留本人、合影组只留合影里那几个人;别的有名人物的名字标签(不是亲手指定的)都算残留。清完顶部报数
    private func sweepStaleNameTags() {
        let groups = m.groups
        let names = m.personNames
        let store = app.store
        Task.detached(priority: .userInitiated) {
            var keepers: [String: Set<String>] = [:]
            for g in groups {
                for n in Set(g.members.compactMap { names[$0] }.filter { !$0.isEmpty }) {
                    keepers[n, default: []].formUnion(g.refs)
                }
            }
            var report: [(name: String, count: Int)] = []
            for n in Set(names.values).sorted() where !n.isEmpty {
                let tagged = (try? store.refKeysWithUserTag(
                    n, origins: [VectorStore.TagOrigin.auto, VectorStore.TagOrigin.name], includeLegacy: true)) ?? []
                let stale = PeopleNaming.residualTagRefs(tag: n, taggedRefs: tagged, keepers: [keepers[n] ?? []])
                guard !stale.isEmpty else { continue }
                do {
                    try store.deleteUserTag(n, refs: stale)
                    report.append((n, stale.count))
                } catch {
                    IndexingCoordinator.DiagLog.shared.event("人物归组: 清「\(n)」的残留标签失败: \(error)")
                }
            }
            let total = report.reduce(0) { $0 + $1.count }
            await MainActor.run {
                let shown = report.map { "「\($0.name)」\($0.count) 张" }.joined(separator: "、")
                IndexingCoordinator.DiagLog.shared.event(
                    "人物归组: 旧名字标签清扫——清掉 \(total) 张照片上的残留(\(shown));按「一张照片只留所在组的名字」")
                guard total > 0 else { return }
                let text = "清掉 \(total) 张照片上残留的旧名字标签(\(shown))"
                m.sweptNote = text
                m.note(text, sticky: true)
            }
        }
    }

    /// 批214:给已命名的人物补名字标签(归组做完时 / 上次没写完的)。等文本模型就绪在 addUserTag 里做;
    /// 谁没写上记一行 diag(以前只数个数,分不清是模型没好还是写库出错)。返回没写上的人物数
    private static func syncNameTags(_ pairs: [(name: String, refs: [String])], app: AppModel) async -> Int {
        var fails = 0
        for p in pairs {
            do {
                try await app.addUserTag(p.name, toRefs: p.refs, origin: VectorStore.TagOrigin.auto)
            } catch {
                fails += 1
                IndexingCoordinator.DiagLog.shared.event("人物归组: 「\(p.name)」的名字标签没写上(\(p.refs.count) 张): \(error)")
            }
        }
        return fails
    }

    /// 批214:上一轮归组做完时名字标签没写完的(文本模型当时没就绪 / 进程被掐),进归组页时自动补上,不用重新归组
    ///(用户 2026-12-17 06:41 截图:「10 位人物名字标签补写失败…重新点「开始归组」会自动重试」——补标签不该让他重做一遍归组)
    private func retryPendingTagSync() {
        guard !m.tagSyncRetrying else { return }
        var pairs: [(name: String, refs: [String])] = []
        for (ci, name) in m.personNames {
            guard !name.isEmpty, let refs = m.personRefs[ci], !refs.isEmpty else { continue }
            pairs.append((name, refs))
        }
        guard !pairs.isEmpty else {
            UserDefaults.standard.removeObject(forKey: "peopleTagSyncPending")
            return
        }
        m.tagSyncRetrying = true
        let app = app
        Task.detached(priority: .utility) {
            let fails = await Self.syncNameTags(pairs, app: app)
            if fails == 0 { UserDefaults.standard.removeObject(forKey: "peopleTagSyncPending") }
            await MainActor.run {
                m.tagSyncRetrying = false
                // 页面上正写着别的(比如一步操作的结果,批200)就不盖它
                if fails == 0, m.statusNote.isEmpty { m.note("名字标签已核对补齐(\(pairs.count) 位人物)") }
                IndexingCoordinator.DiagLog.shared.event(
                    "人物归组: 进页补写名字标签——\(pairs.count - fails)/\(pairs.count) 位人物写上\(fails > 0 ? ",其余下次再补" : "")")
            }
        }
    }

    /// 批214:每次进归组页都问一遍——结果已经显示着的页面 hydrateIfNeeded 不会跑,只靠它的话
    /// 要等下次重开 App 才补。归组正在跑的不插队(做完时它自己会补)
    private func retryPendingTagSyncIfIdle() {
        guard !m.scanning, UserDefaults.standard.bool(forKey: "peopleTagSyncPending") else { return }
        retryPendingTagSync()
    }

    /// 两组起了同一个名字:标签和锚都已记好,马上做一次增量归组(簇按锚整簇合并,补认只重算这两组的照片)
    private func mergeNow(_ from: Int, into target: Int) {
        // 批207:名字取来源簇(用户刚给它起的那个)——目标簇可能是没名字的、只是按锚算同一个人才被选成合并目标
        //(他日志 20:35:49「「」两组是同一个人」就是从目标簇取到了空名)
        let name = m.personNames[from] ?? ""
        IndexingCoordinator.DiagLog.shared.event(
            "人物归组: 「\(name)」两组是同一个人(簇 \(from) → \(target))→ 马上增量归组")
        if !name.isEmpty {
            m.pendingReport = (names: [name], moved: m.personRefs[from]?.count ?? 0, before: groupCount(names: [name]))
            m.pendingLockPersons.insert(name)   // 批202:并完之后按归组出来的组锁定
        }
        start()
    }

    /// 从本人里拆出照片(批193):标签和锚都已去掉,马上做一次增量归组
    private func detachNow(_ refs: [String], name: String) {
        let shown = refs.sorted().prefix(8).map { String($0.prefix(8)) }.joined(separator: " ")
        IndexingCoordinator.DiagLog.shared.event("人物归组: 拆出 \(refs.count) 张照片(\(shown))→ 马上增量归组")
        // 批202:锁定里去掉这个名字;只剩它一个的,锁定整个去掉(照片回到模型说了算)
        if let locks = try? app.store.peopleLocks(refs: refs), !locks.isEmpty {
            var entries: [(ref: String, key: PeopleLocking.Key)] = []
            var clear: [String] = []
            for (r, k) in locks {
                var names = k.names
                names.remove(name)
                if names.isEmpty { clear.append(r) } else { entries.append((r, PeopleLocking.Key(names: names, withOthers: k.withOthers))) }
            }
            try? app.store.clearPeopleLocks(refs: clear)
            try? app.store.setPeopleLocks(entries)
        }
        dropFromOpenGroup(refs)
        start()
    }

    /// 把一组指定成「A×B」的合影(批195):名字标签已打,马上做一次增量归组,照片按亲手指定的名单进「A × B」
    private func comboNow(_ refs: [String], target: String) {
        let shown = refs.sorted().prefix(8).map { String($0.prefix(8)) }.joined(separator: " ")
        IndexingCoordinator.DiagLog.shared.event(
            "人物归组: 指定 \(refs.count) 张照片是「\(target)」(\(shown))→ 马上增量归组")
        m.pendingReport = (names: Set(target.components(separatedBy: " × ")), moved: refs.count,
                           before: groupCount(names: Set(target.components(separatedBy: " × "))))
        // 批202:亲手指定的照片同时锁定在这个组(只有改名 / 排除 / 重新命名能动它)
        let targetNames = Set(target.components(separatedBy: " × "))
        try? app.store.setPeopleLocks(refs.map { (ref: $0, key: PeopleLocking.Key(names: targetNames, withOthers: false)) })
        dropFromOpenGroup(refs)
        start()
    }

    // MARK: - 正在看的那一组(批197)

    /// 移出 / 拆出 / 指给别的人:这些照片先从正在看的那一组里去掉(界面马上变),
    /// 归组做完由 refreshOpenGroup 换成最新结果;一张不剩就直接回到列表
    private func dropFromOpenGroup(_ gone: [String]) {
        guard var og = openGroup else { return }
        let goneSet = Set(gone)
        let kept = og.refs.enumerated().filter { !goneSet.contains($0.element) }.map { $0.offset }
        og.scores = kept.map { og.scores.indices.contains($0) ? og.scores[$0] : 1 }
        og.refs = kept.map { og.refs[$0] }
        openGroup = kept.isEmpty ? nil : og
    }

    /// 归组做完:正在看的那一组,按它**剩下的照片**在最新结果里找——簇号和标题每一轮都会变,对不上;照片不会变。
    /// 剩下的照片落在哪一组最多,哪一组就是它(并进了别的组时就是并进去的那一组);
    /// 剩下的照片一张都不在任何组里 → 这一组没了,回到列表
    private func refreshOpenGroup() {
        guard var og = openGroup else { return }
        let want = Set(og.refs)
        guard !want.isEmpty else { openGroup = nil; return }
        var best: (group: ComboGroup, kept: Int)?
        for g in m.groups {
            let kept = Set(g.refs).intersection(want).count
            if kept > 0, kept > (best?.kept ?? 0) { best = (g, kept) }
        }
        guard let best else { openGroup = nil; return }
        og.members = best.group.members
        og.refs = best.group.refs
        og.scores = best.group.scores
        og.title = groupTitle(best.group)
        og.withOthers = best.group.withOthers
        openGroup = og
    }

    /// 归组做完:把上一步操作的结果报出来(批200;用户 2026-12-01:「用户做完都没有任何信心合并成功了,提醒啦,
    /// 现在多少张,合并完多少张啦」)——「已把 N 张并进「X」:原来 M 张 → 现在 K 张」,留着不自动消失
    private func reportResult() {
        guard let r = m.pendingReport else { return }
        m.pendingReport = nil
        let found = m.groups.first { groupMatches($0, names: r.names) }
        let after = found?.refs.count ?? 0
        let shown = found.map { groupTitle($0) } ?? r.names.sorted().joined(separator: " × ")
        // 用户 2026-12-01 14:16:「没有说发现存在的组,没有说合并前多少张合并后多少张」
        // 批204:「并进 63 张 → 228 张」看着不对(220 + 63 ≠ 228)——63 是小组的全部照片,合影 / 与其他人组里的不在单人组里。
        // 改成报单人组实际新增的张数
        let added = max(after - r.before, 0)
        m.note(after > 0
               ? (r.before > 0
                  ? (added > 0
                     ? "已有「\(shown)」\(r.before) 张,并进 \(added) 张 → \(after) 张"
                     : "已有「\(shown)」\(r.before) 张(这 \(r.moved) 张进的是合影 / 与其他人组,单人组没变)")
                  : "新建「\(shown)」:\(after) 张(并入 \(r.moved) 张)")
               : "已把 \(r.moved) 张归到「\(shown)」", sticky: true)
    }

    /// 这一组的人物名字集合正好是这些(不含「与其他人」组——亲手指定的照片不进那种组,批199)
    private func groupMatches(_ g: ComboGroup, names: Set<String>) -> Bool {
        !g.withOthers && !g.members.isEmpty
            && Set(g.members.compactMap { m.personNames[$0] }.filter { !$0.isEmpty }) == names
    }

    private func groupCount(names: Set<String>) -> Int {
        m.groups.first { groupMatches($0, names: names) }?.refs.count ?? 0
    }

    /// 别的有名人物现在归在哪些照片上(含合影);`exclude` 里的名字不算(与 ClusterDetailView.commitName 同一算法)
    private func othersRouted(exclude: Set<String>) -> [(name: String, refs: Set<String>)] {
        var out: [(name: String, refs: Set<String>)] = []
        for (k, y) in m.personNames where !y.isEmpty && !exclude.contains(y) {
            if let i = out.firstIndex(where: { $0.name == y }) {
                out[i].refs.formUnion(m.personRefs[k] ?? [])
            } else {
                out.append((name: y, refs: Set(m.personRefs[k] ?? [])))
            }
        }
        return out
    }

    /// 撤这些人物在 refSet 这些照片上的残留名字标签(不是亲手指定的、也不在她们自己的组里);返回撤了几个
    private func removeStaleTags(of others: [(name: String, refs: Set<String>)], from refSet: Set<String>) throws -> Int {
        var removed = 0
        for other in others {
            let all = Set(try app.store.refKeysWithUserTag(other.name))
            let manual = Set(try app.store.refKeysWithUserTag(other.name, origins: [VectorStore.TagOrigin.photo]))
            let stale = all.subtracting(manual).subtracting(other.refs).intersection(refSet).sorted()
            guard !stale.isEmpty else { continue }
            try app.store.deleteUserTag(other.name, refs: stale)
            removed += stale.count
        }
        return removed
    }

    /// 「不确定人物」的照片认定成某个人(批200;用户 2026-12-01 13:40:「不确定人物不能重命名,实际上都是程玉婷,模型认不出罢了」):
    /// 没有人物簇,名字直接打在这些照片上(来源 photo)、撤别的名字的残留标签;马上增量归组,照片归到那个人的组
    private func assignPhotos(_ refs: [String], as name: String, shown: String) {
        guard !m.scanning, !assigningSmall, !refs.isEmpty else { return }
        assigningSmall = true
        let refSet = Set(refs)
        let others = self.othersRouted(exclude: [name])
        Task {
            do {
                try await app.addUserTag(name, toRefs: refs, origin: VectorStore.TagOrigin.photo)
                let othersRemoved = try removeStaleTags(of: others, from: refSet)
                IndexingCoordinator.DiagLog.shared.event(
                    "人物归组: 把「\(shown)」的 \(refs.count) 张照片认定成「\(name)」→ 马上增量归组"
                    + (othersRemoved > 0 ? ",撤掉 \(othersRemoved) 个别的名字的残留标签" : ""))
                await MainActor.run {
                    assigningSmall = false
                    m.pendingReport = (names: [name], moved: refs.count, before: groupCount(names: [name]))
                    // 批202:这几张是他认定的,锁定在那个人的组
                    try? app.store.setPeopleLocks(refs.map { (ref: $0, key: PeopleLocking.Key(names: [name], withOthers: false)) })
                    m.note("正在把 \(refs.count) 张照片并进「\(name)」…")
                    start()
                }
            } catch {
                await MainActor.run { assigningSmall = false; app.fail(error) }
            }
        }
    }

    /// 合影第二人现场补认(见 start() 调用处注释)。对每张 keyed 照片:主角级脸
    /// (宽度 ≥ 最大脸 30%,纯背景小脸不算)无闸门检测+对齐+嵌入,与人物质心按
    /// 双判据匹配。返回每张照片 (认出的人物簇集合, 未识别主角级脸数, 归类理由,
    /// 理由附注)。⚠️ 匹配门槛低于入库核验线 0.48:被核验移出/闸门滤掉的第二
    /// 人脸(侧/糊)对本人质心常在 0.32-0.47——用 0.48 认人=逻辑死锁(158 实测)。
    /// 双判据防误认:≥0.40 直接认;0.32-0.40 需比第二名人物高出 0.12(跨人真实
    /// 分布 ~0.16-0.30)。认不出的侧/糊脸(身份匹配不可行)由调用方归「与其他人」
    /// 桶——用户定稿:认不出的不能装作单人。
    /// 归类理由:0 全部强匹配 / 1 弱分回退(note=被吞脸最低分×100) /
    /// 2 取图失败(不落缓存) / 3 复检未检出人脸
    private static func recoverCompanions(refs: [String], baseKeys: [String: Set<Int>],
                                          centroids: [Int: [Float]], dim: Int,
                                          photo: PhotoLibraryService, assets: [String: PHAsset],
                                          face: FaceEmbedder,
                                          siglipAnchors: (two: [Float], one: [Float])?,
                                          coOccurrence: [Int: [Int: Int]],
                                          clusterMembers: [Int: [Int]], flat: [Float],
                                          cached: [String: (matched: Set<Int>, unexplained: Int, reason: Int, note: Int, detail: String)],
                                          store: VectorStore, ver: String, run: String = "",
                                          progress: @escaping (Int, Int) -> Void) async -> (verdicts: [String: (recovered: Set<Int>, unexplained: Int, reason: Int, note: Int, detail: String)], fetchFails: Int) {
        /// 逐躯干 宽%/面% 对(诊断用):「[100%/100%,81%/42%]」——下轮截图
        /// 即知第二人躯干多大、18% 宽线+15% 面积线卡没卡住,数据驱动调线
        func bodyWidths(_ bodies: [CGRect]) -> String {
            guard let hero = bodies.max(by: { $0.width < $1.width }), hero.width > 0 else { return "" }
            let heroArea = hero.width * hero.height
            let parts = bodies.map { b -> (w: Int, s: String) in
                let w = Int((b.width / hero.width * 100).rounded())
                let a = heroArea > 0 ? Int((b.width * b.height / heroArea * 100).rounded()) : 100
                return (w, "\(w)%/\(a)%")
            }.sorted { $0.w > $1.w }.map { $0.s }
            return "[" + parts.joined(separator: ",") + "]"
        }
        /// 簇内 top-5 近邻均值(K 通道):脸向量与该簇每个库内脸逐个余弦,
        /// 取最高 5 个平均。质心是平均脸,对糊/侧脸系统性压分;近邻对
        /// 「同角度/同糊的历史脸」更公平(InsightFace 标准匹配即 KNN)
        func knnMean(_ ci: Int, vec: [Float]) -> Float? {
            guard let rows = clusterMembers[ci], !rows.isEmpty else { return nil }
            var sims = [Float](); sims.reserveCapacity(rows.count)
            for r in rows {
                var d: Float = 0
                vec.withUnsafeBufferPointer { vb in
                    flat.withUnsafeBufferPointer { fb in
                        vDSP_dotpr(vb.baseAddress!, 1, fb.baseAddress! + r * dim, 1,
                                   &d, vDSP_Length(dim))
                    }
                }
                sims.append(d)
            }
            sims.sort(by: >)
            let k = min(5, sims.count)
            return sims.prefix(k).reduce(0, +) / Float(k)
        }
        var out: [String: (recovered: Set<Int>, unexplained: Int, reason: Int, note: Int, detail: String)] = [:]
        for (k, v) in cached { out[k] = (v.matched, v.unexplained, v.reason, v.note, v.detail) }
        // 批189:进度只数真正要重新补认的照片(命中的缓存直接复用,不占进度)——
        // 以前命中的也计数,数字从 0 飞快数到两千多,真增量看起来也像从头跑
        //(用户 2026-11-30:「这是增量吗感觉从头开始?」)
        let total = refs.reduce(0) { $0 + (cached[$1] == nil ? 1 : 0) }
        progress(0, total)
        var done = 0
        var idx = 0
        var fetchFails = 0
        var pending: [(ref: String, matched: Set<Int>, unexplained: Int, reason: Int, note: Int, detail: String)] = []
        /// 取下一个待处理照片;命中的缓存直接跳过(被杀后重跑=秒过),
        /// 攒满 50 张落一次盘,进程再被杀也只丢尾部几十张
        func takeRef() -> String? {
            while idx < refs.count {
                let r = refs[idx]; idx += 1
                if cached[r] != nil { continue }
                return r
            }
            return nil
        }
        func work(_ ref: String) async -> (String, Set<Int>, Int, Bool, Int, Int, String)? {
            guard let a = assets[ref], let key = baseKeys[ref] else { return nil }
            var img: CGImage? = try? await photo.image(for: a, maxPixel: 2048)
            if img == nil {
                // iCloud 优化存储的老照片:2048px 要联网取回,偶发下载失败会把它
                // 静默当"已确认单人"放行——退半秒重试一次,仍失败则计数上报
                try? await Task.sleep(nanoseconds: 600_000_000)
                img = try? await photo.image(for: a, maxPixel: 2048)
            }
            guard let img else { return (ref, [], 0, true, 2, 0, "取图失败") }
            // 协作线程没有逐任务的 autorelease pool:上千张 × 2048px 的 Vision
            // ObjC 临时对象会一路攒到内存红线被系统杀进程(扫描到末尾莫名
            // 无结果的潜在诱因)——每张处理完立即排干
            return autoreleasepool { () -> (String, Set<Int>, Int, Bool, Int, Int, String)? in
                // 无闸门检测(质量/姿态全关):补认的目的恰是找回被闸门滤掉的第二人;
                // 2048px 与索引同级;下限 30px(157 数人头同款)——30% 比例线才是
                // 「纯背景小脸不算」的语义闸门。⚠️ 双通道并集(170 实测漏径:
                // landmarks 版对贴脸/侧脸双人自拍整张只回 1 脸,rectangles 版
                // 检出率不同,并集只增不减);rectangles-only 的脸无关键点,
                // 走 alignedFace 的外接框退化对齐
                let union = FaceKit.detectUnion(cg: img, maxFaces: 12, minFacePx: 30)
                let faces = union.faces
                // keyed 照片复检未发现 ≥30px 候选脸:与 30% 主角脸过滤分开记录,
                // 长按诊断时不会再把“未检出”和“检出后被尺寸门槛过滤”混为一谈。
                guard !faces.isEmpty else {
                    // 零脸照片(远景/糊脸,168 实测新径)也过躯干兜底:脸检彻底
                    // 失败但躯干可数——两人背影/远景合照连一张脸都检不出,
                    // ≥2 同伴级躯干仍是同行证据,不能默认单人
                    let bodies = FaceKit.detectHumans(cg: img)
                    let significant = FaceRecoveryPolicy.significantBodyCount(bodies)
                    if FaceRecoveryPolicy.companionSuspectedByBody(
                        detectedFaces: 0, significantBodies: significant) {
                        return (ref, [], 1, false, 3, 0,
                                "未检出≥30px候选脸;躯干\(bodies.count)个\(bodyWidths(bodies))/同伴级\(significant)→判有同行")
                    }
                    return (ref, [], 0, false, 3, 0,
                            "未检出≥30px候选脸;躯干\(bodies.count)个\(bodyWidths(bodies))/同伴级\(significant)")
                }
                // 主角级脸 = 宽度 ≥ 最大脸 30%:纯背景小脸不参与匹配也不算“他人”。
                // 不以显著脸数量作提前放行条件;每张显著脸仍逐一匹配。
                // 远离门(第二十六批):相对线在主脸也小时失灵——2018 民光街
                // 夜景实测主脸仅占画面宽 6-8%,远处吃饭人按比例过了线、还被
                // J 聚合转正成"同伴"。绝对线:脸宽不足画面 5%(2048px 下约
                // 100px)=远景路人。宽景回退(用户实测建议):全身照/宽景构图主脸
                // 天然小,若所有脸都过不了 5% 线,退回相对线让主脸照常参与——
                // 全身占高 90% 的单人照不该因脸小出局;单人确认四重门(单脸/
                // 已解释/躯干/SigLIP)仍在把守
                let maxW = faces.map { $0.boundingBox.width }.max() ?? 0
                var majorFloor = max(maxW * 0.3, 0.05)
                var major = faces.filter { $0.boundingBox.width >= majorFloor }
                if major.isEmpty, maxW > 0 {
                    majorFloor = maxW * 0.3
                    major = faces.filter { $0.boundingBox.width >= majorFloor }
                }
                let excludedFaceSizes = faces.filter { $0.boundingBox.width < majorFloor }.map {
                    let width = $0.boundingBox.width
                    let pixels = Int((width * CGFloat(img.width)).rounded())
                    let percent = maxW > 0 ? Int((width / maxW * 100).rounded()) : 0
                    return "\(pixels)px/\(percent)%"
                }
                let faceSummary = "≥30px rect检出\(union.rectCount)/关键点\(union.landmarkCount)/并集\(faces.count),≥30%主角\(major.count)脸"
                    + (excludedFaceSizes.isEmpty ? "" : ";过滤小脸 " + excludedFaceSizes.joined(separator: ","))
                    + (majorFloor > maxW * 0.3 ? ";远离门5%生效" : "")
                guard !major.isEmpty else {
                    return (ref, [], 0, false, 3, 0, faceSummary)
                }
                // 先算全部主角级脸的匹配分,再统一裁决(双人认领 veto 需要横向比)
                struct FaceMatch { var ci: Int; var best: Float; var secondCi: Int; var second: Float; var strong: Bool; var embedding: [Float]; var width: CGFloat }
                var fms: [FaceMatch] = []
                var embedFailWidths: [CGFloat] = []
                for obs in major {
                    guard let aligned = FaceKit.alignedFace(source: img, observation: obs),
                          let vec = try? face.embed(aligned: aligned) else {
                        // 对齐/嵌入失败的算未识别(按宽度过背景路人间)
                        embedFailWidths.append(obs.boundingBox.width)
                        continue
                    }
                    var bestCi = -1, secondCi = -1
                    var bestSim: Float = -2, secondSim: Float = -2
                    for (ci, c) in centroids {
                        var dot: Float = 0
                        vDSP_dotpr(vec, 1, c, 1, &dot, vDSP_Length(dim))
                        if dot > bestSim {
                            secondSim = bestSim; secondCi = bestCi
                            bestSim = dot; bestCi = ci
                        } else if dot > secondSim {
                            secondSim = dot; secondCi = ci
                        }
                    }
                    let strong = bestCi >= 0 &&
                        (bestSim >= 0.40 || (bestSim >= 0.32 && bestSim - secondSim >= 0.12))
                    fms.append(FaceMatch(ci: bestCi, best: bestSim,
                                         secondCi: secondCi, second: secondSim,
                                         strong: strong, embedding: vec,
                                         width: obs.boundingBox.width))
                }
                // 同图多脸认领同一主角时,既保留原有分差 veto,也要求强匹配脸
                // 彼此达到逐脸核验线(0.48);否则较弱的脸不能冒充该主角的第二张脸。
                // 裁决 helper 与纯 Swift 回归测试共用,避免生产逻辑和测试漂移。
                let policyMatches = fms.map {
                    FaceRecoveryPolicy.Match(cluster: $0.ci, score: $0.best,
                                             strong: $0.strong, embedding: $0.embedding)
                }
                let vetoed = FaceRecoveryPolicy.vetoedIndices(
                    in: policyMatches, recognizedClusters: key)
                // 同人双脸去重(第二十五批):双通道对同一张脸各框一次(IoU 卡
                // 0.5 线下)或镜像/倒影,两张脸各自认领不同簇(实测 c0@0.85 与
                // c8@0.60)——单人照凭空多出"第二个人"进「程玉婷×未命名」。
                // 嵌入一致(≥0.48 同人线)=同一人,保留认领更强的,低分脸标 M
                let samePerson = FaceRecoveryPolicy.samePersonDuplicateIndices(policyMatches)
                var matched = Set<Int>()
                var unexplainedCount = 0   // 只有「同伴尺寸」的未解释脸才算他人(第十三批)
                var swallowedMin: Float = .infinity   // 被回退吞掉的脸里最低分(诊断用)
                var detailParts: [String] = []
                // 背景路人线:脸宽 < 主脸 45% 且认不出/被降级的 = 远处路人不
                // 算他人(175 实测大量「看起来就是单人」的照片被 30-45% 的
                // 远小路人推进「与其他人」)。≥30% 仍参与匹配——真同伴的
                // 小脸照常能被 S/W/Y/K/J 认出进组合组,识别路径不受影响。
                let strangerFloor = maxW * 0.45
                for (i, f) in fms.enumerated() {
                    let tag: String
                    if samePerson.contains(i) {
                        tag = "M"   // 同人双脸:双通道双框/镜像,低分认领丢弃,不算他人
                    } else if vetoed.contains(i) {
                        if f.width >= strangerFloor {
                            tag = "V"   // 双人认领 veto:未识别
                            unexplainedCount += 1
                        } else {
                            tag = "B"   // 背景路人:认领被降级但脸小,不算他人
                        }
                    } else if f.strong {
                        matched.insert(f.ci)
                        tag = "S"
                    } else if f.ci >= 0, key.contains(f.ci),
                              f.best >= 0.25,
                              f.best - f.second >= 0.08 || key.contains(f.secondCi) {
                        // 本人的难脸(重检更糊对不上线)最像组内本人→吞掉不算"他人"。
                        // 165 的教训:回退必须带地板+边距——同行者的难脸有自己质心做
                        // 近身竞争者(边距≈0),本人难脸的第二名是无关人物(边距天然大)
                        swallowedMin = min(swallowedMin, f.best)
                        tag = "W"
                    } else if f.ci >= 0,
                              FaceRecoveryPolicy.priorRecoveredByCoOccurrence(
                                best: f.best, second: f.second,
                                coCount: key.reduce(0) { max($0, coOccurrence[$1]?[f.ci] ?? 0) }) {
                        // 同框先验(第九批):171 实测 rect 并集已把第二脸找回,但糊脸
                        // 对质心只有 0.22-0.27(双判据线 0.32 下)全判 U,890 张合影堆在
                        // 「与其他人」。未用的强证据:最像的簇与本照片主角历史高频同框
                        // (杨如×程玉婷数百张)——陌生人成不了主角的高频同框者。
                        // 三重门:同框≥20 + 地板 0.22 + 领先 0.06 → 认作该同行者的难脸
                        matched.insert(f.ci)
                        tag = "Y"
                    } else if f.ci >= 0, let bk = knnMean(f.ci, vec: f.embedding),
                              FaceRecoveryPolicy.priorRecoveredByKNN(
                                bestKNN: bk,
                                secondKNN: f.secondCi >= 0 ? knnMean(f.secondCi, vec: f.embedding) : nil) {
                        // 近邻复核(第九批):质心是全簇平均脸,对糊/侧脸系统性压分;
                        // 改与簇内库内成员逐脸比 top-5 均值——糊脸对「同糊历史脸」的
                        // 分高于对平均脸。Y 先验没接住的低领先样本(171 实测
                        // c1@0.22>c2@0.18)由这里救
                        matched.insert(f.ci)
                        tag = "K"
                    } else {
                        if f.width >= strangerFloor {
                            // 噪声脸资格审查(第二十九批):动漫/海报/图案脸的垃圾
                            // 向量分数带 0.07-0.19 与 J 地板 0.18 重叠——实测与动漫
                            // 合影的艺术照,卡通脸以 0.19 擦线、靠跨照片稳定被 J
                            // 转正成家人。真同伴糊脸对簇内某几张同角度历史脸
                            // (近邻 top-5 均值)必然 ≥0.30,垃圾对每张真人脸都
                            // 只有 0.05-0.15——过不了 0.25 的标 N:照旧算未识别
                            // (照片诚实留「与其他人」),但永久失去 J 转正资格
                            let knn = f.ci >= 0 ? knnMean(f.ci, vec: f.embedding) : nil
                            tag = (knn ?? 0) >= 0.25 ? "U" : "N"
                            unexplainedCount += 1
                        } else {
                            tag = "B"   // 背景路人:远小脸认不出,不算他人
                        }
                    }
                    detailParts.append(String(format: "c%d@%.2f>c%d@%.2f%@",
                                              f.ci, f.best, f.secondCi, f.second, tag))
                }
                for w in embedFailWidths {
                    detailParts.append(w >= strangerFloor ? "嵌入失败U" : "嵌入失败B")
                    if w >= strangerFloor { unexplainedCount += 1 }
                }
                // 未识别的同伴尺寸脸 = 认不出/被降级 且宽 ≥ 主脸 45%
                // (侧/糊同伴的脸)。<45% 的远小路人是 B,不算他人(第十三批)。
                // 镜像/海报同人双脸:嵌入一致(≥0.48)豁免分差 veto(第十一批)
                var unexplained = unexplainedCount
                var bodyNote = ""
                var soloConfirmed = false   // 纯单人四重确认过(单脸+已解释+躯干+SigLIP)
                // 单脸存货兜底(第二十七批):唯一检出的脸未识别(U/嵌入失败),
                // 但入库聚类说这张照片只属于一个人物簇(key 唯一)——风景照里
                // 的小脸嵌入质量差,复检向量漂向证件脸捕获盆(实测 c8@0.24,
                // 本人簇连前二都没进),库存身份是权威证据,不被复检烂嵌入推翻。
                // 躯干/SigLIP 也无同行证据时认作该人的难脸(W),按本人路由
                var soleFaceU = false
                if major.count == 1, unexplained == 1, key.count == 1,
                   (fms.count == 1 && embedFailWidths.isEmpty
                       && matched.isEmpty && !swallowedMin.isFinite
                    || fms.count == 0 && embedFailWidths.count == 1) {
                    soleFaceU = true
                }
                // 躯干兜底(167 实测漏径:双人照复检只出 1 脸——同行者的脸被
                // Vision 检测层整个漏掉,根本没进匹配环节):纯单人判决
                // (恰 1 张主角脸且已解释)再数人体,≥2 个同伴级躯干
                // (宽度 ≥ 最宽躯干 18%,见 FaceRecoveryPolicy.significantBodyCount)
                // → 同行者脸被漏检,不能装作单人
                if major.count == 1 && (unexplained == 0 || soleFaceU) {
                    let bodies = FaceKit.detectHumans(cg: img)
                    let significant = FaceRecoveryPolicy.significantBodyCount(bodies)
                    // 用全部检出脸对账(第二十八批):远处吃饭人的脸被远离门
                    // 滤成小脸后,躯干层按「身体2>主角脸1」误判有同行——远景人
                    // 的脸虽小但已入账,身体数≤全部脸数=每个身体都有主,不算
                    // 同行;只有身体数超过全部脸数(真有脸漏检的人)才判有同行
                    var suspected = FaceRecoveryPolicy.companionSuspectedByBody(
                        detectedFaces: faces.count, significantBodies: significant)
                    var extraNote = ""
                    // SigLIP 计数兜底(第三层):脸并集与躯干都只数出 1(170 实测
                    // 『躯干1个/同伴级1』= 贴脸/重叠构图连躯干检测器也只框出一人)
                    // 时,问整图语义「两人 vs 一人」——照片向量已在索引库,零图像
                    // 推理;判据保守(margin 0.025),诊断带双分数可校准。
                    // 远景脸已解释的"第二人"不触发语义计数(第二十八批):
                    // 远处人已被远离门入账,语义层不再越权翻案;躯干数超过
                    // 全部脸数(真漏检)时语义层照常把守
                    let distantAccounted = faces.count > major.count
                    if !suspected, !(distantAccounted && significant <= faces.count),
                       let anchors = siglipAnchors,
                       let pv = store.clipVector(ref: ref), pv.count == anchors.two.count {
                        var two: Float = 0, one: Float = 0
                        vDSP_dotpr(pv, 1, anchors.two, 1, &two, vDSP_Length(pv.count))
                        vDSP_dotpr(pv, 1, anchors.one, 1, &one, vDSP_Length(pv.count))
                        suspected = FaceRecoveryPolicy.companionSuspectedBySigLIP(
                            twoScore: two, oneScore: one)
                        extraNote = String(format: ";siglip two=%.2f/one=%.2f", two, one)
                            + (suspected ? "→判有同行" : "")
                    }
                    if suspected {
                        unexplained = 1
                    } else {
                        soloConfirmed = true
                        if soleFaceU, let soleCi = key.first {
                            // 认作该人的难脸:补认领+清未解释,并把裁决段 U→W
                            // 重写——J 二轮解析 detail 只认 U 段,不重写会被再次转正
                            matched.insert(soleCi)
                            unexplained = 0
                            if fms.count == 1 {
                                let f0 = fms[0]
                                let oldSeg = String(format: "c%d@%.2f>c%d@%.2fU",
                                                    f0.ci, f0.best, f0.secondCi, f0.second)
                                let newSeg = String(format: "c%d@%.2f>c%d@%.2fW",
                                                    f0.ci, f0.best, f0.secondCi, f0.second)
                                for i in detailParts.indices where detailParts[i] == oldSeg {
                                    detailParts[i] = newSeg
                                }
                            } else {
                                for i in detailParts.indices
                                where detailParts[i].hasPrefix("嵌入失败") {
                                    detailParts[i] = "嵌入失败W(存货身份\(soleCi))"
                                }
                            }
                            bodyNote += ";唯一脸未识别→存货身份c\(soleCi)W"
                        }
                    }
                    // 躯干证据无论是否触发都写进诊断(逐躯干宽度百分比:下轮
                    // 截图即知每个躯干多大、18% 线卡没卡住第二人,直接定调线)
                    bodyNote = ";躯干\(bodies.count)个\(bodyWidths(bodies))/同伴级\(significant)"
                        + (suspected ? "→判有同行" : "") + extraNote
                }
                let swallowed = swallowedMin.isFinite
                // reason=4/5=纯单人确认(单主角脸+已解释+躯干/SigLIP 均无同行证据)。
                // 4=现场无被滤小脸:库存额外簇成员是幻影锚,路由剥离(第二十七批)
                // 5=现场有被远离门滤下的小脸:小脸很可能就是库存成员本人(实测杨如
                //    76px 小脸入库时已存进他的簇,「程玉婷×杨如」资格是真的)——
                //    库存身份不剥,照片回纯组合组;用户纠偏:这类照片的正确归宿
                //    是「程玉婷 × 杨如」双人组,不是单人组
                let minorCount = faces.count - major.count
                let reason = swallowed ? 1 : (soloConfirmed ? (minorCount > 0 ? 5 : 4) : 0)
                let note = swallowed ? Int(swallowedMin * 100) : major.count
                return (ref, matched, unexplained, false, reason, note,
                        faceSummary + bodyNote + "; " + detailParts.joined(separator: " | "))
            }
        }
        await withTaskGroup(of: (String, Set<Int>, Int, Bool, Int, Int, String)?.self) { group in
            for _ in 0..<4 {
                if let ref = takeRef() { group.addTask { await work(ref) } }
            }
            while !group.isEmpty {
                if let r = await group.next() {
                    done += 1
                    if done % 10 == 0 || done == total { progress(done, total) }
                    if let (ref, matched, unexplained, failed, reason, note, detail) = r {
                        out[ref] = (matched, unexplained, reason, note, detail)
                        if failed {
                            // 取图失败不落缓存:下次扫描自动重试;先按已入库
                            // 主角归组,完成提示里如实上报数量
                            fetchFails += 1
                        } else {
                            pending.append((ref, matched, unexplained, reason, note, detail))
                            if pending.count >= 50 {
                                store.saveRecoverCache(pending, ver: ver, run: run)
                                pending.removeAll()
                            }
                        }
                    }
                }
                if Task.isCancelled { break }
                if let ref = takeRef() {
                    group.addTask { await work(ref) }
                }
            }
        }
        if !pending.isEmpty { store.saveRecoverCache(pending, ver: ver) }
        // —— 聚合转正(第十批 J 通道):二轮扫描本次运行的全部裁决 ——
        // 单张证据不够线的 U 脸(0.18-0.27 糊脸),若在 ≥8 次观测里稳定 best
        // 指向同一簇,跨照片一致性就是身份铁证——嵌入噪声方向随机,真同伴的
        // 糊脸方向稳定。Y 同框先验救不了它:中频同伴的合影从未有一张被认出
        // → 历史同框计数恒为 0(172 实测 c9@0.27>c6@0.20U,分数边距全过 Y 门)。
        // J 只看本次运行内的 (主角,best簇) 配对频次,自闭环不依赖历史;
        // 转正行重写 recover_cache(INSERT OR REPLACE),归组用的是改后的 out。
        var pairCount: [Int: [Int: Int]] = [:]
        for (ref, v) in out {
            guard let key = baseKeys[ref] else { continue }
            for f in FaceRecoveryPolicy.parseFaceSegments(v.detail)
            where f.tag == "U" && f.ci >= 0 {
                for k in key { pairCount[k, default: [:]][f.ci, default: 0] += 1 }
            }
        }
        var promoted: [(ref: String, matched: Set<Int>, unexplained: Int, reason: Int, note: Int, detail: String)] = []
        for (ref, v) in Array(out) {
            guard let key = baseKeys[ref] else { continue }
            var matched = v.recovered, unexplained = v.unexplained, detail = v.detail
            for f in FaceRecoveryPolicy.parseFaceSegments(v.detail)
            where f.tag == "U" && f.ci >= 0 {
                let count = key.reduce(0) { max($0, pairCount[$1]?[f.ci] ?? 0) }
                // 破平局(第十四批):0.23>0.22 的二义脸在分数上分不出两个候选,
                // 借主角的历史同框破局——杨如数百张 vs 无关候选接近 0。两个都
                // 常同框的伙伴打平时(如 300 vs 280)不赌,诚实留 U
                let coBest = key.reduce(0) { max($0, coOccurrence[$1]?[f.ci] ?? 0) }
                let coSecond = f.secondCi >= 0
                    ? key.reduce(0) { max($0, coOccurrence[$1]?[f.secondCi] ?? 0) } : 0
                // 第二名是主角自己的簇(第二十二批护栏):这张脸在「某同伴 vs
                // 本人」之间撕扯(镜像/糊脸对大质心虚高)——程玉婷的糊脸 best
                // 落到高频同框的杨如簇、second 落回她自己,同框先验会把它判给
                // 杨如,单人照凭空多出一个"同伴"。此况不赌,诚实留 U
                let secondIsProtagonist = f.secondCi >= 0 && key.contains(f.secondCi)
                guard FaceRecoveryPolicy.aggregatedRecovered(
                    pairCount: count, best: f.best, second: f.second)
                        || (!secondIsProtagonist
                            && FaceRecoveryPolicy.aggregatedTieBreakRecovered(
                                pairCount: count, best: f.best, coBest: coBest, coSecond: coSecond))
                    else { continue }
                matched.insert(f.ci)
                unexplained -= 1
                detail = detail.replacingOccurrences(
                    of: String(format: "c%d@%.2f>c%d@%.2fU", f.ci, f.best, f.secondCi, f.second),
                    with: String(format: "c%d@%.2f>c%d@%.2fJ", f.ci, f.best, f.secondCi, f.second))
            }
            if matched != v.recovered {
                out[ref] = (matched, unexplained, v.reason, v.note, detail)
                promoted.append((ref, matched, unexplained, v.reason, v.note, detail))
            }
        }
        if !promoted.isEmpty { store.saveRecoverCache(promoted, ver: ver) }
        return (out, fetchFails)
    }

    /// 水化:进程重启/重开面板时从库内快照直接恢复归组结果(162 前结果只在
    /// 内存,App 退后台被系统结束进程=十分钟的活全白干,用户被迫重跑)。
    /// 人名按当前标签重推——重命名/清标签无需重扫
    private func hydrateIfNeeded() {
        guard m.groups.isEmpty, !m.scanning else { return }
        // 算法盐 a26(批186 由 a25 升:用户亲自命名的同名簇整簇合并 + 只有未命名人物的合影并成一组 + 路由抽成纯函数,归组结果会变):归组/补认逻辑变更必须升盐——旧快照与补认缓存不能复活旧裁决。
        // (人脸行/排除/模型)不含算法版本,163 的旧判决经快照水化+缓存命中在
        // 164 原样复活,用户看到的就是"修了没变化"。第十四批:J 破平局(同框
        // 先验裁决二义脸)改变了 U→J 的转正集合,旧快照/缓存必须作废重判;
        // 第四十二批:personRefs 口径变更(命名范围含补认照片),旧快照的
        // personRefs 会让重命名继续打不到补认照片
        // a20→a21(第四十九批):SigLIP 掩码语义修复激活了 companionSuspectedBySigLIP
        // 兜底层(阈值 0.10 按健康余弦尺度标定,掩码 bug 期间该层分数全在噪声带
        // 从不下判,修复后命中带真正生效=裁决集合改变),旧快照必须作废重判
        // 批76:a21→a22——批75放开 clipVector 的 frame_index 过滤后,兜底层
        // 在 -1 标记态(重建中断设备)从「不下判」变为生效,属裁决集合改变,
        // 依教训③升盐作废旧快照(验收 low)
        let saltModel = "a26-m\(UserDefaults.standard.integer(forKey: "faceModelSize"))"
        let ver = app.store.peopleFingerprint(extra: saltModel)
        // 批193:指纹对不上也先别让页面空着——算法与模型没变(只是人脸数据 / 排除数变了,或上次归组被掐死)时,
        // 照旧从上一份快照水化、先显示旧结果,再在下面自动做一次增量归组刷新。以前是指纹一变页面就空,
        // 只能手动点「开始归组」全量重跑 2~3 分钟(用户:「删一张照片 / 同步进新照片之后,归组页没了」)
        var snap: PeopleSnapshot?
        var snapVer = ver
        var snapStale = false
        if let json = app.store.loadPeopleResults(ver: ver),
           let data = json.data(using: .utf8) {
            snap = try? JSONDecoder().decode(PeopleSnapshot.self, from: data)
        } else if let any = app.store.loadPeopleResultsAny(),
                  PeopleIncremental.sameAlgorithm(snapshotVer: any.ver, saltModel: saltModel),
                  let data = any.json.data(using: .utf8) {
            snap = try? JSONDecoder().decode(PeopleSnapshot.self, from: data)
            snapVer = any.ver
            snapStale = true
        }
        guard let snap else {
            // 没有可用快照却留有「扫描中」记账 = 上次归组被系统掐死在半路
            if UserDefaults.standard.object(forKey: "peopleScanRunning") != nil {
                app.notify("上次归组未完成(App 退后台被系统结束):点「开始归组」继续,已补认的照片会直接秒过")
            }
            IndexingCoordinator.DiagLog.shared.event("人物归组页: 没有可用的归组结果,页面只有设置区")
            return
        }
        var fetched: [String: PHAsset] = [:]
        let allRefs = snap.groups.flatMap { $0.refs }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: allRefs, options: nil)
        fetch.enumerateObjects { a, _, _ in fetched[a.localIdentifier] = a }
        m.groups = snap.groups.enumerated().map { i, g in
            ComboGroup(id: i, members: g.members, refs: g.refs,
                       scores: g.scores, withOthers: g.withOthers)
        }
        m.personRefs = snap.personRefs
        // 名字重推用扫描时的簇口径分母(快照 nameScope),与扫描完成路径同判据;
        // 全量 personRefs 做分母会把补标签失败过的会话里的人物稀释成「未命名」
        let nameScope = snap.nameScope ?? snap.personRefs
        m.nameScope = nameScope
        // 批184~186:同名的几个簇——用户亲自命名过的(锚)保留并合并,没锚的只留照片多的;
        // 与归组完成路径同一判据、同一个分母,没并进去的同名碎片重开面板后不再顶着同一个名字显示
        let anchors = PeopleNaming.loadAnchors()
        let naming = PeopleNaming.resolveNames(
            names: Self.decideNames(personRefs: nameScope, tags: Self.voteTags(for: allRefs, store: app.store), anchors: anchors).names,
            photoSets: nameScope.mapValues { Set($0) },
            anchors: anchors)
        var namesById = naming.kept
        // 批207:虚拟簇号(上一轮归组时这个名字没有任何真簇顶着,按锁定的照片立了组)的名字从锁定表还原——
        // 票选 / 锚不够时也别显示成「未命名#1000000」
        let lockTable = (try? app.store.peopleLocks()) ?? [:]
        if !lockTable.isEmpty {
            for (vid, refs) in nameScope where vid >= 1_000_000 {
                var counts: [String: Int] = [:]
                for r in refs { for n in lockTable[r]?.names ?? [] { counts[n, default: 0] += 1 } }
                if let best = counts.max(by: { $0.value < $1.value }), best.value > 0 { namesById[vid] = best.key }
            }
        }
        m.personNames = namesById
        m.assets = fetched
        m.totalPersons = snap.totalPersons
        m.unknownCount = snap.unknownCount
        m.lastScanAt = snap.savedAt
        var hydrated: [String: (reason: Int, note: Int)] = [:]
        for (k, v) in snap.reasons ?? [:] where v.count >= 2 {
            hydrated[k] = (v[0], v[1])
        }
        m.reasons = hydrated
        m.details = snap.details ?? [:]
        // 批202:升级后第一次打开——已命名人物现在各个组里的照片按现在的组锁定(他之前认定的也要「不能变」)
        if !UserDefaults.standard.bool(forKey: "peopleLockV1") {
            UserDefaults.standard.set(true, forKey: "peopleLockV1")
            lockNamedNow()
        }
        // 批212:升级后第一次进归组页,按「一张照片只留所在组的名字」把残留的旧名字标签清一遍并报数
        if !UserDefaults.standard.bool(forKey: "peopleTagSweepV1") {
            UserDefaults.standard.set(true, forKey: "peopleTagSweepV1")
            sweepStaleNameTags()
        }
        // 批214:上一轮归组做完时名字标签没写完的,进页时自动补上(等文本模型就绪),不用重新归组。
        // 升级后第一次进页也补一遍:他 06:40 那次失败的 10 位人物没有记账(那时还没这笔记账),不补的话要等下次归组
        if !UserDefaults.standard.bool(forKey: "peopleTagSync214V1") {
            UserDefaults.standard.set(true, forKey: "peopleTagSync214V1")
            UserDefaults.standard.set(true, forKey: "peopleTagSyncPending")
        }
        retryPendingTagSyncIfIdle()
        // 批193:旧快照(没有编号)给一个对不上任何缓存行的编号——旧缓存行不敢接着用(见 start() 里 cacheVer 处的说明),
        // 升级后第一次全量;之后每份快照都带编号
        m.runId = snap.runId ?? PeopleIncremental.legacyRunId
        UserDefaults.standard.removeObject(forKey: "peopleScanRunning")
        // 批192 / 193 / 194:打开面板时自动做一次归组,做完才停在最新的结果上;每次启动只做一次,免得并不成时反复触发。
        // ①快照里还有同名却没并到一起的簇(旧版本命名后没并成);②快照已过期(人脸数据 / 排除数变了);
        // ③快照是旧的(没有编号):旧缓存行不沿用,升级后第一次得跑一遍(全量 2~3 分钟)。批193 漏了③——
        //   用户 3 (55) 装上后「没有重新跑」(54 上已经并过、数据也没变,①②都不成立),这一遍会落到他第一次移出 / 命名的时候,
        //   在「正在增量归组」的盖层下跑 2~3 分钟,像又从头开始
        IndexingCoordinator.DiagLog.shared.event(
            "人物归组页: 显示上次归组的 \(m.groups.count) 组(\(m.lastScanAt.map { Self.timeFmt.string(from: $0) } ?? "?") 归组的)\(snapStale ? ",快照已过期" : "")")
        // 批199:路由规则变过(亲手指定的照片不再拆「与其他人」)——升级后第一次打开归组页自动增量归组一次(几秒),照片归位;
        // 不升盐:聚类与补认没变,只是每张照片进哪个组的判据变了一条
        let routingChanged = UserDefaults.standard.string(forKey: "peopleRoutingVersion") != Self.routingVersion
        if routingChanged { UserDefaults.standard.set(Self.routingVersion, forKey: "peopleRoutingVersion") }
        let unmerged = naming.keepers.filter { $0.value.count > 1 }.sorted { $0.key < $1.key }
        let legacySnapshot = snap.runId == nil
        if (PeopleIncremental.refreshOnOpen(stale: snapStale, legacySnapshot: legacySnapshot, unmerged: unmerged.count)
            || routingChanged), !m.autoRefreshedThisLaunch {
            m.autoRefreshedThisLaunch = true
            let shown = unmerged.map { "「\($0.key)」簇 \($0.value.sorted().map(String.init).joined(separator: "/"))" }
                .joined(separator: " ")
            let why = routingChanged ? "归组规则更新(亲手指定的照片不再拆「与其他人」)"
                : snapStale ? "快照的人脸数据 / 排除数已变(\(snapVer.suffix(24)))"
                : legacySnapshot ? "旧快照没有编号,旧缓存行不沿用,升级后第一次全量"
                : "快照里还有同名的簇没并到一起(\(shown))"
            IndexingCoordinator.DiagLog.shared.event("人物归组: \(why)→ 马上归组")
            start()
        }
    }

    /// 人名推导:该人照片里 ≥3 票且过半的标签众数(148 教训,无门槛会污染)。
    /// 扫描完成与快照水化共用同一判据,保证两条路名字一致
    private static func deriveNames(personRefs: [Int: [String]],
                                    tags: [String: [String]]) -> [Int: String] {
        var names: [Int: String] = [:]
        for (ci, refs) in personRefs where !refs.isEmpty {
            var counts: [String: Int] = [:]
            for r in refs { for t in tags[r] ?? [] { counts[t, default: 0] += 1 } }
            if let best = counts.max(by: { $0.value < $1.value }),
               best.value >= 3, best.value * 2 >= refs.count {
                names[ci] = best.key
            }
        }
        return names
    }

    /// 票选用的标签(批196):不含「亲手指定的」(来源 photo)——那是照片级的判定(归组时按它路由),
    /// 不该拿来给整个簇起名。否则用户把一批评测 / 合影照片手动指给某个人之后,另一个簇可能因为票数被改名字
    private static func voteTags(for refs: [String], store: VectorStore) -> [String: [String]] {
        let rows = (try? store.userTagsWithOrigin(forRefs: refs)) ?? [:]
        var out: [String: [String]] = [:]
        for (r, list) in rows {
            let kept = list.filter { $0.origin != VectorStore.TagOrigin.photo }.map { $0.tag }
            if !kept.isEmpty { out[r] = kept }
        }
        return out
    }

    /// 票选 + 用户亲自命名的锚(批192):归组开始的同名并组、归组完成、快照水化三条路径共用,
    /// 保证三处名字一致。`byAnchor` = 票选没推出、靠锚才认定的(给 diag 用)。
    /// 用户 2026-11-30 夜:「命名程玉婷,我搞了 n 次…就没有合并」——票数过不了半的簇(照片多是和别人的合影),
    /// 用户亲自命名过也要算这个名字,之后的同名裁决才会把它整簇并进去(见 PeopleNaming.withAnchoredNames)
    private static func decideNames(personRefs: [Int: [String]], tags: [String: [String]],
                                    anchors: [String: [[String]]])
        -> (names: [Int: String], byAnchor: [(cluster: Int, name: String)]) {
        let voted = deriveNames(personRefs: personRefs, tags: tags)
        let fixed = PeopleNaming.withAnchoredNames(voted, photoSets: personRefs.mapValues { Set($0) }, tags: tags, anchors: anchors)
        return (fixed.names, fixed.applied.filter { voted[$0.cluster] != $0.name })
    }

    /// 扫描期间收到的重算请求在这一跑结束时补跑;面板关着时错过结束时机,下次打开再补
    private func rerunAfterScanIfRequested() {
        guard !m.scanning, m.rerunRequested else { return }
        m.rerunRequested = false
        start()
    }

    private func start() {
        // 批186:正在跑的时候不丢请求——记下来,跑完补一次(剔除照片 / 恢复已排除 / 命名要合并都走这里)。
        // 以前直接 return,存储里已经改了、界面却停在旧结果上
        guard !m.scanning else { m.rerunRequested = true; return }
        // 守卫:人脸模型换了但脸数据还没按新模型重嵌——此时聚类的是旧模型向量,
        // 新旧嵌入空间不通用,聚出来的必然混人。重建中(库被清空重嵌)不拦,
        // 聚的是已完成部分的新向量
        let want = UserDefaults.standard.integer(forKey: "faceModelSize")
        let indexed = UserDefaults.standard.integer(forKey: "faceIndexedSize")
        if want > 0, want != indexed, app.store.faceStats().faces > 0 {
            app.notify("人脸模型已更换,旧数据还没重建完:回资料库等「同步」跑完再归组(约 30-60 分钟,可中断可续)")
            m.pendingReport = nil
            return
        }
        m.scanning = true
        // 批193:聚类那一两秒不报「x/2895」(那是脸的总数,看着像从头跑);补认阶段才报真正要重算的张数(批189)
        m.progress = nil
        let store = app.store
        let photoLib = app.photoLib
        let faceModel = app.models.face
        let model = app.people   // 结果写共享模型:面板关了再开不丢(160 教训)
        // 指纹:人脸数据/排除集合/模型任一变化,快照与补认缓存自动作废;
        // a26=算法盐(批186 由 a25 升),归组逻辑变更必须升盐(与 hydrateIfNeeded 同串;
        // a20→a21=第四十九批掩码修复激活 SigLIP 兜底层,见上)
        let saltModel = "a26-m\(UserDefaults.standard.integer(forKey: "faceModelSize"))"
        let diagOn = diagnosticsOn
        // 批202:认定后锁定——这一轮做完要锁定的人物(用户刚认定过的)
        let lockPersons = m.pendingLockPersons
        m.pendingLockPersons = []
        let t0 = Date()   // 批197:完成行里报耗时
        let ver = store.peopleFingerprint(extra: saltModel)
        // 批188(用户 2026-11-30:「要你设计马上生效,马上做到增量扫描,做完增量再退出」):合影补认缓存改按
        //「人脸数据 + 模型 + 算法」存(不带排除数、不带标签);哪些照片要重算,由 PeopleIncremental 按簇的稳定性决定
        //(见下面取缓存的地方)。批186 的缓存版本带着排除数与标签摘要,升级后把那些行改挂到新版本上,
        // 第一次归组就不必全量重跑;快照仍按 ver(带排除数)存取。
        // 批189:改挂按「数据版本-b%-t%」这个模式找——批186 的版本 = 指纹 + "-t" + 标签摘要,摘要是那一轮归组开始时算的,
        // 归组结束时自动补了名字标签就变了;批188 按当前摘要去找整串,一行都没对上,3 (49) 升级后第一次归组是全量
        // 批193:补认缓存只认「算法 + 模型」,不再带人脸数据——人脸多了少了,由 PeopleIncremental 按簇稳不稳定决定哪些照片重算。
        // 以前脸行数一变(新同步进带人脸的照片 / 删了照片)整份缓存作废、快照失效:归组页变空、重跑全量 2~3 分钟。
        // 升级到这一版的第一次是全量(一次性,2~3 分钟):旧缓存行没有「出自哪一轮」的编号,而批188~192 复用的行不回写、
        // 还带着更早那一轮的簇号,多次增量之后对不上快照的簇,不敢接着用;之后每一轮做完,缓存行全是这一轮的簇号与编号
        let cacheVer = saltModel
        // 上一轮每个簇的照片与那一轮的编号:增量的基准(扫描结束才会被覆盖)。编号对不上任何行时(第一次 / 换过算法 /
        // 旧快照)缓存行全部作废、老老实实全量
        let prevNameScope = m.nameScope.mapValues { Set($0) }
        let prevRun = prevNameScope.isEmpty ? PeopleIncremental.noRunId : m.runId
        let runId = UUID().uuidString      // 这一轮的编号:这一轮写的行、做完后的快照都带它
        // 「扫描中」记账 + 屏幕常亮:退后台被系统结束进程后,重开面板能明确
        // 告知「上次未完成」;常亮防前台锁屏挂起
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "peopleScanRunning")
        UIApplication.shared.isIdleTimerDisabled = true
        Task.detached(priority: .userInitiated) {
            do {
                // SigLIP 计数兜底锚点(第八批):两人/一人各两条 prompt 取均值
                // 再归一——脸并集与躯干都只数出 1 时,问整图语义「几个人」作
                // 最后证据。模型未装(nil)该层静默跳过;嵌入在此一次完成,
                // 归组全程只做向量算术
                var siglipAnchors: (two: [Float], one: [Float])? = nil
                let siglipModel = await MainActor.run { app.models.siglip }
                if let sig = siglipModel {
                    func anchor(_ prompts: [String]) -> [Float]? {
                        var acc: [Float]? = nil
                        for p in prompts {
                            guard let v = try? sig.embedQuery(p) else { return nil }
                            if var a = acc { for i in v.indices { a[i] += v[i] }; acc = a }
                            else { acc = v }
                        }
                        guard var a = acc else { return nil }
                        var ss: Float = 0
                        vDSP_dotpr(a, 1, a, 1, &ss, vDSP_Length(a.count))
                        let n = max(ss.squareRoot(), 1e-8)
                        for i in a.indices { a[i] /= n }
                        return a
                    }
                    if let t = anchor(["This is a photo of two people.",
                                       "This is a photo of a couple."]),
                       let o = anchor(["This is a photo of one person.",
                                       "This is a photo of a single person."]) {
                        siglipAnchors = (t, o)
                    }
                }
                var data = try store.allFaceVectors()
                // 批185(用户 2026-11-30「你就照你的主意做」):牌上带 screenshot 的照片(网页、聊天记录存成的图,
                // 系统没把它们当截图、脸照常入库)里的脸不参与人物归组——3 (44)/3 (45) 取证里那堆「网页脸」
                // (诊所截图上的 5 个医生等)自成两簇、还顶着「程玉婷」的标签。脸不删,只是这里不取
                let screenRefs = Set((((try? store.allPhotoLabels()) ?? []).filter {
                    $0.title.components(separatedBy: ", ").contains("screenshot")
                }).map(\.refKey))
                if !screenRefs.isEmpty {
                    let all = data
                    var keys: [String] = [], refs: [String] = [], flat: [Float] = []
                    flat.reserveCapacity(all.flat.count)
                    for i in 0..<all.refs.count where !screenRefs.contains(all.refs[i]) {
                        keys.append(all.keys[i])
                        refs.append(all.refs[i])
                        flat.append(contentsOf: all.flat[(i * all.dim)..<((i + 1) * all.dim)])
                    }
                    if refs.count != all.refs.count {
                        IndexingCoordinator.DiagLog.shared.event(
                            "人物归组: 牌上是截图的照片里的脸 \(all.refs.count - refs.count) 张(\(Set(all.refs).subtracting(refs).count) 张照片)不参与归组")
                        data = (keys, refs, flat, all.dim)
                    }
                }
                // 批185:名字的锚(用户亲自给哪些组命过名),起名与同名并组都用它
                let nameAnchors = PeopleNaming.loadAnchors()
                let raw = DuplicateScanner.scan(
                    keys: data.keys, flat: data.flat, dim: data.dim, threshold: threshold, progress: { _, _ in })
                // 组间合并+垃圾剔除+逐脸核验+内聚解散+双峰拆分(全部在扫描器内完成)
                let groupedIdx = Set(raw.flatMap { $0.map(\.index) })
                let singletons = (0..<data.keys.count).filter { !groupedIdx.contains($0) }
                var scored = DuplicateScanner.mergeGroups(
                    raw, flat: data.flat, dim: data.dim,
                    linkThreshold: link, expelFloor: expelFloor,
                    singletons: singletons,
                    coherenceFloor: coherenceFloor, verifyFloor: verifyFloor,
                    splitFloor: splitFloor)

                // 同名簇合并(第二十二批):聚类撕人时,同一真人会留下多个
                // 碎片簇——每个碎片各自成组(用户实测「程玉婷 与其他人」
                // 434/25/21 三组并存),碎片间还互相组合出「程玉婷 × 未命名」
                // (332 张混满单人照:镜像双脸各命中一个碎片)。只要多个簇从
                // 用户标签推出同一个人名,成员并回代表簇(簇号最小,确定性);
                // 在路由/质心/同框统计之前合并,下游全部看到合并后的簇。
                // 批184(用户 2026-11-30 在程玉婷的组里找到一张诊所网页截图:5 个医生的脸都算成她;
                // 「你确定没有改变想法,就做」):并进去之前逐脸核验——碎片成员对代表簇平均脸
                // ≥ verifyFloor 才并入,不像的留在自己的簇(DuplicateScanner.verifiedSameNameMerge)。
                // 此前整个并、不看像不像:归组后自动补的名字标签是照片级的,合影里同伴的脸
                // 下一轮就从照片上继承了主人的名字,连同没标签的照片上的脸一起被拉进来
                // (3 (44) 取证:程玉婷簇里 51 张别人的脸,对平均脸 0.01~0.30)
                do {
                    var earlyRefs: [Int: [String]] = [:]
                    for (ci, g) in scored.enumerated() {
                        var s = Set<String>()
                        for m in g { s.insert(data.refs[m.index]) }
                        earlyRefs[ci] = Array(s)
                    }
                    let earlyTags = Self.voteTags(for: Array(Set(earlyRefs.values.flatMap { $0 })), store: store)
                    // 批192:票选 + 用户亲自命名的锚——票数过不了半的簇(照片多是和别人的合影),用户命名过也算
                    let earlyNaming = Self.decideNames(personRefs: earlyRefs, tags: earlyTags, anchors: nameAnchors)
                    let earlyNames = earlyNaming.names
                    for a in earlyNaming.byAnchor {
                        IndexingCoordinator.DiagLog.shared.event(
                            "命名[\(a.name)] 簇 \(a.cluster): 票选没推出这个名字,按用户亲自命名的锚认定")
                    }
                    // 批185 / 186:同名的几个簇——用户亲自命名过的(锚的主人,以及保留下来的旧认领者)整簇并进代表;
                    // 没有锚的碎片逐脸核验,不像的留在自己的簇(见 verifiedSameNameMerge)
                    let earlyFix = PeopleNaming.resolveNames(
                        names: earlyNames, photoSets: earlyRefs.mapValues { Set($0) }, anchors: nameAnchors)
                    var owners: [String: Int] = [:]
                    var wholesale = Set<Int>()
                    for (n, keep) in earlyFix.keepers {
                        guard let rep = earlyFix.reps[n] else { continue }
                        owners[n] = rep
                        wholesale.formUnion(keep.filter { $0 != rep })
                    }
                    let plan = FaceRecoveryPolicy.sameNameMergePlan(clusterNames: earlyNames, owners: owners)
                    if !plan.isEmpty {
                        let merged = DuplicateScanner.verifiedSameNameMerge(
                            scored, plan: plan, flat: data.flat, dim: data.dim, verifyFloor: verifyFloor,
                            wholesale: wholesale)
                        scored = merged.merged
                        for r in merged.report {
                            let how = wholesale.contains(r.frag)
                                ? "用户给它们起了同一个名字,整簇并入 \(r.moved) 张"
                                : "过核验并入 \(r.moved) 张 / 没过留下 \(r.stayed) 张(留在原簇)"
                            IndexingCoordinator.DiagLog.shared.event(
                                "同名并组[\(earlyNames[r.frag] ?? "?")] 碎片 \(r.frag) → 代表 \(r.rep): \(how)")
                        }
                    }
                }

                // ① 簇 → 照片集合(同照片多脸去重)与每照片最高分
                var refClusters: [String: Set<Int>] = [:]
                var clusterBest: [Int: [String: Float]] = [:]
                for (ci, g) in scored.enumerated() {
                    for m in g {
                        let r = data.refs[m.index]
                        refClusters[r, default: []].insert(ci)
                        if m.score > (clusterBest[ci]?[r] ?? -1) {
                            clusterBest[ci, default: [:]][r] = m.score
                        }
                    }
                }
                var clusterRefSets: [Int: Set<String>] = [:]
                for (ci, best) in clusterBest { clusterRefSets[ci] = Set(best.keys) }
                // ② 谁是「人物」:簇覆盖 ≥3 张不同照片;更小簇是一次性路人/误检脸
                let persons = Set(clusterRefSets.filter { $0.value.count >= personMinPhotos }.keys)
                // ③ 先取资产(补认要用图),再对「合影嫌疑照片」做第二人现场补认,
                // 最后按主角集合精确归组
                var fetched: [String: PHAsset] = [:]
                let fetch = PHAsset.fetchAssets(withLocalIdentifiers: Array(refClusters.keys), options: nil)
                fetch.enumerateObjects { a, _, _ in fetched[a.localIdentifier] = a }

                // 合影第二人现场补认:入库闸门(小脸/质量/姿态)会把合影里第二个人
                // 的脸滤在库外 → 该照片只挂主角、混进单人组(156/158 两轮实测
                // 程玉婷/杨如合影仍挂在单人组)。逐张补认:主角级脸数 > 主角数的
                // 照片,对其主角级脸无闸门检测+对齐+嵌入(2048px 与索引同级),
                // 与人物质心按 158 修定的双判据(≥0.40 或 ≥0.32+领先第二名 0.12)
                // 匹配 → 主角集合扩为真实集合,进对应组合组(杨如×程玉婷);
                // 认不出的(路人/背景脸)不算他人——单人组只放真单人照
                var baseKeys: [String: Set<Int>] = [:]
                for (r, cs) in refClusters {
                    let key = cs.intersection(persons)
                    if !key.isEmpty { baseKeys[r] = key }
                }
                var centroids: [Int: [Float]] = [:]
                for (ci, g) in scored.enumerated() where persons.contains(ci) {
                    var c = [Float](repeating: 0, count: data.dim)
                    for m in g { for d in 0..<data.dim { c[d] += data.flat[m.index * data.dim + d] } }
                    var ss: Float = 0
                    vDSP_dotpr(c, 1, c, 1, &ss, vDSP_Length(data.dim))
                    let n = max(ss.squareRoot(), 1e-8)
                    for d in 0..<data.dim { c[d] /= n }
                    centroids[ci] = c
                }
                // 同框计数(第九批 Y 通道):每对人物在多少张照片里同时被认出——
                // 杨如×程玉婷数百张;陌生人/低频路人到不了 20
                var coOccurrence: [Int: [Int: Int]] = [:]
                for ks in baseKeys.values {
                    let ps = Array(ks).sorted()
                    for i in 0..<ps.count {
                        for j in (i + 1)..<ps.count {
                            coOccurrence[ps[i], default: [:]][ps[j], default: 0] += 1
                            coOccurrence[ps[j], default: [:]][ps[i], default: 0] += 1
                        }
                    }
                }
                // 簇成员行号(第九批 K 通道 KNN 用):脸向量在 flat 里的行
                var clusterMembers: [Int: [Int]] = [:]
                for (ci, g) in scored.enumerated() where persons.contains(ci) {
                    clusterMembers[ci] = g.map { $0.index }
                }
                var recovered: [String: (recovered: Set<Int>, unexplained: Int, reason: Int, note: Int, detail: String)] = [:]
                var reused: [String: (matched: Set<Int>, unexplained: Int, reason: Int, note: Int, detail: String)] = [:]
                var recomputedCount = 0   // 批199:真正重算的张数(recovered 里也有复用的,不能拿它当重算数)
                var fetchFails = 0
                if let faceModel {
                    // 取上一轮的补认缓存(按「人脸数据 + 模型 + 算法」版本)。
                    // 批188 增量:重聚类之后,稳定的簇(照片重合 ≥ 95%)的照片复用上一轮的补认结果——簇号按照片
                    // 重合换算;沾到不稳定簇的照片(移出过照片的小簇、刚并到一起的两组、被拆开的、全新的)
                    // 才重新补认。这样移出几张照片、给两组起同一个名字,都只重算相关的几十张,几秒钟完事
                    let allCached = store.loadRecoverCache(ver: cacheVer, run: prevRun)
                    IndexingCoordinator.DiagLog.shared.event(
                        "人物归组: 补认缓存可用 \(allCached.count) 张("
                        + (prevNameScope.isEmpty ? "第一次运行或换过算法,没有上一轮"
                           : prevRun == PeopleIncremental.legacyRunId ? "上一轮是旧快照,旧缓存行不接着用"
                           : "上一轮编号 " + String(prevRun.prefix(8))) + ")")
                    let plan = PeopleIncremental.plan(old: prevNameScope, new: clusterRefSets)
                    let split = PeopleIncremental.reusable(
                        cached: allCached.mapValues { $0.matched }, storedOf: refClusters, plan: plan)
                    var cached: [String: (matched: Set<Int>, unexplained: Int, reason: Int, note: Int, detail: String)] = [:]
                    for (ref, ids) in split.reuse {
                        if let c = allCached[ref] {
                            cached[ref] = (ids, c.unexplained, c.reason, c.note, c.detail)
                        }
                    }
                    reused = cached
                    IndexingCoordinator.DiagLog.shared.event(
                        "增量归组: 上一轮 \(prevNameScope.count) 个簇、这一轮 \(clusterRefSets.count) 个,其中稳定 \(plan.stable.count) 个 | 补认:复用 \(cached.count) 张、重算 \(split.recompute.count) 张 + 之前没算过的照片")
                    (recovered, fetchFails) = await Self.recoverCompanions(
                        refs: Array(baseKeys.keys), baseKeys: baseKeys,
                        centroids: centroids, dim: data.dim,
                        photo: photoLib, assets: fetched, face: faceModel,
                        siglipAnchors: siglipAnchors,
                        coOccurrence: coOccurrence, clusterMembers: clusterMembers,
                        flat: data.flat,
                        cached: cached, store: store, ver: cacheVer, run: runId) { done, total in
                        Task { @MainActor in model.progress = (done, total) }
                    }
                    recomputedCount = max(recovered.count - cached.count, 0)
                }

                var comboMap: [Set<Int>: (refs: [String], scores: [Float])] = [:]
                var othersMap: [Set<Int>: (refs: [String], scores: [Float])] = [:]
                var unknownRefs: [String] = []
                var unknownScores: [Float] = []
                var reasonsMap: [String: (reason: Int, note: Int)] = [:]
                var detailsMap: [String: String] = [:]
                var statRecovered = 0   // 补认出 ≥1 个新主角的照片数
                var statOthers = 0      // 仍有认不出的主角级同行脸的照片数
                // 名字判定沿用入库簇口径(clusterRefSets):标签历史上写在簇命中
                // 照片上,分母扩到含补认的全量 refsOf 会把过半判据稀释(如旧口径
                // 90/161 过半、新口径 90/255 不过),原本已命名的人变「未命名」,
                // 自动补标签反而跳过他——验收 medium。打标签范围仍用全量 refsOf
                var nameScope: [Int: [String]] = [:]
                for ci in persons {
                    nameScope[ci] = Array(clusterRefSets[ci] ?? []).sorted()
                }
                // 批185:起名提到路由之前——合影里「谁算其他人」要看人物有没有名字。
                // 批186:同名裁决(PeopleNaming.resolveNames)——用户亲自命名过的簇(锚)保留并整簇合并
                //(合并在上面的同名并组里做),没有锚的只留照片多的;与快照水化同一判据、同一个分母
                let naming = PeopleNaming.resolveNames(
                    names: Self.decideNames(personRefs: nameScope,
                                            tags: Self.voteTags(for: Array(Set(nameScope.values.flatMap { $0 })), store: store),
                                            anchors: nameAnchors).names,
                    photoSets: nameScope.mapValues { Set($0) }, anchors: nameAnchors)
                let names = naming.kept
                let named = Set(names.keys)
                for d in naming.dropped {
                    IndexingCoordinator.DiagLog.shared.event(
                        "同名去重[\(d.name)] 簇 \(d.cluster)(\(nameScope[d.cluster]?.count ?? 0) 张照片)不是这个名字的主人(按用户命名的锚 / 照片数),改回未命名")
                }
                if !naming.anchored.isEmpty {
                    IndexingCoordinator.DiagLog.shared.event("同名裁决 按用户命名的锚保留: \(naming.anchored.joined(separator: " / "))")
                }
                // 路由(批186 起判断在 PeopleRouting.decide,每种情形都有断言):
                //  ① 有名字的人物在场 → 「A」「A × B」;带着没名字的 / 认不出的同行脸 → 「A 与其他人」(批185)
                //  ② 没有任何够得上人物的脸 → 「不确定人物」
                //  ③ 只有没名字的人物:一个人 → 他自己的组;不止一个 → 统一的「未命名人物的合影」
                var unnamedTogetherRefs: [String] = []
                var unnamedTogetherScores: [Float] = []
                // 批195(用户:「不可能靠人脸识别正确划分、只能我手动,你要负责把用户设置保存下来,正确合并」):亲手指定的名字优先——
                // 照片详情页的「我的标签」、搜索页批量打标签、把一组命名成「A×B」,来源都是 photo。
                // 照片上有哪些人物的名字,就归到那些人物的组(一个 → 他的组;不止一个 → 合影组),不看人脸认出了谁
                var manualKeys: [String: Set<Int>] = [:]
                for (ci, name) in names {
                    for r in (try? store.refKeysWithUserTag(name, origins: [VectorStore.TagOrigin.photo])) ?? [] {
                        manualKeys[r, default: []].insert(ci)
                    }
                }
                let blockedRefs = Set(app.store.blockedFacePhotoStates().map { $0.ref })
                // 亲手指定过、库里却没有任何簇的脸的照片,缩略图也要取得回来
                // 批202:认定后锁定(表 people_lock):用户认定过的照片,归组做完放回认定时的组;库里没它的脸也要取得回缩略图
                let locks = (try? store.peopleLocks()) ?? [:]
                let manualFetch = PHAsset.fetchAssets(
                    withLocalIdentifiers: (Array(manualKeys.keys) + Array(locks.keys)).filter { fetched[$0] == nil && !blockedRefs.contains($0) },
                    options: nil)
                manualFetch.enumerateObjects { a, _, _ in fetched[a.localIdentifier] = a }
                var decisionsByRef: [String: PeopleRouting.Decision] = [:]
                for (r, cs) in refClusters {
                    let libKey = cs.intersection(persons)
                    let rec = recovered[r]
                    if let rec { reasonsMap[r] = (rec.reason, rec.note); detailsMap[r] = rec.detail }
                    if let rec, !rec.recovered.isSubset(of: libKey) { statRecovered += 1 }
                    var decision = PeopleRouting.decide(
                        stored: cs, recovered: rec?.recovered, reason: rec?.reason,
                        unexplained: rec?.unexplained ?? 0, persons: persons, named: named)
                    if let manual = manualKeys[r], !blockedRefs.contains(r) {
                        decision = PeopleRouting.byManualTags(key: manual, unexplained: rec?.unexplained ?? 0)
                    }
                    decisionsByRef[r] = decision
                    let best = cs.compactMap { clusterBest[$0]?[r] }.max() ?? Float(1)
                    switch decision.bucket {
                    case .unknown:
                        unknownRefs.append(r); unknownScores.append(best)
                    case .others:
                        // 主角认得出 + 还有认不出 / 没名字的同行脸 → 「主角 与其他人」。
                        // 用户三轮定稿:这批不能装作单人;逐张分流,不污染纯单人组(157 组级打标教训)
                        var entry = othersMap[decision.key] ?? ([], [])
                        entry.refs.append(r); entry.scores.append(best)
                        othersMap[decision.key] = entry
                        statOthers += 1
                    case .unnamedTogether:
                        unnamedTogetherRefs.append(r); unnamedTogetherScores.append(best)
                    case .combo:
                        var entry = comboMap[decision.key] ?? ([], [])
                        entry.refs.append(r); entry.scores.append(best)
                        comboMap[decision.key] = entry
                    }
                }
                // 亲手指定过、库里没有任何簇的脸的照片(没检出脸 / 脸都太小):按手动名单直接进对应的组(已排除的不回来)
                for (r, key) in manualKeys where refClusters[r] == nil && !blockedRefs.contains(r) {
                    var entry = comboMap[key] ?? ([], [])
                    entry.refs.append(r); entry.scores.append(1)
                    comboMap[key] = entry
                }
                var ordered: [(members: [Int], refs: [String], scores: [Float], withOthers: Bool)] =
                    comboMap.map { (Array($0.key).sorted(), $0.value.refs, $0.value.scores, false) }
                    + othersMap.map { (Array($0.key).sorted(), $0.value.refs, $0.value.scores, true) }
                // 不确定组 / 未命名人物的合影先入列再排序:它们也是普通一组,按照片数排(153 排序 bug 教训:
                // 排序后追加会让 44 张的不确定组落在 10 张组后面)
                if !unknownRefs.isEmpty {
                    ordered.append(([], unknownRefs, unknownScores, false))
                }
                if !unnamedTogetherRefs.isEmpty {
                    ordered.append(([], unnamedTogetherRefs, unnamedTogetherScores, true))
                }
                // 按组内照片数降序(用户指定)
                ordered.sort { $0.refs.count > $1.refs.count }
                // 批202(用户 2026-12-01:「认定完除非用户改名或者排除才能修改,否则这个归组内容不能变,模型只能往里加内容,
                // 不能重新生成,重新归组也不能变,也只能把新相片加到目前组里」「其他人起名了,就按程玉婷×新名字创建新组啊」):
                // 套锁定——用户认定过的照片放回认定时的组;唯一例外:锁定时认不出的「其他人」这回有名字了,跟着进合影组
                var lockPromoted: [String: PeopleLocking.Key] = [:]
                // 批207(他 21:52 的日志:有名字 13 → 12 → 11 地掉——路人 / 程弟那种小组被模型重新聚散后名字丢了,锁定的照片
                //「名字对不上簇」12~62 张):用户起过的名字这一轮没有任何簇顶着 → 给它一个虚拟簇号,锁定的照片照样立成他的组
                let (nameOf, virtualIds, missingNames): ([Int: String], Set<Int>, [String]) = {
                    var table = names
                    var ids: Set<Int> = []
                    let missing = Set(locks.values.flatMap { $0.names }).subtracting(Set(names.values)).sorted()
                    for (k, n) in missing.enumerated() {
                        table[1_000_000 + k] = n
                        ids.insert(1_000_000 + k)
                    }
                    return (table, ids, missing)
                }()
                if !missingNames.isEmpty {
                    IndexingCoordinator.DiagLog.shared.event(
                        "认定后锁定: 这些名字这一轮没有簇顶着(新起的名字还没有簇,或模型重新聚散把名字弄丢了),按锁定的照片立组: \(missingNames.joined(separator: " / "))")
                }
                if !locks.isEmpty {
                    var routedByRef: [String: PeopleLocking.Routed] = [:]
                    for (r, d) in decisionsByRef {
                        routedByRef[r] = PeopleLocking.Routed(named: d.key, withOthers: d.bucket == .others)
                    }
                    let outcome = PeopleLocking.apply(
                        locks: locks,
                        to: ordered.map { PeopleLocking.Bucket(members: $0.members, refs: $0.refs, scores: $0.scores, withOthers: $0.withOthers) },
                        nameOf: nameOf, routed: routedByRef)
                    ordered = outcome.buckets.map { ($0.members, $0.refs, $0.scores, $0.withOthers) }
                    ordered.sort { $0.refs.count > $1.refs.count }
                    lockPromoted = outcome.promoted
                    IndexingCoordinator.DiagLog.shared.event(
                        "认定后锁定: 锁定 \(locks.count) 张 → 放回认定时的组 \(outcome.kept) 张、「其他人」有了名字进合影组 \(outcome.promoted.count) 张、名字对不上簇 \(outcome.skipped) 张")
                }
                // 用户刚认定过的人物:按这一轮归组出来的组,锁定他的全部照片
                if !lockPersons.isEmpty {
                    var entries: [(ref: String, key: PeopleLocking.Key)] = []
                    for g in ordered {
                        let gn = Set(g.members.compactMap { nameOf[$0] }.filter { !$0.isEmpty })
                        guard !gn.isDisjoint(with: lockPersons) else { continue }
                        for r in g.refs { entries.append((r, PeopleLocking.Key(names: gn, withOthers: g.withOthers))) }
                    }
                    if !entries.isEmpty { try store.setPeopleLocks(entries) }
                    IndexingCoordinator.DiagLog.shared.event(
                        "认定后锁定: 用户刚认定了「\(lockPersons.sorted().joined(separator: "、"))」,按这一轮归组的组锁定 \(entries.count) 张照片")
                }
                if !lockPromoted.isEmpty {
                    try store.setPeopleLocks(lockPromoted.map { (ref: $0.key, key: $0.value) })
                }
                // 名字已在路由之前判定(批185,见上「名字判定沿用入库簇口径」)
                // 第四十二批:命名打标签范围 = 该人参与的全部归组照片,按路由
                // key 反查。此前取 scan 期 clusterRefSets,补认救回进组合组的
                // 照片(J/Y/K/W 救回的第二人)不在范围内——组 255 张 vs 搜
                // 「程玉婷 杨如」161 张、重命名也不涨,就是那 94 张补认照片
                // 从未被打上第二人名字标签(2026-10-21 用户实测)。24 批
                // 「1,178 vs 769」的口径自此改为含补认:组员数、打标签数、
                // 双词搜索数三者对齐
                var refsOf: [Int: [String]] = [:]
                for g in ordered {
                    for ci in g.members where persons.contains(ci) || virtualIds.contains(ci) {
                        refsOf[ci, default: []].append(contentsOf: g.refs)
                    }
                }
                for ci in refsOf.keys { refsOf[ci] = Array(Set(refsOf[ci] ?? [])).sorted() }
                // 批207:虚拟簇号的「自己的照片」= 锁定立出来的那组(命名 / 记锚 / 合并候选都用它)
                for vid in virtualIds { nameScope[vid] = refsOf[vid] ?? [] }
                // 批195(用户 2026-11-30 夜:「里面为什么还残留青青的名字,去不掉吗,都重新归组过还有残留」):
                // 名字标签不再对得上归属的就撤——归组后自动补的(auto)、给整组命名时跟着打的(name),
                // 照片已经不在这位人物的任何一个组里 → 删。用户亲手指定的(photo)永远不动;
                // 批212(用户 2026-12-02「既然都是程玉婷标签就该覆盖原来旧标签」→「确认」):一张照片只留所在组的名字——
                // 这一版之前打的(没有来源记录的)也算残留,一并撤;以前不碰它们,他 11-30 下午给青青命名时自动打上的
                //「青青」标签就一直挂在程玉婷的单人组里(1,178 张里看不出哪几张)
                var routedByName: [String: Set<String>] = [:]
                for g in ordered {
                    for ci in g.members where persons.contains(ci) || virtualIds.contains(ci) {
                        if let n = nameOf[ci] { routedByName[n, default: []].formUnion(g.refs) }
                    }
                }
                var staleRemoved = 0
                var staleByName: [String: Int] = [:]
                for n in Set(nameOf.values) {
                    let tagged = (try? store.refKeysWithUserTag(n, origins: [VectorStore.TagOrigin.auto, VectorStore.TagOrigin.name], includeLegacy: true)) ?? []
                    let stale = PeopleNaming.residualTagRefs(tag: n, taggedRefs: tagged, keepers: [routedByName[n] ?? []])
                    guard !stale.isEmpty else { continue }
                    do {
                        try store.deleteUserTag(n, refs: stale)
                        staleRemoved += stale.count
                        staleByName[n, default: 0] += stale.count
                    } catch {
                        IndexingCoordinator.DiagLog.shared.event("人物归组: 撤「\(n)」的残留标签失败: \(error)")
                    }
                }
                if staleRemoved > 0 {
                    IndexingCoordinator.DiagLog.shared.event(
                        "人物归组: 撤掉 \(staleRemoved) 个不再对得上归属的名字标签(归组后自动补的 / 给整组命名时打的 / 以前没记来源的旧标签)")
                }
                // 批212:清掉的残留也在页面里报数(他:「程玉婷相片那么多如何清除掉被标青青的标签,都看不清」);只记日志他看不到
                let staleMsg: String? = staleRemoved > 0
                    ? "清掉 \(staleRemoved) 张照片上残留的旧名字标签(\(staleByName.sorted { $0.key < $1.key }.map { "「\($0.key)」\($0.value) 张" }.joined(separator: "、")))"
                    : nil

                // 批182(用户 2026-11-30:「必须有数据支撑,你可以输出更多调试信息」):归组取证——只记录,不改任何结果。
                // 三张表(脸 / 人 / 零脸)写进「文件」App → 智搜,diag 留「归组取证[…]」摘要行:有多少脸不在任何簇里
                // (连「不确定人物」也没进)、每个人物的脸彼此最不像到多少、带标签却不在本人簇里的照片对本人多像、
                // 牌上有人而库里没脸的照片有多少。零脸照片的抽检放结果出来之后的后台任务里(见本任务末尾)。写盘失败不影响归组
                var zeroFaceSample: [String] = []
                if diagOn {
                do {
                    var plates: [String: String] = [:]
                    for r in (try? store.allPhotoLabels()) ?? [] where plates[r.refKey] == nil {
                        plates[r.refKey] = r.title
                    }
                    // 批183:按名字反查全部带标签的照片(含库里没脸的)——之前只从有脸的照片读标签,
                    // 「带名字标签却没脸、牌上也没写有人」的照片四张表里都找不到
                    var tagged: [String: [String]] = [:]
                    for nm in Set(names.values) where !nm.isEmpty {
                        tagged[nm] = (try? store.searchUserTags(query: nm)) ?? []
                    }
                    let report = PeopleDiagnostics.make(PeopleDiagnostics.Input(
                        keys: data.keys, refs: data.refs, flat: data.flat, dim: data.dim,
                        clusters: scored, persons: persons, names: names,
                        tagsByRef: store.userTagsForRefs(Array(Set(data.refs))), plates: plates,
                        taggedRefsByName: tagged,
                        rawGrouped: groupedIdx, personMinPhotos: personMinPhotos,
                        absorbLine: link - 0.03, modelBytes: UserDefaults.standard.integer(forKey: "faceModelSize")))
                    for line in report.lines { IndexingCoordinator.DiagLog.shared.event(line) }
                    if let written = try? PeopleDiagnostics.write(report), !written.isEmpty {
                        IndexingCoordinator.DiagLog.shared.event(
                            "归组取证[表] 已写 \(written.count) 张(文件 App → 智搜): \(written.joined(separator: " "))")
                    }
                    zeroFaceSample = report.zeroFaceSample
                } }
                var outGroups: [ComboGroup] = []
                for (i, o) in ordered.enumerated() {
                    // PHAsset 取回整体为空(授权降级/图库瞬断)时不能把全部结果
                    // 滤没——宁可保留组,缩略图占灰块,结果不能凭空消失
                    let alive = fetched.isEmpty ? o.refs : o.refs.filter { fetched[$0] != nil }
                    guard !alive.isEmpty else { continue }
                    let aliveSet = Set(alive)
                    let scores = o.scores.enumerated()
                        .filter { aliveSet.contains(o.refs[$0.offset]) }.map(\.element)
                    outGroups.append(ComboGroup(id: i, members: o.members,
                                                refs: alive, scores: scores, withOthers: o.withOthers))
                }
                // 不确定人物 = 成员为空且不是「未命名人物的合影」(后者用 withOthers 区分)
                let unknownAlive = outGroups.first { $0.members.isEmpty && !$0.withOthers }?.refs.count ?? 0
                // 批185(用户 2026-11-30:「人物归组那一页太长无法完整截图,你需要将它加入调试信息」):把这一页
                // 实际显示的组(按照片数排好的顺序、与界面同一标题)写进 归组取证-组.tsv,diag 留摘要行;
                // 每组给最新 3 张、最旧 3 张照片的 ref 与拍摄日期,对着表就知道屏幕上是什么
                if diagOn {
                let dateFmt = DateFormatter()
                dateFmt.dateFormat = "yyyy-MM-dd"
                var groupRows: [PeopleDiagnostics.GroupRow] = []
                for (i, g) in outGroups.enumerated() {
                    let title = g.members.isEmpty
                        ? (g.withOthers ? "未命名人物的合影" : "不确定人物")
                        : g.members.map { names[$0] ?? "未命名#\($0)" }.joined(separator: " × ")
                            + (g.withOthers ? " 与其他人" : "")
                    let dated = g.refs.map { (ref: $0, date: fetched[$0]?.creationDate) }
                        .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
                    let picks = Array(dated.prefix(3)) + (dated.count > 3 ? Array(dated.suffix(3)) : [])
                    groupRows.append(.init(
                        order: i + 1, title: title, photos: g.refs.count, members: g.members, withOthers: g.withOthers,
                        samples: picks.map { "\(PeopleDiagnostics.ref8($0.ref)) \($0.date.map { dateFmt.string(from: $0) } ?? "?")" }))
                }
                let (groupLines, groupTsv) = PeopleDiagnostics.groupReport(
                    groupRows, named: names.count, persons: persons.count)
                for line in groupLines { IndexingCoordinator.DiagLog.shared.event(line) }
                if (try? PeopleDiagnostics.writeGroups(groupTsv)) != nil {
                    IndexingCoordinator.DiagLog.shared.event("归组取证[表] 已写 归组取证-组.tsv(\(groupRows.count) 组)")
                }
                }

                // 第四十二批:已命名人物自动补标签——补认救回的新照片立即有
                // 名字,重跑归组后搜双名立即对齐组员数,无需再手动重命名
                // (已有同名标签的照片自动跳过,批量通道秒级)。
                // 批214(用户 2026-12-17 06:41 截图:「10 位人物名字标签补写失败(文本模型未就绪/写库出错),重新点「开始归组」会自动重试」):
                // 以前在这里直接写。人脸模型先于 Gemma 就绪(批157~161),刚启动就进归组页、做完时文本模型还没好 → 整批失败,
                // 还要他重新归组一遍。现在先把结果存库、显示出来,再等文本模型就绪补写(结果出来之后,见下面 MainActor.run 之后);
                // 没写完的先记一笔,下次进归组页自动补——以前「放在落库之前防丢单」的理由由这笔记账接住,被掐也不丢
                var tagPairs: [(name: String, refs: [String])] = []
                for (ci, name) in names {
                    if let refs = refsOf[ci], !refs.isEmpty { tagPairs.append((name, refs)) }
                }
                let tagSyncWanted = !tagPairs.isEmpty
                if tagSyncWanted { UserDefaults.standard.set(true, forKey: "peopleTagSyncPending") }

                // 批193:复用的那些行换上这一轮的编号与换算后的簇号(库里存的还是上一轮的编号、上一轮的簇号)——
                // 做完的快照记的是这一轮的编号,下一轮只认这一轮的行;紧接着就存快照,中间被掐死也只是下一轮全量
                if !reused.isEmpty {
                    store.saveRecoverCache(reused.map {
                        (ref: $0.key, matched: $0.value.matched, unexplained: $0.value.unexplained,
                         reason: $0.value.reason, note: $0.value.note, detail: $0.value.detail)
                    }, ver: cacheVer, run: runId)
                }
                // 结果落库(162):进程随时被杀都拿得回来,重开面板直接水化;
                // 完成即清「扫描中」记账
                let snap = PeopleSnapshot(
                    groups: outGroups.map {
                        .init(members: $0.members, refs: $0.refs,
                              scores: $0.scores, withOthers: $0.withOthers)
                    },
                    personRefs: refsOf, totalPersons: persons.count + virtualIds.count,
                    unknownCount: unknownAlive, savedAt: Date(),
                    reasons: reasonsMap.mapValues { [$0.reason, $0.note] },
                    details: detailsMap, nameScope: nameScope, runId: runId)
                if let data = try? JSONEncoder().encode(snap) {
                    store.savePeopleResults(json: String(decoding: data, as: UTF8.self), ver: ver)
                }
                UserDefaults.standard.removeObject(forKey: "peopleScanRunning")

                await MainActor.run {
                    model.scanning = false
                    model.progress = nil
                    model.lastScanAt = Date()
                    UIApplication.shared.isIdleTimerDisabled = false
                    model.groups = outGroups
                    model.personNames = nameOf
                    model.personRefs = refsOf
                    model.nameScope = nameScope
                    model.runId = runId
                    model.assets = fetched
                    model.totalPersons = persons.count + virtualIds.count
                    model.unknownCount = unknownAlive
                    model.reasons = reasonsMap
                    model.details = detailsMap
                    // 批197:做完一行(以前只有「→ 马上归组」没有「做完」,页面退出时说不清是做完了还是被掐了)
                    IndexingCoordinator.DiagLog.shared.event(
                        "人物归组: 做完——\(outGroups.count) 组 / \(persons.count + virtualIds.count) 人(有名字 \(Set(nameOf.values).count) 人: \(Set(nameOf.values).sorted().joined(separator: " / ")));补认复用 \(reused.count) 张、重算 \(recomputedCount) 张;耗时 \(Int(Date().timeIntervalSince(t0))) 秒")
                    if outGroups.isEmpty {
                        app.notify("没有找到可归组的人脸")
                    } else {
                        var msg: String?
                        if statRecovered > 0 || statOthers > 0 {
                            // 诊断口径:认出=进了对应组合组;未识别同行=进了「与其他人」
                            msg = fetchFails > 0
                               ? "合影补认:认出 \(statRecovered) 张进对应组合组,\(statOthers) 张带着同行人(没命名的 / 侧脸模糊认不出的)已归「与其他人」;\(fetchFails) 张 iCloud 照片未能复检(已按入库主角归组,下次扫描自动重试)"
                               : "合影补认:认出 \(statRecovered) 张进对应组合组,\(statOthers) 张带着同行人(没命名的 / 侧脸模糊认不出的)已归「与其他人」"
                        }
                        // 批197:人物归组页开着就写在页面里(不弹「完成」框打断勾选);关着才弹全局框
                        // 批212:这一轮清掉的残留旧名字标签、进页时清扫的那句话并进来,不被补认汇总句盖掉
                        if model.pendingReport == nil {   // 批200:有操作结果要报,汇总句不抢这一行
                            let text = [model.sweptNote, msg, staleMsg].compactMap { $0 }.joined(separator: "\n")
                            if !text.isEmpty {
                                if model.panelVisible { model.note(text, sticky: model.sweptNote != nil || staleMsg != nil) } else { app.notify(text) }
                            }
                        }
                        model.sweptNote = nil
                    }
                }
                // 批214:结果已经显示出来了,现在补名字标签——addUserTag 里等文本模型就绪;
                // 没写完的留着记账,下次进归组页自动补(retryPendingTagSync),不用重新归组
                if tagSyncWanted {
                    let tagFails = await Self.syncNameTags(tagPairs, app: app)
                    if tagFails == 0 {
                        UserDefaults.standard.removeObject(forKey: "peopleTagSyncPending")
                    } else {
                        IndexingCoordinator.DiagLog.shared.event(
                            "人物归组: \(tagFails)/\(tagPairs.count) 位人物的名字标签没写上,下次进归组页自动补")
                        await MainActor.run {
                            app.notify("⚠️ \(tagFails) 位人物的名字标签还没写上(文本模型没就绪),下次进人物归组会自动补,不用重新归组")
                        }
                    }
                }
                // 批182:零脸照片抽检(只记录)——牌上有人、库里却一张脸都没有的照片,重新走一遍入库同款的三道闸门
                // (FaceKit.gateProbe,分辨率与入库同级),看是被闸门挡了还是根本没检出。结果已经显示出来之后才做,
                // 不拖慢归组;带名字标签的排最前,最多 200 张;每张取图 + 两次检测约 0.2 秒
                let sampleRefs = zeroFaceSample
                if !sampleRefs.isEmpty {
                    let sampleMaxPixel = IndexingCoordinator.ocrMaxPixel
                    Task.detached(priority: .utility) {
                        var fetchedSample: [String: PHAsset] = [:]
                        PHAsset.fetchAssets(withLocalIdentifiers: sampleRefs, options: nil)
                            .enumerateObjects { a, _, _ in fetchedSample[a.localIdentifier] = a }
                        let assets = fetchedSample
                        func work(_ ref: String) async -> PeopleDiagnostics.SampleRow? {
                            guard let a = assets[ref] else { return nil }
                            var img: CGImage? = try? await photoLib.image(for: a, maxPixel: sampleMaxPixel)
                            if img == nil {
                                try? await Task.sleep(nanoseconds: 600_000_000)   // iCloud 未下载的重试一次(recoverCompanions 同规)
                                img = try? await photoLib.image(for: a, maxPixel: sampleMaxPixel)
                            }
                            guard let img else { return nil }
                            return autoreleasepool { () -> PeopleDiagnostics.SampleRow in
                                let p = FaceKit.gateProbe(cg: img)
                                return PeopleDiagnostics.SampleRow(
                                    ref: ref, landmarks: p.landmarks, rectangles: p.rectangles,
                                    afterSize: p.afterSize, afterYaw: p.afterYaw, afterQuality: p.afterQuality,
                                    widthsPct: p.widthsPct, yawsDeg: p.yawsDeg, qualities: p.qualities)
                            }
                        }
                        var rows: [PeopleDiagnostics.SampleRow] = []
                        for ref in sampleRefs {
                            if let row = await work(ref) { rows.append(row) }
                        }
                        let (lines, tsv) = PeopleDiagnostics.sampleReport(rows, total: sampleRefs.count)
                        for line in lines { IndexingCoordinator.DiagLog.shared.event(line) }
                        if (try? PeopleDiagnostics.writeSample(tsv)) != nil {
                            IndexingCoordinator.DiagLog.shared.event("归组取证[表] 已写 归组取证-补检.tsv(\(rows.count) 张)")
                        }
                    }
                }
            } catch {
                UserDefaults.standard.removeObject(forKey: "peopleScanRunning")
                IndexingCoordinator.DiagLog.shared.event("人物归组: 没做完,出错: \(error)")
                await MainActor.run {
                    model.pendingReport = nil
                    model.scanning = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    app.fail(error)
                }
            }
        }
    }
}

/// 组合组详情:照片网格 + 「本组人物」命名区。
/// 命名对象是「人」不是「组」:给该人物出现的全部照片(含其他合照)打同名
/// 标签,搜索名字即命中全部;147 的教训是不能按组名显示(标签众数会污染)
struct ClusterDetailView: View {
    /// 批197(用户 2026-12-01:「选完一组马上处理,处理完可以排除第二组啦,为什么退出了」):这一组的数据由父页面给——
    /// 移出 / 拆出 / 给所选命名之后**留在本页**;归组做完父页面按剩下的照片找回这一组、重写 `group`,这里跟着变。
    /// 以前是 NavigationLink 按列表序号认的详情页:归组后顺序一变,推开着的页面就被换成别的组或弹回去
    let group: OpenGroup
    var members: [Int] { group.members }
    var refs: [String] { group.refs }
    var scores: [Float] { group.scores }
    @Binding var personNames: [Int: String]
    var personRefs: [Int: [String]] { people.personRefs }
    /// 每个人物簇自己的照片(批186:命名记锚用)
    var nameScope: [Int: [String]] { people.nameScope }
    var title: String { group.title }
    /// 「主角 与其他人」组(members 也恰好是 1 个主角,但照片里有认不出的
    /// 同行脸):单人组诊断角标不得在此组显示——第十四批实测「见N脸·均判
    /// 本人」挂满与其他人组且文案失真(组内照片必有 U 脸,并非"全判本人")
    var withOthers: Bool { group.withOthers }
    /// 每张照片的归类理由(单人组标注「为什么算单人」);空=旧快照无数据
    var reasons: [String: (reason: Int, note: Int)] { people.reasons }
    /// 逐脸匹配明细(长按照片弹诊断);空=旧快照/缓存无数据
    var details: [String: String] { people.details }
    /// 共享的归组模型(批188:看 scanning / progress——移出照片、两组同名之后留在这一页等增量归组做完)
    @ObservedObject var people: PeopleModel
    /// 移出照片后的回调(批187 / 188:父级马上做一次增量归组)
    var onExclude: (([String]) -> Void)?
    /// 两组起了同一个名字后的回调(批187 / 188:父级马上做一次增量归组)
    var onMerge: ((Int, Int) -> Void)?
    /// 从本人里拆出照片后的回调(批193:父级马上做一次增量归组);第二个参数 = 拆的是哪个名字(批202:锁定里去掉它)
    var onDetach: (([String], String) -> Void)?
    /// 给人物起名 / 改名之后(没有归组的那种;批202:父级按现在的组锁定他的照片)
    var onNamed: ((Int) -> Void)?
    /// 用户在这一组页面给人物认定之后(批202):这一组的照片锁定为这些人、不再带「与其他人」(他命名「路人」
    /// 就该得到「路人」,不是又被模型摆回「路人 与其他人」);传的是这一页的组
    var onConfirm: ((OpenGroup) -> Void)?
    /// 把一组指定成「A×B」合影 / 给所选照片命名后的回调(批195 / 196:父级马上做一次增量归组);
    /// 第二个参数 = 目标组的名字(批200:归组做完由父页面报「原来 M 张 → 现在 K 张」)
    var onCombo: (([String], String) -> Void)?
    /// 批188(用户:「马上做到增量扫描,做完增量再退出」):移出 / 合并之后留在这页等增量归组做完;
    /// 批197 起做完也**不退出**——留在这一页刷新成处理后的样子,接着勾选下一批
    @State private var waitingRegroup = false

    private var regroupText: String {
        if let p = people.progress, p.total > 0 { return "正在增量归组… \(p.done)/\(p.total)" }
        return "正在增量归组…"
    }

    @EnvironmentObject var app: AppModel
    @State private var assets: [String: PHAsset] = [:]
    @State private var naming = false            // 146 真机验证过的纯 Bool 弹出方式
    @State private var namingMember: Int?
    @State private var nameText = ""
    @State private var applying = false
    @State private var selectedHit: DisplayHit?
    @State private var selecting = false         // 排除模式:点选照片移出本组
    @State private var selected: Set<String> = []
    // 划选(第二十批):排除模式下横划过一排即批量勾选;竖向移动让给滚动
    @State private var swipe = SwipeSelectState()
    @State private var swipeFrames: [String: CGRect] = [:]
    @State private var excluding = false
    /// 批193:名字已有别的组在用 → 命名弹窗关掉后弹确认;确认了才写标签、记锚、合并
    @State private var pendingMerge: (name: String, member: Int, target: Int)?
    @State private var confirmMerge: (name: String, member: Int, target: Int)?
    /// 批193:没有名字的单人组,照片上却带着别的有名人物的名字标签(以前归组后自动补上去的残留)——让用户一键清掉
    @State private var staleTags: [String] = []
    /// 批212:带残留的照片 → 残留的名字(角标用);点角标看的那一张、它上面的名字标签
    @State private var staleByRef: [String: [String]] = [:]
    @State private var staleInspectRef: String?
    @State private var staleInspectTags: [(tag: String, origin: String?)] = []
    @State private var confirmClearStale = false
    /// 批196:命名弹窗这次是「给勾选的照片命名」而不是「给人物命名」
    @State private var namingSelection = false
    /// 批200:「不确定人物」「未命名人物的合影」没有人物可命名,工具栏的「命名」= 给这一组的全部照片命名
    @State private var namingAll = false
    /// 批200:打的名字不在人物里、却跟某个名字很像 → 命名弹窗关掉后先问一句是不是打错了(用户:「可能用户输错名字了」)
    @State private var pendingTypo: (typed: String, suggestion: String, selection: Bool)?
    @State private var confirmTypo: (typed: String, suggestion: String, selection: Bool)?

    private let columns = [GridItem(.flexible(), spacing: 6),
                           GridItem(.flexible(), spacing: 6),
                           GridItem(.flexible(), spacing: 6)]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if !members.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本组人物")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                        ForEach(members, id: \.self) { mi in
                            Button {
                                guard !applying else { return }
                                nameText = personNames[mi] ?? ""
                                namingMember = mi
                                namingSelection = false
                                naming = true
                            } label: {
                                HStack {
                                    Image(systemName: "person.crop.circle")
                                    Text(displayName(mi))
                                        .fontWeight(personNames[mi] != nil ? .semibold : .regular)
                                    Spacer()
                                    Text(applying && namingMember == mi ? "命名中…" : "命名 >")
                                        .font(.footnote)
                                        .foregroundStyle(.blue)
                                }
                            }
                            .disabled(applying)
                        }
                    }
                    .padding(.horizontal, 2)
                }
                // 批193:没名字的单人组带着别的有名人物的标签(诊所截图顶着「程玉婷」那种)——一键清掉
                if !staleTags.isEmpty {
                    Button { confirmClearStale = true } label: {
                        // 批212:显示张数——他:「程玉婷相片那么多如何清除掉被标青青的标签,都看不清」
                        Label("清掉 \(staleByRef.count) 张照片上残留的「\(staleTags.joined(separator: "、"))」", systemImage: "tag.slash")
                            .font(.footnote)
                    }
                    .padding(.horizontal, 2)
                }
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(sortedCells) { c in
                        cell(ref: c.ref, score: c.score)
                    }
                }
                .coordinateSpace(name: "peopleGrid")
                .swipeSelectContainer(space: "peopleGrid", enabled: selecting,
                                      onSweep: { p in
                                          swipe.handle(p, frames: swipeFrames,
                                                       isSelected: { selected.contains($0) },
                                                       apply: { id, on in
                                                           if on { selected.insert(id) } else { selected.remove(id) }
                                                       })
                                      }, onEnd: { swipe.reset() })
                .onPreferenceChange(SwipeCellFramesKey.self) { swipeFrames = $0 }
            }
            .padding(12)
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button(role: .destructive) {
                            excludeSelected()
                        } label: {
                            Label(selected.isEmpty ? "点选要移出的错误照片"
                                                   : "移出所选 \(selected.count) 张(不再参与归组)",
                                  systemImage: "minus.circle")
                                .fontWeight(.semibold)
                        }
                        .disabled(selected.isEmpty || excluding)
                        Spacer()
                        Text("移出的脸不再参与聚类,马上增量归组,可在上层恢复")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    // 批193(用户:「同名合并…也拆不开」):有名的人物组里可以把选中的照片从这个人里拆出来——
                    // 去掉它们的名字标签与锚,马上增量归组;脸和本人不像的,重新聚类后自然回到「未命名」
                    if let name = detachName {
                        Button { detachSelected(name: name) } label: {
                            Label(selected.isEmpty
                                   ? "或者:点选不属于「\(name)」的照片,把它们从这个人里拆出"
                                   : "拆出所选 \(selected.count) 张(照片还在归组里,只是不算「\(name)」)",
                                  systemImage: "arrow.uturn.left")
                                .fontWeight(.semibold)
                        }
                        .disabled(selected.isEmpty || excluding)
                    }
                    // 批196(用户 2026-12-01 凌晨:「所见即所得命名、可以复选照片命名直到所有照片回到正确分组」):
                    // 勾选的照片直接说它们是谁——写人名归到那个人,写「A×B」归到合影组;一轮一轮来,把混在一起的一组拆开
                    Button {
                        namingSelection = true
                        namingAll = false
                        nameText = ""
                        naming = true
                    } label: {
                        Label(selected.isEmpty
                               ? "或者:点选照片,直接给它们命名(人名 或 A×B)"
                               : "给所选 \(selected.count) 张命名…",
                              systemImage: "pencil")
                            .fontWeight(.semibold)
                    }
                    .disabled(selected.isEmpty || excluding)
                }
                .padding(12)
                .background(.bar)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        // 批201:操作结果钉在导航栏下面(以前夹在网格上面,一滚就走;这一组处理光回列表时列表也不在顶上 → 他以为没有提示)
        .safeAreaInset(edge: .top, spacing: 0) {
            if !people.statusNote.isEmpty { StatusBanner(text: people.statusNote) }
        }
        // 批188(用户:「马上生效,马上做到增量扫描,做完增量再退出」):移出照片 / 两组同名之后留在这一页,
        // 盖一层进度等增量归组做完;批197 起做完不退出——父页面按剩下的照片找回这一组、重写数据
        .overlay {
            if waitingRegroup {
                ZStack {
                    Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(regroupText).font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
        .onChange(of: people.scanning) { _, scanning in
            if !scanning { waitingRegroup = false }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if selecting {
                    Button("取消") {
                        selecting = false
                        selected = []
                    }
                } else {
                    Button("排除") { selecting = true }
                    // 单人组的命名主入口放工具栏(146 同款位置,醒目);
                    // 组合组从「本组人物」逐行命名
                    if members.count == 1 {
                        Button(applying ? "命名中…" : "命名") {
                            nameText = personNames[members[0]] ?? ""
                            namingMember = members[0]
                            namingSelection = false
                            naming = true
                        }
                        .disabled(applying)
                    } else if members.isEmpty {
                        // 批200(用户 2026-12-01:「不确定人物不能重命名,实际上都是程玉婷,模型认不出罢了」):
                        // 没有人物簇的组也能命名——名字直接打在这一组的全部照片上
                        Button(applying ? "命名中…" : "命名") {
                            nameText = ""
                            namingMember = nil
                            namingSelection = true
                            namingAll = true
                            naming = true
                        }
                        .disabled(applying || refs.isEmpty)
                    }
                }
            }
        }
        .alert(namingAll ? "给这一组的 \(refs.count) 张照片命名"
               : namingSelection ? "给所选 \(selected.count) 张照片命名" : "命名这个人物",
               isPresented: $naming) {
            TextField(namingSelection ? "人名 或 A×B" : "人名,如 张三", text: $nameText)
            Button("命名") { applyName() }
            Button("取消", role: .cancel) {}
        } message: {
            if namingAll {
                Text("这一组没有认出人物(脸太小、太偏、模型认不出)。写一个名字(如 程玉婷;还没起过的新名字也行):这些照片就归到那个人的组;写合影名(如 程玉婷×杨如):归到合影组。以后重新归组也保持。只想给其中几张命名:点「排除」勾选后用「给所选 N 张命名」")
            } else if namingSelection {
                Text("写一个人名(如 程玉婷):这几张归到那个人的组;写合影名(如 程玉婷×杨如):归到合影组。以后重新归组也保持;一轮一轮来,直到照片都回到对的组。还没起过的新名字也行:这几张直接建成一个新人物")
            } else {
                let n = namingMember.flatMap { personRefs[$0] }?.count ?? 0
                let extra = max(n - refs.count, 0)
                Text("命名的是「人」不是「组」:该人物出现的全部 \(n) 张照片都会打上这个名字(本组 \(refs.count) 张 + 合影/多人照 \(extra) 张);搜索名字即可全部找到。合影认不出来时,可以写成「程玉婷×杨如」(两个人都要先起过名字):这些照片就归到「程玉婷 × 杨如」,以后重新归组也保持")
            }
        }
        // 批193:命名弹窗关掉之后再弹确认(两个弹窗不能同时出示,所以等 naming 变回 false)
        .onChange(of: naming) { _, shown in
            if !shown, let t = pendingTypo {
                pendingTypo = nil
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    confirmTypo = t
                }
                return
            }
            if !shown, let p = pendingMerge {
                pendingMerge = nil
                // 等命名弹窗完全收起再出示确认(两个弹窗同时出示,后一个会被系统丢掉)
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    confirmMerge = p
                }
            }
        }
        // 批200:打错字的提醒(用户:「如果用户命名系统已经有类似名,可以提醒啦、可能用户输错名字了」)
        .confirmationDialog("「\(confirmTypo?.typed ?? "")」是不是指「\(confirmTypo?.suggestion ?? "")」?",
                            isPresented: Binding(get: { confirmTypo != nil }, set: { if !$0 { confirmTypo = nil } }),
                            titleVisibility: .visible) {
            Button("是,就是「\(confirmTypo?.suggestion ?? "")」") {
                if let t = confirmTypo { proceedName(t.suggestion, selection: t.selection, insisted: true) }
            }
            Button("不是,就叫「\(confirmTypo?.typed ?? "")」") {
                if let t = confirmTypo { proceedName(t.typed, selection: t.selection, insisted: true) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("人物里已经有「\(confirmTypo?.suggestion ?? "")」,名字只差一两个字,可能打错了")
        }
        .confirmationDialog("「\(confirmMerge?.name ?? "")」已经有另一组在用",
                            isPresented: Binding(get: { confirmMerge != nil }, set: { if !$0 { confirmMerge = nil } }),
                            titleVisibility: .visible) {
            Button("是同一个人,并进那一组", role: .destructive) {
                if let p = confirmMerge { commitName(name: p.name, member: p.member) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("并进去后这一组的照片都算这个人(不看像不像),并打上名字标签;以后想拆开:进那一组点「排除」、选照片、点「拆出所选」")
        }
        .confirmationDialog("清掉这些照片上的旧名字标签?", isPresented: $confirmClearStale, titleVisibility: .visible) {
            Button("清掉「\(staleTags.joined(separator: "、"))」", role: .destructive) { clearStaleTags() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这 \(staleByRef.count) 张照片带着\(staleTags.map { "「\($0)」" }.joined())的标签,但本组并不是\(staleTags.map { "「\($0)」" }.joined())本人——是以前归组后自动补上去的,搜索这些名字会搜到它们。清掉只删标签,照片和分组不动")
        }
        // 批212:点角标看这一张上的名字标签,可以单张删
        .alert("这张照片上的名字标签", isPresented: Binding(
            get: { staleInspectRef != nil }, set: { if !$0 { staleInspectRef = nil } })) {
            ForEach(staleInspectRef.flatMap { staleByRef[$0] } ?? [], id: \.self) { t in
                Button("删掉「\(t)」", role: .destructive) { deleteStaleOnInspected(t) }
            }
            Button("好", role: .cancel) {}
        } message: {
            Text(staleInspectTags.isEmpty
                 ? "这张照片上没有名字标签"
                 : staleInspectTags.map { t in
                     "「\(t.tag)」" + (t.origin == VectorStore.TagOrigin.photo ? "(你亲手指定的)" : "")
                 }.joined(separator: "、"))
        }

        .sheet(item: $selectedHit) { hit in
            DetailSheet(hit: hit)
        }
        .onAppear {
            fetchAssets()
            refreshStaleTags()
        }
        // 批197:归组做完父页面重写了这一组 → 新进来的照片补取缩略图,重算「清掉旧名字标签」
        .onChange(of: group) { _, _ in
            fetchAssets()
            refreshStaleTags()
        }
    }

    /// 批193 / 195 / 212:找残留——照片带着别的有名人物的名字,却不是用户亲手在单张照片上指定的(来源 photo)。
    /// 批212 扩到所有组:一张照片只留所在组的名字,单人组只留本人、合影组只留合影里那几个人;别的名字都算残留
    ///(亲手指定的照片本来就路由到亲手指定的组,不会出现在别人的单人组里)
    private func refreshStaleTags() {
        staleTags = []
        staleByRef = [:]
        let own = Set(members.compactMap { personNames[$0] }.filter { !$0.isEmpty })
        let named = Set(personNames.values.filter { !$0.isEmpty })
        let rows = (try? app.store.userTagsWithOrigin(forRefs: refs)) ?? [:]
        for (r, list) in rows {
            let stale = list.filter { named.contains($0.tag) && !own.contains($0.tag) && $0.origin != VectorStore.TagOrigin.photo }
                .map { $0.tag }.sorted()
            guard !stale.isEmpty else { continue }
            staleByRef[r] = stale
        }
        staleTags = Array(Set(staleByRef.values.flatMap { $0 })).sorted()
    }

    /// 批212:点角标——看这一张上的名字标签(含来源),可以单张删掉残留
    private func inspectStale(_ ref: String) {
        let rows = (try? app.store.userTagsWithOrigin(forRefs: [ref])) ?? [:]
        staleInspectTags = (rows[ref] ?? []).sorted { $0.tag < $1.tag }
        staleInspectRef = ref
    }

    private func deleteStaleOnInspected(_ tag: String) {
        guard let ref = staleInspectRef else { return }
        do {
            try app.store.deleteUserTag(tag, refs: [ref])
            staleInspectRef = nil
            people.note("已删掉这张照片上的「\(tag)」", sticky: true)
            refreshStaleTags()
        } catch {
            app.fail(error)
        }
    }

    /// 移出 / 拆出 / 给所选命名之后:归组在跑就盖一层等它做完(做完由父页面按剩下的照片找回本组、重写 group);
    /// 没在跑(比如人脸模型在重建、归组没启动)就不盖,页面停在去掉这几张之后的样子
    private func stayForRegroup() {
        waitingRegroup = people.scanning
    }

    private struct GridCell: Identifiable {
        let ref: String
        let score: Float
        var id: String { ref }
    }

    /// 网格的顺序(批203;用户 2026-12-01:「程玉婷与其他人,其他人超过 20 张图片,要做一下排序,否则很难命名以及做排除」):
    /// 按拍摄时间从新到旧(和系统相册一样),同一时刻按照片编号——同一趟拍的照片挨在一起,划选一批命名 / 排除就方便。
    /// 以前是归组时字典遍历的顺序(锁定放回的还排最后),二百多张是乱的
    private var sortedCells: [GridCell] {
        let pairs = refs.enumerated().map {
            GridCell(ref: $0.element, score: scores.indices.contains($0.offset) ? scores[$0.offset] : 1)
        }
        return pairs.sorted { a, b in
            let da = assets[a.ref]?.creationDate ?? .distantPast
            let db = assets[b.ref]?.creationDate ?? .distantPast
            return da != db ? da > db : a.ref < b.ref
        }
    }

    /// 取这一组照片的缩略图资产(归组后新进来的照片补取)
    private func fetchAssets() {
        let missing = refs.filter { assets[$0] == nil }
        guard !missing.isEmpty else { return }
        PHAsset.fetchAssets(withLocalIdentifiers: missing, options: nil)
            .enumerateObjects { a, _, _ in assets[a.localIdentifier] = a }
    }

    private func displayName(_ ci: Int) -> String {
        let n = personNames[ci] ?? ""
        // 批185:与 PeoplePanel.personDisplay 同口径(未命名#簇号)
        return n.isEmpty ? "未命名#\(ci)" : n
    }

    private func cell(ref: String, score: Float) -> some View {
        Group {
            if let a = assets[ref] {
                AssetThumbView(asset: a, pixel: 240)
                    .frame(height: 124)
                    .clipped()
                    .onTapGesture {
                        if selecting {
                            if selected.contains(ref) { selected.remove(ref) } else { selected.insert(ref) }
                        } else {
                            selectedHit = DisplayHit(
                                id: "face-\(ref)", refKey: ref, target: .asset(a),
                                kind: .photo,
                                title: "人物:\(title)",
                                score: 1, date: a.creationDate, color: nil)
                        }
                    }
            } else {
                Rectangle().fill(Color(.systemGray5)).frame(height: 124)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .swipeCellFrame(id: ref, space: "peopleGrid", enabled: selecting)
        // 批212:带着别的名字的照片,右上角一个角标(写着那个名字);点它看这张上的标签
        .overlay(alignment: .topTrailing) {
            if let others = staleByRef[ref], let first = others.first {
                Text(others.count > 1 ? "\(first)+\(others.count - 1)" : first)
                    .font(.caption2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 110, alignment: .trailing)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.orange, in: Capsule())
                    .foregroundStyle(.white)
                    .padding(4)
                    .onTapGesture { inspectStale(ref) }
            }
        }
        .overlay(alignment: .topLeading) {
            if selecting {
                Image(systemName: selected.contains(ref) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected.contains(ref) ? .blue : .white)
                    .shadow(radius: 2)
                    .padding(6)
            }
        }
    }

    /// 移出所选(批187):全部人脸退出聚类(face_block),核对排除表确实记上了,父级立即把照片从
    /// 当前结果里去掉并保存(不重新归组),然后退回上一层——留在这里看到的是旧列表
    private func excludeSelected() {
        guard !selected.isEmpty, !excluding else { return }
        excluding = true
        let refs = Array(selected)
        Task {
            do {
                let before = app.store.blockedFacePhotoCount()
                try app.store.blockFacePhotos(refs)
                let after = app.store.blockedFacePhotoCount()
                await MainActor.run {
                    excluding = false
                    guard after >= before + refs.count else {
                        app.notify("移出没有记上(排除表 \(before) → \(after) 张):请再试一次")
                        return
                    }
                    selected = []
                    people.note("已移出 \(refs.count) 张照片,正在增量归组…")
                    onExclude?(refs)
                    // 归组在跑就留在这页等它做完,做完刷新本组(批197:不再退出);没启动就直接刷新
                    stayForRegroup()
                }
            } catch {
                await MainActor.run { excluding = false; app.fail(error) }
            }
        }
    }

    /// 有名字的单人组才提供「拆出」:拆的是这个人的名字
    private var detachName: String? {
        guard members.count == 1, let n = personNames[members[0]], !n.isEmpty else { return nil }
        return n
    }

    /// 拆出所选(批193):去掉这些照片上的本组名字标签、去掉被它们盖住一半以上的锚,然后马上增量归组——
    /// 这些照片的脸和本人不像的,重新聚类后自然回到「未命名」;照片不移出归组
    private func detachSelected(name: String) {
        guard !selected.isEmpty, !excluding else { return }
        excluding = true
        let refs = Array(selected)
        Task {
            do {
                try app.store.deleteUserTag(name, refs: refs)
                PeopleNaming.removeAnchor(name: name, of: refs)
                await MainActor.run {
                    excluding = false
                    selected = []
                    people.note("已把 \(refs.count) 张照片从「\(name)」里拆出,正在增量归组…")
                    onDetach?(refs, name)
                    stayForRegroup()
                }
            } catch {
                await MainActor.run { excluding = false; app.fail(error) }
            }
        }
    }

    /// 清掉这一组照片上别的名字的残留标签(批193 / 212):只删标签,照片和分组不动,不用重新归组
    private func clearStaleTags() {
        do {
            for t in staleTags {
                try app.store.deleteUserTag(t, refs: staleByRef.filter { $0.value.contains(t) }.map(\.key))
            }
            people.note("已清掉 \(staleByRef.count) 张照片上的旧名字标签(\(staleTags.joined(separator: "、")))", sticky: true)
            staleTags = []
            staleByRef = [:]
        } catch {
            app.fail(error)
        }
    }

    /// 这个名字是不是已经有别的组在用:现在显示着这个名字的组,或用户以前亲自起过这个名字的组(按锚找)。有 → 命名前先确认
    private func mergeTarget(name: String, member mi: Int) -> Int? {
        if let shown = personNames.first(where: { $0.key != mi && $0.value == name })?.key { return shown }
        let anchors = PeopleNaming.loadAnchors()
        // 批207:按锚找到的候选只能是**没名字的**簇——顶着别的名字的簇不算(他日志 20:34:56 把「刚出生的球球」并进了顶着「程弟」的簇)
        return nameScope.first {
            $0.key != mi && (personNames[$0.key] ?? "").isEmpty && PeopleNaming.owns(Set($0.value), name: name, anchors: anchors)
        }?.key
    }

    /// 命名弹窗的「命名」(批193):名字已有别的组在用 → 先弹确认(是同一个人才合并——合并后整簇并入、不看像不像,
    /// 想拆开只能进那一组把照片「拆出」);没有别的组在用 → 直接写。
    /// 批195:写成「A×B」是合影名 → 不给这个人物簇改名,给这些照片亲手打上 A、B 两个名字,归组时归进「A × B」。
    /// 批196:勾选模式下给所选照片命名 → 只做「亲手指定」,不动任何人物簇
    private func applyName() {
        guard !applying else { return }
        let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let known = Set(personNames.values.filter { !$0.isEmpty })
        // 批200(用户 2026-12-01:「如果用户命名系统已经有类似名,可以提醒啦、可能用户输错名字了」):
        // 名字不在人物里、却跟某个名字只差一两个字 → 先问一句;完全一样的不问
        if !known.contains(name), let close = PeopleNaming.closeMatch(name, among: known.sorted()) {
            pendingTypo = (typed: name, suggestion: close, selection: namingSelection)
            return
        }
        proceedName(name, selection: namingSelection, insisted: false)
    }

    /// 批200:打错字的确认框之后接着做(用改过的名字,或者坚持用他打的)。
    /// 批213:`insisted` = 他在确认框里答过话(「是」用改过的,「不是」坚持用他打的)——答过「不是」的名字,下面不许再按像的名字改
    private func proceedName(_ name: String, selection: Bool, insisted: Bool) {
        if selection {
            applyNameToSelection(name, insisted: insisted)
            return
        }
        applyPersonName(name)
    }

    /// 给这个人物簇命名(批195:写成「A×B」是指定合影;批193:名字已有别的组在用 → 先确认)
    private func applyPersonName(_ name: String) {
        guard let mi = namingMember else { return }
        let known = Set(personNames.values.filter { !$0.isEmpty })
        let parsed = PeopleNaming.assignmentTargets(name, known: known)
        if parsed.targets.count >= 2 {
            guard parsed.unknown.isEmpty else {
                app.notify("「\(parsed.unknown.joined(separator: "、"))」还不是人物的名字。合影写成「A×B」时,A、B 都要先起过名字")
                return
            }
            applyCombo(parsed.targets, member: mi)
        } else if let target = mergeTarget(name: name, member: mi) {
            pendingMerge = (name: name, member: mi, target: target)
        } else {
            commitName(name: name, member: mi)
        }
    }

    /// 命名成「A×B」(批195;用户 2026-11-30 夜:「刚才那个就是程玉婷×杨如合影,手动命名它,你该把它放到正确组里去,不是造成混乱,
    /// 你该识别这是一个合并组名字」):这一组的照片是 A 和 B 的合影。这个人物簇本身不改名、不并;照片亲手指定成 A、B
    private func applyCombo(_ targets: [String], member mi: Int) {
        guard !applying else { return }
        let refs = personRefs[mi] ?? []
        guard !refs.isEmpty else {
            app.notify("这一组里没有照片,没法指定合影")
            return
        }
        assignManual(targets, refs: refs, what: "")
    }

    /// 给勾选的照片命名(批196;用户 2026-12-01 凌晨,在「程玉婷 × 刚出生的球球」里:「这一组实际上有程玉婷与杨如合影、
    /// 程玉婷与刚出生的球球合影、程玉婷一个人拍照,所以该是所见即所得命名、可以复选照片命名直到所有照片回到正确分组」):
    /// 写人名 → 这几张归到那个人的组;写「A×B」→ 归到合影组。
    /// 批213(用户 2026-12-02 10:34 截图:「我就选程家,结果还是给我搞成程弟」):新名字也行——这几张照片直接建成一个新人物
    ///(亲手打标签 + 记锚 + 锁定成他的组,不靠模型);跟某个人物只差一两个字的名字先问一句,他答「不是」之后不再按像的名字改。
    /// 以前确认框里答了「不是,就叫程家」,这里又拿它跟人物比一遍、像「程弟」就按程弟算(批200 加确认框之前写的「像就按它算」没拆)
    private func applyNameToSelection(_ name: String, insisted: Bool) {
        guard !applying else { return }
        // 批200:「不确定人物」「未命名人物的合影」没有人物可命名,工具栏的「命名」= 给这一组的全部照片命名(namingAll)
        let photoRefs = namingAll ? Array(refs) : Array(selected)
        guard !photoRefs.isEmpty else { return }
        let known = Set(personNames.values.filter { !$0.isEmpty })
        let picked = PeopleNaming.selectionTargets(name, known: known, insisted: insisted)
        if let ask = picked.ask {
            // 命名弹窗正在收起,等它收完再弹确认(.onChange(of: naming) 里接手)
            pendingTypo = (typed: ask.typed, suggestion: ask.suggestion, selection: true)
            return
        }
        guard !picked.targets.isEmpty else { return }
        assignManual(picked.targets, refs: photoRefs, what: namingAll ? "整组" : "勾选")
    }

    /// 把一批照片亲手指定成某些人物(批195 命名成合影;批196 给勾选的照片命名)。`targets` 是一个或多个人名,
    /// 每张照片打上这些名字(来源 photo:归组时以它为准、不随人脸识别走、永远不会被当残留清掉);这些照片上别的名字去掉
    ///(批213 起亲手指定的也去)。马上增量归组 → 一个名字进那个人的组,不止一个进合影组。
    /// 批213:`targets` 里可以有还没起过的新名字——这几张照片就是那个新人物(归组时按锁定立成他的组)
    private func assignManual(_ targets: [String], refs: [String], what: String) {
        guard !applying, !refs.isEmpty else { return }
        applying = true
        let refSet = Set(refs)
        let title = targets.joined(separator: " × ")
        let known = Set(personNames.values.filter { !$0.isEmpty })
        let others = known.subtracting(targets).sorted()
        // 批213:还没起过的新名字(「程家」)——不记锚:这一组就是他选的这几张(用户原则:他的操作不被模型改);
        // 记了锚的话,这几张脸所在的簇(可能还有他没选的照片)会整个顶上新名字。以后新照片他自己再选进来
        let fresh = targets.filter { !known.contains($0) }
        Task {
            do {
                for p in targets {
                    try await app.addUserTag(p, toRefs: refs, origin: VectorStore.TagOrigin.photo)
                }
                // 别的有名人物在这些照片上的标签去掉(用户说了,这几张是谁)。
                // 批213:亲手指定的也去——以前留着,他第一次被打错名字并进去的「程弟」就一直挂在照片上,
                // 这几张明明已经是「程家」,搜「程弟」还搜得到、归组时也按两个名字算
                var removed = 0
                for y in others {
                    let stale = Set(try app.store.refKeysWithUserTag(y)).intersection(refSet).sorted()
                    guard !stale.isEmpty else { continue }
                    try app.store.deleteUserTag(y, refs: stale)
                    removed += stale.count
                }
                IndexingCoordinator.DiagLog.shared.event(
                    "人物归组: \(what)指定 \(refs.count) 张照片是「\(title)」(亲手打上 \(targets.map { "「\($0)」" }.joined()))"
                    + (removed > 0 ? ",去掉 \(removed) 个别的名字标签" : "")
                    + (fresh.isEmpty ? "" : ";其中 \(fresh.map { "「\($0)」" }.joined()) 是新人物,按所选照片立组"))
                await MainActor.run {
                    applying = false
                    namingMember = nil
                    namingSelection = false
                    namingAll = false
                    selected = []
                    // 批200:归组做完由父页面报「已把 N 张并进「X」:原来 M 张 → 现在 K 张」;这里先说正在做什么
                    people.note("正在把 \(refs.count) 张照片并进「\(title)」…")
                    onCombo?(refs, title)
                    stayForRegroup()
                }
            } catch {
                await MainActor.run { applying = false; app.fail(error) }
            }
        }
    }

    private func commitName(name: String, member mi: Int) {
        guard !applying else { return }
        applying = true
        let oldName = personNames[mi] ?? ""
        let cleanup = (!oldName.isEmpty && oldName != name) ? oldName : nil
        // 批213(用户 2026-12-02 10:34「我就选程家,结果还是给我搞成程弟」):同名的不止这一个簇——代表簇 + 并进来的小组
        // 都顶着旧名字(他日志「同名并组[程弟] 碎片 22 → 代表 16」)。改的是这个人:照片范围把同名簇的并进来,
        // 界面上同名的簇一起换名、锚全搬(下面)、锁定表里的旧名字也换;以前只改代表簇,小组那份旧锚留在旧名字下
        let sameName = cleanup.map { c in personNames.filter { $0.key != mi && $0.value == c }.map(\.key).sorted() } ?? []
        var allRefs = Set(personRefs[mi] ?? [])
        for c in sameName { allRefs.formUnion(personRefs[c] ?? []) }
        let refs = allRefs.sorted()
        let refSet = Set(refs)
        // 批186:记锚用该簇**自己的**照片(nameScope)——3 (46) 上用了含合影的全量 personRefs,
        // 重合不到一半,锚没生效(用户把 8 张那组改名「程玉婷」,重新归组后仍是未命名);没有时才退回全量
        let coreRefs = nameScope[mi] ?? refs
        // 重命名=覆盖:先删该人身上的旧名标签再写新名,不能累积两个名字
        // (155 用户点名:第二次命名要覆盖第一次)
        // 批193:改名离开旧名字时,「改名之后仍然顶着旧名字的别的组」不算残留——按它们的打标签范围(personRefs,含合影)算,
        // 与命名 / 自动补标签用的是同一个集合(在主线程上先读出来)。批213:同名的簇是同一个人、一起改名,旧名字不再留给谁
        let stillNamed: [Set<String>] = []
        let mergeInto = mergeTarget(name: name, member: mi)
        // 批195:别的有名人物现在归在哪些照片上(含合影;在主线程上先读出来)——用户说这一组是「name」,
        // 这些照片上别的名字(不是亲手指定的、也不在那些人物的组里)就是残留,一并撤
        var othersRouted: [(name: String, refs: Set<String>)] = []
        for (k, y) in personNames
        where k != mi && !y.isEmpty && y != name && y != (cleanup ?? "") {
            if let i = othersRouted.firstIndex(where: { $0.name == y }) {
                othersRouted[i].refs.formUnion(personRefs[k] ?? [])
            } else {
                othersRouted.append((name: y, refs: Set(personRefs[k] ?? [])))
            }
        }
        Task {
            do {
                // 批202:改名前记下哪些照片带着这个人物的「亲手指定」——改名后新名字要保持亲手指定(否则就只剩模型说了算)
                let manualOld = cleanup.map { c in Set((try? app.store.refKeysWithUserTag(c, origins: [VectorStore.TagOrigin.photo])) ?? []) } ?? []
                if let cleanup {
                    try app.store.deleteUserTag(cleanup, refs: refs)
                    // 批193:别的组的照片上残留的旧名字标签(以前归组后自动补上去的,「汉堡」那 8 张那种)一并清掉。
                    // 不清的话,原主人改名走后它们成了旧名字唯一的认领者,旧名字会跳回错的组
                    let residual = PeopleNaming.residualTagRefs(
                        tag: cleanup, taggedRefs: try app.store.refKeysWithUserTag(cleanup), keepers: stillNamed)
                    if !residual.isEmpty {
                        try app.store.deleteUserTag(cleanup, refs: residual)
                        IndexingCoordinator.DiagLog.shared.event(
                            "人物归组: 「\(cleanup)」改名离开,清掉 \(residual.count) 张别的组照片上的残留标签")
                    }
                }
                // 批量通道:向量只嵌一次(此前逐张推理,命名两千张要几十分钟)
                try await app.addUserTag(name, toRefs: refs, origin: VectorStore.TagOrigin.name)
                let keepManual = manualOld.intersection(refSet).sorted()
                if !keepManual.isEmpty {
                    try await app.addUserTag(name, toRefs: keepManual, origin: VectorStore.TagOrigin.photo)
                }
                // 批195(用户:「里面为什么还残留青青的名字,去不掉吗,都重新归组过还有残留」):
                // 这组照片上别的有名人物的名字,不是亲手指定的、也不在那些人物的组里 → 撤。
                //(「未命名#19」顶着「青青」那种:给这组起名之后,「青青」就不该还在)
                var othersRemoved = 0
                for other in othersRouted {
                    let all = Set(try app.store.refKeysWithUserTag(other.name))
                    let manual = Set(try app.store.refKeysWithUserTag(other.name, origins: [VectorStore.TagOrigin.photo]))
                    let stale = all.subtracting(manual).subtracting(other.refs).intersection(refSet).sorted()
                    guard !stale.isEmpty else { continue }
                    try app.store.deleteUserTag(other.name, refs: stale)
                    othersRemoved += stale.count
                }
                if othersRemoved > 0 {
                    IndexingCoordinator.DiagLog.shared.event("人物归组: 给这一组命名「\(name)」,撤掉 \(othersRemoved) 个别的名字的残留标签")
                }
                // 批185 / 186:记锚——用户亲自给这一组起了这个名字;同一个名字可以有多份锚
                //(给几个组起同一个名字 = 它们是同一个人);改名时只去掉这个名字下属于本组的那一份
                // 批193:改名时把这个组名下的锚(含并进来的小组那几份)一起搬到新名字(PeopleNaming.renamed)——
                // 以前只给大组记一份新样本,改名后小组会散掉
                if let cleanup {
                    // 批213:锚按这个人的全部照片搬(同名的簇是同一个人,旧名字下属于他的锚都是他的)
                    PeopleNaming.renameAnchor(from: cleanup, to: name, refs: refs)
                    // 批213:锁定表里带着旧名字的照片(别的组里锁成「程弟 × X」的、锁了之后没跟上改名的)名字一起换;
                    // 不换的话下一轮归组旧名字没有簇顶着,按锁定又立出一个「程弟」组
                    let lockRenamed = try app.store.renamePeopleLock(from: cleanup, to: name)
                    if lockRenamed > 0 {
                        IndexingCoordinator.DiagLog.shared.event(
                            "人物归组: 「\(cleanup)」改名「\(name)」,锁定表里 \(lockRenamed) 张照片的名字一起换")
                    }
                }
                else { PeopleNaming.recordAnchor(name: name, refs: coreRefs) }
                await MainActor.run {
                    applying = false
                    personNames[mi] = name
                    for c in sameName { personNames[c] = name }
                    namingMember = nil
                    onConfirm?(group)
                    if let mergeInto {
                        people.note("正在把这一组并进「\(name)」…")
                        onMerge?(mi, mergeInto)
                        stayForRegroup()
                    } else {
                        onNamed?(mi)
                        for c in sameName { onNamed?(c) }
                        people.note(cleanup != nil
                                   ? "已把「\(cleanup)」改名为「\(name)」(\(refs.count) 张照片)"
                                   : "已给 \(refs.count) 张照片打上「\(name)」标签,搜索「\(name)」即可找到")
                    }
                }
            } catch {
                await MainActor.run { applying = false; app.fail(error) }
            }
        }
    }
}

/// 「已排除的照片」(批190 / 191;用户 2026-11-30:「16 张做一个入口支持恢复或者删除」→
/// 「从相册删除,或者别再出现在名单,除非选择恢复,两种方式兼而有之」)。
/// 以前只有一行「恢复 N 张已排除照片(重新参与归组)」——一键全部放回的按钮,看不到是哪些照片。
/// 这里按照排除的先后列出每张照片:点缩略图看大图;每张可以「恢复」(重新参与归组)、「隐藏」(照样不参与归组,
/// 只是不再出现在名单里;点「显示已隐藏的」才找得回来)、「删除」(从系统相册删除,进「最近删除」保留 30 天);
/// 左上「全部恢复」只恢复当时列出来的那些。恢复过的照片在关掉这一页时做一次增量归组(几秒钟)
/// 批206(用户 2026-12-01 21:36 截图:「可以复选处理」「选删除按钮有问题不起作用」):加「复选」——勾几张,底部一栏
/// 恢复 / 隐藏 / 删除所选;删除的确认框改成纯 Bool 弹出(146 真机验证过的方式,以前拿可选值拼绑定),失败在本页内提示
///(根视图的「出错了」弹框隔着两层弹层未必看得见),每一步记 diag
struct ExcludedPhotosView: View {
    /// 关掉这一页时若恢复过照片 → 父级马上增量归组
    var onRestored: (() -> Void)?
    /// 名单变了 → 父级刷新「已排除 N 张 / 另有 M 张已隐藏」
    var onChanged: (() -> Void)?
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var items: [Item] = []          // 名单里显示的,按照排除的先后
    @State private var hiddenItems: [Item] = []    // 已隐藏的
    @State private var showHidden = false
    @State private var restoredAny = false
    @State private var busy = false
    /// 批206:删除的确认框——纯 Bool 弹出(146 真机验证过的方式),要删的那几张另外记
    @State private var confirmDelete = false
    @State private var deleteTargets: [Item] = []
    @State private var showDeleteError = false
    @State private var deleteError = ""
    /// 批206:复选模式
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var selectedHit: DisplayHit?

    private struct Item: Identifiable {
        var ref: String
        var asset: PHAsset
        var hidden: Bool
        var id: String { ref }
    }

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 12)]
    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    /// 这一页当前列出来的照片(没点开隐藏时只有显示的;点开了含已隐藏的)——「全部恢复」只恢复这些
    private var listed: [Item] { showHidden ? items + hiddenItems : items }

    var body: some View {
        NavigationStack {
            Group {
                if items.isEmpty && hiddenItems.isEmpty {
                    ContentUnavailableView("没有已排除的照片", systemImage: "tray",
                                            description: Text("在人物归组里移出的照片会出现在这里"))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if !hiddenItems.isEmpty {
                                Button(showHidden ? "收起已隐藏的 \(hiddenItems.count) 张"
                                                 : "显示已隐藏的 \(hiddenItems.count) 张") {
                                    withAnimation { showHidden.toggle() }
                                }
                                .font(.footnote)
                            }
                            LazyVGrid(columns: columns, spacing: 16) {
                                ForEach(items) { cell($0) }
                                if showHidden {
                                    ForEach(hiddenItems) { cell($0) }
                                }
                            }
                            Text(selecting
                                 ? "点照片勾选;底部一栏对勾选的一起做。恢复 = 重新参与归组;隐藏 = 照片照样不参与归组,只是不再出现在名单里;删除 = 从相册删除(「最近删除」里保留 30 天)"
                                 : "恢复 = 重新参与归组(关掉这一页时做一次增量归组);隐藏 = 照片照样不参与归组,只是不再出现在名单里;"
                                 + "删除 = 从相册删除(「最近删除」里保留 30 天)")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding(14)
                    }
                }
            }
            .navigationTitle("已排除的照片")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selecting { selectionBar }
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if selecting {
                        Button("全选") { selected = Set(listed.map(\.ref)) }
                    } else if !listed.isEmpty {
                        Button("全部恢复") { restoreAll() }
                            .disabled(busy)
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !listed.isEmpty {
                        Button(selecting ? "取消" : "复选") {
                            selecting.toggle()
                            selected = []
                        }
                    }
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog(deleteTargets.count > 1
                                ? "从相册删除这 \(deleteTargets.count) 张照片?"
                                : "从相册删除这张照片\(deleteTargets.first?.asset.creationDate.map { "(\(Self.dateFmt.string(from: $0)))" } ?? "")?",
                                isPresented: $confirmDelete,
                                titleVisibility: .visible) {
                Button("删除(进「最近删除」,保留 30 天)", role: .destructive) {
                    deletePhotos(deleteTargets)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(deleteTargets.count > 1
                     ? "删除后这些照片从相册里消失,索引里的内容一并清掉;只想让它们重新参与归组请用「恢复」。系统还会再问一次"
                     : "只想让它重新参与归组请用「恢复」;不想再看到它请用「隐藏」。删除后这张照片从相册里消失,索引里的内容一并清掉。系统还会再问一次")
            }
            .alert("删除失败", isPresented: $showDeleteError) {
                Button("好", role: .cancel) {}
            } message: {
                Text(deleteError)
            }
            .sheet(item: $selectedHit) { hit in DetailSheet(hit: hit) }
            .onAppear(perform: reload)
            .onDisappear {
                // 恢复过照片才归组;只触发一次
                if restoredAny {
                    restoredAny = false
                    onRestored?()
                }
            }
        }
    }

    private func cell(_ item: Item) -> some View {
        let on = selected.contains(item.ref)
        return VStack(spacing: 6) {
            ZStack(alignment: .topLeading) {
                AssetThumbView(asset: item.asset, pixel: 240)
                    .frame(height: 120)
                    .clipped()
                    .cornerRadius(8)
                    .onTapGesture {
                        // 批208(用户 22:35:「选不了啦」):以前复选模式下缩略图自己的点按把点击吃掉、什么都不做,
                        // 只有格子下半截能勾——缩略图在复选模式下也勾选
                        if selecting { toggle(item.ref) } else { selectedHit = hit(item) }
                    }
                if selecting {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(on ? .blue : .white)
                        .shadow(radius: 2)
                        .padding(6)
                } else if item.hidden {
                    Text("已隐藏")
                        .font(.caption2)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.thinMaterial, in: Capsule())
                        .padding(4)
                }
            }
            Text(item.asset.creationDate.map { Self.dateFmt.string(from: $0) } ?? "日期未知")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if !selecting {
                HStack(spacing: 12) {
                    Button("恢复") { restore(item.ref) }
                    Button(item.hidden ? "取消隐藏" : "隐藏") { hide(item.ref, hidden: !item.hidden) }
                    Button(role: .destructive) {
                        deleteTargets = [item]
                        confirmDelete = true
                    } label: { Text("删除") }
                }
                .font(.footnote)
                .disabled(busy)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if selecting { toggle(item.ref) } }
    }

    /// 复选模式底部一栏(批206):对勾选的一起做
    private var selectionBar: some View {
        let picked = targets(in: selected)
        let allHidden = !picked.isEmpty && picked.allSatisfy { $0.hidden }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Button { restoreRefs(picked.map(\.ref)) } label: {
                    Label("恢复所选 \(selected.count) 张", systemImage: "arrow.uturn.left")
                }
                .disabled(selected.isEmpty || busy)
                Button { hideRefs(picked.map(\.ref), hidden: !allHidden) } label: {
                    Text(allHidden ? "取消隐藏所选 \(selected.count) 张" : "隐藏所选 \(selected.count) 张")
                }
                .disabled(selected.isEmpty || busy)
                Spacer()
            }
            Button(role: .destructive) {
                deleteTargets = picked
                confirmDelete = true
            } label: {
                Label("删除所选 \(selected.count) 张(从相册)", systemImage: "trash")
            }
            .disabled(selected.isEmpty || busy)
        }
        .font(.subheadline)
        .padding(12)
        .background(.bar)
    }

    private func hit(_ item: Item) -> DisplayHit {
        DisplayHit(id: "excluded-\(item.ref)", refKey: item.ref, target: .asset(item.asset), kind: .photo,
                   title: "已排除的照片", score: 1, date: item.asset.creationDate, color: nil)
    }

    private func toggle(_ ref: String) {
        if selected.contains(ref) { selected.remove(ref) } else { selected.insert(ref) }
    }

    private func targets(in refs: Set<String>) -> [Item] {
        listed.filter { refs.contains($0.ref) }
    }

    private func reload() {
        let states = app.store.blockedFacePhotoStates()
        let all = states.map(\.ref)
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: all, options: nil)
        var assets: [String: PHAsset] = [:]
        fetch.enumerateObjects { a, _, _ in assets[a.localIdentifier] = a }
        // 相册里已经不存在的(在别处删过):排除行顺手清掉,不再占个数
        let dead = all.filter { assets[$0] == nil }
        if !dead.isEmpty {
            try? app.store.unblockFacePhotos(dead)
            IndexingCoordinator.DiagLog.shared.event("人物归组: 已排除的照片里有 \(dead.count) 张相册中已不存在,排除行已清掉")
        }
        let live = states.filter { assets[$0.ref] != nil }
        items = live.filter { !$0.hidden }.map { Item(ref: $0.ref, asset: assets[$0.ref]!, hidden: false) }
        hiddenItems = live.filter { $0.hidden }.map { Item(ref: $0.ref, asset: assets[$0.ref]!, hidden: true) }
        if !dead.isEmpty { onChanged?() }
    }

    private func removeRow(_ ref: String) {
        items.removeAll { $0.ref == ref }
        hiddenItems.removeAll { $0.ref == ref }
    }

    private func restore(_ ref: String) { restoreRefs([ref]) }

    /// 恢复几张(批206:单张与复选共用)
    private func restoreRefs(_ refs: [String]) {
        guard !refs.isEmpty else { return }
        do {
            try app.store.unblockFacePhotos(refs)
            for r in refs { removeRow(r); selected.remove(r) }
            restoredAny = true
            // 批208(用户:「操作一次一给退出了」):处理完留在复选模式,接着勾下一批
            onChanged?()
            IndexingCoordinator.DiagLog.shared.event(
                "人物归组: 恢复 \(refs.count) 张已排除的照片(\(refs.sorted().prefix(8).map { String($0.prefix(8)) }.joined(separator: " ")))→ 关掉「已排除的照片」时增量归组")
        } catch {
            app.fail(error)
        }
    }

    private func restoreAll() {
        let refs = listed.map(\.ref)
        do {
            try app.store.unblockFacePhotos(refs)
            restoredAny = true
            items = []
            // 批193:没点开「显示已隐藏的」时只恢复了显示着的那几张——隐藏的还在,别把它们从页面上抹掉
            //(以前这里把隐藏的也清空,页面显示「没有已排除的照片」,要退出重进才看得到)
            if showHidden { hiddenItems = [] }
            showHidden = false
            onChanged?()
            IndexingCoordinator.DiagLog.shared.event("人物归组: 全部恢复 \(refs.count) 张已排除的照片 → 关掉「已排除的照片」时增量归组")
        } catch {
            app.fail(error)
        }
    }

    private func hide(_ ref: String, hidden: Bool) { hideRefs([ref], hidden: hidden) }

    /// 隐藏 / 取消隐藏几张(批206:单张与复选共用):只动名单,不用重新归组
    private func hideRefs(_ refs: [String], hidden: Bool) {
        guard !refs.isEmpty else { return }
        do {
            for ref in refs {
                try app.store.hideFacePhoto(ref, hidden: hidden)
                if hidden, let i = items.firstIndex(where: { $0.ref == ref }) {
                    var it = items[i]
                    it.hidden = true
                    items.remove(at: i)
                    hiddenItems.append(it)
                } else if !hidden, let i = hiddenItems.firstIndex(where: { $0.ref == ref }) {
                    var it = hiddenItems[i]
                    it.hidden = false
                    hiddenItems.remove(at: i)
                    items.append(it)
                }
            }
            selected = []
            onChanged?()
            IndexingCoordinator.DiagLog.shared.event(
                "人物归组: \(hidden ? "隐藏" : "取消隐藏") \(refs.count) 张已排除的照片(\(refs.sorted().prefix(8).map { String($0.prefix(8)) }.joined(separator: " ")))(不参与归组不变,不用重新归组)")
        } catch {
            app.fail(error)
        }
    }

    /// 从相册删除几张(批206:单张与复选共用)。系统会再弹一次「允许删除」;删完索引里的内容一并清掉
    private func deletePhotos(_ targets: [Item]) {
        deleteTargets = []
        guard !targets.isEmpty, !busy else { return }
        busy = true
        let refs = targets.map(\.ref)
        let shown = refs.sorted().prefix(8).map { String($0.prefix(8)) }.joined(separator: " ")
        IndexingCoordinator.DiagLog.shared.event("人物归组: 已排除照片 删除 \(refs.count) 张(\(shown))→ 请求系统删除")
        Task {
            do {
                let fetch = PHAsset.fetchAssets(withLocalIdentifiers: refs, options: nil)
                let inLibrary = fetch.count
                if inLibrary > 0 {
                    try await PHPhotoLibrary.shared().performChanges {
                        PHAssetChangeRequest.deleteAssets(fetch as NSFastEnumeration)
                    }
                }
                // 批211:库里的清理挪到后台(3 (74) 看门狗:删 3 张时主线程卡了 544 毫秒,就是这几条删除)
                let store = app.store
                await Task.detached(priority: .userInitiated) {
                    for r in refs {
                        try? store.removeEverythingForRef(r)
                        try? store.unblockFacePhoto(r)
                    }
                }.value
                await MainActor.run {
                    for r in refs { removeRow(r); selected.remove(r) }
                    busy = false
                    onChanged?()
                    IndexingCoordinator.DiagLog.shared.event(
                        "人物归组: 已排除照片 删除完成——相册里删掉 \(inLibrary) 张,名单去掉 \(refs.count) 张")
                    app.notify(inLibrary > 0
                               ? "已删除 \(inLibrary) 张照片(「最近删除」里保留 30 天)"
                               : "相册里已经没有这些照片,已从名单去掉")
                }
            } catch {
                await MainActor.run {
                    busy = false
                    deleteError = error.localizedDescription
                    showDeleteError = true
                    IndexingCoordinator.DiagLog.shared.event("人物归组: 已排除照片 删除失败: \(error)")
                }
            }
        }
    }
}
