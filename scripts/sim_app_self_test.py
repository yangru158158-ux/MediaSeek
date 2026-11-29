# 批173:「App 自身的截图不进画面通道」的存储层 SQL 同构模拟(Python sqlite3)。
#
# VectorStore.swift 里批173 加的东西(appSelfRefsLocked 的 SQL + 判定、search / searchRelative /
# allPhotoLabels / allVideoFrameLabels 里的跳过、saveOCR / removeRefs 里的缓存置空、5 秒有效期),
# 本机编不了 Swift 的 SQLite3 部分(桩模块只能做类型检查),SQL 与判定逻辑是纯文本——这里把语句
# 逐条抄过来,用与 VectorStore.open() 相同的建表语句在内存库里跑,断言存储层的行为:
#   认得出结果页截图(名字被拆成两行也算)/ 只是字相近的不算 / 语音转写里提到不算 /
#   录屏的视频帧算 / 导入的文件不算 / 截图分块行一并跳过 / 结果内限定照旧 /
#   标签牌跳过 / 文字通道默认不进 App 自身(批177,显式「文字:」前缀才进) / 存 OCR 后立刻生效 / 漏掉的写入路径靠 5 秒有效期兜底 /
#   删图后集合跟着变 / 精选线不再被结果页截图抬高(3 (32) 装机「人 火车」掉 5 张的机制)/ 查询计划。
#
# 用法:python scripts/sim_app_self_test.py   (Windows 本机与 ubuntu CI 都跑,只依赖标准库)
import sqlite3
import struct

# 与 VectorStore.open() 里的建表语句相同(只留相关的三张)
DDL_ITEMS = """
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
"""
DDL_INDEX = "CREATE INDEX IF NOT EXISTS idx_items_kind_space ON items(kind, space)"
DDL_OCR = "CREATE TABLE IF NOT EXISTS ocr_text(ref_key TEXT PRIMARY KEY, text TEXT)"
DDL_FACE_DONE = "CREATE TABLE IF NOT EXISTS face_done(ref_key TEXT PRIMARY KEY)"

# 与 VectorStore 各函数相同(逐条)。AppSelfText.markerHead = "智"、marker = "智搜"
MARKER_HEAD = "智"
MARKER = "智搜"
# 批176:底部页签栏的三个词,三个都在也算 App 自身(人物归组 / 设置页没有「智搜」标题)
TAB_BAR = ("搜索", "资料库", "设置")
# 批178:照片详情页(弹层)的截图,标题栏和页签栏都拍不到,靠页面里「我的标签」认
DETAIL = "我的标签"
SQL_APP_SELF = """
SELECT o.ref_key, o.text FROM ocr_text o
WHERE (o.text LIKE '%智%' OR o.text LIKE '%资料库%' OR o.text LIKE '%我的标签%')
  AND EXISTS (SELECT 1 FROM items i WHERE i.ref_key = o.ref_key AND i.kind IN ('photo', 'videoFrame'))
"""
SQL_SEARCH = """
SELECT kind, ref_key, frame_index, title, created_at, dim, vec, color
FROM items WHERE space = ? AND kind IN (%s)
"""
SQL_SEARCH_RELATIVE = """
SELECT kind, ref_key, frame_index, title, created_at, dim, vec, color
FROM items WHERE space = ? AND kind IN (%s)%s
"""
SQL_PHOTO_LABELS = "SELECT ref_key, title FROM items WHERE kind = 'photoLabel' AND title IS NOT NULL"
SQL_FRAME_LABELS = "SELECT ref_key, title FROM items WHERE kind = 'videoFrameLabel' AND title IS NOT NULL"
SQL_OCR_TEXT = "SELECT ref_key, text, rowid FROM ocr_text WHERE text LIKE ? ESCAPE '\\' AND ref_key IN (%s)"
SQL_OCR = "SELECT ref_key, text FROM ocr_text WHERE text LIKE ? ESCAPE '\\' LIMIT 4000"
SQL_SAVE_OCR = "INSERT OR REPLACE INTO ocr_text(ref_key, text) VALUES(?,?)"
SQL_REMOVE_REFS = "DELETE FROM items WHERE kind IN (%s) AND ref_key = ?"
SQL_REMOVE_OCR = "DELETE FROM ocr_text WHERE ref_key = ?"
SQL_REMOVE_FACE_DONE = "DELETE FROM face_done WHERE ref_key = ?"

