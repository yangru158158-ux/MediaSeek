import SwiftUI
import Photos
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject var app: AppModel

    @State private var photoCount = 0
    @State private var videoCount = 0
    @State private var importedFiles: [ImportedFile] = []
    @State private var showFilePicker = false
    @State private var pickFolder = false
    @State private var confirmRebuild = false
    @State private var refreshPending = false
    @State private var filesExpanded = false
    @State private var previewFile: ImportedFile?
    @State private var fileSelectionMode = false
    @State private var selectedFileIDs: Set<String> = []
    /// 删除确认弹窗的目标快照:按下「删除」那一刻锁定。弹窗存续期间选择集
    /// 可能被清空(索引进度触发的刷新/取消选择/上一次删除的收尾),标题与
    /// 动作都以快照为准——用户实测弹窗开着却显示「删除 0 个导入文件」、
    /// 按钮按了没反应(guard targets.isEmpty 静默返回)
    @State private var pendingDeleteIDs: Set<String> = []
    @State private var showFileDeleteDialog = false
    @State private var showDupResults = false
    @State private var showDupScan = false
    @State private var showPeople = false
    @State private var faceCount = 0

    private let columns = [GridItem(.flexible()), GridItem(.flexible())]

    var body: some View {
        NavigationStack {
            List {
                setupSection
                permissionSection
                statsSection
                indexingSection
                peopleSection
                dedupSection
                importSection
                if !importedFiles.isEmpty {
                    importedSection
                }
            }
            .navigationTitle("资料库")
            .onAppear {
                IndexingCoordinator.DiagLog.shared.event("资料库页: 打开(已索引照片数 \(app.indexing.indexedPhotoCount))")
                refresh()
            }
            .onChange(of: app.indexing.phase) { _ in refresh() }
            // 批86:两个 fileImporter 叠挂=后者占掉唯一呈现位,先挂的「选择
            // 文件」点了没反应(只有「导入文件夹」能用,234 装机)。合并为
            // 单一入口,模式由 pickFolder 决定——设置在呈现翻转前落定,
            // fileImporter 呈现时读到的即是正确配置
            .fileImporter(isPresented: $showFilePicker,
                          allowedContentTypes: pickFolder ? [.folder] : [.item],
                          allowsMultipleSelection: !pickFolder) { result in
                handleImport(result)
            }
            .confirmationDialog("全量重建会删除现有索引并重新处理所有内容,耗时较长。继续?",
                                isPresented: $confirmRebuild, titleVisibility: .visible) {
                Button("全量重建", role: .destructive) { app.indexing.rebuildAll() }
                Button("取消", role: .cancel) {}
            }
            .sheet(item: $previewFile) { f in
                NavigationStack {
                    FilePreviewScreen(record: f)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                ShareSaveButton(item: .file(f))
                            }
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("完成") { previewFile = nil }
                            }
                        }
                }
            }
            .sheet(isPresented: $showDupScan) {
                DuplicateScanView()
            }
            .sheet(isPresented: $showPeople) {
                // 批200:这一页只能用「关闭」按钮关——往下一滑就把弹层关掉了(用户报「归组页自己退出、要二次进入」;
                // 日志里 13:35:33 那次「关闭」前面没有「用户点「关闭」」),里面有归组在跑时更不该滑掉
                PeopleView()
                    .interactiveDismissDisabled(true)
            }
            .confirmationDialog("删除 \(pendingDeleteIDs.count) 个导入文件", isPresented: $showFileDeleteDialog,
                                titleVisibility: .visible) {
                Button("删除记录(保留原文件)", role: .destructive) { deleteSelectedFiles(deleteOriginal: false) }
                Button("删除记录+原文件(原文件将被移除)", role: .destructive) { deleteSelectedFiles(deleteOriginal: true) }
                Button("取消", role: .cancel) {}
            }
        }
    }

    // MARK: - 权限

    /// 首次使用三步引导(第七十六批):有强制顺序(授权→模型→索引)就得
    /// 每步检测前置并指路——此前顺序只存在于用户踩坑里,装完不会走第一步
    /// 是装机实测点名。三步全完成后整卡消失;未完成步骤的按钮不可用时
    /// 明示「上一步是什么」
    @ViewBuilder
    private var setupSection: some View {
        let authorized = app.photoLib.isAuthorized
        let modelsReady = app.models.bothReady
        // 模型装了但还在加载(冷启动头十几秒、导入模型包后):②写「加载中」,别指路去下载
        let modelsLoading = !modelsReady
            && (app.models.textState == .loading || app.models.imageState == .loading)
        // 批209:-1 = 还不知道(数据库没开 / 没查过),按已索引处理——别在启动加载期把这张卡闪出来(批161 的教训)
        let indexed = app.indexing.indexedPhotoCount != 0
        // 批161:相册已授权、已有索引、模型只是还在加载(冷启动头十几秒)——三步其实都完成过,
        // 这张「首次使用」卡不该闪出来(按代码推演:3 (21) 里这段时间 modelsReady 为 false,
        // 卡仍会出现;用户启动后常直接进「资料库」看索引)。只有真有一步没完成(没授权 /
        // 没装模型或加载失败 / 还没有索引)才显示
        if !(authorized && indexed && (modelsReady || modelsLoading)) {
            Section("首次使用(按顺序三步)") {
                // ① 授权
                setupRow(no: "①", title: "授权照片库",
                         detail: "搜索/索引/人物归组的全部原料",
                         done: authorized, blockedBy: nil,
                         actionTitle: "去授权") {
                    Task { await app.photoLib.requestAccess() }
                }
                // ② 模型
                setupRow(no: "②", title: "下载模型",
                         detail: modelsReady
                            ? "模型已就绪"
                            : (modelsLoading
                                ? "模型加载中,稍候即可索引"
                                : "到「设置」页 → 模型在线更新:两个包都装(基础模型包=文本+人脸,图像模型=so400m),装完再开索引"),
                         done: modelsReady, blockedBy: authorized ? nil : "①授权照片库",
                         actionTitle: nil, action: nil)
                // ③ 索引
                setupRow(no: "③", title: "开始索引",
                         detail: indexed ? "已有索引,后续增量自动" : "快扫先行(可搜),富集后台补齐",
                         done: indexed,
                         // 已有索引就不再写「先完成上一步」:那行会跟绿勾同时出现(批160,
                         // 3 (19) 用户截图:③打勾又写「先完成上一步:②下载模型」);
                         // 模型在加载时也不写(点了「开始索引」会自己等模型)
                         blockedBy: indexed ? nil
                             : (authorized ? ((modelsReady || modelsLoading) ? nil : "②下载模型") : "①授权照片库"),
                         actionTitle: "开始索引") {
                    app.indexing.runIncremental()
                }
            }
        }
    }

    private func setupRow(no: String, title: String, detail: String, done: Bool,
                          blockedBy: String?, actionTitle: String?,
                          action: (() -> Void)?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(no).circle")
                .foregroundStyle(done ? .green : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline)
                Text(detail).font(.caption2).foregroundStyle(.secondary)
                if let blockedBy {
                    Text("先完成上一步:\(blockedBy)")
                        .font(.caption2).foregroundStyle(.orange)
                }
            }
            Spacer()
            if !done, let actionTitle, let action, blockedBy == nil {
                Button(actionTitle, action: action)
                    .font(.subheadline)
            } else if !done, actionTitle != nil, blockedBy != nil {
                Text("待上一步").font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var permissionSection: some View {
        Section("系统相册") {
            switch app.photoLib.authStatus {
            case .notDetermined:
                Button {
                    Task { await app.photoLib.requestAccess() }
                } label: {
                    Label("授权访问全部照片与视频", systemImage: "lock.open")
                        .bold()
                }
            case .limited:
                Label("仅授权了部分照片,建议在系统设置中改为「所有照片」", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
            case .authorized:
                Label("已授权,新照片会自动进入索引", systemImage: "checkmark.seal")
                    .font(.footnote).foregroundStyle(.secondary)
            default:
                Label("相册访问受限,请到系统设置中开启", systemImage: "lock")
                    .font(.footnote)
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Link("打开系统设置", destination: url)
                }
            }
        }
    }

    // MARK: - 统计

    private func statCard(_ title: String, _ value: String, _ icon: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.title3).foregroundStyle(.tint)
            Text(value).font(.headline)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 12))
    }

    private var statsSection: some View {
        Section {
            LazyVGrid(columns: columns, spacing: 10) {
                statCard("照片", "\(photoCount)", "photo")
                statCard("视频", "\(videoCount)", "video")
                statCard("导入文件", "\(importedFiles.count)", "doc")
                statCard("索引总数", "\(photoCount + videoCount + importedFiles.count)",
                         "point.3.filled.connected.trianglepath.dotted")
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        }
    }

    // MARK: - 索引

    private var indexingSection: some View {
        Section("索引") {
            if app.indexing.isRunning {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(app.indexing.phaseText).font(.footnote)
                        Spacer()
                        // 批75:快扫相位跟随快扫 x/y(此前只认照片/视频相位计数,
                        // 快扫全程 0/13555 纹丝不动)
                        Text("\(app.indexing.progressDone) / \(app.indexing.progressTotal)")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: app.indexing.progressTotal > 0
                                 ? Double(app.indexing.progressDone) / Double(app.indexing.progressTotal) : 0)
                    if app.indexing.errorCount > 0 {
                        Text("\(app.indexing.errorCount) 项处理失败(已跳过)\(app.indexing.firstErrorMessage.map { ":\($0)" } ?? "")")
                            .font(.caption2).foregroundStyle(.orange)
                    }
                    Button("停止", role: .destructive) { app.indexing.cancel() }
                        .font(.footnote)
                }
            } else {
                Button {
                    app.indexing.runIncremental()
                } label: {
                    Label("同步新增内容", systemImage: "arrow.triangle.2.circlepath")
                }
                Button {
                    confirmRebuild = true
                } label: {
                    Label("全量重建索引", systemImage: "arrow.counterclockwise")
                }
                if let last = app.indexing.lastSyncAt {
                    Text("上次同步:\(last.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 批量删除选中的导入文件:记录+全类型向量+OCR 原文;
    /// deleteOriginal=true 时连书签指向的实体文件一并移除
    private func deleteSelectedFiles(deleteOriginal: Bool) {
        let targets = importedFiles.filter { pendingDeleteIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        var ok = 0
        var originals = 0
        for f in targets {
            if deleteOriginal, let url = try? app.imports.resolveURL(f) {
                do {
                    try FileManager.default.removeItem(at: url)
                    originals += 1
                } catch { /* 原文件删不掉(只读/iCloud)则仅删记录 */ }
                url.stopAccessingSecurityScopedResource()
            }
            do { try app.imports.remove(f); ok += 1 } catch { app.fail(error) }
        }
        selectedFileIDs.removeAll()
        pendingDeleteIDs.removeAll()
        fileSelectionMode = false
        refresh()
        app.notify(deleteOriginal
                   ? "已删除 \(ok) 个文件记录(原文件移除 \(originals) 个)"
                   : "已删除 \(ok) 个文件记录(原文件保留)")
    }

    // MARK: - 查重

    private var dedupSection: some View {
        Section("查重") {
            Button {
                showDupScan = true
            } label: {
                Label(photoCount < 2 ? "查重(需先索引照片)" : "查找重复/雷同照片",
                      systemImage: "square.stack.3d.down.right")
            }
            .disabled(photoCount < 2)
            Text("基于语义向量找出画面雷同的照片;删除走系统相册「最近删除」,30 天内可恢复。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    // MARK: - 人物归组

    private var peopleSection: some View {
        Section("人物") {
            Button {
                showPeople = true
            } label: {
                Label(faceCount > 0 ? "按人物浏览/归组(\(faceCount) 张照片)" : "按人物浏览/归组",
                      systemImage: "person.2")
            }
            .disabled(faceCount < 2)
            Text(faceCount > 0
                 ? "同一人的照片自动归为一组;给组命名后,搜索名字即可找到全部照片。"
                 : "需先在「设置」导入含人脸模型的新模型包,并点「同步新增内容」补全人脸数据(约 30-60 分钟,可中断可续)。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    // MARK: - 导入

    private var importSection: some View {
        Section("从「文件」导入") {
            Button {
                pickFolder = false
                showFilePicker = true
            } label: {
                Label("选择文件(可多选)", systemImage: "plus.square.on.square")
            }
            Button {
                pickFolder = true
                showFilePicker = true
            } label: {
                Label("导入整个文件夹", systemImage: "folder.badge.plus")
            }
            Text("支持图片、视频、PDF、文本、代码等;文件保留在原位置,通过书签访问,不复制不占用额外空间。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var importedSection: some View {
        Section {
            if importedFiles.count > 8 || fileSelectionMode {
                HStack {
                    Button {
                        withAnimation { filesExpanded.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text(filesExpanded ? "收起列表" : "展开全部 \(importedFiles.count) 个文件")
                                .font(.footnote)
                            Image(systemName: filesExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption2)
                        }
                    }
                    Spacer()
                    if !fileSelectionMode {
                        Button("选择") { fileSelectionMode = true }
                            .font(.footnote)
                    }
                }
                .buttonStyle(.plain)
            }
            if filesExpanded || importedFiles.count <= 8 {
                if fileSelectionMode {
                    HStack {
                        Button("全选") {
                            selectedFileIDs = Set(importedFiles.map(\.id))
                        }
                        Spacer()
                        Button("取消选择") {
                            fileSelectionMode = false
                            selectedFileIDs.removeAll()
                        }
                        Button("删除(\(selectedFileIDs.count))", role: .destructive) {
                            pendingDeleteIDs = selectedFileIDs   // 弹窗存续期以快照为准
                            showFileDeleteDialog = true
                        }
                        .disabled(selectedFileIDs.isEmpty)
                    }
                    .font(.footnote)
                }
                ForEach(importedFiles) { file in
                    Button {
                        if fileSelectionMode {
                            if selectedFileIDs.contains(file.id) {
                                selectedFileIDs.remove(file.id)
                            } else {
                                selectedFileIDs.insert(file.id)
                            }
                        } else {
                            previewFile = file
                        }
                    } label: {
                        HStack(spacing: 10) {
                            if fileSelectionMode {
                                Image(systemName: selectedFileIDs.contains(file.id)
                                      ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selectedFileIDs.contains(file.id) ? .blue : .secondary)
                            }
                            FileThumbView(record: file)
                                .frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.name).font(.footnote).lineLimit(1)
                                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
                                     + (file.indexed ? " · 已索引" : " · 待索引"))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !fileSelectionMode {
                                Image(systemName: "doc.text.magnifyingglass")
                                    .font(.caption).foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .onDelete { indexSet in
                    for i in indexSet {
                        try? app.imports.remove(importedFiles[i])
                    }
                    refresh()
                }
            } else {
                Text("列表已收起,点上方展开")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Button {
                withAnimation { filesExpanded.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Text("已导入文件(\(importedFiles.count))")
                    Image(systemName: filesExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                }
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 动作

    private func refresh() {
        // SwiftUI 26 对「视图更新进行中写 @State」直接断言崩溃(EXC_BREAKPOINT):
        // 导入完成后 alert 绑定翻转 + onChange(phase) 同步刷新正撞在更新中途
        // (21:32 构建 69 崩溃栈:body witness→refresh)。一律推迟到本轮更新
        // 结束后执行,短时间连发合并成一次。
        // 批205(用户 2026-12-01:「打开 app 搜索页加载完模型,切换到资料库会卡」):这三个查库以前在主线程——
        // 模型加载完自动同步刚开始写库,主线程的读排在串行队列里等写事务提交,切到这一页就卡住。改到后台查、主线程只赋值
        guard !refreshPending else { return }
        refreshPending = true
        let store = app.store
        let imports = app.imports
        let t0 = Date()
        Task.detached(priority: .userInitiated) {
            let counts = (try? store.counts()) ?? [:]
            let t1 = Date()
            let faces = store.faceStats()
            let t2 = Date()
            let files = imports.allFiles()
            let t3 = Date()
            // 批209:三段查询各自的耗时(都在后台,不影响界面;对不上「卡」就说明卡的不是这里)
            IndexingCoordinator.DiagLog.shared.event(String(
                format: "资料库页: 刷新——计数 %.0fms / 人脸统计 %.0fms / 导入文件 %.0fms",
                t1.timeIntervalSince(t0) * 1000, t2.timeIntervalSince(t1) * 1000, t3.timeIntervalSince(t2) * 1000))
            await MainActor.run {
                refreshPending = false
                photoCount = counts[.photo] ?? 0
                videoCount = counts[.videoFrame] ?? 0
                faceCount = faces.photos
                importedFiles = files
            }
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            // 文件选择器回调上下文里同步做重活(枚举+写库)会在 iOS 26 崩溃,
            // 导入搬到后台线程,主线程只刷新界面
            Task.detached(priority: .userInitiated) {
                do {
                    let n = try app.imports.importURLs(urls)
                    await MainActor.run {
                        // 成功提示走「完成」弹窗,别占用 errorMessage(顶着「出错了」标题吓人)
                        if n > 0 { app.notify("已加入 \(n) 个文件,正在后台建立索引…") }
                        refresh()
                    }
                    // IndexingCoordinator 是 @MainActor:detached 上下文里必须显式跳回主线程,
                    // 否则 startRun 在后台线程执行(@Published 跨线程写、Task 丢失 actor 上下文)
                    // 批77:改走 startAutoSyncIfAuthorized——首索引门控不能被导入旁路
                    // 绕过(首索引唯一入口=三步卡按钮)
                    if n > 0 { await MainActor.run { app.indexing.startAutoSyncIfAuthorized() } }
                } catch {
                    await MainActor.run { app.fail(error) }
                }
            }
        case .failure(let error):
            app.fail(error)
        }
    }
}
