import SwiftUI
import Photos
import Combine

@main
struct MediaSeekApp: App {
    @StateObject private var app = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
        }
    }
}

/// 全局依赖容器:数据库、模型管理、索引编排、检索引擎
@MainActor
final class AppModel: ObservableObject {
    let store: VectorStore
    let photoLib = PhotoLibraryService()
    let imports: ImportLibrary
    let models: ModelManager
    let indexing: IndexingCoordinator
    let search: SearchEngine
    /// 人物归组的扫描状态与结果:App 级共享,归组面板关了再开不丢
    /// (160 教训:结果放视图 @State,长扫描期间关面板=结果写给已销毁视图)
    let people = PeopleModel()

    @Published var errorMessage: String?
    @Published var successMessage: String?
    @Published var recentSearches: [String] = UserDefaults.standard.stringArray(forKey: "recentSearches") ?? []
    private var bag = Set<AnyCancellable>()

    init() {
        let s = VectorStore()
        store = s
        imports = ImportLibrary(store: s)
        let m = ModelManager()
        models = m
        indexing = IndexingCoordinator(store: s, models: m, photo: photoLib, imports: imports)
        search = SearchEngine(store: s, models: m, photo: photoLib, imports: imports)
        // 批156:相对分默认打开——启动时就预热参照词向量(后台等模型就绪再算),
        // 免得每次冷启动后的第一次搜索现算 66 个参照词
        if SearchEngine.relativeScoreEnabled { search.warmRelativeReferences() }

        // 子服务都是 ObservableObject,但视图只观察 AppModel;
        // 把它们的状态变化统一转发,否则授权/模型/索引进度界面不会刷新
        photoLib.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        models.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        indexing.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        imports.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        // 归组状态也走同一转发通道:面板的 @ObservedObject 之外再补一条
        // AppModel 级刷新路径,完成瞬间的列表更新双保险
        people.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)

        // 人脸模型指纹变化(导入/在线升级)→ 立即增量同步:同步开始时自动清空
        // 旧模型脸向量并走人脸补全重嵌。此前只在 App 启动时自动同步,导入完
        // 不重启就没人触发,用户拿着旧向量去归组只能看到混人
        NotificationCenter.default.publisher(for: .faceModelChanged)
            .sink { [weak self] _ in
                Task { @MainActor in self?.indexing.startAutoSyncIfAuthorized() }
            }
            .store(in: &bag)