# VectorStore.appSelfKinds:这三类行(照片 / 视频帧 / 截图分块)才查集合
APP_SELF_KINDS = {"photo", "videoFrame", "photoTile"}
# VectorStore.appSelfCacheTTL
CACHE_TTL = 5.0
SPEECH_MARKER = "〔语音〕"
DIM = 3
CLIP = "clip"
TEXT = "text"


def split_speech(text):
    """VectorStore.splitSpeech 的同款:拆成 (OCR 正文, 语音段);没有语音段返回 None"""
    if text.startswith(SPEECH_MARKER):
        return ("", text)
    idx = text.find("\n" + SPEECH_MARKER)
    if idx < 0:
        return None
    return (text[:idx], text[idx:])


def is_app_self(ocr):
    """AppSelfText.isAppSelf 的同款:去掉所有空白再找 marker"""
    q = "".join(ch for ch in ocr if not ch.isspace())
    return MARKER in q or DETAIL in q or all(m in q for m in TAB_BAR)


def expect(cond, message):
    global passed
    if cond:
        passed += 1
    else:
        raise AssertionError(message)


passed = 0


class Store:
    """只装被模拟的那几个函数;参数校验与 Swift 版相同"""

    def __init__(self):
        # isolation_level=None:关掉 Python 的隐式事务,显式 BEGIN / COMMIT 与 Swift 侧(C API)同行为
        self.db = sqlite3.connect(":memory:", isolation_level=None)
        self.db.executescript(DDL_ITEMS)
        self.db.execute(DDL_INDEX)
        self.db.execute(DDL_OCR)
        self.db.execute(DDL_FACE_DONE)
        self.cache = None            # VectorStore.appSelfCache:(时刻, 集合)
        self.clock = 1000.0          # 可拨的钟(VectorStore 用 Date())

    def upsert_row(self, kind, ref, frame, space, vec, title=None):
        blob = struct.pack("<%df" % len(vec), *vec)
        self.db.execute("INSERT INTO items(kind, ref_key, frame_index, space, dim, vec, title, created_at, color) "
                        "VALUES(?,?,?,?,?,?,?,?,NULL)", (kind, ref, frame, space, len(vec), blob, title, 1.0))

    # ---- 批173 的本体 ----
    def app_self_refs_locked(self):
        if self.cache is not None and self.clock - self.cache[0] < CACHE_TTL:
            return self.cache[1]
        refs = set()
        for ref, raw in self.db.execute(SQL_APP_SELF).fetchall():
            split = split_speech(raw)
            if is_app_self(split[0] if split else raw):
                refs.add(ref)
        self.cache = (self.clock, refs)
        return refs

    def app_self_refs(self):
        return self.app_self_refs_locked()

    def save_ocr(self, ref, text):
        merged = text
        row = self.db.execute("SELECT text FROM ocr_text WHERE ref_key = ?", (ref,)).fetchone()
        if row:
            split = split_speech(row[0])
            if split and split[1]:
                merged = text if text == "" else text + "\n" + split[1].lstrip("\n")
        self.db.execute(SQL_SAVE_OCR, (ref, merged))
        self.cache = None            # saveOCR 开头置空

    def remove_refs(self, kinds, keep):
        ph = ",".join("?" * len(kinds))
        existing = {r[0] for r in self.db.execute(
            "SELECT DISTINCT ref_key FROM items WHERE kind IN (%s)" % ph, kinds)}
        stale = existing - keep
        if not stale:
            return
        self.cache = None            # removeRefs 置空
        self.db.execute("BEGIN")
        for key in stale:
            self.db.execute(SQL_REMOVE_REFS % ph, list(kinds) + [key])
            self.db.execute(SQL_REMOVE_OCR, (key,))
            self.db.execute(SQL_REMOVE_FACE_DONE, (key,))
        self.db.execute("COMMIT")

    def _skip(self, kind, ref, app_self):
        return bool(app_self) and kind in APP_SELF_KINDS and ref in app_self

    def search(self, space, kinds, query, limit, min_score, among=None):
        app_self = set()
        if any(k in APP_SELF_KINDS for k in kinds):
            app_self = self.app_self_refs_locked()
        ph = ",".join("?" * len(kinds))
        hits = []
        for kind, ref, frame, title, created, dim, blob, color in self.db.execute(
                SQL_SEARCH % ph, [space] + list(kinds)).fetchall():
            if among is not None and ref not in among:
                continue
            if self._skip(kind, ref, app_self):
                continue
            if dim != len(query) or blob is None or len(blob) != dim * 4:
                continue
            vec = struct.unpack("<%df" % dim, blob)
            score = sum(a * b for a, b in zip(vec, query))
            if score >= min_score:
                hits.append((score, ref))
        return [ref for _, ref in sorted(hits, key=lambda h: -h[0])][:limit]

    def search_relative(self, space, kinds, query, refs, min_abs, min_z):
        """只模拟「跳过」与名次:参照分用真实公式(均值 / 总体标准差)"""
        app_self = set()
        if any(k in APP_SELF_KINDS for k in kinds):
            app_self = self.app_self_refs_locked()
        ph = ",".join("?" * len(kinds))
        out = []
        for kind, ref, frame, title, created, dim, blob, color in self.db.execute(
                SQL_SEARCH_RELATIVE % (ph, ""), [space] + list(kinds)).fetchall():
            if self._skip(kind, ref, app_self):
                continue
            vec = struct.unpack("<%df" % dim, blob)
            score = sum(a * b for a, b in zip(vec, query))
            if score < min_abs:
                continue
            xs = [sum(a * b for a, b in zip(vec, r)) for r in refs]
            n = float(len(xs))
            mean = sum(xs) / n
            var = sum(x * x for x in xs) / n - mean * mean
            if var <= 1e-10:
                continue
            z = (score - mean) / var ** 0.5
            if z >= min_z:
                out.append(ref)
        return out

    def all_photo_labels(self):
        app_self = self.app_self_refs_locked()
        return [(ref, title) for ref, title in self.db.execute(SQL_PHOTO_LABELS).fetchall()
                if ref not in app_self]

    def all_video_frame_labels(self):
        app_self = self.app_self_refs_locked()
        return [(ref, title) for ref, title in self.db.execute(SQL_FRAME_LABELS).fetchall()
                if ref not in app_self]

    def _app_self_unless(self, include_app_self):
        """批177:App 自身的图默认不进文字通道,includeAppSelf 才进"""
        return set() if include_app_self else self.app_self_refs_locked()

    def search_ocr(self, query, include_app_self=False):
        """同 VectorStore.searchOCR(全局,LIMIT 4000,按扫描顺序);批177:默认不含 App 自身的图"""
        escaped = query.replace("%", "\\%").replace("_", "\\_")
        app_self = self._app_self_unless(include_app_self)
        return [ref for ref, text in self.db.execute(SQL_OCR, ["%" + escaped + "%"]).fetchall()
                if ref not in app_self]

    def search_ocr_text(self, query, among, include_app_self=False):
        """同 VectorStore.searchOCRText,按 rowid 排、只收一次;批177:同 search_ocr"""
        escaped = query.replace("%", "\\%").replace("_", "\\_")
        app_self = self._app_self_unless(include_app_self)
        rows, seen = [], set()
        for start in range(0, len(among), 400):
            part = among[start:start + 400]
            marks = ",".join("?" * len(part))
            for ref, text, row in self.db.execute(SQL_OCR_TEXT % marks, ["%" + escaped + "%"] + part).fetchall():
                if ref in app_self:
                    continue
                if ref not in seen:
                    seen.add(ref)
                    rows.append((row, ref))
        return [ref for _, ref in sorted(rows)]


