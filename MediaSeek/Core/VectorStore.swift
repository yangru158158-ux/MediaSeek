import Foundation
import SQLite3
import Accelerate

/// 媒体条目类别。photoLabel 是照片的 Vision 标签文本向量(gemma 空间),
/// 让"一只猫"这类中文查询通过多语言文本模型命中照片。
/// photoTile(批170)是截图的 3×3 分块向量(clip 空间,frame_index = 块号;-1 = 「算过」记账行)——
/// 语义:多词的截图复核用;只认 photoTile 的查询才看得到它,其它按 kind 过滤的查询不受影响
enum ItemKind: String, CaseIterable {
    case photo, photoLabel, userTag, videoFrame, videoFrameLabel, file, fileChunk, face, photoTile
}

struct SearchHit {
    let kind: ItemKind
    let refKey: String
    let frameIndex: Int
    let space: String
    let title: String?
    let date: Date?
    let score: Float
    let color: String?
}

/// 从"文件"App 导入的文件记录(书签持久化,不复制文件本身)
struct ImportedFile: Identifiable {
    let id: String
    var folderID: Int64?      // 非空表示位于某个导入的文件夹内
    var relPath: String?
    var bookmark: Data?       // 独立导入时的文件书签
    var name: String
    var size: Int64
    var addedAt: Date
    var indexed: Bool
}

/// 轻量 SQLite 向量库:每行一个归一化 float32 向量,检索用 vDSP 暴力点积
/// (768 维 × 数万条 < 10ms),足够"快速找到所有相关图片"。
final class VectorStore {
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(OpaquePointer(bitPattern: -1),
                                                 to: sqlite3_destructor_type.self)

    /// 数据库并发防护:FULLMUTEX 只保证单条 API 调用原子,跨线程的
    /// 事务/多语句序列仍会交错(构建 68 导入崩溃的归因)。所有公开方法
    /// 经串行队列执行;已在队列上的调用直接执行,事务嵌套不死锁。
    private static let dbKey = DispatchSpecificKey<UInt8>()
    private let dbQueue: DispatchQueue
    private var onDbQueue: Bool { DispatchQueue.getSpecific(key: Self.dbKey) == 1 }
    private func serialized<T>(_ work: () throws -> T) rethrows -> T {
        if onDbQueue { return try work() }
        return try dbQueue.sync(execute: work)
    }

    init() {
        dbQueue = DispatchQueue(label: "com.medseek.vectordb", qos: .userInitiated)
        dbQueue.setSpecific(key: Self.dbKey, value: 1)
    }

    // MARK: - 打开 / 建表

    func open() throws { try serialized {
        guard db == nil else { return }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MediaSeek", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("index.sqlite").path
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK else {
            throw MSError("无法打开数据库 \(path)")
        }
        db = handle
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA synchronous=NORMAL")
        try exec("CREATE TABLE IF NOT EXISTS ocr_text(ref_key TEXT PRIMARY KEY, text TEXT)")
        // 人脸处理记账:该照片已按当前人脸模型做过检测/嵌入(含 0 脸照片)。
        // 没有它,无脸照片(截图/风景)会因「缺 face 行」被每轮同步反复重处理
        try exec("CREATE TABLE IF NOT EXISTS face_done(ref_key TEXT PRIMARY KEY)")
        // 人工排除的照片:用户在人物归组里勾选「移出本组」的错误分组照片,
        // 全部人脸不参与聚类(153 用户要求:人工排除个别错误分组)
        try exec("CREATE TABLE IF NOT EXISTS face_block(ref_key TEXT PRIMARY KEY)")
        // 批191(用户 2026-11-30:「从相册删除,或者别再出现在名单,除非选择恢复,两种方式兼而有之」):
        // 排除行可以「隐藏」——照片照样不参与归组,只是不再出现在「已排除的照片」名单里,
        // 点「显示已隐藏的」才找得回来。旧行补列,默认 0 = 照常显示
        try? exec("ALTER TABLE face_block ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0")
        // 批195(用户 2026-11-30 夜:「不可能靠人脸识别正确划分、只能我手动,你要负责把用户设置保存下来,正确合并」):
        // 名字标签是怎么来的——photo = 用户亲手指定(照片详情页的「我的标签」、搜索页批量打标签、把一组命名成「A×B」);
        // name = 给整组命名时跟着打上的;auto = 归组完成后自动补的。残留清理只动 name / auto,photo 永远保留;
        // 没有记录的行是这一版之前打的(旧),不自动删,只在用户给整组命名时按「不是亲手指定的」清
        try exec("CREATE TABLE IF NOT EXISTS user_tag_origin(ref_key TEXT NOT NULL, tag TEXT NOT NULL, origin TEXT NOT NULL, PRIMARY KEY(ref_key, tag))")
        // 批202(用户 2026-12-01:「认定完除非用户改名或者排除才能修改,否则这个归组内容不能变,模型只能往里加内容」):
        // 认定后锁定——照片 → 认定时所在的组(人物名字排序后用 U+001F 隔开 + 是否「与其他人」)。归组做完 PeopleLocking.apply 套上
        try exec("CREATE TABLE IF NOT EXISTS people_lock(ref_key TEXT NOT NULL PRIMARY KEY, names TEXT NOT NULL, others INTEGER NOT NULL DEFAULT 0)")
        // 一次性迁移:132 版人脸对齐几何错误(变换顺序反+y 轴未翻转),全部对齐图
        // 是黑图、人脸嵌入彼此相同(36 张脸归一组实锤)——清空脸向量与记账,
        // 下一次同步自动全量重嵌(走修复后的对齐)
        if !UserDefaults.standard.bool(forKey: "face_align_v2") {
            try? exec("DELETE FROM items WHERE kind = 'face'")
            try? exec("DELETE FROM face_done")
            UserDefaults.standard.set(true, forKey: "face_align_v2")
        }
        // 一次性迁移 v3:135 版未按 x 排序眼位,若 Vision 的 leftEye 命名与图像
        // 左右相反,对齐脸倒立、嵌入区分度崩塌(不同人+证件聚 128 张大组)——再清一次
        if !UserDefaults.standard.bool(forKey: "face_align_v3") {
            try? exec("DELETE FROM items WHERE kind = 'face'")
            try? exec("DELETE FROM face_done")
            UserDefaults.standard.set(true, forKey: "face_align_v3")
        }
        // 一次性迁移 v4:关键点坐标一直按「整图归一化」换算,而 Vision 的
        // normalizedPoints 实为「人脸框内归一化」——眼睛被算到脸框外,错法随
        // 脸在照片里的位置/大小变化,嵌入近乎随机(同人 0.24 < 跨人 0.56,
        // CI 真实照片端到端实锤)。修的是坐标换算、模型文件未变,指纹不会
        // 触发重建,必须迁移清库重嵌
        if !UserDefaults.standard.bool(forKey: "face_align_v4") {
            try? exec("DELETE FROM items WHERE kind = 'face'")
            try? exec("DELETE FROM face_done")
            UserDefaults.standard.set(true, forKey: "face_align_v4")
        }
        // 一次性迁移 v5:入库源头加质量闸门(截图一律不索引人脸 + 苹果官方
        // 采集质量分 <0.35 过滤 + |yaw|>45° 侧脸过滤)。存量脸向量里混着截图
        // 小头像/模糊脸的「打印脸」垃圾——它们在嵌入空间互相相似、自凝成内部
        // 一致的假人物簇,任何簇级统计都杀不死(154 用户实测),只能清库按
        // 新闸门重检;真实相机照片的好脸不受影响
        if !UserDefaults.standard.bool(forKey: "face_gate_v5") {
            try? exec("DELETE FROM items WHERE kind = 'face'")
            try? exec("DELETE FROM face_done")
            UserDefaults.standard.set(true, forKey: "face_gate_v5")
        }
        // 「不相关」黑名单:term=归一化查询词,ref=被标记的结果(该查询下不再出现)
        try exec("CREATE TABLE IF NOT EXISTS query_block(term TEXT NOT NULL, ref_key TEXT NOT NULL, created_at REAL NOT NULL, UNIQUE(term, ref_key))")
        try exec("CREATE TABLE IF NOT EXISTS label_vocab(label TEXT PRIMARY KEY, vec BLOB)")
        // 人物归组持久化(162):结果快照 + 合影补认进度缓存
        try exec("CREATE TABLE IF NOT EXISTS people_results(id INTEGER PRIMARY KEY CHECK(id = 1), payload TEXT NOT NULL, ver TEXT NOT NULL)")
        try exec("CREATE TABLE IF NOT EXISTS recover_cache(ref_key TEXT PRIMARY KEY, matched TEXT NOT NULL, unexplained INTEGER NOT NULL, ver TEXT NOT NULL)")
        // 165 起缓存带归类理由(旧表补列;旧行 reason=0=正常)。理由跟随判决产生时刻,
        // 缓存命中时原样带出——单人组详情页据此标注「为什么算单人」
        try? exec("ALTER TABLE recover_cache ADD COLUMN reason INTEGER NOT NULL DEFAULT 0")
        try? exec("ALTER TABLE recover_cache ADD COLUMN note INTEGER NOT NULL DEFAULT 0")
        // 166 起缓存带逐脸匹配明细(如「共2脸: c3@0.65>c7@0.21S | c3@0.35>c7@0.20V」),
        // 单人组详情页长按照片可读——合影漏进单人组的每张照片都能给出裁决依据
        try? exec("ALTER TABLE recover_cache ADD COLUMN detail TEXT NOT NULL DEFAULT ''")
        // 批193:缓存行记「出自哪一轮归组」(旧表补列,旧行为空串):只有上一轮**做完的**那一轮写的行才能接着用——
        // 中途被掐死的那一轮写的行,簇号是那一轮的,和做完的快照的簇对不上;空串对应批193 之前存的旧快照
        try? exec("ALTER TABLE recover_cache ADD COLUMN run TEXT NOT NULL DEFAULT ''")
        try exec("""
        CREATE TABLE IF NOT EXISTS items(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          kind TEXT NOT NULL,
          ref_key TEXT NOT NULL,
          frame_index INTEGER NOT NULL DEFAULT 0,
          space TEXT NOT NULL,
          dim INTEGER NOT NULL,
          vec BLOB NOT NULL,
          title TEXT,
          created_at REAL,
          color TEXT,
          UNIQUE(kind, ref_key, frame_index)
        )
        """)
        // 旧库补列迁移:必须放在建表之后——放前面的话,新库上表还不存在,
        // ALTER 被 try? 静默吞掉,color 列就永远缺失(导致全部照片索引失败的事故)
        try? exec("ALTER TABLE items ADD COLUMN color TEXT")
        try exec("CREATE INDEX IF NOT EXISTS idx_items_kind_space ON items(kind, space)")
        try exec("""
        CREATE TABLE IF NOT EXISTS folders(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          bookmark BLOB NOT NULL,
          added_at REAL NOT NULL
        )
        """)
        try exec("""
        CREATE TABLE IF NOT EXISTS files(
          id TEXT PRIMARY KEY,
          folder_id INTEGER,
          rel_path TEXT,
          bookmark BLOB,
          name TEXT NOT NULL,
          size INTEGER DEFAULT 0,
          added_at REAL NOT NULL,
          indexed INTEGER NOT NULL DEFAULT 0
        )
        """)
        // 自愈:清剿漏绑 id 时代写入的 NULL 毒行(记录已无主,重导即重建)
        try? exec("DELETE FROM files WHERE id IS NULL")
        // 自愈:已入库但从未做过 OCR 的 PDF 置回待索引,下次同步逐页 OCR
        // (扫描件月结单此前只有文件名可搜;有 ocr_text 原文的不再折腾)
        try? exec("""
        UPDATE files SET indexed = 0
        WHERE indexed = 1 AND lower(name || COALESCE(rel_path,'')) LIKE '%.pdf'
          AND id NOT IN (SELECT ref_key FROM ocr_text)
        """)
        // 自愈:文本/表格文件在「原文入 ocr_text」改造(2MB 上限放宽/XLSX 内容索引)之前
        // 已按旧逻辑索引,置回待索引补全文;新索引器对无文字文件写 "" 占位,故至多重处理一次
        try? exec("""
        UPDATE files SET indexed = 0
        WHERE indexed = 1 AND (
            lower(name || COALESCE(rel_path,'')) LIKE '%.xlsx' OR
            lower(name || COALESCE(rel_path,'')) LIKE '%.xlsm' OR
            lower(name || COALESCE(rel_path,'')) LIKE '%.csv' OR
            lower(name || COALESCE(rel_path,'')) LIKE '%.tsv' OR
            lower(name || COALESCE(rel_path,'')) LIKE '%.txt' OR
            lower(name || COALESCE(rel_path,'')) LIKE '%.md'
          ) AND id NOT IN (SELECT ref_key FROM ocr_text)
        """)
        // 一次性迁移:历史向量未归一化(点积≠余弦,门槛随查询漂移)→ 统一单位化
        if !UserDefaults.standard.bool(forKey: "vec_norm_migrated_1") {
            var updates: [(rowid: Int64, vec: Data)] = []
            let sel = try prepare("SELECT rowid, vec, dim FROM items")
            while sqlite3_step(sel) == SQLITE_ROW {
                let d = Int(sqlite3_column_int(sel, 2))
                guard d > 0, let blob = sqlite3_column_blob(sel, 1) else { continue }
                let v = Array(UnsafeBufferPointer(
                    start: blob.assumingMemoryBound(to: Float.self), count: d))
                let norm = vDSP.dot(v, v).squareRoot()
                guard norm > 0.0001, abs(norm - 1) > 0.001 else { continue }
                var unit = v.map { $0 / norm }
                updates.append((sqlite3_column_int64(sel, 0),
                                unit.withUnsafeBytes { Data($0) }))
            }
            sqlite3_finalize(sel)
            if !updates.isEmpty {
                let upd = try prepare("UPDATE items SET vec = ? WHERE rowid = ?")
                try exec("BEGIN IMMEDIATE")
                for u in updates {
                    u.vec.withUnsafeBytes { raw in
                        _ = sqlite3_bind_blob(upd, 1, raw.baseAddress, Int32(u.vec.count), Self.transient)
                    }
                    sqlite3_bind_int64(upd, 2, u.rowid)
                    sqlite3_step(upd)
                    sqlite3_reset(upd)
                    sqlite3_clear_bindings(upd)
                }
                try exec("COMMIT")
                sqlite3_finalize(upd)
            }
            UserDefaults.standard.set(true, forKey: "vec_norm_migrated_1")
        }
    } }

