import Foundation
import Compression
import Photos
import AVFoundation
import UIKit
import Vision
import PDFKit
import UniformTypeIdentifiers

/// 索引编排器:照片→SigLIP 图向量 + Vision 标签(走 EmbeddingGemma 中文语义),
/// 视频→关键帧向量,文件→文件名/文本块向量。后台顺序处理,实时进度。
@MainActor
final class IndexingCoordinator: ObservableObject {
    enum Phase: Equatable {
        case idle, waitingModel, fastScan, photos, videos, faces, files, speech, tiles, done, failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var processed = 0
    @Published private(set) var total = 0
    @Published private(set) var isRunning = false
    /// 批75:因退后台而暂停(区别于用户手动停止;回前台自动续跑)
    @Published private(set) var backgroundPaused = false
    /// 批77:当前是否真在后台(区别于短暂失活与真后台,决定 didBecomeActive
    /// 是否即时续跑)
    private var inBackground = false
    /// 批80:后台任务主张——真根因修复(见 willResignActive 注释)
    private var bgTask = UIBackgroundTaskIdentifier.invalid
    @Published private(set) var errorCount = 0
    @Published private(set) var firstErrorMessage: String?
    @Published private(set) var lastSyncAt: Date?
    /// 第七十批:快扫进度独立计数——同一批照片快扫+富集各过一遍,共用
    /// processed/total 会让进度翻倍;快扫自己的 n/N 进相位文案展示
    @Published private(set) var fastScanDone = 0
    @Published private(set) var fastScanTotal = 0
    /// 批170:截图分块相位自己的 n/N(同快扫的理由:不与 processed/total 混)
    @Published private(set) var tileDone = 0
    @Published private(set) var tileTotal = 0
    /// 批170:本轮同步要算分块的截图(准备段算出的存量名单 + 本轮新索引的截图),
    /// 相位放在 run() 最末尾——最长的活不挡照片 / 视频 / 语音转写
    private var pendingTiles: [PHAsset] = []
    /// 第七十批:照片富集分段计时摘要(每 50 张刷新,装机验证提速用)
    @Published private(set) var stageNote = ""

    /// 跨并发记录第一个处理错误(线程安全)
    final class FirstErrorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var message: String?
        func set(_ m: String) {
            lock.lock()
            if message == nil { message = m }
            lock.unlock()
        }
        func get() -> String? {
            lock.lock(); defer { lock.unlock() }
            return message
        }
    }


    /// 批81:诊断账本——崩溃幸存(App Support 落盘,环形 300 条+文件 500KB 封顶)。
    /// 六连看门狗的教训:崩溃时在途状态全靠 ips 反推;账本记生命周期/热态/
    /// 相位/闸口与在途数,下次崩溃导出即定案
    final class DiagLog: @unchecked Sendable {
        static let shared = DiagLog()
        private let lock = NSLock()
        private var ring: [String] = []
        /// 批210:事件计数,每 100 条把最近 300 条另存一份小文件
        private var tick = 0
        // 批117:落盘串行队列(防并发写覆盖/FIFO 保序)
        private let ioQueue = DispatchQueue(label: "mediaseek.diaglog.io")
        private let df: DateFormatter = {
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
        }()
        /// 日志文件的唯一路径(批151):写入、建文件、设置页导出三处共用。
        /// 批82 把日志从 Application Support 搬到 Documents(文件 App「我的 iPhone」
        /// 里直达),但设置页的导出按钮只改了文件名、没改目录,指向 Application Support
        /// 下一个从来没有日志的文件——按钮坏了一个月没人发现(用户一直从「文件」App 取)。
        /// 路径只在这里算一次,免得各写一遍再走散
        static let logURL: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("diag.log")
        /// 批210:最新约 60KB 的小日志——对话附件在约 64KB 处截断(他 2026-12-02 08:15 发来的 diag.log 只到前一晚 23:21,
        /// 新装那版的记录全被截掉)。每 100 条把最近 300 条写到这里,发这个文件就能完整收到
        static let recentURL: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("diag-最近.log")
        func event(_ msg: String) {
            let line = df.string(from: Date()) + " " + msg
            lock.lock()
            ring.append(line)
            if ring.count > 300 { ring.removeFirst(ring.count - 300) }
            tick += 1
            let recent = tick % 100 == 0 ? ring : nil
            lock.unlock()
            // 批81一修(验收):磁盘 I/O 移出调用线程——resign 热路径在主线程
            // 同步开文件/追加是给看门狗递刀,落盘全部转后台
            // 批117修(装机实锤乱码):Task.detached 每 event 一个任务,调度
            // 不保证 FIFO 且并发 seekToEnd+write 互相覆盖(明细行被摘要行
            // 劈断覆盖,UTF-8 断点成 �)——改 DispatchSerialQueue:串行=
            // FIFO+互斥,仍不阻塞调用线程
            let out = line
            ioQueue.async {
                // 批82一修(用户点名):Application Support 在沙盒深处文件 App 看不见;
                // Documents=文件 App「我的 iPhone → MediaSeek → diag.log」直达
                let u = Self.logURL
                if let h = FileHandle(forWritingAtPath: u.path) {
                    h.seekToEndOfFile()
                    h.write((out + "\n").data(using: .utf8)!)
                    h.closeFile()
                } else {
                    try? (out + "\n").data(using: .utf8)?.write(to: u)
                }
                if let sz = try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int, sz > 500_000 {
                    // 批199:以前是整个删掉——开着取证表时每轮归组写一百来 KB,几轮就清一次,
                    // 用户报「归组页自己退出」时日志刚好被清空(2026-12-01 那份只剩 12:52 起的 6 分钟)。改成只留最新的 250KB
                    Self.trimLog(at: u)
                }
                if let recent { Self.writeRecent(recent) }
            }
        }
        /// 批210:最近 300 条写到 diag-最近.log(超过约 60KB 就从整行开始截掉最旧的,保证发得出去)
        private static func writeRecent(_ lines: [String]) {
            var text = lines.joined(separator: "\n")
            if text.utf8.count > 60_000 {
                let i = text.utf8.index(text.utf8.startIndex, offsetBy: text.utf8.count - 60_000)
                if let cut = text[i...].firstIndex(of: "\n") {
                    text = String(text[cut...].dropFirst())
                }
            }
            try? text.data(using: .utf8)?.write(to: recentURL)
        }
        /// 只留日志最新的约 250KB(批199):从整行开始,被截断的半行丢掉;删掉的是最旧的
        private static func trimLog(at u: URL) {
            guard let data = try? Data(contentsOf: u), data.count > 250_000 else { return }
            var bytes = Array(data.suffix(250_000))
            if let nl = bytes.firstIndex(of: 0x0A) { bytes.removeSubrange(0...nl) }
            try? Data(bytes).write(to: u)
        }
        /// 确保日志文件存在(设置页导出前调用,防分享不存在的文件——验收 medium)
        nonisolated func ensureFileExists() {
            let u = Self.logURL
            if !FileManager.default.fileExists(atPath: u.path) {
                try? "—— 诊断日志 ——\n".data(using: .utf8)?.write(to: u)
            }
        }
        func snapshot() -> String {
            lock.lock(); defer { lock.unlock() }
            return ring.joined(separator: "\n")
        }
    }

    /// 第七十批:分段计时盒(取图/OCR/嵌入/标签/人脸 各段毫秒累计,线程安全)。
    /// 索引 3 小时的账要装机可对——瓶颈定位从「猜」变「读」
    final class StageTiming: @unchecked Sendable {
        private let lock = NSLock()
        private var ms: [String: Double] = [:]
        private var cnt: [String: Int] = [:]
        private var n = 0
        func add(_ key: String, _ seconds: Double) {
            lock.lock()
            ms[key, default: 0] += seconds * 1000
            cnt[key, default: 0] += 1
            lock.unlock()
        }
        func tick() -> (n: Int, summary: String) {
            lock.lock(); defer { lock.unlock() }
            n += 1
            // 各段按「实际执行该段的照片数」均摊:labels 只在开标签且检出时
            // 累计、faces 只在人脸模型在位时累计——分母用全量 n 会系统性偏低
            // (四验 low)。n 仍按完成数走(50 张刷新一次摘要)
            func avg(_ k: String) -> String {
                guard let t = ms[k], let c = cnt[k], c > 0 else { return "0" }
                return String(format: "%.0f", t / Double(c))
            }
            return (n, "取图\(avg("fetch"))ms·OCR\(avg("ocr"))ms·嵌入\(avg("embed"))ms·标签\(avg("labels"))ms·人脸\(avg("faces"))ms/张")
        }
    }

    var videoFramesPerVideo: Int {
        get { UserDefaults.standard.object(forKey: "videoFrames") as? Int ?? 3 }
        set { UserDefaults.standard.set(newValue, forKey: "videoFrames") }
    }