def add_photo(s, ref, vec, ocr=None, plate=None, tiles=False):
    s.upsert_row("photo", ref, 0, CLIP, vec)
    if plate is not None:
        s.upsert_row("photoLabel", ref, 0, "gemma", [0.0] * DIM, plate)
    if ocr is not None:
        s.db.execute(SQL_SAVE_OCR, (ref, ocr))
    if tiles:
        s.upsert_row("photoTile", ref, -1, CLIP, [0.0] * DIM)
        s.upsert_row("photoTile", ref, 0, CLIP, vec)


def add_video(s, ref, vecs, ocr, plate=None):
    for i, v in enumerate(vecs):
        s.upsert_row("videoFrame", ref, i, CLIP, v)
        if plate is not None:
            s.upsert_row("videoFrameLabel", ref, i, "gemma", [0.0] * DIM, plate)
    s.db.execute(SQL_SAVE_OCR, (ref, ocr))


Q = [1.0, 0.0, 0.0]          # 查「人 火车」那种:结果页截图(全是火车人群缩略图)分最高
s = Store()

# 布景:三张本 App 结果页截图(名字连读 / 名字被拆成两行)、五张普通图、两部视频、一个导入文件
add_photo(s, "A", [1.0, 0, 0], "10:23 智搜\nQ 语义：人 火车\n全部 照片 视频", "document, screenshot, people, adult", tiles=True)
add_photo(s, "A2", [0.99, 0, 0], "10:41 智搜 Q 语义：人 火车 全部 照片 视频", "document, screenshot, people, adult")
add_photo(s, "B", [0.98, 0, 0], "智\n搜\n语义：桥 江", "document, screenshot, people, adult")
add_photo(s, "C", [0.60, 0, 0], "智慧搜索 很方便", "people, adult")
add_photo(s, "G", [0.59, 0, 0], "搜智", "people")
add_photo(s, "I", [0.58, 0, 0], "智者乐水", "outdoor, sky")
add_photo(s, "D", [0.50, 0, 0], "10:02 车厢里的人群", "people, adult, crowd")
add_photo(s, "E", [0.40, 0, 0], None, "people, adult, train_station")
add_photo(s, "T", [0.95, 0, 0], "7:38 人物归组\n杨如 × 汉美 与其他人\n搜索 资料库 设置", "document, screenshot, people, adult")
add_photo(s, "U", [0.35, 0, 0], "设置 无线局域网 蓝牙 搜索", "document, screenshot")
add_photo(s, "Q", [0.97, 0, 0], "5:44 拍摄日期：2018年6月24日 13:24 香港迪士尼乐园 在「照片」App 中打开 我的标签(人名/主题,可用于搜索) 添加", "document, screenshot, people, adult")
add_photo(s, "R", [0.33, 0, 0], "拍摄日期：2018年6月24日 在「照片」App 中打开", "people, adult")
add_video(s, "V", [[0.7, 0, 0], [0.65, 0, 0]], "〔语音〕\n我们今天聊聊智搜", "people, adult")
add_video(s, "W", [[0.9, 0, 0], [0.8, 0, 0]], "10:23 智搜\n语义：鱼 花\n〔语音〕\n大家好", "document, screenshot")
s.upsert_row("fileChunk", "F", 0, TEXT, [1.0, 0, 0])
s.db.execute(SQL_SAVE_OCR, ("F", "#智搜校准数据 v3\n照片=13553"))
all_refs = ["A", "A2", "B", "C", "G", "I", "D", "E", "V", "W", "F", "T", "U", "Q", "R"]