        // 图像模型变更(第四十六批:标准 ↔ so400m 切换;2.0 起切换逻辑已删,改由
        // 导入新的图像模型包后的维度变化触发)→ 同一模式:同步开始处的维度比对
        // 自动清空旧 clip 向量并全量重嵌,不用重启也不用手动点同步
        NotificationCenter.default.publisher(for: .clipModelChanged)
            .sink { [weak self] _ in
                Task { @MainActor in self?.indexing.startAutoSyncIfAuthorized() }
            }
            .store(in: &bag)
    }

    /// 批210(用户 2026-12-01 22:35「每次都喜欢退出」;他 23:52 前的 diag:两次「已排除照片 删除完成」之后 0.65 秒就是「人物归组页: 关闭」,
    /// 中间没有「用户点「关闭」」):全局「完成 / 出错了」弹框挂在根视图上,人物归组弹层开着时它一出来,弹层就被系统收掉。
    /// 人物归组页开着的时候,提示改写在归组页顶部那一条(不弹框);关着才弹全局框。两种都记一行 diag,下次能对上是哪一种
    func fail(_ error: Error) {
        let text = error.localizedDescription
        IndexingCoordinator.DiagLog.shared.event("全局提示[出错了]: \(text.prefix(80))")
        if people.panelVisible { people.note("出错了: \(text)", sticky: true); return }
        errorMessage = text
    }

    func notify(_ message: String) {
        IndexingCoordinator.DiagLog.shared.event("全局提示[完成]: \(message.prefix(80))")
        if people.panelVisible { people.note(message, sticky: true); return }
        successMessage = message
    }

    /// 记录一次搜索(最新在前,去重,最多保留 20 条)
    func addSearchHistory(_ query: String) {
        let t = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        var list = recentSearches.filter { $0 != t }
        list.insert(t, at: 0)
        recentSearches = Array(list.prefix(20))
        UserDefaults.standard.set(recentSearches, forKey: "recentSearches")
    }

    func removeSearchHistory(_ query: String) {
        recentSearches.removeAll { $0 == query }
        UserDefaults.standard.set(recentSearches, forKey: "recentSearches")
    }

    func clearSearchHistory() {
        recentSearches.removeAll()
        UserDefaults.standard.removeObject(forKey: "recentSearches")
    }

    /// 给照片/视频添加人名或主题标签(生成 Gemma 语义向量)。
    /// frame_index 用递增槽位:同一张合照可以挂多个人名(人物归组分别命名);
    /// 已有同名标签则跳过,不重复建行。批195:这是用户在单张照片上亲手打的——来源记成 photo,
    /// 归组时以它为准(照片归到这个名字的人物 / 合影组),永远不当残留清
    func addUserTag(refKey: String, tag: String) async throws {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // 批214:文本模型还没好就等它(最多 120 秒),不再立刻报「未就绪」——刚启动那十几秒打标签以前必失败
        guard await models.waitTextReady(), let gemma = models.gemma else { throw MSError("文本模型未就绪") }
        if (try? store.userTags(forRefKey: refKey))?.contains(trimmed) != true {
            let vec = try await Task.detached(priority: .userInitiated) {
                try gemma.embedDocument("person: \(trimmed)")
            }.value
            let slot = store.nextUserTagSlot(refKey: refKey)
            try store.upsert(kind: .userTag, refKey: refKey, frameIndex: slot, space: gemma.space,
                             vector: vec, title: trimmed, date: Date())
        }
        try? store.setUserTagOrigin(refKey: refKey, tag: trimmed, origin: VectorStore.TagOrigin.photo)
    }

    /// 批量给一组照片挂同一标签:同名标签向量相同,只嵌一次;
    /// 查重一次批量读,写行逐张。此前人物归组命名逐张调 addUserTag,
    /// 每张跑一次 Gemma 推理,命名两千张要几十分钟(146 用户实测
    /// 「一直在命名中」);批量后秒级。
    /// `origin`(批195):photo = 用户亲手指定了这几张(搜索页批量打标签、把一组命名成「A×B」)——已有的同名标签也升成 photo;
    /// name = 给整组命名时跟着打的;auto = 归组完成后自动补的。后两种只给新建的行记来源,不改动已有的
    func addUserTag(_ tag: String, toRefs refs: [String], origin: String) async throws {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !refs.isEmpty else { return }
        // 批214:文本模型还没好就等它(最多 120 秒),不再立刻报「未就绪」(归组结束的补写、给所选命名都走这里)
        guard await models.waitTextReady(), let gemma = models.gemma else { throw MSError("文本模型未就绪") }
        let vec = try await Task.detached(priority: .userInitiated) {
            try gemma.embedDocument("person: \(trimmed)")
        }.value
        let existing = store.userTagsForRefs(refs)
        for ref in refs where !(existing[ref]?.contains(trimmed) ?? false) {
            let slot = store.nextUserTagSlot(refKey: ref)
            try store.upsert(kind: .userTag, refKey: ref, frameIndex: slot, space: gemma.space,
                             vector: vec, title: trimmed, date: Date())
            try? store.setUserTagOrigin(refKey: ref, tag: trimmed, origin: origin)
        }
        if origin == VectorStore.TagOrigin.photo {
            for ref in refs {
                try? store.setUserTagOrigin(refKey: ref, tag: trimmed, origin: origin)
            }
        }
    }

    func bootstrap() async {
        do {
            try store.open()
        } catch {
            fail(error)
        }
        // 批209:库一打开就把「已索引照片数」查出来(-1 = 还不知道,期间界面按已索引处理,首次使用卡不闪)
        indexing.refreshIndexedPhotoCount()
        MainThreadWatchdog.start()
        await models.loadAll()
        indexing.startAutoSyncIfAuthorized()
        // 清理上次会话留下的旧共享副本(单项共享/另存物化到 tmp 的文件)
        Task.detached(priority: .utility) { SearchExporter.purgeStaleShareCopies() }
    }
}