    /// 第七十批:索引速度。「精准」(默认)=OCR/抽帧 2048px,远景小字召回优先;
    /// 「极速」=1280px,OCR 像素量降约 2.5 倍,截图/证件大字几乎无损。
    /// 用户拍板默认精准(2026-10-25);切换后对已索引内容要「全量重建索引」生效
    var ocrFastMode: Bool {
        get { UserDefaults.standard.object(forKey: "ocrFastMode") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "ocrFastMode") }
    }
    /// OCR/抽帧分辨率(照片取图与视频抽帧共用;嵌入仍固定 320 降采样)
    nonisolated static var ocrMaxPixel: CGFloat {
        (UserDefaults.standard.object(forKey: "ocrFastMode") as? Bool ?? false) ? 1280 : 2048
    }

    /// 第七十批·热背压:按系统热状态(thermalState)折算并发上限。
    /// 手机发烫是用户实测痛点——烧毁有 iOS 硬保护不会发生,但降频白忙+电池
    /// 老化是真的;并发随温度自适应:凉时全速,温热减半,严重单路,危急暂停
    /// (喂料循环每完成一张读一次当前状态,critical 时睡 5 秒冷却,自动续跑)。
    /// 轮询而非通知:任务完成粒度(秒级)足够反应,免去跨线程观察者管理
    nonisolated static func thermalLimit(base: Int) -> Int {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return base
        case .fair: return max(1, base / 2)
        case .serious: return 1
        case .critical: return 0
        @unknown default: return base
        }
    }

    /// 第七十三批·温热不减速档(快扫与照片富集共用):用户授权(2026-10-26)
    /// 「轻微发热无妨」——快扫实测 4 路 76%/约 40 分钟;富集实测 4 路一小时仅
    /// 三分之一(3,910/13,548,分段计时 OCR 551ms 为大头,机身被快扫烤到 fair
    /// 后减半雪上加霜)。fair(温热)不再减半保全速,serious 压到 2 路,
    /// critical 仍暂停——「温热可忍、过热必停」的授权口径。其余相位
    /// (视频/人脸)沿用 thermalLimit(温热减半)不变
    nonisolated static func thermalLimitBoosted(base: Int) -> Int {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal, .fair: return base
        case .serious: return min(2, base)
        case .critical: return 0
        @unknown default: return base
        }
    }

    /// 视频记账互斥锁:视频 2 路并发后,两个 detached 任务对同一 UserDefaults
    /// key 的「读→改→写」会互相覆盖(后写吃掉先写)——丢 vidFrameCfg 则改抽帧
    /// 数后该视频不重建;丢 vidNoLabel/vidAllBlack 则回到「每轮同步反复重处理」
    /// (155 用户实测过的根因,三验 medium 实锤)。markVideoAssetFail(MainActor)
    /// 与 detached 成功清计数同用此锁互斥
    nonisolated static let vidCfgLock = NSLock()

    /// 中文语义标签(Vision+Gemma):增强中文物体查询,但每张照片多两次推理,慢 2-3 倍
    /// 已索引照片数(空态提示用)。批205(用户 2026-12-01:「打开 app 搜索页加载完模型,切换到资料库会卡」):以前是计算属性,
    /// 界面每刷一次就同步查一次库(搜索页空态读 4 次、资料库页 1 次),索引写库时主线程排在写事务后面跟着卡;
    /// 改成缓存:启动时查一次,每轮索引做完 / 取消后在后台刷新
    // 批209(用户 23:21「又多了老问题」:首次使用卡又闪出来):init 里查库时数据库还没打开,countPhotos() 返回 0,
    // 卡上 ③「开始索引」一直是没打勾,直到这一轮同步做完。-1 = 还不知道(数据库没开 / 没查过),界面按「已索引」处理;
    // bootstrap() 里 open() 之后立刻刷新一次
    @Published private(set) var indexedPhotoCount = -1

    func refreshIndexedPhotoCount() {
        let store = self.store
        Task.detached(priority: .utility) {
            let n = store.countPhotos()
            await MainActor.run { self.indexedPhotoCount = n }
        }
    }

    /// 视频索引覆盖度一行摘要(搜索页视频范围空态展示)
    var videoCoverageSummary: String? {
        guard photo.isAuthorized, let stats = try? store.videoFrameStats() else { return nil }
        let total = photo.totalVideoCount()
        return "视频帧已索引 \(stats.videos) / 相册共 \(total) 部;改抽帧数后同步会自动重索引"
    }

    var chineseLabels: Bool {
        get { UserDefaults.standard.object(forKey: "chineseLabels") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "chineseLabels") }
    }

    private var processedLocal = 0
    private var rerunPending = false

    private let store: VectorStore
    private let models: ModelManager
    private let photo: PhotoLibraryService
    private let imports: ImportLibrary
    private var task: Task<Void, Never>?

    init(store: VectorStore, models: ModelManager, photo: PhotoLibraryService, imports: ImportLibrary) {
        self.store = store
        self.models = models
        self.photo = photo
        self.imports = imports
        // 批205 想在这里查一次「已索引照片数」,批209 改掉:这时数据库还没打开(bootstrap() 才 open),查出来是 0
        // 第七十五批:退后台=协作暂停,回前台自动续跑。8 路 CPU 洪流会把
        // didEnterBackground 的系统框架观察者饿死(主线程 NSOperation
        // waitUntilFinished >10s → 0x8BADF00D 场景看门狗杀)。
        // 第七十七批(根治):didEnterBackground 再取消输在观察者排队顺序上
        // ——通知按注册顺序同步投递,系统观察者排前面,主线程在它内部就堵死,
        // 我们的取消排后面永远轮不到(225/226 装机 19:54 同签名崩溃实锤)。
        // 触发提前到 willResignActive(离开前台的瞬间,主线程还健康、看门狗
        // 窗口未开):立即取消,Worker 秒级排空,真正进后台时 CPU 已闲。
        // 代价:下拉通知中心等短暂失活也会暂停→恢复一次(断点精确续,损失秒级)
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRunning, !self.backgroundPaused else { return }
                DiagLog.shared.event("resign: 取消索引 在途OCR=\(Self.ocrInFlight) 在途嵌入或标签=\(Self.embedInFlight)")
                // 批80(五连崩同签名真根因):不申请后台主张,进后台瞬间
                // 神经引擎服务被系统暂停——在途 Vision/CoreML 调用(不可中断)
                // 整体冻结(229 崩溃 CPU 统计 0.017s/0% 实锤),主线程的进
                // 后台系统观察者等一个永远不来的完成 → 10s 场景看门狗杀。
                // 并发数从来不是变量(4/5/8 路同死法,只是冻住的线程数不同)。
                // 主张给 ~30s:服务保持活 → 在途调用秒级排空 → 观察者解锁;
                // 到期回调兜底取消,优雅挂起而非被杀
                if self.bgTask == .invalid {
                    self.bgTask = UIApplication.shared.beginBackgroundTask(withName: "index-drain") { [weak self] in
                        // Apple 契约:到期回调必须自行结束任务——主线程可能正忙,
                        // 依赖异步链的释放不可靠(验收 medium);同步 end + 异步取消
                        DiagLog.shared.event("bgTask到期:同步end+cancel 在途OCR=\(Self.ocrInFlight)")
                        let id = self?.bgTask ?? .invalid
                        if id != .invalid {
                            self?.bgTask = .invalid
                            UIApplication.shared.endBackgroundTask(id)
                        }
                        Task { @MainActor in self?.task?.cancel() }
                    }
                }
                self.task?.cancel()
                self.backgroundPaused = true
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                DiagLog.shared.event("didEnterBackground")
                self.inBackground = true
                // willResignActive 通常已取消过;兜底再打一次(幂等,防
                // 直通后台路径漏触发)
                if self.isRunning {
                    self.task?.cancel()
                    self.backgroundPaused = true
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                DiagLog.shared.event("willEnterForeground")
                self.inBackground = false
                if self.bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(self.bgTask)
                    self.bgTask = .invalid
                }
                guard self.backgroundPaused else { return }
                self.backgroundPaused = false
                // 批76:续跑轮本身就含文件/增量同步,顺带消费暂停期间积压的
                // 补跑标记,免得续跑结束再来一轮冗余增量(验收 low)
                self.rerunPending = false
                self.startRun(full: false)   // 增量:剩余照片靠 -1 标记可见
            }
        }
        // 短暂失活(未真正进后台)的即时恢复:下拉通知中心/控制中心收起后
        // 立刻续跑,不等 willEnterForeground(那条只在真后台返回时触发)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.inBackground, self.backgroundPaused else { return }
                DiagLog.shared.event("didBecomeActive 即时续跑")
                if self.bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(self.bgTask)
                    self.bgTask = .invalid
                }
                self.backgroundPaused = false
                self.rerunPending = false
                self.startRun(full: false)
            }
        }
    }

    /// 批75:进度条统一视图——快扫相位用自己的 x/y 计数。此前进度条只认
    /// 照片/视频相位的 processed/total,快扫 20+ 分钟里条纹丝不动(装机点名)
    var progressDone: Int {
        switch phase {
        case .fastScan: return fastScanDone
        case .tiles: return tileDone
        default: return processed
        }
    }
    var progressTotal: Int {
        switch phase {
        case .fastScan: return fastScanTotal
        case .tiles: return tileTotal
        default: return total
        }
    }

    var phaseText: String {
        switch phase {
        case .idle: return backgroundPaused ? "后台已暂停,回到前台自动继续" : "未开始"
        case .waitingModel: return "等待模型加载…"
        case .fastScan:
            return "快扫 \(fastScanDone)/\(fastScanTotal) · \(indexConcurrency)路(已可搜)" + (stageNote.isEmpty ? "" : " · \(stageNote)")
        case .photos: return "正在索引照片 · \(indexConcurrency)路" + (stageNote.isEmpty ? "" : " · \(stageNote)")
        case .videos: return "正在索引视频 · 2路" + (stageNote.isEmpty ? "" : " · \(stageNote)")
        case .faces: return "正在补人脸数据 · 2路" + (stageNote.isEmpty ? "" : " · \(stageNote)")
        // 批164:同步开头的准备工作挪到后台后,这段(≤1 秒)界面真的渲染得出来了,
        // 带上阶段备注(「正在索引文件 · 正在核对相册」),别说成只在索引文件
        // 批207(用户:「一直有一个索引,每次启动都有」):这一段是核对相册 + 按需加载图像模型,不是在索引文件——说清楚
        case .files: return "正在准备同步" + (stageNote.isEmpty ? "" : " · \(stageNote)")
        case .speech: return "正在转写视频语音"
        // 批170:给截图算分块向量(语义:多词的截图复核用);升级后第一次是一轮较长的后台补算
        case .tiles:
            return "截图分块 \(tileDone)/\(tileTotal) · \(indexConcurrency)路" + (stageNote.isEmpty ? "" : " · \(stageNote)")
        case .done: return "索引完成"
        case .failed(let m): return "失败:\(m)"
        }
    }

    // MARK: - 入口

    func startAutoSyncIfAuthorized() {
        guard photo.isAuthorized else { return }
        // 批77:首索引用户门控——第一次全库索引开始前,一切自动同步静默
        // (App 启动/模型变更通知都不开跑),唯一入口=资料库三步卡的
        // 「开始索引」。已有索引的设备(升级用户)不受影响,自动增量照旧。
        // 2.0 更新理由:原文是「装完①就自动用标准向量开跑,用户想先装③
        // so400m 的窗口被吞,切换=全部重嵌」。2.0 已无标准模型,但两个模型包
        // 仍可能只装了基础包——那时自动开跑会建出没有视觉向量的索引,门控照留
        let firstStarted = UserDefaults.standard.bool(forKey: "firstIndexStarted")
        guard firstStarted || store.countPhotos() > 0 else { return }
        runIncremental()
    }

    func runIncremental() {
        startRun(full: false)
    }

    func rebuildAll() {
        startRun(full: true)
    }

    func cancel() {
        task?.cancel()
        task = nil
        UIApplication.shared.isIdleTimerDisabled = false
        refreshIndexedPhotoCount()   // 批205:取消后已索引的照片数也要对
    }

    private func startRun(full: Bool) {
        guard !isRunning else {
            // 已有任务在跑:记一笔,本轮结束自动补跑(治「导入第二轮文件一直待索引」)
            rerunPending = true
            // 批83:被挡必须可见——232 悬死时回前台续跑全被这里无声吞掉,
            // diag 里 willEnterForeground 后没有任何 startRun 才靠推理定位
            DiagLog.shared.event("startRun被挡:已有任务在跑 phase=\(phase)")
            return
        }
        // 批76:全量重建的 -1 标记提前到任务启动瞬间(原在照片同步开头)——
        // 关掉「启动~markAll 之间被后台暂停,回前台降级增量丢重建意图」的
        // 窗口(waitingModel 最长 120 秒,验收 medium);标记幂等,失败时
        // 同步内 forceAll 路径仍以 known=∅ 全量兜底
        if full { try? store.markAllPhotosForEnrichment() }
        DiagLog.shared.event("startRun full=\(full) 并发=\(indexConcurrency)")
        // 批77:任何一轮任务启动即记「首索引已开始」,自动同步从此放行
        UserDefaults.standard.set(true, forKey: "firstIndexStarted")
        isRunning = true
        processed = 0
        processedLocal = 0
        total = 0
        errorCount = 0
        firstErrorMessage = nil
        fastScanDone = 0
        fastScanTotal = 0
        tileDone = 0
        tileTotal = 0
        pendingTiles = []
        stageNote = ""
        phase = models.bothReady ? .photos : .waitingModel
        // 重建期间禁止自动锁屏:保持前台+插电即可连续索引(iOS 后台会冻结 App)
        UIApplication.shared.isIdleTimerDisabled = true
        let errors = FirstErrorBox()
        task = Task { [full, errors] in
            await self.run(full: full, errors: errors)
            self.isRunning = false
            self.task = nil
            UIApplication.shared.isIdleTimerDisabled = false
            // 批80:后台排空完毕即释放主张(后台额度有限,不白占)
            if self.bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(self.bgTask)
                self.bgTask = .invalid
            }
            // 跑完后若期间有新导入排队,立刻补跑一轮(文件秒级变「已索引」)。
            // 批75:后台暂停触发的取消不补跑——后台重启索引=再送看门狗,
            // 留给回前台的 willEnterForeground 续跑
            if self.rerunPending, !self.backgroundPaused {
                self.rerunPending = false
                self.startRun(full: false)
            }
        }
    }

    private func run(full: Bool, errors: FirstErrorBox) async {
        do {
            let ready = await models.waitReady()
            guard ready else {
                // 批76:后台暂停触发的取消不误报「模型未就绪」(waitReady 在
                // 取消时返回 false,验收 medium);文案同时改成指路第②步
                if Task.isCancelled {
                    phase = .idle
                } else {
                    phase = .failed("先完成「首次使用」第②步:设置 → 模型在线更新,装好基础模型包与图像模型(so400m)")
                }
                return
            }
            // 全量重建不再先清空旧索引:全量覆盖更新,搜索全程不断档
            // (结束时按现有相册清单自动清理已删除照片的旧行)
            // 文件量级小(几十个)先跑完,用户立刻能看到「已索引」;相册大批量随后
            try await syncImportedFiles()
            try await syncPhotoLibrary(forceAll: full, errors: errors)
            // 语音转写(开关制)放最尾:核心索引不被数小时的转写挡道
            try await syncSpeechTranscripts(errors: errors)
            try await prebuildLabelVocab()   // 批83:可中断——取消/超时不再悬死收尾
            // 批170:截图分块放整个一轮的最末尾——升级后第一次是较长的后台补算,不挡前面的活;
            // 中断可续(没写记账行的截图下一轮再来)
            try await syncScreenshotTiles(errors: errors)

            lastSyncAt = Date()
            DiagLog.shared.event("完成: 处理\(processedLocal) 错\(errorCount)")
            refreshIndexedPhotoCount()   // 批205:索引做完再刷新已索引照片数
            phase = .done
        } catch is CancellationError {
            phase = .idle
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// 把库内去重标签全部嵌入词向量表(语义路由用),量级几百条、一次性
    /// 第八十三批:改可中断轮询。原实现 `await Task.detached{...}.value` 是
    /// 非结构化等待——不吃父任务取消;嵌入调用被后台神经服务冻结则永不
    /// 返回 → run() 悬死在收尾段,isRunning 永不归零 → startRun 全被
    /// guard 挡死、回前台续跑不再发生,UI 卡「正在索引照片 2018/2018」+
    /// 停止无效(232 装机实锤,按人物归组重启神经服务才碰巧解冻)。
    /// 子任务照旧 detached(推理必须离主线程,防看门狗),完成信号走
    /// Counter 盒:主循环每 200ms 醒一次(Task.sleep 吃取消),父取消
    /// 立即抛中止;180s 超时放弃(词表只是首次搜索的提速优化,缺了由
    /// 懒加载兜底、下轮完成时补建)。冻结子任务成僵尸不占闸不计数,
    /// saveLabelVec 幂等,无害。
    private func prebuildLabelVocab() async throws {
        guard !Task.isCancelled else { throw CancellationError() }
        guard let gemma = models.gemma,
              let labels = try? store.allDistinctLabels(), !labels.isEmpty else { return }
        let known = Set(((try? store.labelVocab()) ?? []).map { $0.label })
        let missing = Array(labels.prefix(2000).filter { !known.contains($0) })
        guard !missing.isEmpty else { return }
        let done = Counter()
        Task.detached(priority: .utility) { [store, done] in
            for label in missing {
                guard let v = try? gemma.embedDocument(label) else { continue }
                try? store.saveLabelVec(label, vec: v)
                try? await Task.sleep(nanoseconds: 2_000_000)   // 每 2ms 让路,防持续满载
            }
            done.add(1)
        }
        let deadline = CFAbsoluteTimeGetCurrent() + 180
        while done.value == 0 {
            if Task.isCancelled { throw CancellationError() }
            if CFAbsoluteTimeGetCurrent() > deadline {
                DiagLog.shared.event("标签词表构建超时放弃(疑似冻结) missing=\(missing.count)")
                return
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    // MARK: - 相册

    /// 同步开头的准备结果(批164:后台线程算好,交回主线程)
    struct LibrarySyncPlan {
        let newPhotos: [PHAsset]
        let newVideos: [PHAsset]
        let faceBackfill: [PHAsset]
        /// 批170:已索引、系统标记为截图、却还没有分块记录的照片(存量补算名单)
        let tileBackfill: [PHAsset]
    }

    /// 同步开头的准备工作(批164 起在后台线程里跑):换模型检测、算出哪些照片 / 视频
    /// 要处理(已索引的跳过,各路自愈把缺数据的放回待处理)、人脸补全名单、枚举相册、
    /// 清掉已删除资产的旧行。只碰数据库(VectorStore 内部串行队列,任意线程可调)、
    /// 系统相册与 UserDefaults,不碰主线程状态——主线程的值(videoFrames、有没有
    /// 人脸模型)由调用方读好传进来
    /// 批207:同步计划日志里新内容的拍摄日期
    nonisolated private static let planDateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    nonisolated private static func planLibrarySync(
        store: VectorStore, photo: PhotoLibraryService,
        forceAll: Bool, hasFaceEmbedder: Bool, videoFrames: Int
    ) throws -> LibrarySyncPlan {
        let fetch = photo.fetchAllAssets()
        if forceAll {
            // 全量重建 = 给失败黑名单一次重试机会(iCloud 重新下载/网络恢复后)
            UserDefaults.standard.removeObject(forKey: "vidAssetFail")
            UserDefaults.standard.removeObject(forKey: "vidAssetFailCnt")
            UserDefaults.standard.removeObject(forKey: "vidNoLabel")
            // 语音转写:只清失败记账,不清 speechDone(已转写文本独立有效,
            // 全量重建把几小时转写重跑一遍纯属浪费)
            UserDefaults.standard.removeObject(forKey: "speechFail")
            UserDefaults.standard.removeObject(forKey: "speechFailCnt")
            // (-1 全库标记已在 startRun(full:) 启动瞬间打过,批76上移;
            // 此处不再重复——幂等但多余)
        }
        // 图像模型更换检测(so400m 等在线升级):模型加载时记下当前维度
        // (ModelManager 写 clipModelDim),与库内向量维度不一致 = 换过嵌入模型,
        // 旧向量点积无意义——清空 clip 向量(OCR/标签/人脸保留),本轮全量重嵌
        if let wantDim = UserDefaults.standard.object(forKey: "clipModelDim") as? Int,
           store.clipVectorDim() > 0, store.clipVectorDim() != wantDim {
            try store.wipeClipVectors()
        }
        // 批170:分块算法版本变了(块数 / 取图上限 / 降采样 / 空白判定改过)= 旧块向量与线表不可比,
        // 清掉全部块行——下一轮的截图分块相位按「没有记账行」全量重算。首次装到这一版时表里
        // 本来就没有块行,这一步等于空操作
        if UserDefaults.standard.integer(forKey: "tileAlgoVersion") != TileGeometry.algoVersion {
            try store.removeAllPhotoTiles()
            UserDefaults.standard.set(TileGeometry.algoVersion, forKey: "tileAlgoVersion")
        }
        // 人脸模型更换检测:模型加载时记下指纹(faceModelSize,如 mbf→r50 升级),
        // 与库内已嵌指纹不一致 = 换过嵌入模型,旧向量空间不通用——清空重嵌
        let faceWant = UserDefaults.standard.integer(forKey: "faceModelSize")
        let faceIndexed = UserDefaults.standard.integer(forKey: "faceIndexedSize")
        if faceWant > 0, faceWant != faceIndexed {
            if store.faceStats().faces > 0 { try store.wipeFaceVectors() }
            UserDefaults.standard.set(faceWant, forKey: "faceIndexedSize")
        }
        // 全量重建:所有照片视为新照片全量覆盖;增量同步:跳过已索引。
        // 「已索引」只认 clip 向量行本身——标签/人脸行不算数,否则换模型
        // 清空向量后照片仍被当成已索引,一张都不会重建
        var known = forceAll ? Set<String>() : try store.refKeysWithClipVectors()
        // 增量自动补全:有快扫标记(frame_index=-1)或缺 OCR 原文的照片视为
        // 待补(原位覆盖),跑多少存多少、中断可续,无需全量重建(第七十四批
        // 扩判据:无字照片有 "" 占位行,不会反复补;标记行覆盖后自动消除)
        if !forceAll {
            for key in try store.photoRefKeysNeedingEnrichment() { known.remove(key) }
            // 抽帧数变更:视频记录了「处理时用的抽帧数」,设置真变了才重处理。
            // 不能直接比帧行数——部分帧黑(114 起跳过)后行数天然小于设置值,
            // 直接比会无限重跑(2026-10-11 用户实测 25 部视频反复索引)
            if let cfg = UserDefaults.standard.dictionary(forKey: "vidFrameCfg") as? [String: Int],
               let stats = try? store.videoFrameStats(), stats.videos > 0 {
                for key in stats.perVideo.keys {
                    if let used = cfg[key], used != videoFrames { known.remove(key) }
                }
            }
            // 帧OCR自愈:有帧向量但缺 OCR 行的视频原位重处理一次
            // (无文字视频写 "" 占位行,不会循环)
            if let missing = try? store.videoRefKeysMissingOCR(), !missing.isEmpty {
                known.subtract(missing)
            }
            // 帧标签自愈:有帧向量但缺标签行的视频原位重处理一次
            // (标签是视频侧唯一可靠召回通道,2026-10-11 马尔代夫抖音噪声实锤后补)
            // ⚠️ vidNoLabel 里的跳过:整部视频所有帧 Vision 分类置信度都 <0.3
            // (暗光/抽象内容)的视频永远写不出标签行,不跳过=每轮自愈无限重跑
            // (155 用户实测「永远有 6 个视频一直可以索引」的根因之一)
            if let frameStats = try? store.videoFrameStats(), frameStats.videos > 0,
               let labelRefs = try? store.refKeys(kinds: [.videoFrameLabel]) {
                let noLabel = Set(UserDefaults.standard.stringArray(forKey: "vidNoLabel") ?? [])
                for key in frameStats.perVideo.keys
                where !labelRefs.contains(key) && !noLabel.contains(key) {
                    known.remove(key)
                }
            }
        }
        // 批183(用户 2026-11-30「好的按你主意做」):入库闸门放宽(质量分 0.35→0.25、偏转 45°→60°,见 FaceGatePolicy)
        // 后的一次性补检。取证(3 (43)):牌上写有人的照片 5037 张里 3469 张一张脸都没存,其中过了姿态关的脸
        // 有一半以上是被质量分挡掉的。做法:把「已记账、库里没脸、牌上有人或带用户标签」的照片清掉 face_done 记账,
        // 下面 missingFaces 就把它们卷进人脸补全队列(轻量管线,可中断可续;装机估算 3469 张 × ~0.2 秒 ≈ 12 分钟)。
        // 只在闸门版本变化时做一次(全量重建不做);清掉后仍检测不到脸的会重新记账、不再被卷进来
        if FaceGatePolicy.backfillDue(
            doneVersion: UserDefaults.standard.string(forKey: FaceGatePolicy.backfillVersionKey),
            forceAll: forceAll, hasFaceEmbedder: hasFaceEmbedder) {
            let cleared = (try? store.resetFaceDoneForFaceless(
                personWords: Array(QueryUnderstanding.personFamily))) ?? -1
            if cleared >= 0 {
                UserDefaults.standard.set(FaceGatePolicy.version, forKey: FaceGatePolicy.backfillVersionKey)
            }
            DiagLog.shared.event(
                "人脸补检[闸门 \(FaceGatePolicy.version)] 清记账 \(max(cleared, 0)) 张(牌上有人或带名字标签、库里没脸)→ 进人脸补全队列"
                + (cleared < 0 ? ";清记账失败,下次同步重试" : ""))
        } else if forceAll, hasFaceEmbedder,
                  UserDefaults.standard.string(forKey: FaceGatePolicy.backfillVersionKey) != FaceGatePolicy.version {
            // 批193:全量重建本来就给每张照片重新检脸(富集管线无条件走 embedFaces),补检没必要再做——
            // 记上版本,免得重建完的第一次增量同步又把两千多张没脸的照片清记账重检一遍(约 1 分半)
            UserDefaults.standard.set(FaceGatePolicy.version, forKey: FaceGatePolicy.backfillVersionKey)
            DiagLog.shared.event("人脸补检[闸门 \(FaceGatePolicy.version)] 全量重建会给全部照片重新检脸,记上补检版本")
        }
        // 人脸补全:已索引但未做过人脸处理的照片(装上人脸模型后的一次性回填)。
        // 走轻量管线(只检测+嵌入,不重跑 SigLIP/OCR/标签),可中断可续;
        // 人脸模型未装时跳过——face_done 不记账,装上后下一轮同步自动开始补
        let missingFaces: Set<String> = (!forceAll && hasFaceEmbedder)
            ? try store.photoRefKeysMissingFaces() : []

        let recentlyDeleted = Self.recentlyDeletedIDs()
        // 黑屏录音类视频记账(全帧黑、无可索引内容):跳过抽帧,不再每轮同步反复扫
        let fullyBlack = Set(UserDefaults.standard.stringArray(forKey: "vidAllBlack") ?? [])
        // 视频读取/处理连续失败记账(3 次拉黑):iCloud 未下载或损坏的视频每轮同步
        // 都会被当新视频重做一遍且无声空转(132 用户实测 7 个视频每轮都索引);
        // 拉黑后跳过,「全量重建索引」会清空黑名单重试(下载/网络恢复后可恢复)
        let assetFailed = Set(UserDefaults.standard.stringArray(forKey: "vidAssetFail") ?? [])

        var libIDs = Set<String>()
        var newPhotos: [PHAsset] = []
        var newVideos: [PHAsset] = []
        var faceBackfill: [PHAsset] = []
        // 批170:已索引的截图里还没有分块记录的(系统相册自带的截图标记 photoScreenshot,建索引前
        // 就知道,不依赖 Vision 的牌);新索引的截图由相位自己从本轮名单里挑
        var tileBackfill: [PHAsset] = []
        let hasTiles = try store.refKeysWithTiles()
        fetch.enumerateObjects { asset, _, _ in
            // 「最近删除」里的照片/视频不入库:不新增索引,旧行按 stale 一并清除
            guard recentlyDeleted.contains(asset.localIdentifier) == false else { return }
            // 全黑视频:不进 libIDs(遗留行顺带清除),也不重新处理
            guard !fullyBlack.contains(asset.localIdentifier) else { return }
            // 连续失败已拉黑的视频:同全黑视频处理,不再每轮空转
            guard !assetFailed.contains(asset.localIdentifier) else { return }
            libIDs.insert(asset.localIdentifier)
            if known.contains(asset.localIdentifier) {
                // 已索引但缺人脸数据 → 人脸补全队列(轻量)
                if missingFaces.contains(asset.localIdentifier), asset.mediaType == .image {
                    faceBackfill.append(asset)
                }
                // 已索引的截图、还没有分块记录 → 分块补算队列
                if asset.mediaType == .image, asset.mediaSubtypes.contains(.photoScreenshot),
                   !hasTiles.contains(asset.localIdentifier) {
                    tileBackfill.append(asset)
                }
                return
            }
            if asset.mediaType == .image {
                newPhotos.append(asset)
            } else if asset.mediaType == .video {
                newVideos.append(asset)
            }
        }
        // 批170:.photoTile(截图分块向量)也按同一份相册清单清旧行——截图被删后块行不留
        try store.removeRefs(kinds: [.photo, .photoLabel, .userTag, .videoFrame, .videoFrameLabel, .face, .photoTile], notIn: libIDs)
        return LibrarySyncPlan(newPhotos: newPhotos, newVideos: newVideos, faceBackfill: faceBackfill,
                               tileBackfill: tileBackfill)
    }

    private func syncPhotoLibrary(forceAll: Bool = false, errors: FirstErrorBox) async throws {
        // 批164(用户:「这几个版本,第一次启动切到资料页都会卡一会才进入资料页」):
        // 同步开头的准备工作(上面那个函数)原先整段在主线程上同步跑——
        // IndexingCoordinator 是 @MainActor,await 之间全是主线程;十来次数据库
        // 查询(主线程同步等串行队列)+ 两次同步访问系统相册 + 把相册里一万多个资产
        // 逐个枚举做比对。diag 实测 16 次启动「startRun → 第一条相位」0.4~1.1 秒,
        // 这段里界面是冻住的,此刻点任何页签都要等它结束(资料库页自己的查询很轻,
        // 只扫索引)。现在挪到后台线程,主线程只收结果,准备期间界面照常响应。
        // 准备这段不做取消检查——清旧行那一步做完才算一轮完整准备,与此前「这段
        // 不可中断」等价;取消(停止 / 切后台暂停)在它回来之后立即生效
        let faceEmbedder = models.face
        let planStore = self.store
        let planPhoto = self.photo
        let hasFaceEmbedder = faceEmbedder != nil
        let videoFrames = videoFramesPerVideo
        let started = Date()
        stageNote = "正在核对相册"
        let outcome = await Task.detached(priority: .userInitiated) { () -> Result<LibrarySyncPlan, Error> in
            do {
                return .success(try Self.planLibrarySync(
                    store: planStore, photo: planPhoto, forceAll: forceAll,
                    hasFaceEmbedder: hasFaceEmbedder, videoFrames: videoFrames))
            } catch {
                return .failure(error)
            }
        }.value
        stageNote = ""
        let plan = try outcome.get()
        DiagLog.shared.event(String(format: "同步准备 %.0fms(后台线程)", Date().timeIntervalSince(started) * 1000))
        try Task.checkCancellation()
        let newPhotos = plan.newPhotos
        let newVideos = plan.newVideos
        let faceBackfill = plan.faceBackfill
        // 批170:本轮要算分块的截图 = 存量补算名单 + 本轮新索引的照片里系统标记为截图的。
        // 相位在 run() 最末尾跑,那时新截图的整图向量已落库
        pendingTiles = plan.tileBackfill + newPhotos.filter { $0.mediaSubtypes.contains(.photoScreenshot) }

        total += newPhotos.count + newVideos.count + faceBackfill.count
        // 批158:图像塔按需加载——真有新照片 / 视频要嵌时才挂上(2GB,冷启动「打开模型」
        // 13 秒;「处理 0」的那几轮同步就不必等它)。挂不上(没装 / 这次进程里挂失败)
        // 下面快扫、视频、富集各段照旧按 imageTowerReady 跳过,下一轮同步再试
        // 批207:新内容很少时记一行是什么(他日志里每次启动都正好 1 张新截图,要能看出是什么)
        if !newPhotos.isEmpty || !newVideos.isEmpty {
            let n = newPhotos.count + newVideos.count
            if n <= 10 {
                DiagLog.shared.event("同步计划: 新照片 \(newPhotos.count) 张、新视频 \(newVideos.count) 部——"
                    + (newPhotos.map { "\(String($0.localIdentifier.prefix(8))) \(Self.planDateFmt.string(from: $0.creationDate ?? .distantPast))\($0.mediaSubtypes.contains(.photoScreenshot) ? " 截图" : "")" }
                        + newVideos.map { "\(String($0.localIdentifier.prefix(8))) \(Self.planDateFmt.string(from: $0.creationDate ?? .distantPast)) 视频" }).joined(separator: " | "))
            }
            // 批209(用户 23:21「卡还在卡」):新内容很少时晚 10 秒再挂图像模型——那 12 秒的加载把磁盘和 CPU 占满,
            // 用户恰恰在搜索页可用之后马上切到资料库。晚 10 秒不影响什么,先把界面让出来
            if n <= 10, faceBackfill.isEmpty {
                stageNote = "新内容 \(n) 张,10 秒后处理(先把界面让给你)"
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                try Task.checkCancellation()
            }
            stageNote = "加载图像模型(要处理 \(n) 张新照片 / 视频)"
            await models.ensureImageTower()
            stageNote = ""
        }
        // 第七十批·两阶段索引:先全库快扫(640px 取图 + SigLIP 嵌入 + 颜色),
        // 单张 <0.1s、并发 4 路——1 万张约十来分钟,全部「语义可搜」;
        // OCR/标签/人脸由随后的富集(原全量管线)补齐,中途停止也不丢:
        // 快扫不写 OCR 行,「缺 OCR 自愈」下一轮自动接力(中断可续)。
        // 取图 640px 而非 2048:解码像素量降约 10 倍,嵌入只需 320——快扫的
        // 唯一职责是让向量先落库,精度活全部留给富集阶段
        if !newPhotos.isEmpty, models.imageTowerReady, let clip = models.siglip {
            // 已有 clip 向量的照片跳过快扫:中断续跑时「缺 OCR 自愈」把这批
            // 放回 newPhotos,但向量早已落库可搜——整批重嵌是纯重复劳动
            // (upsert 幂等,白费 1 万张×0.1s;三验 low)
            let scanned = (try? store.refKeysWithClipVectors()) ?? Set<String>()
            let scanList = newPhotos.filter { !scanned.contains($0.localIdentifier) }
            DiagLog.shared.event("相位:快扫 x\(scanList.count) 并发\(indexConcurrency) 热态\(ProcessInfo.processInfo.thermalState.rawValue)")
            phase = .fastScan
            fastScanDone = 0
            fastScanTotal = scanList.count
            let fstore = self.store
            let fphoto = self.photo
            var fastAbort: String? = nil
            // 快扫失败独立计数:与富集共用会把同一张取图失败记两次,20 阈值减半
            var fastFails = 0
            await withTaskGroup(of: Int.self) { group in
                var index = 0
                var inFlight = 0
                // 批81:热切换——喂料循环每次补位实时读设置(批80 的相位启动
                // 锁定值改为仅作初值);热背压快扫专用档照旧
                let base = indexConcurrency
                // 阶段启动时已 critical:先等降温再开喂,否则 limit=0 → inFlight=0
                // → 主循环不进入,整个阶段被静默跳过(验收 medium 实锤)
                var limit = Self.thermalLimitBoosted(base: indexConcurrency)
                while limit == 0, !Task.isCancelled {
                    stageNote = "过热暂停,冷却后继续"
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    limit = Self.thermalLimitBoosted(base: indexConcurrency)
                }
                stageNote = ""
                while inFlight < limit, index < scanList.count, !Task.isCancelled {
                    let asset = scanList[index]; index += 1; inFlight += 1
                    group.addTask { await Self.fastScanWork(
                        asset: asset, photo: fphoto, store: fstore, clip: clip, errors: errors) }
                }
                while inFlight > 0 {
                    let fails = await group.next() ?? 0
                    inFlight -= 1
                    errorCount += fails
                    fastFails += fails
                    fastScanDone += 1
                    if fails > 0, firstErrorMessage == nil {
                        firstErrorMessage = errors.get()
                    }
                    if fastFails >= 20, let msg = errors.get() {
                        fastAbort = "快扫连续失败已停止:\(msg)"
                        break
                    }
                    if Task.isCancelled { break }
                    while Self.thermalLimitBoosted(base: indexConcurrency) == 0, !Task.isCancelled {
                        stageNote = "过热暂停,冷却后继续"
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                    }
                    stageNote = ""   // 恢复即清提示,不留过期文案
                    limit = Self.thermalLimitBoosted(base: indexConcurrency)
                    while inFlight < limit, index < scanList.count, !Task.isCancelled {
                        let asset = scanList[index]; index += 1; inFlight += 1
                        group.addTask { await Self.fastScanWork(
                            asset: asset, photo: fphoto, store: fstore, clip: clip, errors: errors) }
                    }
                }
            }
            // 快扫阈值触顶不整轮抛错:同一批照片富集会重试并按自己的阈值判停,
            // 视频相位也不被照片取图失败连坐。无条件覆写 firstErrorMessage:
            // fastAbort 内嵌的就是 errors.get() 的首个错误(FirstErrorBox 只存
            // 首错),「?? 兜底」是死代码——首个失败早已把 firstErrorMessage 占住,
            // 停止文案永远浮不出来(复验收 low 实锤)
            if let fastAbort { firstErrorMessage = fastAbort }
            try Task.checkCancellation()
        }
        // 视频量级小先处理:几分钟后即可被「视频」范围搜到,不必等全部照片。
        // 第七十批:串行→2 路并发——抽帧/解码(CPU)与嵌入/OCR(ANE/Vision)
        // 错峰重叠,视频段约快一倍
        DiagLog.shared.event("相位:视频")
        phase = .videos
        await withTaskGroup(of: Int.self) { group in
            var index = 0
            var inFlight = 0
            let base = 2
            // 阶段启动已 critical:先等降温(同快扫,防整段静默跳过)
            var limit = Self.thermalLimit(base: base)
            // 空清单不等待:无事可做的增量同步不该在 critical 时空等数分钟
            // (快扫/人脸两处在各自非空 if 内,天然有护栏;复验收 low)
            if !newVideos.isEmpty {
                while limit == 0, !Task.isCancelled {
                    stageNote = "过热暂停,冷却后继续"
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    limit = Self.thermalLimit(base: base)
                }
                stageNote = ""
            }
            while inFlight < limit, index < newVideos.count, !Task.isCancelled {
                let asset = newVideos[index]; index += 1; inFlight += 1
                group.addTask { await self.embedVideo(asset, errors: errors); return 0 }
            }
            while inFlight > 0 {
                _ = await group.next()
                inFlight -= 1
                processedLocal += 1
                processed = processedLocal
                if Task.isCancelled { break }
                while Self.thermalLimit(base: base) == 0, !Task.isCancelled {
                    stageNote = "过热暂停,冷却后继续"
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
                stageNote = ""   // 恢复即清提示
                limit = Self.thermalLimit(base: base)
                while inFlight < limit, index < newVideos.count, !Task.isCancelled {
                    let asset = newVideos[index]; index += 1; inFlight += 1
                    group.addTask { await self.embedVideo(asset, errors: errors); return 0 }
                }
            }
        }
        try Task.checkCancellation()   // 取消后不再进人脸/照片相位(旧串行每部前的同款断点)
        // 人脸补全先于新照片:人物归组数据尽早可用,且与照片全量嵌入互不阻塞
        if !faceBackfill.isEmpty, let faceEmbedder {
            phase = .faces
            let fstore = self.store
            let fphoto = self.photo
            var faceAbort: String? = nil
            // 人脸失败独立计数(与快扫/富集同规,阈值不被前面相位预支)
            var faceFails = 0
            await withTaskGroup(of: Int.self) { group in
                var index = 0
                var inFlight = 0
                let base = 2
                // 热背压同规(验收:人脸相位独缺背压=策略自相矛盾)
                var limit = Self.thermalLimit(base: base)
                while limit == 0, !Task.isCancelled {
                    stageNote = "过热暂停,冷却后继续"
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    limit = Self.thermalLimit(base: base)
                }
                stageNote = ""
                while inFlight < limit, index < faceBackfill.count, !Task.isCancelled {
                    let asset = faceBackfill[index]; index += 1; inFlight += 1
                    group.addTask { await Self.faceOnlyWork(
                        asset: asset, photo: fphoto, store: fstore, face: faceEmbedder, errors: errors) }
                }
                while inFlight > 0 {
                    let fails = await group.next() ?? 0
                    inFlight -= 1
                    errorCount += fails
                    faceFails += fails
                    processedLocal += 1
                    if processedLocal % 5 == 0 { processed = processedLocal }
                    if fails > 0, firstErrorMessage == nil {
                        firstErrorMessage = errors.get()
                    }
                    if faceFails >= 20, let msg = errors.get() {
                        faceAbort = "人脸补全连续失败已停止:\(msg)"
                        break
                    }
                    if Task.isCancelled { break }
                    while Self.thermalLimit(base: base) == 0, !Task.isCancelled {
                        stageNote = "过热暂停,冷却后继续"
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                    }
                    stageNote = ""
                    limit = Self.thermalLimit(base: base)
                    while inFlight < limit, index < faceBackfill.count, !Task.isCancelled {
                        let asset = faceBackfill[index]; index += 1; inFlight += 1
                        group.addTask { await Self.faceOnlyWork(
                            asset: asset, photo: fphoto, store: fstore, face: faceEmbedder, errors: errors) }
                    }
                }
            }
            if let faceAbort { throw MSError(faceAbort) }
        }
        DiagLog.shared.event("相位:照片富集 并发\(indexConcurrency) 热态\(ProcessInfo.processInfo.thermalState.rawValue)")
        phase = .photos
        // 第七十批:并发 2→4(OCR/Vision 吃 CPU+GPU,嵌入走 ANE,错峰重叠),
        // 并挂分段计时——每 50 张把「取图/OCR/嵌入/标签/人脸 毫秒均摊」
        // 刷进相位文案,装机实测提速有账可对
        let useLabels = chineseLabels
        // 批157:SigLIP 文本塔先就绪、图像塔随后才挂上——要嵌图的地方只认 imageTowerReady
        let clip = models.imageTowerReady ? models.siglip : nil
        let gemma = models.gemma
        let face = models.face
        let store = self.store
        let photo = self.photo
        let timing = StageTiming()
        var abortReason: String? = nil
        // 富集失败独立计数:与快扫共用会把同一张取图失败记两次,20 阈值减半
        var photoFails = 0
        await withTaskGroup(of: Int.self) { group in
            var index = 0
            var inFlight = 0
            // 批81:热切换——补位循环实时读设置,改动立即生效;批80 的
            // 「下一轮生效」限制取消
            let base = indexConcurrency
            // 阶段启动已 critical:先等降温(同快扫,防整段静默跳过)
            var limit = Self.thermalLimitBoosted(base: indexConcurrency)
            // 空清单不等待(同视频组,复验收 low)
            if !newPhotos.isEmpty {
                while limit == 0, !Task.isCancelled {
                    stageNote = "过热暂停,冷却后继续"
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    limit = Self.thermalLimitBoosted(base: indexConcurrency)
                }
                stageNote = ""
            }
            while inFlight < limit, index < newPhotos.count, !Task.isCancelled {
                let asset = newPhotos[index]; index += 1; inFlight += 1
                group.addTask { await Self.embedPhotoWork(
                    asset: asset, photo: photo, store: store,
                    clip: clip, gemma: gemma, face: face, useLabels: useLabels,
                    errors: errors, timing: timing) }
            }
            while inFlight > 0 {
                let fails = await group.next() ?? 0
                inFlight -= 1
                errorCount += fails
                photoFails += fails
                processedLocal += 1
                if processedLocal % 5 == 0 { processed = processedLocal }
                // 只按成功张计均摊:失败张已累计的部分段耗时(如取图)随失败
                // 张一起丢弃,显示略偏保守而非失真(四验 low 修正注释前提)
                if fails == 0 {
                    let (n, sum) = timing.tick()
                    if n % 50 == 0 { stageNote = sum }
                }
                if fails > 0, firstErrorMessage == nil {
                    firstErrorMessage = errors.get()
                }
                // 连续失败 20 张 = 系统性故障,不再排新任务(在组外统一抛错停止)
                if photoFails >= 20, let msg = errors.get() {
                    abortReason = "连续处理失败已停止:\(msg)"
                    break
                }
                if Task.isCancelled { break }
                // 只在真暂停过才清:无条件清会把同一迭代上面 n%50 刚写的计时
                // 摘要立即抹掉(复验收 medium,分段计时从此不可见)
                var overheated = false
                while Self.thermalLimitBoosted(base: indexConcurrency) == 0, !Task.isCancelled {
                    stageNote = "过热暂停,冷却后继续"
                    overheated = true
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
                if overheated { stageNote = "" }
                limit = Self.thermalLimitBoosted(base: indexConcurrency)
                while inFlight < limit, index < newPhotos.count, !Task.isCancelled {
                    let asset = newPhotos[index]; index += 1; inFlight += 1
                    group.addTask { await Self.embedPhotoWork(
                        asset: asset, photo: photo, store: store,
                        clip: clip, gemma: gemma, face: face, useLabels: useLabels,
                        errors: errors, timing: timing) }
                }
            }
        }
        if let abortReason { throw MSError(abortReason) }
        try Task.checkCancellation()   // 「停止」从这里立即生效
        processed = processedLocal
    }

    // MARK: - 截图分块(批170)

    /// 给截图算 3×3 分块向量并落库(语义:多词的截图复核用,规则与线见 TileRule)。
    /// 用户 2026-11-29 在「搜索时后台验 + 记住」(A)与「建索引时预算」(B)里选了 B:搜索零延迟、
    /// 第一次搜索就对;代价是升级后第一次是一轮较长的后台补算(每块嵌图约 0.17 秒,一张截图
    /// 非空白块 5~9 块)。放在一轮同步的最末尾,不挡照片 / 视频 / 语音转写;中断可续——
    /// 没写记账行(-1)的截图下一轮再来;只给已有整图向量的截图算(没有向量的进不了搜索结果);
    /// 已经有记账行的不重算(「全量重建」不触发整轮重算)。热背压用 thermalLimitBoosted
    /// (与快扫 / 富集同档:用户授权「轻微发热无妨,过热必停」)。失败连续 20 张 = 系统性故障,
    /// 整轮抛错停止(与其它相位同规)
    private func syncScreenshotTiles(errors: FirstErrorBox) async throws {
        guard !pendingTiles.isEmpty else { return }
        let indexed = (try? store.refKeysWithClipVectors()) ?? []
        let hasTiles = (try? store.refKeysWithTiles()) ?? []
        // 批207:App 自身的截图不进画面通道(批173),给它们算分块是白算——跳过。用户 2026-12-01 21:53
        //「一直有一个索引,每次启动都有」:他每次启动前都刚截了 App 的图,日志里每轮都是这一张截图在算分块
        let appSelf = store.appSelfRefs()
        if !appSelf.isEmpty, !pendingTiles.isEmpty {
            let skipped = pendingTiles.filter { appSelf.contains($0.localIdentifier) }.count
            if skipped > 0 {
                DiagLog.shared.event("相位:截图分块 App 自身的截图 \(skipped) 张不算(它们不进画面通道)")
            }
        }
        var seen = Set<String>()
        let pending = pendingTiles.filter { asset in
            let id = asset.localIdentifier
            guard indexed.contains(id), !hasTiles.contains(id), !seen.contains(id), !appSelf.contains(id) else { return false }
            seen.insert(id)
            return true
        }
        pendingTiles = []
        guard !pending.isEmpty else {
            DiagLog.shared.event("相位:截图分块 无待算")
            return
        }
        // 图像塔按需挂(批158):处理 0 的那一轮同步本来不挂它,这里真有活要嵌才挂
        if !models.imageTowerReady {
            stageNote = "正在加载图像模型"
            let ok = await models.ensureImageTower()
            stageNote = ""
            guard ok else {
                DiagLog.shared.event("相位:截图分块 图像塔未就绪,本轮跳过 \(pending.count) 张")
                return
            }
        }
        guard let clip = models.siglip else { return }
        let dim = store.clipVectorDim()
        guard dim > 0 else {
            DiagLog.shared.event("相位:截图分块 库里没有 clip 向量维度,本轮跳过")
            return
        }
        let started = Date()
        DiagLog.shared.event("相位:截图分块 x\(pending.count) 并发\(indexConcurrency) 热态\(ProcessInfo.processInfo.thermalState.rawValue)")
        phase = .tiles
        tileDone = 0
        tileTotal = pending.count
        let tstore = self.store
        let tphoto = self.photo
        var tileAbort: String? = nil
        var tileFails = 0
        var tilesStored = 0
        await withTaskGroup(of: Int.self) { group in
            var index = 0
            var inFlight = 0
            let base = indexConcurrency
            var limit = Self.thermalLimitBoosted(base: indexConcurrency)
            while limit == 0, !Task.isCancelled {
                stageNote = "过热暂停,冷却后继续"
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                limit = Self.thermalLimitBoosted(base: indexConcurrency)
            }
            stageNote = ""
            while inFlight < limit, index < pending.count, !Task.isCancelled {
                let asset = pending[index]; index += 1; inFlight += 1
                group.addTask { await Self.tileWork(
                    asset: asset, photo: tphoto, store: tstore, clip: clip, dim: dim, errors: errors) }
            }
            while inFlight > 0 {
                let stored = await group.next() ?? -1
                inFlight -= 1
                if stored < 0 {
                    errorCount += 1
                    tileFails += 1
                    if firstErrorMessage == nil { firstErrorMessage = errors.get() }
                } else {
                    tilesStored += stored
                }
                tileDone += 1
                if tileFails >= 20, let msg = errors.get() {
                    tileAbort = "截图分块连续失败已停止:\(msg)"
                    break
                }
                if Task.isCancelled { break }
                var overheated = false
                while Self.thermalLimitBoosted(base: indexConcurrency) == 0, !Task.isCancelled {
                    stageNote = "过热暂停,冷却后继续"
                    overheated = true
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
                if overheated { stageNote = "" }
                limit = Self.thermalLimitBoosted(base: indexConcurrency)
                if tileDone % 100 == 0, stageNote.isEmpty {
                    stageNote = String(format: "均 %.1f 秒/张", Date().timeIntervalSince(started) / Double(tileDone))
                }
                if tileDone % 500 == 0 {
                    DiagLog.shared.event(String(
                        format: "截图分块 进度 %d/%d 块%d 用时 %.0f 秒 热态%d",
                        tileDone, tileTotal, tilesStored, Date().timeIntervalSince(started),
                        ProcessInfo.processInfo.thermalState.rawValue))
                }
                while inFlight < limit, index < pending.count, !Task.isCancelled {
                    let asset = pending[index]; index += 1; inFlight += 1
                    group.addTask { await Self.tileWork(
                        asset: asset, photo: tphoto, store: tstore, clip: clip, dim: dim, errors: errors) }
                }
            }
        }
        if let tileAbort { throw MSError(tileAbort) }
        try Task.checkCancellation()   // 「停止」从这里立即生效;没写记账行的下一轮再来
        DiagLog.shared.event(String(
            format: "截图分块 完成 %d/%d 张 块%d 用时 %.0f 秒 错%d",
            tileDone, tileTotal, tilesStored, Date().timeIntervalSince(started), tileFails))
    }

    /// 一张截图的分块:1536 取图 → 3×3 切块 → 空白块跳过 → 320 降采样 → 嵌图 → 落库(记账行 + 各块,
    /// 同一事务)。与批167~169 三轮取证同一条链路——TileRule 的线是在这上面量的,别改参数。
    /// 返回落库的块数;取图 / 落库失败返回 -1(计 1 张错);取消返回 0(不算错,没写记账行=下一轮再来)
    nonisolated private static func tileWork(
        asset: PHAsset, photo: PhotoLibraryService, store: VectorStore,
        clip: SigLIPEmbedder, dim: Int, errors: FirstErrorBox) async -> Int {
        do {
            guard let cg = try await photo.image(for: asset, maxPixel: CGFloat(TileGeometry.loadMaxPixel)) else {
                errors.set("截图分块取图失败(可能 iCloud 未下载):\(asset.localIdentifier)")
                return -1
            }
            try Task.checkCancellation()   // 取图后立即中断
            let rects = TileGeometry.tiles(width: cg.width, height: cg.height)
            var tiles: [(index: Int, vector: [Float])] = []
            for (i, r) in rects.enumerated() {
                if Task.isCancelled { throw CancellationError() }
                guard let tile = cg.cropping(to: CGRect(x: r.x, y: r.y, width: r.w, height: r.h)) else { continue }
                // 空白块不嵌图(3 (27) 实测纯白块对任何词都是 0.040,嵌了也是白嵌)
                if TileGeometry.blankStats(tileProbeBuffer(tile)).isBlank { continue }
                guard let small = downscaled(tile, to: TileGeometry.tileSide) else { continue }
                let v = try await embedWithANERetry(clip, small)
                tiles.append((index: i, vector: v))
            }
            try store.replacePhotoTiles(refKey: asset.localIdentifier, space: clip.space, dim: dim,
                                        date: asset.creationDate, tiles: tiles)
            return tiles.count
        } catch {
            if Task.isCancelled { return 0 }   // 用户停止不算错误
            errors.set("截图分块失败:\(error)")
            return -1
        }
    }

    /// 把一块先缩成 16×16 的 RGBA 小缓冲(空白判定用;画法与 ImagePreprocess.normalizedNCHW 同式)
    nonisolated private static func tileProbeBuffer(_ image: CGImage) -> [UInt8] {
        let side = TileGeometry.probeSide
        var buf = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(data: &buf, width: side, height: side,
                                  bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return buf
    }

    // MARK: - 视频语音转写(设置开关,默认关)

    /// 开关开启时,同步收尾把还没转写过的视频逐部抽音轨做端侧识别,
    /// 文本追加进 ocr_text(文字: 精确命中)。耗时≈音频时长,可中断可续;
    /// 无语音/转写为空也记账 speechDone(与 OCR "" 占位同理,防每轮重跑)。
    /// 失败连续 3 次进 speechFail 黑名单(与视频资产黑名单同范式),
    /// 「全量重建」清黑名单给重试机会;连续 10 部失败视为系统性故障,本轮放弃
    private func syncSpeechTranscripts(errors: FirstErrorBox) async throws {
        guard UserDefaults.standard.bool(forKey: "speechEnabled") else { return }

        let done = Set(UserDefaults.standard.stringArray(forKey: "speechDone") ?? [])
        let failed = Set(UserDefaults.standard.stringArray(forKey: "speechFail") ?? [])
        let rd = Self.recentlyDeletedIDs()
        let black = Set(UserDefaults.standard.stringArray(forKey: "vidAllBlack") ?? [])
        let assetFailed = Set(UserDefaults.standard.stringArray(forKey: "vidAssetFail") ?? [])
        // 批147(3 (6) 装机实锤:已记账 349 部,库里只剩 16 部有转写文本)转写自愈:
        // 已记账、但文字行里没有语音段的 = 文本被视频重新索引整行覆盖丢了
        // (saveOCR 此前不保留语音段,批147 起保留)。这些重新排进待转写——
        // 处理过的视频(含无语音的)行尾必有「〔语音〕」段,所以判得准
        let lost = (try? store.refsWithoutSpeech(Array(done))) ?? []
        var pending: [PHAsset] = []
        let fetch = PHAsset.fetchAssets(with: .video, options: nil)
        fetch.enumerateObjects { asset, _, _ in
            let id = asset.localIdentifier
            guard !rd.contains(id), !black.contains(id), !assetFailed.contains(id),
                  !failed.contains(id), !done.contains(id) || lost.contains(id) else { return }
            pending.append(asset)
        }
        let lostPending = pending.filter { done.contains($0.localIdentifier) }.count
        if lostPending > 0 {
            IndexingCoordinator.DiagLog.shared.event(
                "语音自愈: 已记账 \(done.count) 部,文本已丢 \(lost.count) 部,本轮补转写 \(lostPending) 部")
        }
        guard !pending.isEmpty else { return }
        // 有活干才碰权限:语音权限弹窗只在首轮转写前出现一次
        let authorized = await SpeechTranscriber.requestAuthorization()
        UserDefaults.standard.set(!authorized, forKey: "speechDenied")
        guard authorized else { return }
        let supported = SpeechTranscriber.onDeviceSupported()
        UserDefaults.standard.set(!supported, forKey: "speechUnsupported")
        guard supported else { return }

        total += pending.count
        phase = .speech
        let store = self.store
        let photo = self.photo
        var consecutiveFails = 0
        for asset in pending {
            try Task.checkCancellation()
            let ok = await Self.speechWork(asset: asset, photo: photo, store: store, errors: errors)
            processedLocal += 1
            processed = processedLocal
            if ok {
                consecutiveFails = 0
            } else {
                errorCount += 1
                if firstErrorMessage == nil { firstErrorMessage = errors.get() }
                consecutiveFails += 1
                if consecutiveFails >= 10 {
                    errors.set("语音转写连续失败已停止,其余视频下轮同步重试")
                    break
                }
            }
        }
    }

    /// 单部视频转写。成功(含无语音)返回 true 并记账;失败返回 false 记失败计数
    nonisolated private static func speechWork(
        asset: PHAsset, photo: PhotoLibraryService, store: VectorStore,
        errors: FirstErrorBox) async -> Bool {
        let id = asset.localIdentifier
        do {
            guard let avAsset = await photo.avAsset(for: asset) else {
                errors.set("视频读取失败(可能未下载到本机):\(id)")
                markSpeechFail(id)
                return false
            }
            try Task.checkCancellation()
            let text = try await SpeechTranscriber.transcribeVideo(avAsset: avAsset)
            // 空结果写占位而非丢弃(第三十七批):防"假完成"——听写未启用时
            // 全部空转,旧逻辑表面转完实际零字节。纯空白文本同理按占位记
            // (验收发现④:只判 isEmpty 时"全空格"仍走静默丢的窄口)
            let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            try store.appendSpeechText(
                refKey: id,
                text: trimmedText.isEmpty ? SpeechTranscriber.noSpeechMarker : trimmedText)
            var done = Set(UserDefaults.standard.stringArray(forKey: "speechDone") ?? [])
            done.insert(id)
            UserDefaults.standard.set(Array(done), forKey: "speechDone")
            return true
        } catch is CancellationError {
            return true   // 用户停止:不记账不算错,下轮同步从未转写的继续
        } catch {
            // 真没语音:按错误码判定(第三十七批验收发现:localizedDescription
            // 随系统语言本地化,中文 iPhone 上不含英文 "No speech" 字样,文案
            // 匹配会让修复在中文机上失效退回失败重试旧路径)。
            // kAFAssistantErrorDomain code=1101 = no speech detected
            let ns = error as NSError
            let noSpeech = (ns.domain.contains("kAFAssistant") && ns.code == 1101)
                || ns.localizedDescription.contains("No speech")
                || ns.localizedDescription.contains("没有语音")
                || ns.localizedDescription.contains("未检测到语音")
            if noSpeech {
                // 真没语音的视频:写占位并按成功记账,不再进失败重试队列
                try? store.appendSpeechText(refKey: id, text: SpeechTranscriber.noSpeechMarker)
                var done = Set(UserDefaults.standard.stringArray(forKey: "speechDone") ?? [])
                done.insert(id)
                UserDefaults.standard.set(Array(done), forKey: "speechDone")
                return true
            }
            errors.set("语音转写失败:\(ns.localizedDescription)")
            markSpeechFail(id)
            return false
        }
    }

    /// 语音转写失败计数:同一视频连续失败 3 次进 speechFail 黑名单不再重试
    nonisolated private static func markSpeechFail(_ refKey: String) {
        var cnt = (UserDefaults.standard.dictionary(forKey: "speechFailCnt") as? [String: Int]) ?? [:]
        cnt[refKey, default: 0] += 1
        UserDefaults.standard.set(cnt, forKey: "speechFailCnt")
        if cnt[refKey] ?? 0 >= 3 {
            var set = Set(UserDefaults.standard.stringArray(forKey: "speechFail") ?? [])
            set.insert(refKey)
            UserDefaults.standard.set(Array(set), forKey: "speechFail")
        }
    }

    /// 「最近删除」智能相册的资产 ID。系统未公开对应枚举,
    /// 通行做法:按智能相册 subtype 原始值 1000000201 识别(中英文标题兜底);
    /// 若系统未暴露该相册,返回空集,行为退化为不过滤。
    /// 批164:nonisolated——同步开头的准备工作在后台线程里跑,要调它
    nonisolated private static func recentlyDeletedIDs() -> Set<String> {
        var ids = Set<String>()
        let cols = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil)
        cols.enumerateObjects { col, _, _ in
            let isRD = col.assetCollectionSubtype.rawValue == 1000000201
                || col.localizedTitle == "最近删除" || col.localizedTitle == "Recently Deleted"
            guard isRD else { return }
            PHAsset.fetchAssets(in: col, options: nil).enumerateObjects { asset, _, _ in
                ids.insert(asset.localIdentifier)
            }
        }
        return ids
    }

    /// 批78:异步计数信号量——限制同时进入 ANE 的 SigLIP 嵌入数(≤2)。
    /// 8 路 Worker 的取图/OCR(CPU/GPU)照旧并行,只有嵌入推理过闸:
    /// 嵌入仅占单张耗时 26%(278/1077ms),2 路并发吞吐(≈7 张/秒)恰等于
    /// 管线天花板,速度不降而 ANE 队列永不满——根治「E5RT 超时→半死→
    /// 取消打不进挂死的 CoreML 调用→看门狗」链(224/226/227 三次同签名
    /// 崩溃,227 的 willResignActive 前置取消也拦不住,UUID 对验实锤)。
    /// 锁协议:wait 持锁检查/入队后闭包内解锁(同步执行);signal 持锁
    /// 出队,名额直接转让给唤醒者;单锁无嵌套无死锁面
    final class AsyncSemaphore: @unchecked Sendable {
        private let lock = NSLock()
        private var available: Int
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(limit: Int) { available = limit }

        func wait() async {
            lock.lock()
            if available > 0 {
                available -= 1
                lock.unlock()
                return
            }
            await withCheckedContinuation { c in
                waiters.append(c)
                lock.unlock()
            }
        }

        func signal() {
            lock.lock()
            if !waiters.isEmpty {
                let c = waiters.removeFirst()
                lock.unlock()
                c.resume()   // 名额转让,available 不变
                return
            }
            available += 1
            lock.unlock()
        }
    }

    /// 神经引擎统一闸门(批78 建,批79 扩全量):SigLIP 嵌入 + Vision OCR
    /// + Vision 标签共享。批78 只管 SigLIP 被装机证伪——228 崩溃时刻
    /// 7 个线程全卡在 recognizeText(Vision OCR 的 CoreML 同样跑 ANE,
    /// dSYM 符号化实锤),OCR 占单张 51% 才是最大消费者。
    /// 上限固定 8(批80二修:真根因=后台服务冻结而非并发,闸门降级为保险层
    /// 不再当瓶颈;实际并发由设置项 indexConcurrency 控制)
    nonisolated private static let aneGate = AsyncSemaphore(limit: 8)

    /// 批81:OCR 专用窄闸(≤2)。五连崩符号化实锤:后台冻结的是在途 OCR
    /// (4~7 个/次);系统观察者等 Vision 队列排空,数量越多越排不完。
    /// 压到 2 赌「少量冻结系统可容忍排空」;吞吐不受损(OCR 占单张 51%,
    /// 2 路并发 ≈ 3.6 张/秒 ≥ 四路 worker 的其余段合计速率,OCR 本来就是
    /// 瓶颈段,窄闸=流水线化)
    nonisolated private static let ocrGate = AsyncSemaphore(limit: 2)
    /// 批81:在途计数(resign 时写进账本,崩溃反推的硬数据)。
    /// nonisolated static var 不合法(Swift 并发)——值装进 final class 容器
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var v = 0
        func add(_ d: Int) { lock.lock(); v += d; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return v }
    }
    nonisolated private static let _ocrInFlight = Counter()
    nonisolated static var ocrInFlight: Int { _ocrInFlight.value }
    nonisolated private static let _embedInFlight = Counter()
    nonisolated static var embedInFlight: Int { _embedInFlight.value }

    /// 索引并发数(批80二修,用户可调 2~8,默认 4):设置页「索引并发数」,
    /// 相位启动时读取——变更对下一次开始/续跑的索引生效
    var indexConcurrency: Int {
        let n = UserDefaults.standard.integer(forKey: "indexConcurrency")
        return (2...8).contains(n) ? n : 4
    }

    /// 批75:SigLIP 嵌入带一次 ANE 超时重试——8 路并发把神经引擎请求队列
    /// 挤爆的偶发超时(224 装机实测快扫 4/2753 报 E5RT: ANE inference
    /// operation failed/timed out),等 0.8s 让队列排空再试一次;再失败按
    /// 原路抛出(各相位既有记账/自愈照走)。只重试一次:真坏图/坏模型
    /// 不该空转两轮以上。
    /// 批78:①过闸(aneGate,批80二修起上限 8=保险层,真正压并发的是
    ///    indexConcurrency 设置项;闸外不算 ANE 压力,defer 保证释放);
    /// ②重试前查取消——正在挂死的调用救不了,但「重试再挂 10 秒」直接
    /// 跳过,停止后最多 10 秒内排空(227 装机「反复按停止无效」实锤)
    /// 批167 改为 internal(当时给搜索后的分块取证用);批170 起截图分块相位(tileWork)给各块嵌图,
    /// 走同一个闸、同一次重试
    nonisolated static func embedWithANERetry(
        _ clip: SigLIPEmbedder, _ cg: CGImage) async throws -> [Float] {
        await aneGate.wait()
        _embedInFlight.add(1)
        defer {
            aneGate.signal()
            _embedInFlight.add(-1)
        }
        if Task.isCancelled { throw CancellationError() }
        do {
            return try clip.embedImage(cg)
        } catch {
            if Task.isCancelled { throw error }
            try? await Task.sleep(nanoseconds: 800_000_000)
            return try clip.embedImage(cg)
        }
    }

    nonisolated private static func embedPhotoWork(
        asset: PHAsset, photo: PhotoLibraryService, store: VectorStore,
        clip: SigLIPEmbedder?, gemma: GemmaTextEmbedder?, face: FaceEmbedder?,
        useLabels: Bool, errors: FirstErrorBox, timing: StageTiming? = nil) async -> Int {
        guard let clip, let gemma else { return 0 }
        do {
            // 取图分辨率挂「索引速度」设置:精准 2048(默认)/极速 1280(第七十批);
            // 320px 用于嵌入向量,OCR 用原图。⚠️ 极速下人脸检测随取图同步降为
            // 1280(一次取图 OCR/人脸共用,分开取图得不偿失);只有 faceOnlyWork
            // 补全管线固定 2048(三验 medium:披露与认知对齐)
            let t0 = CFAbsoluteTimeGetCurrent()
            guard let full = try await photo.image(for: asset, maxPixel: Self.ocrMaxPixel) else {
                errors.set("取图失败(可能 iCloud 未下载或存储空间不足):\(asset.localIdentifier)")
                return 1
            }
            timing?.add("fetch", CFAbsoluteTimeGetCurrent() - t0)
            try Task.checkCancellation()   // 取消:取图后立即中断
            let t1 = CFAbsoluteTimeGetCurrent()
            guard let small = Self.downscaled(full, to: 320) else {
                errors.set("图像降采样失败:\(asset.localIdentifier)")
                return 1
            }
            let colorBucket = PhotoColor.bucket(of: small)
            let vec = try await Self.embedWithANERetry(clip, small)
            timing?.add("embed", CFAbsoluteTimeGetCurrent() - t1) // 嵌入段含降采样,量级可忽略
            // 第七十四批二修:换 upsertPhotoEnriched(写 0 行+删快扫 -1 标记行,
            // 同一序列化块)——UNIQUE 键含 frame_index,普通 upsert 的 0 行与快扫
            // -1 行互不冲突会并排留双行,标记永不清除(验收 high)
            try store.upsertPhotoEnriched(refKey: asset.localIdentifier, space: clip.space,
                                          vector: vec, date: asset.creationDate, color: colorBucket)

            // OCR 文字层:屏幕文字/证件名/编号可被精确检索
            // 无文字也写 "" 占位行:增量同步靠「缺 OCR 行」识别待补照片,
            // 没有占位的话风景照等无字照片会被每轮反复重处理
            let t2 = CFAbsoluteTimeGetCurrent()
            let ocr = try await Self.recognizeTextGated(in: full)
            timing?.add("ocr", CFAbsoluteTimeGetCurrent() - t2)
            try store.saveOCR(refKey: asset.localIdentifier, text: ocr ?? "")

            // 人脸层:检测+对齐+身份向量(人物归组数据源);模型未装则跳过且不记账。
            // 截图(聊天记录/转账/菜单)不做人脸索引——截图里的头像/小脸是「打印脸」
            // 巨簇的污染源(154 用户实测鱼龙混杂组的主体),iOS 原生 photoScreenshot
            // 标记直接排除;截图走 OCR 文字检索,不需要人脸身份
            let t3 = CFAbsoluteTimeGetCurrent()
            try Self.embedFaces(full: full, assetID: asset.localIdentifier,
                                date: asset.creationDate, face: face, store: store,
                                screenshot: asset.mediaSubtypes.contains(.photoScreenshot))
            timing?.add("faces", CFAbsoluteTimeGetCurrent() - t3)

            let t4 = CFAbsoluteTimeGetCurrent()
            guard useLabels else { return 0 }
            let labels = try await Self.visionLabelsGated(cg: small)
            guard let labels, !labels.isEmpty else { return 0 }
            try Task.checkCancellation()
            let lvec = try gemma.embedDocument("photo tags: \(labels)")
            try store.upsert(kind: .photoLabel, refKey: asset.localIdentifier, space: gemma.space,
                             vector: lvec, title: labels, date: asset.creationDate)
            timing?.add("labels", CFAbsoluteTimeGetCurrent() - t4)
            return 0
        } catch {
            if Task.isCancelled { return 0 }   // 用户停止不算错误
            errors.set("照片处理失败:\(error)")
            return 1
        }
    }

    /// 第七十批·快扫管线:全库「先可搜」——640px 取图 + 320 嵌入 + 颜色,
    /// 不做 OCR/标签/人脸(富集阶段补;快扫不写 OCR 行,缺 OCR 自愈自动接力)。
    /// 取图失败计 1 张错误(与富集同口径),照片无拉黑机制
    nonisolated private static func fastScanWork(
        asset: PHAsset, photo: PhotoLibraryService, store: VectorStore,
        clip: SigLIPEmbedder, errors: FirstErrorBox) async -> Int {
        do {
            guard let img = try await photo.image(for: asset, maxPixel: 640) else {
                errors.set("快扫取图失败(可能 iCloud 未下载):\(asset.localIdentifier)")
                return 1
            }
            guard let small = Self.downscaled(img, to: 320) else {
                errors.set("快扫降采样失败:\(asset.localIdentifier)")
                return 1
            }
            let vec = try await Self.embedWithANERetry(clip, small)
            // 第七十四批:frame_index=-1 = 快扫标记,富集侧用
            // upsertPhotoEnriched(写 0+删-1)清除。续跑判据从「缺 OCR 行」
            // 扩成「有标记或缺行」——存量库重建(模型切换只清向量,OCR 行
            // 保留)中断后,剩余照片 OCR 行都在,旧判据判定无事可做,富集
            // 静默断流(223 装机实锤)。clipVector(ref:) 已不限 frame_index
            // (批75一修 42b9f93),-1 行同样可供 PeopleView 锚点对比,无窗口降级
            try store.upsert(kind: .photo, refKey: asset.localIdentifier, frameIndex: -1,
                             space: clip.space,
                             vector: vec, title: nil, date: asset.creationDate,
                             color: PhotoColor.bucket(of: small))
            return 0
        } catch {
            if Task.isCancelled { return 0 }
            errors.set("快扫失败:\(error)")
            return 1
        }
    }

    /// 人脸补全(轻量管线):对已索引但缺人脸数据的照片只做检测+嵌入,
    /// 不重跑 SigLIP/OCR/标签——14k 张约 30-60 分钟,可中断可续
    nonisolated private static func faceOnlyWork(
        asset: PHAsset, photo: PhotoLibraryService, store: VectorStore,
        face: FaceEmbedder, errors: FirstErrorBox) async -> Int {
        do {
            // 与富集管线同源(第七十批四修后统一):速度设置管全部索引分辨率
            // ——极速时补全管线也 1280,消除「同一批照片走哪条管线人脸分辨率
            // 不同」的归组质量差异(四验 medium:一致性优先于补全管线保 2048)
            guard let full = try await photo.image(for: asset, maxPixel: Self.ocrMaxPixel) else {
                errors.set("取图失败(可能 iCloud 未下载):\(asset.localIdentifier)")
                return 1
            }
            try Task.checkCancellation()
            try Self.embedFaces(full: full, assetID: asset.localIdentifier,
                                date: asset.creationDate, face: face, store: store,
                                screenshot: asset.mediaSubtypes.contains(.photoScreenshot))
            return 0
        } catch {
            if Task.isCancelled { return 0 }
            errors.set("人脸处理失败:\(error)")
            return 1
        }
    }

    /// 检测人脸并对齐嵌入入库。先清旧行防残留(重处理时脸数可能变少);
    /// 无论检出几张(含 0 张)都写 face_done 记账,防无脸照片反复重处理。
    /// screenshot=true 时只清旧账+记账不嵌入(截图的小脸/头像只污染聚类)
    nonisolated private static func embedFaces(full: CGImage, assetID: String,
                                               date: Date?, face: FaceEmbedder?,
                                               store: VectorStore, screenshot: Bool = false) throws {
        guard let face else { return }
        try store.removeByRef(kind: .face, refKey: assetID)
        if !screenshot {
            for (i, obs) in FaceKit.detect(cg: full).enumerated() {
                guard let aligned = FaceKit.alignedFace(source: full, observation: obs) else { continue }
                let vec = try face.embed(aligned: aligned)
                try store.upsert(kind: .face, refKey: assetID, frameIndex: i, space: face.space,
                                 vector: vec, title: nil, date: date)
            }
        }
        try store.markFaceDone(refKey: assetID)
    }

    private func embedVideo(_ asset: PHAsset, errors: FirstErrorBox) async {
        do {
            guard models.imageTowerReady, let clip = models.siglip else { return }
            let gemma = models.gemma
            let store = self.store
            let photo = self.photo
            let frameCount = videoFramesPerVideo
            let refKey = asset.localIdentifier
            guard let avAsset = await photo.avAsset(for: asset) else {
                // iCloud 未下载/损坏的视频读不出 AVAsset:原先这里无声 return,
                // 不报错不记账不写行 → 每轮同步都被当新视频重做(132 实测 7 个视频
                // 每轮空转)。改为可见失败 + 计数拉黑
                errors.set("视频读取失败(可能未下载到本机或已损坏)")
                errorCount += 1
                markVideoAssetFail(refKey)
                return
            }
            // 闭包返回 (抽样帧数, 入库帧行数):0 帧的失败记账要在 detached 外做
            // (闭包内不能碰实例状态)。155 用户实测「永远有 6 个视频一直可以索引」
            // 根因之一 = 抽帧 0 帧「不记下次重试」= 坏视频每轮同步无限空转
            let outcome: (sampled: Int, rows: Int) =
                try await Task.detached(priority: .utility) { () -> (Int, Int) in
                // 先清旧帧再采新帧:重索引(如抽帧数变更)后不残留旧帧行
                try? store.removeFrames(refKey: asset.localIdentifier)
                // 抽帧分辨率挂「索引速度」设置(帧 OCR 需要照片同级分辨率,第七十批)
                let frames = try await FrameSampler.sample(asset: avAsset, count: frameCount,
                                                           maxPixel: Self.ocrMaxPixel)
                var rows = 0
                var labelRows = 0
                var ocrParts: [String] = []
                for (i, frame) in frames.enumerated() {
                    // 近全黑帧不入索引:黑屏录音类视频没有视觉内容,入库后只会被
                    // 视频相对标定灌进任何搜索结果(2026-10-11 用户实测 water/常住
                    // 混入"只有声音"黑视频)
                    if PhotoColor.isTooDark(frame) { continue }
                    guard let small = Self.downscaled(frame, to: 320) else { continue }
                    let vec = try await Self.embedWithANERetry(clip, small)
                    try store.upsert(kind: .videoFrame, refKey: asset.localIdentifier, frameIndex: i,
                                     space: clip.space, vector: vec, title: nil, date: asset.creationDate,
                                     color: PhotoColor.bucket(of: small))
                    rows += 1
                    // 帧标签:视频侧唯一可靠的召回通道(与照片同款 Vision 分类)。
                    // SigLIP 图文分数在本库区分度不足(马尔代夫 vs 抖音噪声分不开),
                    // 标签零幻觉:海滩/水上屋帧得 beach/island/water,抖音室内帧得
                    // people/clothing,词典词不命中即不灌入
                    if let gemma, let labels = try await Self.visionLabelsGated(cg: small) {
                        let lvec = try gemma.embedDocument("photo tags: \(labels)")
                        try store.upsert(kind: .videoFrameLabel, refKey: asset.localIdentifier,
                                         frameIndex: i, space: gemma.space, vector: lvec,
                                         title: labels, date: asset.creationDate)
                        labelRows += 1
                    }
                    // 帧OCR(与照片同管线):视频画面里的文字可被 文字: 命中
                    if let t = try await Self.recognizeTextGated(in: frame) {
                        ocrParts.append("【帧\(i)】\(t)")
                    }
                }
                // OCR 原文与照片同表同键;无文字写 "" 占位,防「缺 OCR 行」自愈反复重处理
                try store.saveOCR(refKey: asset.localIdentifier,
                                  text: String(ocrParts.joined(separator: "\n").prefix(12_000)))
                // 记账:≥1 帧入库记下当时的抽帧数(「抽帧数变更」判断的唯一依据,
                // 直接比行数会因黑帧跳过而无限重跑);采到帧但全黑(0 行)拉黑名单,
                // 同步直接跳过
                if !frames.isEmpty, rows > 0 {
                    Self.vidCfgLock.lock()
                    var cfg = (UserDefaults.standard.dictionary(forKey: "vidFrameCfg") as? [String: Int]) ?? [:]
                    cfg[asset.localIdentifier] = frameCount
                    UserDefaults.standard.set(cfg, forKey: "vidFrameCfg")
                    // 成功落库清失败计数(此前几次失败可能是网络/时机问题)
                    var cnt = (UserDefaults.standard.dictionary(forKey: "vidAssetFailCnt") as? [String: Int]) ?? [:]
                    if cnt.removeValue(forKey: asset.localIdentifier) != nil {
                        UserDefaults.standard.set(cnt, forKey: "vidAssetFailCnt")
                    }
                    // 标签记账:整部视频所有帧 Vision 分类都给不出标签(暗光/抽象
                    // 内容,置信度全 <0.3)→ 记 vidNoLabel,帧标签自愈跳过它——
                    // 否则「有帧无标签行」每轮自愈重处理,永远跑不完(6 视频根因
                    // 之二)。gemma 未装时不记:那不是视频的错,装上后重处理补
                    var noLabel = Set(UserDefaults.standard.stringArray(forKey: "vidNoLabel") ?? [])
                    if gemma != nil, labelRows == 0 {
                        noLabel.insert(asset.localIdentifier)
                    } else {
                        noLabel.remove(asset.localIdentifier)
                    }
                    UserDefaults.standard.set(Array(noLabel), forKey: "vidNoLabel")
                    Self.vidCfgLock.unlock()
                } else if !frames.isEmpty {
                    Self.vidCfgLock.lock()
                    var set = Set(UserDefaults.standard.stringArray(forKey: "vidAllBlack") ?? [])
                    set.insert(asset.localIdentifier)
                    UserDefaults.standard.set(Array(set), forKey: "vidAllBlack")
                    Self.vidCfgLock.unlock()
                }
                return (frames.count, rows)
            }.value
            if outcome.sampled == 0 {
                // 抽帧 0 帧(损坏/特殊格式/超短视频):计入失败,3 次拉黑停转,
                // 错误可见——不再走「下次重试」的无限空转
                errors.set("视频抽帧失败(可能损坏或格式特殊):\(asset.localIdentifier)")
                errorCount += 1
                markVideoAssetFail(asset.localIdentifier)
            }
        } catch is CancellationError {
            return   // 用户停止不算错误
        } catch {
            errors.set("视频处理失败:\(error)")
            errorCount += 1
            markVideoAssetFail(asset.localIdentifier)
        }
    }

    /// 视频读取/处理失败计数:同一视频连续失败 3 次进黑名单 vidAssetFail,
    /// 增量同步不再重试(避免每轮空转);成功处理会在 embedVideo 落库时清零计数
    private func markVideoAssetFail(_ refKey: String) {
        Self.vidCfgLock.lock()
        var cnt = (UserDefaults.standard.dictionary(forKey: "vidAssetFailCnt") as? [String: Int]) ?? [:]
        cnt[refKey, default: 0] += 1
        UserDefaults.standard.set(cnt, forKey: "vidAssetFailCnt")
        if cnt[refKey] ?? 0 >= 3 {
            var set = Set(UserDefaults.standard.stringArray(forKey: "vidAssetFail") ?? [])
            set.insert(refKey)
            UserDefaults.standard.set(Array(set), forKey: "vidAssetFail")
        }
        Self.vidCfgLock.unlock()
    }

    /// Vision 内置 1300+ 类分类器,取高置信度标签(如 cat / dog / beach)
    /// 批79:OCR 过闸——Vision 的 performRequests 不可中断,挂死时与嵌入
    /// 同死法。批79三修(验收 high):取消改 throw 中止本张——原 return nil
    /// 会让管线继续走并写空 OCR 占位行,自愈判据把被取消照片错标「已补全」,
    /// 每次停止批量丢一批照片的 OCR 且不可自愈;改 throw 后 catch 里
    /// return 0 不写任何行,下轮自愈重做(与嵌入路径同规)
    nonisolated private static func recognizeTextGated(in cg: CGImage) async throws -> String? {
        await ocrGate.wait()
        _ocrInFlight.add(1)
        defer {
            ocrGate.signal()
            _ocrInFlight.add(-1)
        }
        if Task.isCancelled { throw CancellationError() }
        let t = CFAbsoluteTimeGetCurrent()
        let r = recognizeText(in: cg)
        let ms = Int((CFAbsoluteTimeGetCurrent() - t) * 1000)
        if ms > 3000 { DiagLog.shared.event("OCR 慢:\(ms)ms>3s(ANE排队信号)") }
        return r
    }

    /// 批79:Vision 标签过闸;批82二修:改走 ocrGate——231 崩溃实锤 4×
    /// visionLabels 在途(aneGate=8 拦不住),与 OCR 共享窄闸(全部 Vision ≤2)
    nonisolated private static func visionLabelsGated(cg: CGImage) async throws -> String? {
        await ocrGate.wait()
        _embedInFlight.add(1)
        defer {
            ocrGate.signal()
            _embedInFlight.add(-1)
        }
        if Task.isCancelled { throw CancellationError() }
        return visionLabels(cg: cg)
    }

    nonisolated private static func visionLabels(cg: CGImage) -> String? {
        let request = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        do {
            try handler.perform([request])
            // 批121:名额 6→12——人像照前 6 名被 person/adult/outdoor 等主体
            // 标签占满,背景物(bridge/beach/railing)排 7+ 被截断:272 装机
            // 实锤全库 bridge 牌仅 11 张(纯风景桥),用户几十张「有桥有人」
            // 照全没牌;扩到 12 让背景物进榜(连带 beach/猫牌同涨)。置信度
            // 0.3 门槛不动(以下属瞎猜)。改后需全量重建索引重发牌
            let labels = (request.results ?? [])
                .filter { $0.confidence >= 0.3 }
                .prefix(12)
                .map { $0.identifier }
            return labels.isEmpty ? nil : labels.joined(separator: ", ")
        } catch {
            return nil
        }
    }

    /// Vision 文字识别(OCR):简繁中文+英文,精确检索层的数据来源
    nonisolated private static func recognizeText(in cg: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        do {
            try handler.perform([request])
            let lines = (request.results as? [VNRecognizedTextObservation])?
                .compactMap { $0.topCandidates(1).first?.string } ?? []
            let joined = lines.joined(separator: "\n")
            return joined.isEmpty ? nil : String(joined.prefix(2000))
        } catch {
            return nil
        }
    }

    /// 高分辨率图降采样到嵌入模型需要的尺寸(资源不足时返回 nil,不再强解包)。
    /// 批167 改为 internal(当时给搜索后的分块取证用);批170 起截图分块相位(tileWork)给各块降采样,
    /// 用同一份代码,链路与索引一致、块向量与线表可比
    nonisolated static func downscaled(_ image: CGImage, to side: Int) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return ctx.makeImage()
    }

    // MARK: - 导入文件

    private func syncImportedFiles() async throws {
        // 批137二修(2.0 验收 medium):导入文件的视觉向量随图像模型重建。
        // 换模型时 startRun 的维度比对清空的是整个 clip 空间,图片/视频文件的
        // 视觉向量(embedImported 写的 .file/.fileChunk 行)也在其中;而这里原先
        // 只挑 !indexed 的文件,被清掉的向量永不重建——第四十六批标准↔so400m
        // 切换时即如此,2.0 把「从 Base 切到 so400m」变成迁移的必经之路才暴露。
        // 与照片侧「只认向量行本身」(refKeysWithClipVectors)同规,按模型维度记账:
        //   · fileClipRebuiltDim ≠ 当前图像模型维度 = 这个模型下还没给文件建过
        //     视觉向量 → 图片/视频文件全部重做一次(不论 indexed),整轮做完记账
        //   · 库内文件的 clip 向量维度已与当前模型一致 → 直接对齐记账,不重做
        //     (在用 so400m 的设备升级后文件侧零重做)
        //   · 图像模型没装(Base 已停用、so400m 未下载):图片/视频文件先不做。
        //     原先会在没有视觉向量的情况下把它们记成已索引,此后永不补
        // 批157:只认图像塔(文本塔先就绪时 siglip 已非空,但还不能嵌图)
        // 批158:图像塔按需加载——有图片 / 视频文件要建视觉向量时才挂上:新导入还没索引的,
        // 或换过图像模型待重建的(下面的记账维度与当前模型维度对不上)
        let hasVisualTodo = imports.allFiles().contains(where: { !$0.indexed && Self.isVisualFile($0.name) })
        let rebuildPending: Bool = {
            guard let modelDim = UserDefaults.standard.object(forKey: "clipModelDim") as? Int else { return false }
            let rebuiltDim = UserDefaults.standard.object(forKey: "fileClipRebuiltDim") as? Int
            return (rebuiltDim ?? 0) != modelDim
        }()
        if hasVisualTodo || rebuildPending { await models.ensureImageTower() }
        let clipReady = models.imageTowerReady
        let modelDim = UserDefaults.standard.object(forKey: "clipModelDim") as? Int
        var rebuildVisual = false
        if clipReady, let modelDim {
            let rebuiltDim = UserDefaults.standard.object(forKey: "fileClipRebuiltDim") as? Int
            if (rebuiltDim ?? 0) != modelDim {
                rebuildVisual = store.fileClipVectorDim() != modelDim
                if !rebuildVisual {
                    UserDefaults.standard.set(modelDim, forKey: "fileClipRebuiltDim")
                }
            }
        }
        let files = imports.allFiles().filter { record in
            if !record.indexed {
                return clipReady || !Self.isVisualFile(record.name)
            }
            return rebuildVisual && Self.isVisualFile(record.name)
        }
        total += files.count
        phase = .files
        for file in files {
            try Task.checkCancellation()
            await embedImported(file)
            processed += 1
        }
        // 整轮做完才记账:中途被取消则下一次从头再做(重做是幂等的,只多花时间)
        if rebuildVisual, let modelDim {
            UserDefaults.standard.set(modelDim, forKey: "fileClipRebuiltDim")
        }
    }

    /// 导入文件是否图片/视频(与 embedImported 同口径:按扩展名对应的 UTType 判;
    /// record.name 就是文件名,见 ImportLibrary 写入处的 lastPathComponent)
    private static func isVisualFile(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie)
    }

    func embedImported(_ record: ImportedFile) async {
        do {
            guard let gemma = models.gemma else { throw MSError("文本模型未就绪") }
            // 批157:图像塔没挂上就不做视觉向量(文件名向量照做),下轮同步自会补
            let clip = models.imageTowerReady ? models.siglip : nil
            let imports = self.imports
            let store = self.store
            let frameCount = videoFramesPerVideo
            try await Task.detached(priority: .utility) {
                let url = try imports.resolveURL(record)
                defer { url.stopAccessingSecurityScopedResource() }

                let type = UTType(filenameExtension: url.pathExtension) ?? .data
                let date = record.addedAt

                // 文件名总是嵌入(基础可检索性)
                let nameVec = try gemma.embedDocument("filename: \(record.name)")
                try store.upsert(kind: .file, refKey: record.id, space: gemma.space,
                                 vector: nameVec, title: record.name, date: date)

                if type.conforms(to: .image), let clip,
                   let cg = Self.downsampled(at: url, maxPixel: 320) {
                    let vec = try clip.embedImage(cg)
                    try store.upsert(kind: .file, refKey: record.id, space: clip.space,
                                     vector: vec, title: record.name, date: date)
                } else if type.conforms(to: .movie), let clip {
                    let frames = try await FrameSampler.sample(url: url, count: frameCount)
                    for (i, frame) in frames.enumerated() {
                        let vec = try clip.embedImage(frame)
                        try store.upsert(kind: .fileChunk, refKey: record.id, frameIndex: 1000 + i,
                                         space: clip.space, vector: vec, title: record.name, date: date)
                    }
                } else if type.conforms(to: .pdf) || url.pathExtension.lowercased() == "pdf" {
                    // 扫描件月结单等:PDF 无文字层,逐页 OCR(繁简)。原文入 ocr_text
                    // 供 文字: 精确搜;每页文本做 Gemma 嵌入供 语义: 搜
                    let pages = TextExtractor.pdfPageTexts(at: url)
                    if !pages.isEmpty {
                        let joined = pages.map { "【第\($0.page)页】\($0.text)" }.joined(separator: "\n")
                        try store.saveOCR(refKey: record.id, text: String(joined.prefix(40000)))
                    }
                    for (i, page) in pages.enumerated() where !page.text.isEmpty {
                        let vec = try gemma.embedDocument(page.text)
                        try store.upsert(kind: .fileChunk, refKey: record.id, frameIndex: 3000 + i,
                                         space: gemma.space, vector: vec,
                                         title: String(page.text.prefix(60)), date: date)
                    }
                } else if let text = TextExtractor.extractText(at: url) {
                    // 原文入 ocr_text(与扫描 PDF 同路径):内容可被 文字: 精确命中。
                    // 无文字也写 "" 占位:open() 自愈按「无 OCR 行」挑文件,占位防反复重处理
                    try store.saveOCR(refKey: record.id, text: String(text.prefix(120_000)))
                    for (i, chunk) in TextExtractor.chunks(of: text).enumerated() {
                        let vec = try gemma.embedDocument(chunk)
                        try store.upsert(kind: .fileChunk, refKey: record.id, frameIndex: i,
                                         space: gemma.space, vector: vec,
                                         title: String(chunk.prefix(60)), date: date)
                    }
                }
                try store.setFileIndexed(id: record.id)
            }.value
        } catch {
            errorCount += 1
        }
    }

    nonisolated private static func downsampled(at url: URL, maxPixel: CGFloat) -> CGImage? {
        let src = CGImageSourceCreateWithURL(url as CFURL, nil)
        guard let src else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixel)
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

// MARK: - 视频抽帧

enum FrameSampler {
    static func sample(asset: AVAsset, count: Int, maxPixel: CGFloat = 320) async throws -> [CGImage] {
        let duration = try await asset.load(.duration)
        guard duration.seconds > 0, count > 0 else { return [] }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)

        let step = duration.seconds / Double(max(count, 1))
        let times: [CMTime] = (0..<count).map { i in
            let sec = min(Double(i) * step + step / 2, max(duration.seconds - 0.1, 0))
            return CMTime(seconds: sec, preferredTimescale: 600)
        }

        var frames: [CGImage] = []
        for await result in gen.images(for: times) {
            if case .success(let frame) = result {
                frames.append(frame.image)
            }
        }
        return frames
    }

    static func sample(url: URL, count: Int) async throws -> [CGImage] {
        let asset = AVURLAsset(url: url)
        return try await sample(asset: asset, count: count)
    }
}

// MARK: - 文本抽取与分块

enum TextExtractor {
    static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "csv", "tsv", "json", "xml", "yaml", "yml",
        "log", "rtf", "swift", "m", "h", "c", "cpp", "py", "js", "ts", "html", "css",
        "java", "kt", "go", "rs", "sql", "ini", "conf", "plist"
    ]

    static func extractText(at url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        if ext == "xlsx" || ext == "xlsm" {
            return xlsxText(at: url) ?? ""
        }
        // 大于 10MB 的纯文本不抽全文,避免病态文件(用户 3.5MB 交易 CSV 需覆盖)。
        // 支持的类型一律返回 String(空串而非 nil):调用方写 "" 占位 OCR 行,
        // open() 的自愈按「无 OCR 行」挑文件,占位防止每个同步反复重处理
        if textExtensions.contains(ext) {
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return "" }
            guard size < 10_000_000 else { return "" }
            guard let data = try? Data(contentsOf: url) else { return "" }
            if ext == "rtf" {
                guard let attr = try? NSAttributedString(
                    data: data,
                    options: [.documentType: NSAttributedString.DocumentType.rtf],
                    documentAttributes: nil) else { return "" }
                return attr.string
            }
            return String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
                ?? ""
        }
        if ext == "pdf" {
            guard let doc = PDFDocument(url: url) else { return nil }
            var all = ""
            for i in 0..<min(doc.pageCount, 200) {
                if let page = doc.page(at: i), let s = page.string {
                    all += s + "\n"
                }
            }
            return all.isEmpty ? nil : all
        }
        return nil
    }

    /// 扫描件 PDF 没有文字层:逐页渲染 2048px 位图后走 Vision OCR
    /// (繁体 zh-Hant/简体/英文)。返回 [(页码, 该页文本)],页数封顶防病态文件。
    static func pdfPageTexts(at url: URL, maxPages: Int = 24) -> [(page: Int, text: String)] {
        guard let doc = PDFDocument(url: url) else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hant", "zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        var out: [(page: Int, text: String)] = []
        for i in 0..<min(doc.pageCount, maxPages) {
            guard let page = doc.page(at: i),
                  let cg = page.thumbnail(of: CGSize(width: 2048, height: 2048), for: .mediaBox).cgImage
            else { continue }
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            guard (try? handler.perform([request])) != nil else { continue }
            let text = ((request.results as? [VNRecognizedTextObservation]) ?? [])
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: "\n")
            if !text.isEmpty { out.append((i + 1, text)) }
        }
        return out
    }

    /// xlsx/xlsm(Office Open XML)内容抽取:本质是 ZIP 容器。
    /// iOS 无公开 zip API,用自实现最小读取器解包,只取 sharedStrings 与
    /// 各 worksheet;单元格文本按行拼接(数字/日期序列号以原值入文,供编号检索)。
    static func xlsxText(at url: URL) -> String? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 20_000_000,
              let data = try? Data(contentsOf: url),
              let entries = MiniZip.entries(of: data) else { return nil }
        var shared: [String] = []
        for entry in entries where entry.name == "xl/sharedStrings.xml" {
            guard let xml = MiniZip.entryData(entry, in: data) else { continue }
            let parser = XMLParser(data: xml)
            let delegate = XLSXTextParser(mode: .sharedStrings, shared: [])
            parser.delegate = delegate
            parser.parse()
            shared = delegate.shared
        }
        var rows: [String] = []
        for entry in entries where entry.name.hasPrefix("xl/worksheets/sheet") {
            guard let xml = MiniZip.entryData(entry, in: data) else { continue }
            let parser = XMLParser(data: xml)
            let delegate = XLSXTextParser(mode: .sheet, shared: shared)
            parser.delegate = delegate
            parser.parse()
            rows.append(contentsOf: delegate.rows)
        }
        return rows.isEmpty ? nil : rows.joined(separator: "\n")
    }

    /// 按段落聚合为 ~500 字块,相邻块重叠 ~80 字
    static func chunks(of text: String, maxChars: Int = 500, overlap: Int = 80) -> [String] {
        var chunks: [String] = []
        var current = ""
        for para in text.components(separatedBy: .newlines) {
            let p = para.trimmingCharacters(in: .whitespaces)
            if p.isEmpty { continue }
            if current.count + p.count + 1 > maxChars {
                if !current.isEmpty { chunks.append(current) }
                current = current.suffix(overlap) + " " + p
            } else {
                current += (current.isEmpty ? "" : " ") + p
            }
            if chunks.count >= 24 { break }   // 单文件块数上限
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}

// MARK: - 最小 ZIP 只读解析器(xlsx 解包用)

/// xlsx 即 ZIP 容器,iOS 又无公开 zip API——自实现只读路径:
/// 尾部找 EOCD → 中央目录逐条目 → 按本地头偏移取数据。
/// 只走中央目录(尺寸字段可靠,数据描述符场景天然兼容),zip64/加密不在范围。
enum MiniZip {
    struct Entry {
        let name: String
        let method: UInt16          // 0=stored 8=deflate
        let compressedSize: Int
        let uncompressedSize: Int
        let headerOffset: Int
    }

    static func entries(of data: Data) -> [Entry]? {
        guard data.count >= 22 else { return nil }
        var eocd = -1
        let floorBound = max(0, data.count - 65557)   // 注释区最长 65535 + 固定 22
        var i = data.count - 22
        while i >= floorBound {
            if data[i] == 0x50, data[i + 1] == 0x4B, data[i + 2] == 0x05, data[i + 3] == 0x06 {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0, eocd + 22 <= data.count else { return nil }
        let count = u16(data, eocd + 10)
        var p = u32(data, eocd + 16)
        var out: [Entry] = []
        for _ in 0..<count {
            guard p + 46 <= data.count, u32(data, p) == 0x02014B50 else { break }
            let nameLen = u16(data, p + 28), extraLen = u16(data, p + 30), commentLen = u16(data, p + 32)
            guard let nameData = sub(data, p + 46, nameLen),
                  let name = String(data: nameData, encoding: .utf8) else { break }
            out.append(Entry(name: name,
                             method: UInt16(u16(data, p + 10)),
                             compressedSize: u32(data, p + 20),
                             uncompressedSize: u32(data, p + 24),
                             headerOffset: u32(data, p + 42)))
            p += 46 + nameLen + extraLen + commentLen
        }
        return out.isEmpty ? nil : out
    }

    static func entryData(_ entry: Entry, in data: Data) -> Data? {
        let p = entry.headerOffset
        guard p + 30 <= data.count, u32(data, p) == 0x04034B50 else { return nil }
        let nameLen = u16(data, p + 26), extraLen = u16(data, p + 28)
        guard let raw = sub(data, p + 30 + nameLen + extraLen, entry.compressedSize) else { return nil }
        guard entry.method == 8 else { return entry.method == 0 ? raw : nil }
        return inflate(raw, size: entry.uncompressedSize)
    }

    private static func sub(_ data: Data, _ offset: Int, _ length: Int) -> Data? {
        guard length >= 0, offset >= 0, offset + length <= data.count else { return nil }
        return data.subdata(in: offset..<(offset + length))
    }

    private static func u16(_ d: Data, _ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 }
    private static func u32(_ d: Data, _ o: Int) -> Int { u16(d, o) | u16(d, o + 2) << 16 }

    /// zip 条目是 raw deflate;Compression 的 COMPRESSION_ZLIB 即 raw deflate,直接对接
    private static func inflate(_ src: Data, size: Int) -> Data? {
        guard size > 0 else { return Data() }
        var dst = Data(count: size)
        let n = dst.withUnsafeMutableBytes { dp -> Int in
            src.withUnsafeBytes { sp -> Int in
                guard let db = dp.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let sb = sp.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return compression_decode_buffer(db, size, sb, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n >= 0 else { return nil }
        dst.count = n
        return dst
    }
}

// MARK: - xlsx XML 文本抽取

/// sharedStrings.xml 收集全部 <t>(富文本多段自动拼接);
/// sheet 收集每行单元格文本。仅这两类 XML 有检索价值。
final class XLSXTextParser: NSObject, XMLParserDelegate {
    enum Mode { case sharedStrings, sheet }
    private let mode: Mode
    private(set) var shared: [String]
    private(set) var rows: [String] = []

    private var siBuffer = ""
    private var lineBuffer = ""
    private var cellType = ""
    private var cellValue = ""
    private var cellText = ""
    private var collecting: String?

    init(mode: Mode, shared: [String]) {
        self.mode = mode
        self.shared = shared
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch elementName {
        case "si": siBuffer = ""
        case "row": lineBuffer = ""
        case "c":
            cellType = attributeDict["t"] ?? ""
            cellValue = ""
            cellText = ""
        case "v", "t": collecting = elementName
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let tag = collecting else { return }
        switch (mode, tag) {
        case (.sharedStrings, "t"): siBuffer += string
        case (.sheet, "v"): cellValue += string
        case (.sheet, "t"): cellText += string
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATA: Data) {
        guard let tag = collecting, let s = String(data: CDATA, encoding: .utf8) else { return }
        switch (mode, tag) {
        case (.sharedStrings, "t"): siBuffer += s
        case (.sheet, "v"): cellValue += s
        case (.sheet, "t"): cellText += s
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        collecting = nil
        switch elementName {
        case "si":
            shared.append(siBuffer)
        case "c":
            let text: String
            switch cellType {
            case "s":
                let idx = Int(cellValue) ?? -1
                text = idx >= 0 && idx < shared.count ? shared[idx] : ""
            case "inlineStr": text = cellText
            case "b", "e": text = ""          // 布尔/错误值对检索是噪声
            default: text = cellValue         // 数字/日期序列号/公式结果按原值入文
            }
            if !text.isEmpty { lineBuffer += (lineBuffer.isEmpty ? "" : " ") + text }
        case "row":
            if !lineBuffer.isEmpty { rows.append(lineBuffer) }
        default: break
        }
    }
}