# 1. 认得出谁
s.clock += 10
expect(s.app_self_refs() == {"A", "A2", "B", "W", "T", "Q"},
       "App 自身 = 三张结果页截图 + 结果页录屏 + 人物归组页截图(实际:%s)" % s.app_self_refs())

# 1b. 批176:页签栏三个词都在 = App 自身(人物归组页);系统设置页只有「设置」「搜索」,缺「资料库」不算
expect("Q" in s.app_self_refs() and "R" not in s.app_self_refs(),
       "照片详情页的截图(只有「我的标签」)认得出;只有系统相册也有的「拍摄日期 / 在照片 App 中打开」不算(实际:%s)" % sorted(s.app_self_refs()))
expect("T" in s.app_self_refs() and "U" not in s.app_self_refs(),
       "页签栏「搜索 资料库 设置」都在才算;缺一个不算(实际:%s)" % sorted(s.app_self_refs()))

# 2. SigLIP 检索:照片类行里没有它们,真照片按分数照常排
expect(s.search(CLIP, ["photo"], Q, 50, 0.0) == ["C", "G", "I", "D", "E", "U", "R"],
       "search 跳过三张结果页截图和人物归组页截图(实际:%s)" % s.search(CLIP, ["photo"], Q, 50, 0.0))
# 视频帧:录屏跳过,只是语音里提到名字的照常
expect(s.search(CLIP, ["videoFrame"], Q, 50, 0.0) == ["V", "V"], "视频帧:录屏跳过,语音转写里提到不算")
# 截图分块行(同一个 ref)一并跳过
expect(s.search(CLIP, ["photoTile"], Q, 50, 0.0) == [], "截图分块行一并跳过")
expect(s.search(CLIP, ["photo", "photoTile"], Q, 50, 0.0) == ["C", "G", "I", "D", "E", "U", "R"], "照片 + 分块一起查也没有它")
# 导入的文件不算(只认照片 / 视频帧):文字空间里照常
expect(s.search(TEXT, ["fileChunk"], Q, 50, 0.0) == ["F"], "导入文件里写了「智搜」不算,文件检索照常")
# 结果内限定照旧
expect(s.search(CLIP, ["photo"], Q, 50, 0.0, among={"A", "D", "E"}) == ["D", "E"], "结果内限定照旧:只剩池里的真照片")