    private func exec(_ sql: String) throws {
        guard let db else { throw MSError("数据库未打开") }
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "SQL 错误"
            sqlite3_free(err)
            throw MSError(msg)
        }
    }

    deinit {
        if let db { sqlite3_close_v2(db) }
    }

    // MARK: - 事务

    func beginTransaction() throws { try exec("BEGIN IMMEDIATE") }
    func endTransaction() throws { try exec("COMMIT") }
    func rollback() { try? exec("ROLLBACK") }

    // MARK: - 向量条目

    func upsert(kind: ItemKind, refKey: String, frameIndex: Int = 0,
                space: String, vector: [Float], title: String?, date: Date?,
                color: String? = nil) throws { try serialized {
        guard let db else { throw MSError("数据库未打开") }
        do {
            try upsertRow(kind: kind, refKey: refKey, frameIndex: frameIndex, space: space,
                          vector: vector, title: title, date: date, color: color)
        } catch {
            // 自愈:旧库缺 color 列时补列并重试一次
            let msg = String(cString: sqlite3_errmsg(db))
            guard msg.contains("no column named color") else { throw MSError(msg) }
            try? exec("ALTER TABLE items ADD COLUMN color TEXT")
            try upsertRow(kind: kind, refKey: refKey, frameIndex: frameIndex, space: space,
                          vector: vector, title: title, date: date, color: color)
        }
    } }

    private func upsertRow(kind: ItemKind, refKey: String, frameIndex: Int,
                           space: String, vector: [Float], title: String?, date: Date?,
                           color: String?) throws {
        guard let db else { throw MSError("数据库未打开") }
        let sql = """
        INSERT INTO items(kind, ref_key, frame_index, space, dim, vec, title, created_at, color)
        VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(kind, ref_key, frame_index) DO UPDATE SET
          space=excluded.space, dim=excluded.dim, vec=excluded.vec,
          title=excluded.title, created_at=excluded.created_at, color=excluded.color
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        let v = vector
        let dim = v.count
        let blobSize = dim * MemoryLayout<Float>.size
        try v.withUnsafeBytes { raw in
            sqlite3_bind_text(stmt, 1, kind.rawValue, -1, Self.transient)
            sqlite3_bind_text(stmt, 2, refKey, -1, Self.transient)
            sqlite3_bind_int(stmt, 3, Int32(frameIndex))
            sqlite3_bind_text(stmt, 4, space, -1, Self.transient)
            sqlite3_bind_int(stmt, 5, Int32(dim))
            _ = raw.baseAddress.map { sqlite3_bind_blob(stmt, 6, $0, Int32(blobSize), Self.transient) }
            if let title { sqlite3_bind_text(stmt, 7, title, -1, Self.transient) }
            else { sqlite3_bind_null(stmt, 7) }
            sqlite3_bind_double(stmt, 8, date?.timeIntervalSince1970 ?? 0)
            if let color { sqlite3_bind_text(stmt, 9, color, -1, Self.transient) }
            else { sqlite3_bind_null(stmt, 9) }
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw MSError(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    func refKeys(kinds: [ItemKind]) throws -> Set<String> { try serialized {
        guard let db else { return [] }
        let ph = kinds.map { _ in "?" }.joined(separator: ",")
        let stmt = try prepare("SELECT DISTINCT ref_key FROM items WHERE kind IN (\(ph))")
        defer { sqlite3_finalize(stmt) }
        for (i, k) in kinds.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), k.rawValue, -1, Self.transient)
        }
        var result: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) {
                result.insert(String(cString: c))
            }
        }
        return result
    } }

    /// 库同步:删除已不在系统相册里的条目
    func removeRefs(kinds: [ItemKind], notIn keep: Set<String>) throws { try serialized {
        guard let db else { return }
        let existing = try refKeys(kinds: kinds)
        let stale = existing.subtracting(keep)
        guard !stale.isEmpty else { return }
        // 批173:删的是图,App 自身截图的集合跟着重算
        appSelfCache = nil
        let ph = kinds.map { _ in "?" }.joined(separator: ",")
        let stmt = try prepare("DELETE FROM items WHERE kind IN (\(ph)) AND ref_key = ?")
        defer { sqlite3_finalize(stmt) }
        try exec("BEGIN")
        let ocrStmt = try prepare("DELETE FROM ocr_text WHERE ref_key = ?")
        defer { sqlite3_finalize(ocrStmt) }
        let faceDoneStmt = try prepare("DELETE FROM face_done WHERE ref_key = ?")
        defer { sqlite3_finalize(faceDoneStmt) }
        for key in stale {
            for (i, k) in kinds.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), k.rawValue, -1, Self.transient)
            }
            sqlite3_bind_text(stmt, Int32(kinds.count + 1), key, -1, Self.transient)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(ocrStmt, 1, key, -1, Self.transient)
            sqlite3_step(ocrStmt)
            sqlite3_reset(ocrStmt)
            sqlite3_clear_bindings(ocrStmt)
            sqlite3_bind_text(faceDoneStmt, 1, key, -1, Self.transient)
            sqlite3_step(faceDoneStmt)
            sqlite3_reset(faceDoneStmt)
            sqlite3_clear_bindings(faceDoneStmt)
        }
        try exec("COMMIT")
    } }

    func removeByRef(kind: ItemKind, refKey: String) throws { try serialized {
        let stmt = try prepare("DELETE FROM items WHERE kind = ? AND ref_key = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, kind.rawValue, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, refKey, -1, Self.transient)
        sqlite3_step(stmt)
    } }

    // MARK: - 截图分块向量(批170)

    /// 算过分块的截图(有 photoTile 行,含「算过但没有非空白块」的 -1 记账行)。
    /// 搜索端「这张截图验得了」与索引端「这张截图还用不用算」都看它
    func refKeysWithTiles() throws -> Set<String> { try serialized {
        guard let db else { return [] }
        let stmt = try prepare("SELECT DISTINCT ref_key FROM items WHERE kind = 'photoTile'")
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) {
                out.insert(String(cString: c))
            }
        }
        return out
    } }

    /// 给定截图里,各块向量与 query 的最高点积。只看块行(frame_index ≥ 0),-1 记账行不算;
    /// 返回 refKey → (最高分, 块号),没有块向量的截图不出现。blob 字节数与 dim 不一致的坏行跳过
    /// (同 allPhotoVectors 的防越界读)。IN 列表分片绑定,走 UNIQUE(kind, ref_key, frame_index) 索引
    func tileBest(space: String, refKeys: [String], query: [Float]) throws -> [String: (score: Float, tile: Int)] { try serialized {
        guard let db, !refKeys.isEmpty, !query.isEmpty else { return [:] }
        var out: [String: (score: Float, tile: Int)] = [:]
        for chunkStart in stride(from: 0, to: refKeys.count, by: 400) {
            let part = Array(refKeys[chunkStart..<min(chunkStart + 400, refKeys.count)])
            let marks = Array(repeating: "?", count: part.count).joined(separator: ",")
            let stmt = try prepare("""
            SELECT ref_key, frame_index, dim, vec FROM items
            WHERE kind = 'photoTile' AND space = ? AND frame_index >= 0 AND ref_key IN (\(marks))
            """)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, space, -1, Self.transient)
            for (i, id) in part.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 2), id, -1, Self.transient)
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let k = sqlite3_column_text(stmt, 0) else { continue }
                let refKey = String(cString: k)
                let dim = Int(sqlite3_column_int(stmt, 2))
                guard dim == query.count, let blob = sqlite3_column_blob(stmt, 3),
                      sqlite3_column_bytes(stmt, 3) == dim * 4 else { continue }
                let v = blob.assumingMemoryBound(to: Float.self)
                let score = vDSP.dot(Array(UnsafeBufferPointer(start: v, count: dim)), query)
                let tile = Int(sqlite3_column_int(stmt, 1))
                if let cur = out[refKey], cur.score >= score { continue }
                out[refKey] = (score, tile)
            }
        }
        return out
    } }

    /// 替换某张截图的分块向量:同一个事务里先删该 ref 的全部 photoTile 行,再写 -1 记账行与各块
    /// (frame_index = 块号)。记账行 = 「这张截图算过了」——全是空白块的截图也有它,不会每轮同步重算;
    /// 它的向量是零向量(维度同块向量),只存在于 photoTile 这个 kind 下,搜索端只看 frame_index ≥ 0 的行。
    /// 任一块维度不对整批不写(抛错),不会留下半套
    func replacePhotoTiles(refKey: String, space: String, dim: Int, date: Date?,
                           tiles: [(index: Int, vector: [Float])]) throws { try serialized {
        guard let db else { throw MSError("数据库未打开") }
        guard dim > 0, tiles.allSatisfy({ $0.vector.count == dim }) else { throw MSError("分块向量维度不对") }
        try exec("BEGIN IMMEDIATE")
        do {
            let del = try prepare("DELETE FROM items WHERE kind = 'photoTile' AND ref_key = ?")
            defer { sqlite3_finalize(del) }
            sqlite3_bind_text(del, 1, refKey, -1, Self.transient)
            guard sqlite3_step(del) == SQLITE_DONE else { throw MSError(String(cString: sqlite3_errmsg(db))) }
            try upsertRow(kind: .photoTile, refKey: refKey, frameIndex: -1, space: space,
                          vector: [Float](repeating: 0, count: dim), title: nil, date: date, color: nil)
            for t in tiles {
                try upsertRow(kind: .photoTile, refKey: refKey, frameIndex: t.index, space: space,
                              vector: t.vector, title: nil, date: date, color: nil)
            }
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    } }

    /// 清掉全部分块行(分块算法版本变了:旧块向量与新线表不可比,下一轮同步按「没有记账行」全量重算)。
    /// 换图像模型不走这里——wipeClipVectors 清的是整个 clip 空间,分块行同空间,一并清掉
    func removeAllPhotoTiles() throws { try serialized {
        try exec("DELETE FROM items WHERE kind = 'photoTile'")
    } }

    func counts() throws -> [ItemKind: Int] { try serialized {
        guard let db else { return [:] }
        // 批170:photoTile(截图分块向量)也不进资料库页的计数
        let stmt = try prepare("""
        SELECT kind, COUNT(DISTINCT ref_key) FROM items
        WHERE kind NOT IN ('photoLabel','userTag','photoTile') GROUP BY kind
        """)
        defer { sqlite3_finalize(stmt) }
        var out: [ItemKind: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let k = String(cString: sqlite3_column_text(stmt, 0))
            if let kind = ItemKind(rawValue: k) {
                out[kind] = Int(sqlite3_column_int(stmt, 1))
            }
        }
        return out
    } }

    func deleteAll() throws { try serialized {
        try exec("DELETE FROM items")
        try exec("UPDATE files SET indexed = 0")
    } }

    // MARK: - App 自身截图(批173):一律不进画面通道

    /// 「App 自身」的图 = OCR 正文里读得出「智搜」的照片 / 视频(判定与来由见 AppSelfText)。
    /// 这里只管缓存与排除:search / searchRelative 跳过它的照片 / 视频帧 / 截图分块行,
    /// allPhotoLabels / allVideoFrameLabels 跳过它的牌——所有画面搜索路径都经过这几个函数,
    /// 按分数定的线(精选线、尾线、相对分)也就不会再被它抬高。文字通道(searchOCRText)、
    /// 用户标签、人脸、资料库计数都不动:搜图里的字还能找到它。
    /// 缓存只在串行队列(serialized)里读写:saveOCR 写完置空、removeRefs 删图置空;
    /// 另有 5 秒有效期兜底(漏掉的写入路径最多让一张新截图多出现 5 秒)。
    /// 重算 = ocr_text 表一次 LIKE 扫描 + 命中行逐条看
    private static let appSelfKinds: Set<ItemKind> = [.photo, .videoFrame, .photoTile]
    private static let appSelfCacheTTL: TimeInterval = 5
    private var appSelfCache: (at: Date, refs: Set<String>)?

    /// 库里当前的 App 自身图(诊断用)
    func appSelfRefs() -> Set<String> { serialized { appSelfRefsLocked() } }

    private func appSelfRefsLocked() -> Set<String> {
        if let c = appSelfCache, Date().timeIntervalSince(c.at) < Self.appSelfCacheTTL { return c.refs }
        var refs: Set<String> = []
        // 这条查询失败(语句有 Python 同构模拟,理论上不会)也不能拦住检索:当成没有 App 自身图。
        // 预筛三支:标题「智」(搜索页)、页签栏的「资料库」(批176:人物归组 / 设置页没有「智搜」标题)、
        // 详情页的「我的标签」(批178:弹层,标题栏和页签栏都拍不到)
        if db != nil, let stmt = try? prepare("""
                SELECT o.ref_key, o.text FROM ocr_text o
                WHERE (o.text LIKE '%\(AppSelfText.markerHead)%' OR o.text LIKE '%\(AppSelfText.tabBarKey)%'
                       OR o.text LIKE '%\(AppSelfText.detailMarker)%')
                  AND EXISTS (SELECT 1 FROM items i WHERE i.ref_key = o.ref_key AND i.kind IN ('photo', 'videoFrame'))
                """) {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let k = sqlite3_column_text(stmt, 0), let t = sqlite3_column_text(stmt, 1) else { continue }
                let raw = String(cString: t)
                if AppSelfText.isAppSelf(ocr: Self.splitSpeech(raw)?.ocr ?? raw) {
                    refs.insert(String(cString: k))
                }
            }
        }
        appSelfCache = (Date(), refs)
        return refs
    }

    /// 余弦检索(向量写入时已归一化,点积即余弦)
    func search(space: String, kinds: [ItemKind], query: [Float],
                limit: Int, minScore: Float, among: Set<String>? = nil) throws -> [SearchHit] { try serialized {
        guard let db else { return [] }
        // 批173:App 自身的截图不进画面通道(只有照片 / 视频帧 / 截图分块类行才查集合)
        var appSelf: Set<String> = []
        if kinds.contains(where: { Self.appSelfKinds.contains($0) }) { appSelf = appSelfRefsLocked() }
        let ph = kinds.map { _ in "?" }.joined(separator: ",")
        let stmt = try prepare("""
        SELECT kind, ref_key, frame_index, title, created_at, dim, vec, color
        FROM items WHERE space = ? AND kind IN (\(ph))
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, space, -1, Self.transient)
        for (i, k) in kinds.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 2), k.rawValue, -1, Self.transient)
        }
        let q = query
        var hits: [SearchHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let kind = ItemKind(rawValue: String(cString: sqlite3_column_text(stmt, 0))) ?? .file
            let refKey = String(cString: sqlite3_column_text(stmt, 1))
            // 结果内限定:只对基数集合内的行算分(全表扫描成本不变)
            if let among, !among.contains(refKey) { continue }
            if !appSelf.isEmpty, Self.appSelfKinds.contains(kind), appSelf.contains(refKey) { continue }
            let frameIndex = Int(sqlite3_column_int(stmt, 2))
            let title = sqlite3_column_type(stmt, 3) == SQLITE_NULL
                ? nil : String(cString: sqlite3_column_text(stmt, 3))
            let ts = sqlite3_column_double(stmt, 4)
            let date = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
            let dim = Int(sqlite3_column_int(stmt, 5))
            guard dim == q.count, let blob = sqlite3_column_blob(stmt, 6) else { continue }
            let v = blob.assumingMemoryBound(to: Float.self)
            let score = vDSP.dot(Array(UnsafeBufferPointer(start: v, count: dim)), q)
            let color = sqlite3_column_type(stmt, 7) == SQLITE_NULL
                ? nil : String(cString: sqlite3_column_text(stmt, 7))
            if score >= minScore {
                hits.append(SearchHit(kind: kind, refKey: refKey, frameIndex: frameIndex,
                                      space: space, title: title, date: date, score: score,
                                      color: color))
            }
        }
        return Array(hits.sorted { $0.score > $1.score }.prefix(limit))
    } }

    /// 相对分检索(批153,用户「做」;批156 起默认打开)。
    /// 绝对分 ≥ minAbs 的行,再用参照词向量(refs = 参照词数 × dim,按行连续)算这一行
    /// 对全部参照词的分数,得标准化相对分 z = (查询分 − 均值) / 标准差,返回 z ≥ minZ 的行,
    /// 按 z 从高到低排(下游按名次融合,通道内的顺序就是显示顺序;hit 的 score 仍是查询分)。
    /// 排序取 z 不取绝对分的依据(批152 数据,相对分命中内部):前 20 张按 z 排命中率 69%、
    /// 按绝对分 59%;前 10 张持平(58% 对 59%)——差别不大,取与筛选条件一致的 z。
    /// 依据=批152 装机数据(66 词 × 13553 张):绝对分在真实相册上分不开真伪——真命中九成
    /// 落在 0.07~0.157;同一个词在「这张照片自己的分数分布」里有多突出,分得开得多
    /// (同精度 86% 下召回 4.7% → 20.1%)。参照词的个数、阈值都跟着那份数据走,改词表要重量。
    /// 只给 minAbs 以上的行算参照分;不落库、不改索引。
    /// 批166 仪器参数 only:给了就只算这些 ref 的 z(语义:交集取证用,十来张图 × 66 个参照分,
    /// 开销可忽略);不给 = 全库,其余调用点的行为不变
    func searchRelative(space: String, kinds: [ItemKind], query: [Float], refs: [Float],
                        limit: Int, minAbs: Float, minZ: Float, only: [String]? = nil) throws -> [(hit: SearchHit, z: Float)] { try serialized {
        guard let db, !query.isEmpty, !refs.isEmpty, refs.count % query.count == 0 else { return [] }
        // 批173:App 自身的截图不进画面通道
        var appSelf: Set<String> = []
        if kinds.contains(where: { Self.appSelfKinds.contains($0) }) { appSelf = appSelfRefsLocked() }
        let dim = query.count
        let refCount = refs.count / dim
        // 参照向量按行切成数组(vDSP.dot 吃数组;只切一次,循环里复用)
        var refRows: [[Float]] = []
        refRows.reserveCapacity(refCount)
        for i in 0..<refCount {
            refRows.append(Array(refs[(i * dim)..<((i + 1) * dim)]))
        }
        let ph = kinds.map { _ in "?" }.joined(separator: ",")
        var scope = ""
        if let only, !only.isEmpty {
            scope = " AND ref_key IN (\(Array(repeating: "?", count: only.count).joined(separator: ",")))"
        }
        let stmt = try prepare("""
        SELECT kind, ref_key, frame_index, title, created_at, dim, vec, color
        FROM items WHERE space = ? AND kind IN (\(ph))\(scope)
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, space, -1, Self.transient)
        for (i, k) in kinds.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 2), k.rawValue, -1, Self.transient)
        }
        if let only {
            for (i, id) in only.enumerated() {
                sqlite3_bind_text(stmt, Int32(kinds.count + 2 + i), id, -1, Self.transient)
            }
        }
        var out: [(hit: SearchHit, z: Float)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let kind = ItemKind(rawValue: String(cString: sqlite3_column_text(stmt, 0))) ?? .file
            let refKey = String(cString: sqlite3_column_text(stmt, 1))
            // 批173:App 自身的截图不进画面通道(先跳,省掉 66 个参照分)
            if !appSelf.isEmpty, Self.appSelfKinds.contains(kind), appSelf.contains(refKey) { continue }
            let rowDim = Int(sqlite3_column_int(stmt, 5))
            guard rowDim == dim, let blob = sqlite3_column_blob(stmt, 6) else { continue }
            let v = blob.assumingMemoryBound(to: Float.self)
            let vec = Array(UnsafeBufferPointer(start: v, count: dim))
            let score = vDSP.dot(vec, query)
            guard score >= minAbs else { continue }
            // 这一行的参照分均值与(总体)标准差
            var sum: Float = 0
            var sumsq: Float = 0
            for r in refRows {
                let x = vDSP.dot(vec, r)
                sum += x
                sumsq += x * x
            }
            let n = Float(refCount)
            let mean = sum / n
            let variance = sumsq / n - mean * mean
            guard variance > 1e-10 else { continue }
            let z = (score - mean) / variance.squareRoot()
            guard z >= minZ else { continue }
            let frameIndex = Int(sqlite3_column_int(stmt, 2))
            let title = sqlite3_column_type(stmt, 3) == SQLITE_NULL
                ? nil : String(cString: sqlite3_column_text(stmt, 3))
            let ts = sqlite3_column_double(stmt, 4)
            let date = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
            let color = sqlite3_column_type(stmt, 7) == SQLITE_NULL
                ? nil : String(cString: sqlite3_column_text(stmt, 7))
            out.append((SearchHit(kind: kind, refKey: refKey, frameIndex: frameIndex,
                                  space: space, title: title, date: date, score: score,
                                  color: color), z))
        }
        return Array(out.sorted { $0.z > $1.z }.prefix(limit))
    } }

    // MARK: - 导入文件

    func addFolder(bookmark: Data) throws -> Int64 { try serialized {
        let stmt = try prepare("INSERT INTO folders(bookmark, added_at) VALUES(?,?)")
        defer { sqlite3_finalize(stmt) }
        _ = bookmark.withUnsafeBytes { sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32(bookmark.count), Self.transient) }
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("写入文件夹记录失败") }
        return sqlite3_last_insert_rowid(db)
    } }

    func folderBookmark(id: Int64) throws -> Data { try serialized {
        let stmt = try prepare("SELECT bookmark FROM folders WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let blob = sqlite3_column_blob(stmt, 0) else {
            throw MSError("找不到源文件夹,可能已被移动或删除")
        }
        return Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 0)))
    } }

    // MARK: - 用户标签(人名/主题)

    func userTags(forRefKey refKey: String) throws -> [String] { try serialized {
        guard let db else { return [] }
        let stmt = try prepare("SELECT title FROM items WHERE kind = 'userTag' AND ref_key = ? ORDER BY id")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) {
                out.append(String(cString: c))
            }
        }
        return out
    } }

    /// 全部照片标签行(检索端做 token 级精确匹配用)
    func allPhotoLabels() throws -> [(refKey: String, title: String)] { try serialized {
        guard let db else { return [] }
        let appSelf = appSelfRefsLocked()
        let stmt = try prepare("SELECT ref_key, title FROM items WHERE kind = 'photoLabel' AND title IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        var out: [(String, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let refKey = String(cString: sqlite3_column_text(stmt, 0))
            // 批173:App 自身截图的牌不算
            if appSelf.contains(refKey) { continue }
            out.append((refKey, String(cString: sqlite3_column_text(stmt, 1))))
        }
        return out.map { (refKey: $0.0, title: $0.1) }
    } }

    /// 全部视频帧标签行(视频侧的标签精确通道数据源)
    func allVideoFrameLabels() throws -> [(refKey: String, title: String)] { try serialized {
        guard let db else { return [] }
        let appSelf = appSelfRefsLocked()
        let stmt = try prepare("SELECT ref_key, title FROM items WHERE kind = 'videoFrameLabel' AND title IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        var out: [(String, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let refKey = String(cString: sqlite3_column_text(stmt, 0))
            // 批173:App 自身的录屏(帧里读得出「智搜」)的牌不算
            if appSelf.contains(refKey) { continue }
            out.append((refKey, String(cString: sqlite3_column_text(stmt, 1))))
        }
        return out.map { (refKey: $0.0, title: $0.1) }
    } }

    /// 用户标签子串精确匹配(中文)。不设小上限:命名一次写几百上千张同名标签
    /// (程玉婷 894 张),LIMIT 80 会把名字搜索拦腰截断(163 用户实测"该 894 只回
    /// 80 几")——与检索 topK(4000)同额
    func searchUserTags(query: String) throws -> [String] { try serialized {
        guard let db, !query.isEmpty else { return [] }
        let escaped = query
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let stmt = try prepare("SELECT ref_key FROM items WHERE kind = 'userTag' AND title LIKE ? ESCAPE '\\' LIMIT 4000")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, "%\(escaped)%", -1, Self.transient)
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return out
    } }

    // MARK: 「不相关」黑名单(该查询词下不再出现的标记)

    func blockRef(term: String, refKey: String) throws { try serialized {
        guard let db else { throw MSError("数据库未打开") }
        let stmt = try prepare("INSERT OR REPLACE INTO query_block(term, ref_key, created_at) VALUES(?,?,?)")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, term, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, refKey, -1, Self.transient)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw MSError("黑名单写入失败: \(String(cString: sqlite3_errmsg(db)))")
        }
    } }

    func unblockRef(term: String, refKey: String) throws { try serialized {
        guard let db else { throw MSError("数据库未打开") }
        let stmt = try prepare("DELETE FROM query_block WHERE term = ? AND ref_key = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, term, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, refKey, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw MSError("黑名单移除失败: \(String(cString: sqlite3_errmsg(db)))")
        }
    } }

    func blockedRefs(term: String) throws -> Set<String> { try serialized {
        guard let db, !term.isEmpty else { return [] }
        let stmt = try prepare("SELECT ref_key FROM query_block WHERE term = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, term, -1, Self.transient)
        var out: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.insert(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return out
    } }

    /// 库内标签词典:全部照片/视频帧标签及出现次数(降序)——「图像模型能识别哪些英文词」的精确答案
    /// 视频按帧计(同一标签出现在 3 帧=3 次),照片每张 1 行
    func labelVocabCounts() throws -> [(label: String, count: Int)] { try serialized {
        guard let db else { return [] }
        let stmt = try prepare("""
            SELECT title FROM items
            WHERE kind IN ('photoLabel','videoFrameLabel') AND title IS NOT NULL
            """)
        defer { sqlite3_finalize(stmt) }
        var counts: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            // 每行 title 是该照片/帧的标签串("food, fried_egg, ..."),拆开累计
            let title = String(cString: sqlite3_column_text(stmt, 0))
            for label in title.components(separatedBy: ", ") where !label.isEmpty {
                counts[label, default: 0] += 1
            }
        }
        return counts.sorted { $0.value > $1.value }.map { (label: $0.key, count: $0.value) }
    } }

    /// 某索引对象已记录的主色调(任取一行)
    func colorForRef(_ refKey: String) -> String? { try serialized {
        guard let db, let stmt = try? prepare("SELECT color FROM items WHERE ref_key = ? AND color IS NOT NULL LIMIT 1") else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_text(stmt, 0) != nil else { return nil }
        return String(cString: sqlite3_column_text(stmt, 0))
    } }

    /// 批量取一批 ref 的主色调(第六十八批)。items 只有 (kind,ref_key,frame_index)
    /// 复合唯一索引,WHERE ref_key=? 走全表扫——resolve 对每条命中逐个 colorForRef,
    /// OCR 洪泛类大结果集(id 实测 1,690 条)被拖到 22s。一次 IN 分块把扫描次数
    /// 从 O(命中数) 压到 O(块数)。行为与逐条取一致:无色行/缺行者不进结果表
    func colors(for refs: [String]) -> [String: String] { try serialized {
        guard let db, !refs.isEmpty else { return [:] }
        var out: [String: String] = [:]
        let unique = Array(Set(refs))
        // 900/块:留在 SQLite 变量数上限(999)之内,跨版本安全
        for start in stride(from: 0, to: unique.count, by: 900) {
            let chunk = Array(unique[start..<min(start + 900, unique.count)])
            // 批133修(291 装机实锤):占位符拼接 ",?"×(n-1)+"?" 在 n≥2 时产出
            // "IN (,??)" 语法错,try? prepare 静默吞掉→本函数批68 以来对任何
            // ≥2 张的查询恒返回空表(颜色诊断永远 缺失=总数、DisplayHit 色恒空)
            // —色数据一直在库里,读端瞎了;291 日记反证:OR color IS NULL 自愈
            // 一张都没拉(处理6+0/3.8s),色列非空。改全库既有正确写法(819/1131 同款)
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard let stmt = try? prepare(
                "SELECT ref_key, color FROM items WHERE color IS NOT NULL AND ref_key IN (\(placeholders))")
            else {
                // 批133:prepare 失败不再静默——SQL 拼错类缺陷必须第一时间上日记
                IndexingCoordinator.DiagLog.shared.event("颜色批量查询 prepare 失败(块=\(chunk.count),占位符=\(placeholders))")
                continue
            }
            defer { sqlite3_finalize(stmt) }
            for (i, r) in chunk.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), r, -1, Self.transient)
            }
            while sqlite3_step(stmt) == SQLITE_ROW,
                  let key = sqlite3_column_text(stmt, 0), let color = sqlite3_column_text(stmt, 1) {
                out[String(cString: key)] = String(cString: color)
            }
        }
        return out
    } }

    /// 某照片的整图 SigLIP 向量(合影计数兜底用;与检索/查重同源)。
    /// blob 字节数与 dim 不一致(截断/坏行)返回 nil,不越界读。
    func clipVector(ref: String) -> [Float]? { try serialized {
        // 批75一修(42b9f93):不再限定 frame_index=0——全量重建开跑会把全部照片
        // 行打成 -1 标记(markAllPhotosForEnrichment),旧查询在整个重建窗口
        // (可达数小时)对全部照片取不到向量,PeopleView 合影计数兜底全库降级
        // (验收 low)。该查询只喂锚点对比用,快扫向量与富集向量同源同维,
        // 取任意一行即可;双行残留态(批74 upsertPhotoEnriched 的 upsert 与
        // DELETE 非同事务,DELETE 失败可留双行)LIMIT 1 也能取到
        guard let db, let stmt = try? prepare("SELECT vec, dim FROM items WHERE kind = 'photo' AND ref_key = ? LIMIT 1") else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, ref, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let dim = Int(sqlite3_column_int(stmt, 1))
        let n = Int(sqlite3_column_bytes(stmt, 0))
        guard dim > 0, n == dim * 4 else { return nil }
        var vec = [Float](repeating: 0, count: dim)
        if let base = sqlite3_column_blob(stmt, 0) { memcpy(&vec, base, n) }
        return vec
    } }

    /// 已索引照片数(空态提示用)
    func countPhotos() -> Int { try serialized {
        guard let db, let stmt = try? prepare("SELECT COUNT(*) FROM items WHERE kind = 'photo'") else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    } }

    /// 全部去重标签字符串(语义路由的封闭词表)
    func allDistinctLabels() throws -> [String] { try serialized {
        guard let db else { return [] }
        let stmt = try prepare("SELECT DISTINCT title FROM items WHERE kind = 'photoLabel' AND title IS NOT NULL")
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return out
    } }

    /// 标签词向量表(把任意中文查询路由到库内实际存在的英文标签)
    func labelVocab() throws -> [(label: String, vec: [Float])] { try serialized {
        guard let db else { return [] }
        let stmt = try prepare("SELECT label, vec FROM label_vocab")
        defer { sqlite3_finalize(stmt) }
        var out: [(String, [Float])] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let label = String(cString: sqlite3_column_text(stmt, 0))
            let n = Int(sqlite3_column_bytes(stmt, 1))
            var vec = [Float](repeating: 0, count: n / 4)
            if let base = sqlite3_column_blob(stmt, 1) {
                memcpy(&vec, base, n)
            }
            out.append((label, vec))
        }
        return out.map { (label: $0.0, vec: $0.1) }
    } }

    func saveLabelVec(_ label: String, vec: [Float]) throws { try serialized {
        let stmt = try prepare("INSERT OR REPLACE INTO label_vocab(label, vec) VALUES(?,?)")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, label, -1, Self.transient)
        _ = vec.withUnsafeBufferPointer { buf in
            sqlite3_bind_blob(stmt, 2, buf.baseAddress, Int32(buf.count * 4), Self.transient)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("标签词向量保存失败") }
    } }

    /// 移除某照片/视频/文件的**全部**索引行(各类型)
    func removeEverythingForRef(_ refKey: String) throws { try serialized {
        let stmt = try prepare("DELETE FROM items WHERE ref_key = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
        sqlite3_step(stmt)
        let stmt2 = try prepare("DELETE FROM ocr_text WHERE ref_key = ?")
        defer { sqlite3_finalize(stmt2) }
        sqlite3_bind_text(stmt2, 1, refKey, -1, Self.transient)
        sqlite3_step(stmt2)
        let stmt3 = try prepare("DELETE FROM face_done WHERE ref_key = ?")
        defer { sqlite3_finalize(stmt3) }
        sqlite3_bind_text(stmt3, 1, refKey, -1, Self.transient)
        sqlite3_step(stmt3)
        // 批190:排除行一并清掉——照片从相册删了以后,不该还挂在「已排除照片」里占个数
        let stmt4 = try prepare("DELETE FROM face_block WHERE ref_key = ?")
        defer { sqlite3_finalize(stmt4) }
        sqlite3_bind_text(stmt4, 1, refKey, -1, Self.transient)
        sqlite3_step(stmt4)
        let stmt5 = try prepare("DELETE FROM user_tag_origin WHERE ref_key = ?")
        defer { sqlite3_finalize(stmt5) }
        sqlite3_bind_text(stmt5, 1, refKey, -1, Self.transient)
        sqlite3_step(stmt5)
        let stmt6 = try prepare("DELETE FROM people_lock WHERE ref_key = ?")
        defer { sqlite3_finalize(stmt6) }
        sqlite3_bind_text(stmt6, 1, refKey, -1, Self.transient)
        sqlite3_step(stmt6)
    } }

    func deleteUserTag(refKey: String, tag: String) throws { try serialized {
        let stmt = try prepare("DELETE FROM items WHERE kind = 'userTag' AND ref_key = ? AND title = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, tag, -1, Self.transient)
        sqlite3_step(stmt)
        let origin = try prepare("DELETE FROM user_tag_origin WHERE ref_key = ? AND tag = ?")
        defer { sqlite3_finalize(origin) }
        sqlite3_bind_text(origin, 1, refKey, -1, Self.transient)
        sqlite3_bind_text(origin, 2, tag, -1, Self.transient)
        sqlite3_step(origin)
    } }

    /// 名字标签的来源(批195,表 user_tag_origin):亲手指定(photo)> 给整组命名时打的(name)> 归组后自动补的(auto)
    enum TagOrigin {
        static let photo = "photo"
        static let name = "name"
        static let auto = "auto"
    }

    /// 记下某个标签是哪来的;已有记录时只升不降(photo > name > auto)。SQL 与 scripts/sim_tag_origin_test.py 同构
    func setUserTagOrigin(refKey: String, tag: String, origin: String) throws { try serialized {
        guard let db else { return }
        let stmt = try prepare("""
        INSERT INTO user_tag_origin(ref_key, tag, origin) VALUES(?, ?, ?)
        ON CONFLICT(ref_key, tag) DO UPDATE SET origin = excluded.origin
        WHERE (CASE excluded.origin WHEN 'photo' THEN 3 WHEN 'name' THEN 2 ELSE 1 END)
            >= (CASE origin WHEN 'photo' THEN 3 WHEN 'name' THEN 2 ELSE 1 END)
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, tag, -1, Self.transient)
        sqlite3_bind_text(stmt, 3, origin, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("标签来源记不上") }
    } }

    /// 带着某个标签(名字整词相同)的照片编号(批193 加,批195 扩)。`origins` 不给或为空:全部;
    /// 给了就只取这些来源的(`includeLegacy` 同时为真时,这一版之前打的、没有来源记录的也算)
    func refKeysWithUserTag(_ tag: String, origins: Set<String>? = nil, includeLegacy: Bool = false) throws -> [String] { try serialized {
        guard let db, !tag.isEmpty else { return [] }
        let picked = (origins?.isEmpty == false) ? origins! : nil
        let sql: String
        if let picked {
            let marks = "('" + picked.sorted().joined(separator: "','") + "')"
            let legacy = includeLegacy ? " OR o.origin IS NULL" : ""
            sql = "SELECT DISTINCT i.ref_key FROM items i LEFT JOIN user_tag_origin o ON o.ref_key = i.ref_key AND o.tag = i.title WHERE i.kind = 'userTag' AND i.title = ? AND (o.origin IN \(marks)\(legacy))"
        } else {
            sql = "SELECT DISTINCT ref_key FROM items WHERE kind = 'userTag' AND title = ?"
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, tag, -1, Self.transient)
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
        }
        return out
    } }

    /// 一批照片上的全部标签与各自的来源(批195:单人组页面里找残留);来源为 nil = 这之前打的(旧)
    func userTagsWithOrigin(forRefs refKeys: [String]) throws -> [String: [(tag: String, origin: String?)]] { try serialized {
        var out: [String: [(tag: String, origin: String?)]] = [:]
        guard let db, !refKeys.isEmpty else { return out }
        for chunkStart in stride(from: 0, to: refKeys.count, by: 400) {
            let part = Array(refKeys[chunkStart..<min(chunkStart + 400, refKeys.count)])
            let marks = String(repeating: "?,", count: part.count)
            let stmt = try prepare("SELECT i.ref_key, i.title, o.origin FROM items i LEFT JOIN user_tag_origin o ON o.ref_key = i.ref_key AND o.tag = i.title WHERE i.kind = 'userTag' AND i.ref_key IN (\(marks.dropLast()))")
            defer { sqlite3_finalize(stmt) }
            for (i, id) in part.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), id, -1, Self.transient)
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let r = sqlite3_column_text(stmt, 0), let t = sqlite3_column_text(stmt, 1) else { continue }
                out[String(cString: r), default: []].append(
                    (tag: String(cString: t), origin: sqlite3_column_text(stmt, 2).map { String(cString: $0) }))
            }
        }
        return out
    } }


    /// 批量删除一组照片上的某个标签(人物重命名=覆盖:先删旧名再写新名,
    /// 否则一个人身上累积两个名字、搜谁都命中,155 用户点名要求覆盖语义)
    func deleteUserTag(_ tag: String, refs: [String]) throws { try serialized {
        guard !refs.isEmpty else { return }
        let marks = String(repeating: "?,", count: refs.count)
        let stmt = try prepare("DELETE FROM items WHERE kind = 'userTag' AND title = ? AND ref_key IN (\(marks.dropLast()))")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, tag, -1, Self.transient)
        for (i, ref) in refs.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 2), ref, -1, Self.transient)
        }
        sqlite3_step(stmt)
        // 批195:来源记录一并删
        let origin = try prepare("DELETE FROM user_tag_origin WHERE tag = ? AND ref_key IN (\(marks.dropLast()))")
        defer { sqlite3_finalize(origin) }
        sqlite3_bind_text(origin, 1, tag, -1, Self.transient)
        for (i, ref) in refs.enumerated() {
            sqlite3_bind_text(origin, Int32(i + 2), ref, -1, Self.transient)
        }
        sqlite3_step(origin)
    } }

    /// 清空全部人名标签(人物归组「取消命名」用):标签行连向量一起删。
    /// 聚类只看 face 向量,清标签不影响分组结构,组名回到「未命名」
    func deleteAllUserTags() throws { try serialized {
        let stmt = try prepare("DELETE FROM items WHERE kind = 'userTag'")
        defer { sqlite3_finalize(stmt) }
        sqlite3_step(stmt)
        let origin = try prepare("DELETE FROM user_tag_origin")
        defer { sqlite3_finalize(origin) }
        sqlite3_step(origin)
        let lock = try prepare("DELETE FROM people_lock")
        defer { sqlite3_finalize(lock) }
        sqlite3_step(lock)
    } }

    // MARK: - 认定后锁定(批202,表 people_lock)

    /// 全部锁定(或一批照片的):照片编号 → 认定时所在的组。空结果 = 还没人认定过
    func peopleLocks(refs: [String]? = nil) throws -> [String: PeopleLocking.Key] { try serialized {
        var out: [String: PeopleLocking.Key] = [:]
        guard let db else { return out }
        func read(_ stmt: OpaquePointer?) {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let r = sqlite3_column_text(stmt, 0), let n = sqlite3_column_text(stmt, 1),
                      let k = PeopleLocking.Key(joined: String(cString: n), withOthers: sqlite3_column_int(stmt, 2) != 0) else { continue }
                out[String(cString: r)] = k
            }
        }
        if let refs {
            guard !refs.isEmpty else { return out }
            for chunkStart in stride(from: 0, to: refs.count, by: 400) {
                let part = Array(refs[chunkStart..<min(chunkStart + 400, refs.count)])
                let marks = String(repeating: "?,", count: part.count)
                let stmt = try prepare("SELECT ref_key, names, others FROM people_lock WHERE ref_key IN (\(marks.dropLast()))")
                defer { sqlite3_finalize(stmt) }
                for (i, id) in part.enumerated() {
                    sqlite3_bind_text(stmt, Int32(i + 1), id, -1, Self.transient)
                }
                read(stmt)
            }
        } else {
            let stmt = try prepare("SELECT ref_key, names, others FROM people_lock")
            defer { sqlite3_finalize(stmt) }
            read(stmt)
        }
        return out
    } }

    /// 记锁定(同一张照片以最后一次为准)
    func setPeopleLocks(_ entries: [(ref: String, key: PeopleLocking.Key)]) throws { try serialized {
        guard let db else { return }
        let stmt = try prepare("INSERT OR REPLACE INTO people_lock(ref_key, names, others) VALUES(?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        for e in entries {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, e.ref, -1, Self.transient)
            sqlite3_bind_text(stmt, 2, e.key.joined, -1, Self.transient)
            sqlite3_bind_int(stmt, 3, e.key.withOthers ? 1 : 0)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("认定后的锁定写不进库") }
        }
    } }

    /// 去掉一批照片的锁定(排除 / 拆出 / 撤销上一步)
    func clearPeopleLocks(refs: [String]) throws { try serialized {
        guard let db, !refs.isEmpty else { return }
        for chunkStart in stride(from: 0, to: refs.count, by: 400) {
            let part = Array(refs[chunkStart..<min(chunkStart + 400, refs.count)])
            let marks = String(repeating: "?,", count: part.count)
            let stmt = try prepare("DELETE FROM people_lock WHERE ref_key IN (\(marks.dropLast()))")
            defer { sqlite3_finalize(stmt) }
            for (i, id) in part.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), id, -1, Self.transient)
            }
            sqlite3_step(stmt)
        }
    } }

    /// 改名时锁定里的旧名字一起换(批213):带着 `old` 的照片改成 `new`(「程弟 × X」→「程家 × X」)。返回换了几张
    func renamePeopleLock(from old: String, to new: String) throws -> Int { try serialized {
        guard let db, !old.isEmpty, !new.isEmpty, old != new else { return 0 }
        let changed = PeopleLocking.renamed(locks: try peopleLocks(refs: nil), from: old, to: new)
        guard !changed.isEmpty else { return 0 }
        try setPeopleLocks(changed.map { (ref: $0.key, key: $0.value) })
        return changed.count
    } }

    /// 清掉全部锁定(清除全部人名标签时)
    func clearAllPeopleLocks() throws { try serialized {
        let stmt = try prepare("DELETE FROM people_lock")
        defer { sqlite3_finalize(stmt) }
        sqlite3_step(stmt)
    } }

    /// 保存 OCR 文字(每资产一行,重复覆盖)。
    /// 批147(3 (6) 装机实锤:已记账 349 部,库里只剩 16 部有转写文本):覆盖前
    /// 保留该行已有的语音转写段。视频重新索引会整行重写帧 OCR,此前把转写阶段
    /// 追加进来的「〔语音〕…」一并抹掉,而 speechDone 仍记着「已转写」从此不再
    /// 重转——换图像模型/全量重建/改抽帧数都会触发。语音段永远追加在行尾
    /// (appendSpeechText),这里取行尾那一段原样接回去
    func saveOCR(refKey: String, text: String) throws { try serialized {
        // 批173:App 自身截图靠 OCR 正文认,文字一变就重算(下一次 search 时)
        appSelfCache = nil
        var merged = text
        let rd = try prepare("SELECT text FROM ocr_text WHERE ref_key = ?")
        defer { sqlite3_finalize(rd) }
        sqlite3_bind_text(rd, 1, refKey, -1, Self.transient)
        if sqlite3_step(rd) == SQLITE_ROW, let c = sqlite3_column_text(rd, 0),
           let kept = Self.splitSpeech(String(cString: c))?.speech, !kept.isEmpty {
            // splitSpeech 从标记前的换行处起切;这里统一成「正文\n语音段」
            let speech = kept.hasPrefix("\n") ? String(kept.dropFirst()) : kept
            merged = text.isEmpty ? speech : text + "\n" + speech
        }
        let stmt = try prepare("INSERT OR REPLACE INTO ocr_text(ref_key, text) VALUES(?,?)")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, merged, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("OCR 保存失败") }
    } }

    /// 语音转写段的标记(转写阶段追加进行尾;无语音的视频写同款标记的占位)
    static let speechMarker = "〔语音〕"

    /// 「这一行有没有语音段」的唯一判定:把一行文字拆成「OCR 正文」与「语音
    /// 转写段」,没有语音段返回 nil。只认**行首**或**另起一行处**的标记——
    /// 转写永远写在行首(该行原本无文字)或另起一行追加在行尾;OCR 从画面上
    /// 读进来的「[语音]」字样落在句子中间,不算(3 (7) 装机:已记账 349、已存
    /// 文本 351,多出的 2 行就是这种)。
    /// saveOCR 保留、clearSpeechTexts 剥离、refsWithoutSpeech 自愈、
    /// speechDiagnostics 计数、refsWithSpeech 设置页明细,五处共用
    static func splitSpeech(_ text: String) -> (ocr: String, speech: String)? {
        if text.hasPrefix(speechMarker) { return ("", text) }
        guard let r = text.range(of: "\n" + speechMarker) else { return nil }
        return (String(text[..<r.lowerBound]), String(text[r.lowerBound...]))
    }

    /// 视频语音转写追加进该 ref 的 OCR 原文(〔语音〕独立段落):
    /// 帧 OCR 行已存在则追加不覆盖;总长封顶防极端长视频撑爆检索。
    /// 无文字视频已有 "" 占位行,追加后占位被替换,检索行为不变
    func appendSpeechText(refKey: String, text: String) throws { try serialized {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var existing = ""
        let rd = try prepare("SELECT text FROM ocr_text WHERE ref_key = ?")
        sqlite3_bind_text(rd, 1, refKey, -1, Self.transient)
        if sqlite3_step(rd) == SQLITE_ROW, let c = sqlite3_column_text(rd, 0) {
            existing = String(cString: c)
        }
        sqlite3_finalize(rd)
        let merged = existing.isEmpty
            ? "〔语音〕\(trimmed)"
            : existing + "\n〔语音〕\(trimmed)"
        let stmt = try prepare("INSERT OR REPLACE INTO ocr_text(ref_key, text) VALUES(?,?)")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, String(merged.prefix(30_000)), -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("语音文本保存失败") }
    } }

    /// 重新转写前清旧语音文本(第三十七批):从 ocr_text 各行剥掉「〔语音〕…」
    /// 段(保留 OCR 正文),剥完为空的行整行删除——旧白卷/占位全部出清
    func clearSpeechTexts() throws { try serialized {
        guard let db else { return }
        let stmt = try prepare("SELECT ref_key, text FROM ocr_text WHERE text LIKE '%〔语音〕%'")
        defer { sqlite3_finalize(stmt) }
        var rows: [(String, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append((String(cString: sqlite3_column_text(stmt, 0)),
                         String(cString: sqlite3_column_text(stmt, 1))))
        }
        for (key, text) in rows {
            // 批147:改用 splitSpeech(与 saveOCR 保留语音段同一处判定)
            guard let parts = Self.splitSpeech(text) else { continue }
            let head = parts.ocr
            if head.isEmpty {
                let del = try prepare("DELETE FROM ocr_text WHERE ref_key = ?")
                defer { sqlite3_finalize(del) }
                sqlite3_bind_text(del, 1, key, -1, Self.transient)
                _ = sqlite3_step(del)
            } else {
                let upd = try prepare("UPDATE ocr_text SET text = ? WHERE ref_key = ?")
                defer { sqlite3_finalize(upd) }
                sqlite3_bind_text(upd, 1, head, -1, Self.transient)
                sqlite3_bind_text(upd, 2, key, -1, Self.transient)
                _ = sqlite3_step(upd)
            }
        }
    } }

    /// 语音转写诊断(第三十七批):已入库的语音文本行数与样例——
    /// 听写未启用时识别器全交白卷,"转写完成"却零字节,靠这组数暴露。
    /// 批147二修:SQL 只粗筛(任何位置含标记),是否真有语音段由 splitSpeech 判定
    func speechDiagnostics() -> (stored: Int, sample: String) { try serialized {
        guard let db else { return (0, "") }
        // 与 faceStats 同款 try?(第三十七批验收发现:裸 try 使闭包 throwing,
        // rethrows 的 serialized 传染到未标 throws 的本函数=编译错)
        guard let stmt = try? prepare("SELECT text FROM ocr_text WHERE text LIKE '%〔语音〕%'")
            else { return (0, "") }
        defer { sqlite3_finalize(stmt) }
        var n = 0
        var sample = ""
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let t = sqlite3_column_text(stmt, 0),
                  Self.splitSpeech(String(cString: t)) != nil else { continue }
            n += 1
            if sample.isEmpty { sample = String(String(cString: t).prefix(60)) }
        }
        return (n, sample)
    } }

    /// 批147二修:文字行里确有语音段的全部 ref——设置页把「已记账 / 其中有
    /// 文本 / 清单外」拆开列,数字才对得上
    func refsWithSpeech() throws -> Set<String> { try serialized {
        guard let db else { return [] }
        let stmt = try prepare("SELECT ref_key, text FROM ocr_text WHERE text LIKE '%〔语音〕%'")
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let k = sqlite3_column_text(stmt, 0), let t = sqlite3_column_text(stmt, 1),
               Self.splitSpeech(String(cString: t)) != nil {
                out.insert(String(cString: k))
            }
        }
        return out
    } }

    /// OCR 文字精确检索(子串匹配,支持中文/数字/编号)。
    /// 批177(用户 2026-11-29:「app 自己的截图不从文字通道进来 认同」):App 自身的截图默认不进文字通道
    /// ——3 (36) 装机「语义:猫咪 小狗」前四名(100%~95%)全是他之前截的结果页,图里有「猫咪 小狗」
    /// 这几个字。只有显式「文字:」前缀(includeAppSelf = true)才找得到它们
    func searchOCR(query: String, includeAppSelf: Bool = false) throws -> [(refKey: String, text: String)] { try serialized {
        guard let db, !query.isEmpty else { return [] }
        let appSelf: Set<String> = includeAppSelf ? [] : appSelfRefsLocked()
        let escaped = query
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let stmt = try prepare("SELECT ref_key, text FROM ocr_text WHERE text LIKE ? ESCAPE '\\' LIMIT 4000")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, "%\(escaped)%", -1, Self.transient)
        var out: [(String, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let key = String(cString: sqlite3_column_text(stmt, 0))
            if appSelf.contains(key) { continue }
            out.append((key, String(cString: sqlite3_column_text(stmt, 1))))
        }
        return out.map { (refKey: $0.0, text: $0.1) }
    } }

    /// 批147:给定 ref 里,文字行中【没有】语音段的(整行不存在的也算)——
    /// 转写自愈用。处理过的视频(含确认无语音的)行尾必有「〔语音〕」段;
    /// 已记账却没有 = 文本被视频重新索引覆盖丢了。IN 列表分片绑定同 searchOCRText(query:among:)。
    /// 是否真有语音段由 splitSpeech 判定(批147二修:OCR 读进来的行中「[语音]」字样不算)
    func refsWithoutSpeech(_ refs: [String]) throws -> Set<String> { try serialized {
        guard let db, !refs.isEmpty else { return [] }
        var withSpeech = Set<String>()
        for chunkStart in stride(from: 0, to: refs.count, by: 400) {
            let part = Array(refs[chunkStart..<min(chunkStart + 400, refs.count)])
            let marks = Array(repeating: "?", count: part.count).joined(separator: ",")
            let stmt = try prepare("SELECT ref_key, text FROM ocr_text WHERE text LIKE ? AND ref_key IN (\(marks))")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, "%\(Self.speechMarker)%", -1, Self.transient)
            for (i, id) in part.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 2), id, -1, Self.transient)
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let k = sqlite3_column_text(stmt, 0), let t = sqlite3_column_text(stmt, 1),
                   Self.splitSpeech(String(cString: t)) != nil {
                    withSpeech.insert(String(cString: k))
                }
            }
        }
        return Set(refs).subtracting(withSpeech)
    } }

    /// OCR 文字精确检索(限定范围,带原文):只在给定 ref 集合里做子串匹配,
    /// 返回 refKey 与原文(结果内搜索的排序与标题要用原文)。
    /// 批148(批131验收 medium 的余账):结果内分支上一版是「全库检索
    /// (LIMIT 4000)再按结果集过滤」——常见词的全库命中超过 4000 行时,排在
    /// 后面的行永远看不到,其中可能正是结果集里的。这里直接在结果集里查,
    /// 没有全局上限;按 rowid 排序返回,与全表扫描同序——命中不超过 4000 行
    /// 时,两种做法的结果与顺序完全一致(差的那部分只在超限时才露出来)。
    /// IN 列表分片绑定,避免变量数上限。
    /// 批177:与 searchOCR 同规——App 自身的截图默认不进,includeAppSelf 才进
    func searchOCRText(query: String, among: [String], includeAppSelf: Bool = false) throws -> [(refKey: String, text: String)] { try serialized {
        guard let db, !query.isEmpty, !among.isEmpty else { return [] }
        let appSelf: Set<String> = includeAppSelf ? [] : appSelfRefsLocked()
        let escaped = query
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        var rows: [(refKey: String, text: String, row: Int64)] = []
        var seen = Set<String>()
        for chunkStart in stride(from: 0, to: among.count, by: 400) {
            let part = Array(among[chunkStart..<min(chunkStart + 400, among.count)])
            let marks = Array(repeating: "?", count: part.count).joined(separator: ",")
            let stmt = try prepare("SELECT ref_key, text, rowid FROM ocr_text WHERE text LIKE ? ESCAPE '\\' AND ref_key IN (\(marks))")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, "%\(escaped)%", -1, Self.transient)
            for (i, id) in part.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 2), id, -1, Self.transient)
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let k = sqlite3_column_text(stmt, 0), let t = sqlite3_column_text(stmt, 1) else { continue }
                let key = String(cString: k)
                // 同一 ref 在集合里出现多次(跨分片)只收一次
                if appSelf.contains(key) { continue }
                if seen.insert(key).inserted {
                    rows.append((key, String(cString: t), sqlite3_column_int64(stmt, 2)))
                }
            }
        }
        let ordered = rows.sorted { $0.row < $1.row }
        var out: [(refKey: String, text: String)] = []
        for r in ordered { out.append((refKey: r.refKey, text: r.text)) }
        return out
    } }

    /// 批165 仪器:给定 ref 的文字开头(只取 OCR 段,不含语音段;换行压成空格,每条
    /// 截前 maxChars 字;没有文字行的 ref 不出现在返回里)。IN 列表分片绑定,同上
    func ocrSnippets(refKeys: [String], maxChars: Int) throws -> [String: String] { try serialized {
        guard let db, !refKeys.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for chunkStart in stride(from: 0, to: refKeys.count, by: 400) {
            let part = Array(refKeys[chunkStart..<min(chunkStart + 400, refKeys.count)])
            let marks = Array(repeating: "?", count: part.count).joined(separator: ",")
            let stmt = try prepare("SELECT ref_key, text FROM ocr_text WHERE ref_key IN (\(marks))")
            defer { sqlite3_finalize(stmt) }
            for (i, id) in part.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), id, -1, Self.transient)
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let k = sqlite3_column_text(stmt, 0), let t = sqlite3_column_text(stmt, 1) else { continue }
                let text = String(cString: t)
                let ocr = Self.splitSpeech(text)?.ocr ?? text
                let flat = ocr.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).joined(separator: " ")
                out[String(cString: k)] = String(flat.prefix(maxChars))
            }
        }
        return out
    } }

    /// 重命名导入文件记录,并同步其可搜索的文件名
    func renameFile(id: String, newName: String) throws { try serialized {
        let stmt = try prepare("UPDATE files SET name = ? WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, newName, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, id, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("重命名记录失败") }
        let stmt2 = try prepare("UPDATE items SET title = ? WHERE kind = 'file' AND ref_key = ?")
        defer { sqlite3_finalize(stmt2) }
        sqlite3_bind_text(stmt2, 1, newName, -1, Self.transient)
        sqlite3_bind_text(stmt2, 2, id, -1, Self.transient)
        sqlite3_step(stmt2)
    } }

    func addFile(_ f: ImportedFile) throws {        let stmt = try prepare("""
        INSERT OR REPLACE INTO files(id, folder_id, rel_path, bookmark, name, size, added_at, indexed)
        VALUES(?,?,?,?,?,?,?,?)
        """)
        defer { sqlite3_finalize(stmt) }
        // ⚠️ 参数 1=id 必须绑定:此前漏绑,SQLite 以 NULL 主键写行,
        // allFiles 读 NULL id 时 String(cString:) 强解包=EXC_BREAKPOINT
        // (构建 68-70 导入文件夹后必崩的总根源)
        sqlite3_bind_text(stmt, 1, f.id, -1, Self.transient)
        if let fid = f.folderID { sqlite3_bind_int64(stmt, 2, fid) } else { sqlite3_bind_null(stmt, 2) }
        if let p = f.relPath { sqlite3_bind_text(stmt, 3, p, -1, Self.transient) } else { sqlite3_bind_null(stmt, 3) }
        if let b = f.bookmark { _ = b.withUnsafeBytes { sqlite3_bind_blob(stmt, 4, $0.baseAddress, Int32(b.count), Self.transient) } }
        else { sqlite3_bind_null(stmt, 4) }
        sqlite3_bind_text(stmt, 5, f.name, -1, Self.transient)
        sqlite3_bind_int64(stmt, 6, f.size)
        sqlite3_bind_double(stmt, 7, f.addedAt.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 8, f.indexed ? 1 : 0)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("写入文件记录失败") }
    }

    func allFiles() throws -> [ImportedFile] { try serialized {
        guard let db else { return [] }
        let stmt = try prepare("""
        SELECT id, folder_id, rel_path, bookmark, name, size, added_at, indexed FROM files ORDER BY added_at DESC
        """)
        defer { sqlite3_finalize(stmt) }
        var out: [ImportedFile] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            // 毒行防御:漏绑 id 的旧版本写入过 id=NULL 的行,
            // 对 NULL 列做 String(cString:) 是强解包陷阱——跳过,绝不解包
            guard sqlite3_column_type(stmt, 0) != SQLITE_NULL else { continue }
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let folderID: Int64? = sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 1)
            let relPath: String? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : String(cString: sqlite3_column_text(stmt, 2))
            let bm: Data? = sqlite3_column_type(stmt, 3) == SQLITE_NULL
                ? nil
                : Data(bytes: sqlite3_column_blob(stmt, 3), count: Int(sqlite3_column_bytes(stmt, 3)))
            let name = String(cString: sqlite3_column_text(stmt, 4))
            let size = sqlite3_column_int64(stmt, 5)
            let addedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
            let indexed = sqlite3_column_int(stmt, 7) != 0
            out.append(ImportedFile(id: id, folderID: folderID, relPath: relPath, bookmark: bm,
                                    name: name, size: size, addedAt: addedAt, indexed: indexed))
        }
        return out
    } }

    func file(id: String) throws -> ImportedFile? { try serialized {
        try allFiles().first { $0.id == id }
    } }

    func setFileIndexed(id: String) throws { try serialized {
        let stmt = try prepare("UPDATE files SET indexed = 1 WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, Self.transient)
        sqlite3_step(stmt)
    } }

    /// 全部已导入文件的 id(OCR 命中区分 文件/照片 用,files 表量级小)
    func fileIds() throws -> Set<String> { try serialized {
        guard let db else { return [] }
        let stmt = try prepare("SELECT id FROM files")
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.insert(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return out
    } }

    /// 富集完成的照片向量写入(第七十四批二修):写 frame_index=0 行并同事务
    /// 删除快扫标记行(-1)。不能只靠 upsert——UNIQUE(kind,ref_key,frame_index)
    /// 把 frame_index 算进冲突键,0 行与 -1 行互不冲突,只 upsert 会并排留两行:
    /// 标记永不清除 → 每轮增量同步全库重跑富集(验收 high 实锤)。本方法同一
    /// serialized 块内先删 -1 再 upsert 0,窗口期(快扫后未富集)同 refKey 双行
    /// 由搜索侧 dedupByRef 兜底,富集完成即闭合为单行
    func upsertPhotoEnriched(refKey: String, space: String, vector: [Float],
                             date: Date?, color: String?) throws { try serialized {
        try upsertRow(kind: .photo, refKey: refKey, frameIndex: 0, space: space,
                      vector: vector, title: nil, date: date, color: color)
        let stmt = try prepare("DELETE FROM items WHERE kind = 'photo' AND ref_key = ? AND frame_index = -1")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("快扫标记清除失败") }
    } }

    /// 全量重建开跑前给全部照片向量行打 -1 标记(第七十五批):重建中断后
    /// 增量要能看见剩余照片——此前全量重建时快扫对已有向量的照片整段跳过,
    /// 标记从未打下,中断后剩余照片「有向量+有旧行」对增量隐身(224 装机
    /// 死结:中断→重开→「索引完成」但重建只做了一半)。
    /// 批75一修(42b9f93,首版 cddfd4a 的单条 UPDATE 被验收拦下):先 DELETE 已有 -1 行再 UPDATE——直接
    /// UPDATE 在「同照片 0 行与 -1 行并存」的库态(批74 upsertPhotoEnriched
    /// 的 upsert 与 DELETE 非同一事务,DELETE 失败可残留双行;中断重建过的
    /// 224 设备正是高危群体)会撞 UNIQUE(kind,ref_key,frame_index) 整条
    /// 原子失败抛错,全量重建在入口即 .failed(python sqlite3 同构复现实锤)。
    /// 先删 -1 残留再改标记,两步都不可能撞约束;若 DELETE 后 UPDATE 前
    /// 崩溃,被删照片等同无向量,快扫路径自会补 -1 行,无死角。
    /// 标记随富集的 upsertPhotoEnriched 逐张清除
    func markAllPhotosForEnrichment() throws { try serialized {
        guard let db else { throw MSError("数据库未打开") }
        try exec("DELETE FROM items WHERE kind = 'photo' AND space = 'clip' AND frame_index = -1")
        try exec("UPDATE items SET frame_index = -1 WHERE kind = 'photo' AND space = 'clip'")
    } }

    /// 需要富集的照片(第七十四批):快扫标记位(frame_index=-1)或缺 OCR 行
    /// 二者其一。旧判据(photoRefKeysMissingOCR)只认「缺 OCR 行」——全新
    /// 安装场景成立(快扫不写 OCR),但存量库重建(模型切换只清向量,
    /// OCR/标签/人脸保留)中断后剩余照片 OCR 行都在,判据失灵,富集静默
    /// 断流(223 装机实锤)。快扫写入即打 -1,富集的 upsert 默认 0,中断
    /// 恢复不再依赖「碰巧缺行」。标记只挂 photo 空间行——视频帧的
    /// frame_index 是真实帧号,查询已按 kind='photo' 隔离,不受影响;
    /// 无字照片有 "" 占位行,不会因缺行反复重处理
    func photoRefKeysNeedingEnrichment() throws -> Set<String> { try serialized {
        guard let db else { return [] }
        // 批132:加「色缺失」判据——287 装机实锤颜色全灭(0/109,0/67,0/250),
        // 索引重建后色列可能被重置为 NULL;缺色的照片与缺 OCR 一样需要富集自愈
        let stmt = try prepare("""
        SELECT ref_key FROM items
        WHERE kind = 'photo' AND space = 'clip'
          AND (frame_index = -1
               OR ref_key NOT IN (SELECT ref_key FROM ocr_text)
               OR color IS NULL)
        """)
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.insert(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return out
    } }

    /// 有帧向量但缺 OCR 行的视频(帧 OCR 自愈用)
    func videoRefKeysMissingOCR() throws -> Set<String> { try serialized {
        guard let db else { return [] }
        let stmt = try prepare("""
        SELECT DISTINCT ref_key FROM items
        WHERE kind IN ('videoFrame','videoFrameLabel')
          AND ref_key NOT IN (SELECT ref_key FROM ocr_text)
        """)
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.insert(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return out
    } }

    /// 视频帧向量统计:有帧向量的视频数 + 每个视频的帧数(诊断用)
    func videoFrameStats() throws -> (videos: Int, perVideo: [String: Int]) { try serialized {
        guard let db else { return (0, [:]) }
        let stmt = try prepare("""
        SELECT ref_key, COUNT(*) FROM items WHERE kind = 'videoFrame' GROUP BY ref_key
        """)
        defer { sqlite3_finalize(stmt) }
        var per: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            per[String(cString: sqlite3_column_text(stmt, 0))] = Int(sqlite3_column_int(stmt, 1))
        }
        return (per.count, per)
    } }

    /// 删除某视频的全部帧向量与帧标签(重新抽帧前调用,防旧行残留)
    func removeFrames(refKey: String) throws { try serialized {
        guard let db else { return }
        let stmt = try prepare("DELETE FROM items WHERE kind IN ('videoFrame','videoFrameLabel') AND ref_key = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
        sqlite3_step(stmt)
    } }

    // MARK: - 人脸(方案B:人脸识别归组)

    /// 标记照片已完成人脸处理(有脸无脸都记;人脸模型缺失时不记,装上后自动补)
    func markFaceDone(refKey: String) throws { try serialized {
        let stmt = try prepare("INSERT OR REPLACE INTO face_done(ref_key) VALUES(?)")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("face_done 写入失败") }
    } }

    /// 已有照片向量但未做过人脸处理的照片(人脸补全队列;face_done 是唯一依据,
    /// 直接看 face 行会把无脸照片卷进无限重处理)
    func photoRefKeysMissingFaces() throws -> Set<String> { try serialized {
        guard let db else { return [] }
        let stmt = try prepare("""
        SELECT ref_key FROM items
        WHERE kind = 'photo' AND space = 'clip'
          AND ref_key NOT IN (SELECT ref_key FROM face_done)
        """)
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.insert(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return out
    } }

    /// 批183(用户 2026-11-30「好的按你主意做」):入库闸门放宽(质量分 0.35→0.25、偏转 45°→60°,见 FaceGatePolicy)
    /// 后的一次性补检——以前被旧闸门挡掉的脸:照片已记 face_done、库里一张脸都没有、而牌上写着有人或带着用户标签,
    /// 把它们的记账清掉,photoRefKeysMissingFaces() 就会把它们卷回人脸补全队列(轻量管线,可中断可续)。
    /// 清掉后仍检测不到脸的会重新记账、不会再被卷进来(调用方只在闸门版本变化时做一次)。
    /// personWords = Vision 牌里表示「有人」的词(QueryUnderstanding.personFamily),按整词匹配(牌是 ", " 分隔)。
    /// SQL 与 scripts/sim_face_backfill_test.py 同构。返回清掉记账的照片数。
    func resetFaceDoneForFaceless(personWords: [String]) throws -> Int { try serialized {
        guard let db, !personWords.isEmpty else { return 0 }
        let likes = personWords.map { _ in "(', ' || l.title || ', ') LIKE ?" }.joined(separator: " OR ")
        let stmt = try prepare("""
        DELETE FROM face_done WHERE ref_key IN (
            SELECT d.ref_key FROM face_done d
            WHERE NOT EXISTS (SELECT 1 FROM items f WHERE f.kind = 'face' AND f.ref_key = d.ref_key)
              AND (EXISTS (SELECT 1 FROM items l
                           WHERE l.kind = 'photoLabel' AND l.ref_key = d.ref_key AND (\(likes)))
                   OR EXISTS (SELECT 1 FROM items t
                           WHERE t.kind = 'userTag' AND t.ref_key = d.ref_key))
        )
        """)
        defer { sqlite3_finalize(stmt) }
        for (i, w) in personWords.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), "%, \(w), %", -1, Self.transient)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("face_done 补检清理失败") }
        return Int(sqlite3_changes(db))
    } }

    /// 人脸覆盖度(设置/资料库提示用):向量总行数 + 涉及照片数 + 已记账照片数
    func faceStats() -> (faces: Int, photos: Int, done: Int) { try serialized {
        guard let db, let stmt = try? prepare("""
            SELECT (SELECT COUNT(*) FROM items WHERE kind = 'face'),
                   (SELECT COUNT(DISTINCT ref_key) FROM items WHERE kind = 'face'),
                   (SELECT COUNT(*) FROM face_done)
            """) else { return (0, 0, 0) }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return (0, 0, 0) }
        return (Int(sqlite3_column_int64(stmt, 0)),
                Int(sqlite3_column_int64(stmt, 1)),
                Int(sqlite3_column_int64(stmt, 2)))
    } }

    /// 全部人脸向量(归组扫描用):keys 形如 "refKey#脸序号",
    /// refs 与 keys 一一对应指向所属照片;blob 字节数校验防截断行越界(同 allPhotoVectors)。
    /// 被人工排除的照片不参与(face_block)
    func allFaceVectors() throws -> (keys: [String], refs: [String], flat: [Float], dim: Int) { try serialized {
        guard let db else { return ([], [], [], 0) }
        let stmt = try prepare("""
        SELECT ref_key, frame_index, vec, dim FROM items
        WHERE kind = 'face' AND space = 'face'
          AND ref_key NOT IN (SELECT ref_key FROM face_block)
        ORDER BY ref_key
        """)
        defer { sqlite3_finalize(stmt) }
        var keys: [String] = []
        var refs: [String] = []
        var flat: [Float] = []
        var dim = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            let d = Int(sqlite3_column_int(stmt, 3))
            guard d > 0, let blob = sqlite3_column_blob(stmt, 2) else { continue }
            guard sqlite3_column_bytes(stmt, 2) == d * 4 else { continue }
            if dim == 0 { dim = d } else if d != dim { continue }
            let ref = String(cString: sqlite3_column_text(stmt, 0))
            keys.append("\(ref)#\(sqlite3_column_int(stmt, 1))")
            refs.append(ref)
            flat.append(contentsOf: Array(UnsafeBufferPointer(
                start: blob.assumingMemoryBound(to: Float.self), count: d)))
        }
        return (keys, refs, flat, dim)
    } }

    /// 下一张照片的用户标签槽位(frame_index):同照片可挂多个人名(合照两人各归各组)
    func nextUserTagSlot(refKey: String) -> Int { try serialized {
        guard let db,
              let stmt = try? prepare("SELECT COALESCE(MAX(frame_index), -1) + 1 FROM items WHERE kind = 'userTag' AND ref_key = ?")
        else { return 0 }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    } }

    // MARK: - 人脸人工排除(人物归组手动纠错)

    /// 排除照片的全部人脸参与聚类(用户勾选「移出本组」的错误照片)。
    /// 幂等:重复排除无副作用;聚类在排除集合之外重新进行。
    /// 批187:写入结果要看——以前 sqlite3_step 的返回值被丢掉,写失败(库被锁等)也悄无声息,
    /// 界面照样提示「已移出」,重新归组后照片还在,用户看到的就是「移出失败」
    func blockFacePhotos(_ refKeys: [String]) throws { try serialized {
        for refKey in refKeys {
            let stmt = try prepare("INSERT OR REPLACE INTO face_block(ref_key) VALUES(?)")
            sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
            let rc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard rc == SQLITE_DONE else { throw MSError("移出照片写不进排除表(错误码 \(rc))") }
        }
    } }

    /// 当前被排除、且显示在「已排除的照片」名单里的照片数(设置区显示用;隐藏的不算)
    func blockedFacePhotoCount() -> Int { faceBlockCount(hidden: false) }

    /// 已隐藏的排除照片数(批191:照片照样不参与归组,只是不在名单里)
    func hiddenFacePhotoCount() -> Int { faceBlockCount(hidden: true) }

    private func faceBlockCount(hidden: Bool) -> Int { try serialized {
        guard let db, let stmt = try? prepare("SELECT COUNT(*) FROM face_block WHERE hidden = ?") else { return 0 }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, hidden ? 1 : 0)
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    } }

    /// 已排除的照片与它是否被隐藏(批190 的「已排除照片」入口 / 批191 的隐藏),按照排除的先后。
    /// 以前只有一行「恢复 N 张」的一键按钮,看不到是哪些照片
    //(用户 2026-11-30:「16 张做一个入口支持恢复或者删除」→「从相册删除,或者别再出现在名单,除非选择恢复」)
    func blockedFacePhotoStates() -> [(ref: String, hidden: Bool)] { try serialized {
        guard let db, let stmt = try? prepare("SELECT ref_key, hidden FROM face_block ORDER BY rowid") else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [(ref: String, hidden: Bool)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) {
                out.append((String(cString: c), sqlite3_column_int(stmt, 1) != 0))
            }
        }
        return out
    } }

    /// 恢复一张被排除的照片(重新参与归组;归组由调用方触发)
    func unblockFacePhoto(_ refKey: String) throws { try unblockFacePhotos([refKey]) }

    /// 恢复几张被排除的照片(批191:名单页的「全部恢复」只恢复列出来的那些,隐藏的没点开就不动)
    func unblockFacePhotos(_ refKeys: [String]) throws { try serialized {
        for refKey in refKeys {
            let stmt = try prepare("DELETE FROM face_block WHERE ref_key = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, refKey, -1, Self.transient)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("恢复已排除的照片失败") }
        }
    } }

    /// 隐藏 / 取消隐藏一张已排除的照片(批191:用户「从相册删除,或者别再出现在名单,除非选择恢复,两种方式兼而有之」)。
    /// 隐藏 = 照片照样不参与归组,只是不再出现在名单里;归组结果不变,不用重新归组
    func hideFacePhoto(_ refKey: String, hidden: Bool) throws { try serialized {
        let stmt = try prepare("UPDATE face_block SET hidden = ? WHERE ref_key = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, hidden ? 1 : 0)
        sqlite3_bind_text(stmt, 2, refKey, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("隐藏已排除的照片失败") }
    } }

    /// 批量取照片的已有用户标签(人物归组展示组名用),IN 列表分片绑定
    func userTagsForRefs(_ refKeys: [String]) -> [String: [String]] { try serialized {
        var out: [String: [String]] = [:]
        guard let db, !refKeys.isEmpty else { return out }
        for chunkStart in stride(from: 0, to: refKeys.count, by: 400) {
            let part = Array(refKeys[chunkStart..<min(chunkStart + 400, refKeys.count)])
            let marks = Array(repeating: "?", count: part.count).joined(separator: ",")
            guard let stmt = try? prepare("SELECT ref_key, title FROM items WHERE kind = 'userTag' AND ref_key IN (\(marks))")
            else { continue }
            defer { sqlite3_finalize(stmt) }
            for (i, id) in part.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), id, -1, Self.transient)
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let t = sqlite3_column_text(stmt, 1) {
                    out[String(cString: sqlite3_column_text(stmt, 0)), default: []]
                        .append(String(cString: t))
                }
            }
        }
        return out
    } }

    // MARK: - 人物归组持久化(162:结果快照 + 补认进度缓存)

    /// 归组结果有效性指纹:人脸数据/排除集合/模型任一变化,旧快照与旧补认
    /// 缓存即作废(聚类和质心全变了)。用户三轮实测的教训:App 退后台被系统
    /// 结束进程,内存里的归组状态全丢——结果必须落库才拿得回来。
    /// 批188:`includeBlocks = false` 给合影补认缓存用——缓存按「人脸数据 + 模型 + 算法」存,
    /// 排除的照片由 PeopleIncremental 按簇的稳定性决定哪些照片重算,不再因为排除数变了整份作废
    func peopleFingerprint(extra: String, includeBlocks: Bool = true) -> String { try serialized {
        var fp = extra
        if let db, let stmt = try? prepare("SELECT COUNT(*), IFNULL(MAX(rowid),0) FROM items WHERE kind = 'face'") {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                fp += "-f\(sqlite3_column_int(stmt, 0)).\(sqlite3_column_int64(stmt, 1))"
            }
        }
        if includeBlocks, let db, let stmt = try? prepare("SELECT COUNT(*), IFNULL(MAX(rowid),0) FROM face_block") {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                fp += "-b\(sqlite3_column_int(stmt, 0)).\(sqlite3_column_int64(stmt, 1))"
            }
        }
        return fp
    } }

    /// 合影补认进度缓存:照片 → (认出的人物簇集合, 未识别主角级脸数, 归类理由,
    /// 理由附注)。被系统杀掉后重跑,已补认的照片直接命中缓存跳过(2048px 复检是
    /// 归组十来分钟里的大头),缓存按版本隔离,算法 / 模型一变自动过期。
    /// 批193:`ver` 只含算法与模型(不再带人脸数据——哪些照片重算由 PeopleIncremental 按簇的稳定性决定);
    /// `run` = 上一轮做完的归组的编号,只有那一轮写的行能接着用,别的版本 / 别的轮次的行在这里一并清掉。
    /// sim_recover_cache_test.py 与这段 SQL 同构
    func loadRecoverCache(ver: String, run: String = "") -> [String: (matched: Set<Int>, unexplained: Int, reason: Int, note: Int, detail: String)] { try serialized {
        var out: [String: (matched: Set<Int>, unexplained: Int, reason: Int, note: Int, detail: String)] = [:]
        if let old = try? prepare("DELETE FROM recover_cache WHERE ver != ? OR run != ?") {
            sqlite3_bind_text(old, 1, ver, -1, Self.transient)
            sqlite3_bind_text(old, 2, run, -1, Self.transient)
            sqlite3_step(old)
            sqlite3_finalize(old)
        }
        guard let db, let stmt = try? prepare("SELECT ref_key, matched, unexplained, reason, note, detail FROM recover_cache WHERE ver = ? AND run = ?")
        else { return out }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, ver, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, run, -1, Self.transient)
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rk = sqlite3_column_text(stmt, 0) {
                let matchedStr = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                let matched = Set(matchedStr.split(separator: ",").compactMap { Int($0) })
                let detail = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
                out[String(cString: rk)] = (matched, Int(sqlite3_column_int(stmt, 2)),
                                            Int(sqlite3_column_int(stmt, 3)),
                                            Int(sqlite3_column_int(stmt, 4)), detail)
            }
        }
        return out
    } }


    /// 批量写入补认缓存(扫描中每攒 N 张落一次盘,进程被杀也只丢尾部);`run` = 这一轮归组的编号(批193)
    func saveRecoverCache(_ rows: [(ref: String, matched: Set<Int>, unexplained: Int, reason: Int, note: Int, detail: String)], ver: String, run: String = "") { try serialized {
        guard let db else { return }
        for row in rows {
            guard let stmt = try? prepare("INSERT OR REPLACE INTO recover_cache(ref_key, matched, unexplained, reason, note, detail, ver, run) VALUES(?,?,?,?,?,?,?,?)")
            else { continue }
            let matchedText = row.matched.sorted().map(String.init).joined(separator: ",")
            sqlite3_bind_text(stmt, 1, row.ref, -1, Self.transient)
            sqlite3_bind_text(stmt, 2, matchedText, -1, Self.transient)
            sqlite3_bind_int(stmt, 3, Int32(row.unexplained))
            sqlite3_bind_int(stmt, 4, Int32(row.reason))
            sqlite3_bind_int(stmt, 5, Int32(row.note))
            sqlite3_bind_text(stmt, 6, row.detail, -1, Self.transient)
            sqlite3_bind_text(stmt, 7, ver, -1, Self.transient)
            sqlite3_bind_text(stmt, 8, run, -1, Self.transient)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    } }

    /// 归组结果快照(JSON)落库:完成即写,重开面板/重启 App 都直接水化,
    /// 不必重跑十分钟的扫描
    func savePeopleResults(json: String, ver: String) { try serialized {
        guard let db else { return }
        if let stmt = try? prepare("INSERT OR REPLACE INTO people_results(id, payload, ver) VALUES(1, ?, ?)") {
            sqlite3_bind_text(stmt, 1, json, -1, Self.transient)
            sqlite3_bind_text(stmt, 2, ver, -1, Self.transient)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    } }

    /// 读结果快照;指纹不符返回 nil。批193 起调用方拿到 nil 还会试 `loadPeopleResultsAny()`:
    /// 算法与模型没变只是人脸数据 / 排除数变了时,先从旧快照水化再增量归组,页面不再空着
    func loadPeopleResults(ver: String) -> String? { try serialized {
        guard let db, let stmt = try? prepare("SELECT payload FROM people_results WHERE id = 1 AND ver = ?")
        else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, ver, -1, Self.transient)
        return sqlite3_step(stmt) == SQLITE_ROW
            ? String(cString: sqlite3_column_text(stmt, 0))
            : nil
    } }

    /// 读库里那一份快照,不看指纹(批193):算法 / 模型是否相同由调用方按 `ver` 的前缀判断
    func loadPeopleResultsAny() -> (json: String, ver: String)? { try serialized {
        guard let db, let stmt = try? prepare("SELECT payload, ver FROM people_results WHERE id = 1") else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let payload = sqlite3_column_text(stmt, 0), let ver = sqlite3_column_text(stmt, 1) else { return nil }
        return (String(cString: payload), String(cString: ver))
    } }



    /// 库内 clip 向量的维度(任取一行;空库返回 0)。
    /// 检索端对维度不匹配的行本就跳过,这里只为「换模型后清旧向量」提供判据
    func clipVectorDim() -> Int { try serialized {
        guard let db, let stmt = try? prepare("SELECT dim FROM items WHERE space = 'clip' LIMIT 1")
        else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    } }

    /// 清空全部 clip 空间向量(更换图像模型、旧向量点积已无意义时)。
    /// OCR/标签/人脸/用户标签不受影响,照片/视频在下一轮同步全量重嵌。
    /// 注意清的是整个 clip 空间:导入的图片/视频文件的视觉向量(.file/.fileChunk
    /// 行)也在其中,它们的重建由 IndexingCoordinator.syncImportedFiles 的维度
    /// 记账负责(批137二修,2.0 验收 medium——此前文件向量被清后永不重建)
    func wipeClipVectors() throws { try serialized {
        try exec("DELETE FROM items WHERE space = 'clip'")
    } }

    /// 导入文件的 clip 向量维度(任取一行;没有返回 0)。
    /// 文件侧的 clip 行只有两种:图片整图(kind='file')与视频帧(kind='fileChunk')
    /// ——文件名向量与 PDF/文本块虽同用这两个 kind,但在 gemma 空间,已按 space 排除
    func fileClipVectorDim() -> Int { try serialized {
        guard let db, let stmt = try? prepare(
            "SELECT dim FROM items WHERE space = 'clip' AND kind IN ('file','fileChunk') LIMIT 1")
        else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    } }

    /// 已有 clip 向量的照片/视频集合(增量同步的「已索引」口径)。
    /// 只认向量行本身,不认标签/人脸行——更换图像模型清空向量后,
    /// 仅剩标签行的照片也必须重嵌,否则换模型后一张都不会重建
    func refKeysWithClipVectors() throws -> Set<String> { try serialized {
        guard let db else { return [] }
        let stmt = try prepare("""
        SELECT DISTINCT ref_key FROM items WHERE space = 'clip' AND kind IN ('photo','videoFrame')
        """)
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) {
                out.insert(String(cString: c))
            }
        }
        return out
    } }

    /// 清空全部人脸向量与记账(人脸模型更换、旧嵌入空间不通用时)。
    /// 照片/OCR/标签不受影响,下一轮同步走轻量补全通道全量重嵌
    func wipeFaceVectors() throws { try serialized {
        try exec("DELETE FROM items WHERE kind = 'face'")
        try exec("DELETE FROM face_done")
    } }

    /// 全部照片的 clip 向量(查重用):keys 与 flat 内的行一一对应
    func allPhotoVectors() throws -> (keys: [String], flat: [Float], dim: Int) { try serialized {
        guard let db else { return ([], [], 0) }
        let stmt = try prepare("""
        SELECT ref_key, vec, dim FROM items WHERE kind = 'photo' AND space = 'clip' ORDER BY ref_key
        """)
        defer { sqlite3_finalize(stmt) }
        var keys: [String] = []
        var flat: [Float] = []
        var dim = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            let d = Int(sqlite3_column_int(stmt, 2))
            guard d > 0, let blob = sqlite3_column_blob(stmt, 1) else { continue }
            // blob 实际字节数必须与 dim 声明一致:截断行会让 UnsafeBufferPointer
            // 越界读 sqlite 堆内存 → vDSP_mmul SIGSEGV(2026-10-11 查重崩溃实锤)
            guard sqlite3_column_bytes(stmt, 1) == d * 4 else { continue }
            if dim == 0 { dim = d } else if d != dim { continue }
            keys.append(String(cString: sqlite3_column_text(stmt, 0)))
            flat.append(contentsOf: Array(UnsafeBufferPointer(
                start: blob.assumingMemoryBound(to: Float.self), count: d)))
        }
        return (keys, flat, dim)
    } }

    func deleteFile(id: String) throws { try serialized {
        let stmt = try prepare("DELETE FROM files WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, Self.transient)
        // 批86:此前 step 结果被忽略——DB 忙/锁时 DELETE 静默丢失,UI 刷新后
        // 文件「还在列表里」且无任何报错(234 装机)。改为核对执行结果与
        // 受影响行数,失败如实抛错走 app.fail 提示
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MSError("删除文件记录失败(DB 忙/锁)") }
        guard sqlite3_changes(db) > 0 else { throw MSError("记录不存在或未删除") }
        // 全量清除:文件名向量、每页文本向量(fileChunk)、PDF OCR 原文(ocr_text)
        try removeEverythingForRef(id)
    } }

    var fileCount: Int {
        guard let db else { return 0 }
        guard let stmt = try? prepare("SELECT COUNT(*) FROM files") else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    // MARK: - SQLite 辅助

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw MSError("数据库未打开") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw MSError(String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }
}

struct MSError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