# 3. 相对分检索同样跳过
rel = s.search_relative(CLIP, ["photo"], Q, [[1.0, 0, 0], [0, 1.0, 0]], 0.0, -1e9)
expect(sorted(rel) == ["C", "D", "E", "G", "I", "R", "U"], "searchRelative 跳过三张结果页截图和人物归组页截图(实际:%s)" % sorted(rel))

# 4. 标签牌:结果页截图的「people, adult」牌不再算
labels = dict(s.all_photo_labels())
expect("A" not in labels and "A2" not in labels and "B" not in labels and labels["D"] == "people, adult, crowd",
       "照片牌:结果页截图的牌跳过,真照片的牌照常(实际:%s)" % sorted(labels))
flabels = dict(s.all_video_frame_labels())
expect("W" not in flabels and flabels["V"] == "people, adult", "视频帧牌:录屏的牌跳过(实际:%s)" % sorted(flabels))

# 5. 文字通道(批177,用户认同「App 自己的截图不从文字通道进来」):默认不含 App 自身的图;
#    显式「文字:」前缀(includeAppSelf=True)才找得到;语音转写里提到名字的 V、导入文件 F 不受影响
expect(s.search_ocr_text("人 火车", all_refs) == [] and s.search_ocr("人 火车") == [],
       "文字通道默认不出结果页截图(实际:%s / %s)"
       % (s.search_ocr_text("人 火车", all_refs), s.search_ocr("人 火车")))
expect(s.search_ocr_text("人 火车", all_refs, include_app_self=True) == ["A", "A2"]
       and s.search_ocr("人 火车", include_app_self=True) == ["A", "A2"],
       "「文字:」前缀(明说要找字)还找得到结果页截图")
expect(s.search_ocr_text("智搜", all_refs) == ["V", "F"],
       "搜「智搜」:默认只剩语音里提到的 V 和导入文件 F;B 的名字被拆成两行,LIKE 匹配不到(实际:%s)"
       % s.search_ocr_text("智搜", all_refs))
expect(s.search_ocr_text("智搜", all_refs, include_app_self=True) == ["A", "A2", "V", "W", "F"],
       "搜「智搜」带 include:全都在(实际:%s)" % s.search_ocr_text("智搜", all_refs, include_app_self=True))

# 6. 3 (32) 装机「人 火车」掉 5 张的机制:精选线 = 全库最高分 × 0.85。结果页截图在库里时线被抬到
#    0.85,真照片(0.40~0.60)全掉出精选;排除后最高分是真照片的 0.60,线 0.51,0.60 / 0.59 / 0.58 三张进
top_before = 1.0            # A 的分(没排除时 search 的第一名)
top_after = 0.60            # 排除后 search 的第一名 = C
expect(s.search(CLIP, ["photo"], Q, 1, 0.0) == ["C"], "排除后全库最高分是真照片 C 的 0.60")
line_before, line_after = top_before * 0.85, top_after * 0.85
kept_before = [r for r in ["C", "G", "I", "D", "E"] if {"C": 0.60, "G": 0.59, "I": 0.58, "D": 0.50, "E": 0.40}[r] >= line_before]
kept_after = [r for r in ["C", "G", "I", "D", "E"] if {"C": 0.60, "G": 0.59, "I": 0.58, "D": 0.50, "E": 0.40}[r] >= line_after]
expect(kept_before == [] and kept_after == ["C", "G", "I"],
       "精选线 0.85 → 0.51:原来一张真照片都进不了精选,现在三张(实际:%s → %s)" % (kept_before, kept_after))

# 7. 存 OCR 后立刻生效(不靠 5 秒):D 变成了一张 App 截图
s.clock += 0.1
_ = s.app_self_refs()
s.save_ocr("D", "10:50 智搜\n语义：人 火车")
expect(s.app_self_refs() == {"A", "A2", "B", "W", "T", "Q", "D"}, "saveOCR 之后集合立刻重算")
expect("D" not in s.search(CLIP, ["photo"], Q, 50, 0.0), "刚存完 OCR 的 App 截图马上不进画面结果")

# 8. 漏掉的写入路径(直接改库、没走 saveOCR):5 秒内还是旧集合,过了有效期重算
_ = s.app_self_refs()
s.db.execute("UPDATE ocr_text SET text = '智搜 设置' WHERE ref_key = 'C'")
expect(s.app_self_refs() == {"A", "A2", "B", "W", "T", "Q", "D"}, "有效期内的缓存不重算")
s.clock += CACHE_TTL + 0.1
expect(s.app_self_refs() == {"A", "A2", "B", "W", "T", "Q", "D", "C"}, "过了 5 秒有效期重算,新写进来的认出来")

# 9. 删图:items 与 ocr_text 一起删,集合跟着变
_ = s.app_self_refs()
s.remove_refs(["photo", "photoTile"], keep=set(all_refs) - {"A"})
expect("A" not in s.app_self_refs(), "删掉的结果页截图不在集合里了")
expect(s.search_ocr_text("人 火车", all_refs) == []
       and s.search_ocr_text("人 火车", all_refs, include_app_self=True) == ["A2", "D"],
       "删图后文字通道:默认空(剩的 A2 / D 都是 App 自身),带 include 才是这两张")

# 10. 空库 / 没有文字行:集合为空,检索照常
t = Store()
expect(t.app_self_refs() == set() and t.search(CLIP, ["photo"], Q, 10, 0.0) == [], "空库:集合为空、检索照常")
add_photo(t, "X", [1.0, 0, 0])
expect(t.search(CLIP, ["photo"], Q, 10, 0.0) == ["X"] and t.app_self_refs() == set(), "没有文字行的照片照常出现")

# 11. 查询计划:EXISTS 子查询走 UNIQUE(kind, ref_key, frame_index) 索引,不对 items 全表扫
plan = " | ".join(r[3] for r in t.db.execute("EXPLAIN QUERY PLAN " + SQL_APP_SELF).fetchall())
expect("SCAN i" not in plan and "SEARCH i USING COVERING INDEX sqlite_autoindex_items_1" in plan,
       "子查询走 UNIQUE(kind, ref_key, frame_index) 自带索引,不对 items 全表扫(实际:%s)" % plan)

print("PASS: App 自身截图存储模拟 %d 项断言全部通过(认得出 / 拆行 / 语音不算 / 录屏算 / 文件不算 / 分块行 / "
      "结果内限定 / 相对分 / 标签牌 / 文字通道 / 存 OCR 即生效 / 有效期 / 删图 / 精选线 / 查询计划)" % passed)
