# 批170:截图分块向量的存储层 SQL 同构模拟(Python sqlite3)。
#
# VectorStore.swift 里新加的几个函数(refKeysWithTiles / tileBest / replacePhotoTiles /
# removeAllPhotoTiles)以及它们与既有清理路径的交互(wipeClipVectors / markAllPhotosForEnrichment /
# removeRefs / counts / clipVectorDim / photoRefKeysNeedingEnrichment),本机编不了 Swift 的
# CoreML / Photos 部分,但 SQL 是纯文本——这里把语句逐条抄过来,用与 VectorStore.open() 相同的
# 建表语句在内存库里跑,断言存储层的行为:
#   记账行(-1)=「这张截图算过了」、重算不残留旧块、全空白截图只有记账行、最高块只看块行、
#   坏行跳过、换模型连带清掉、全量重建标记不碰块行、删照片连带清块行、资料库页计数不含它。
#
# 用法:python scripts/sim_photo_tiles_test.py   (Windows 本机与 ubuntu CI 都跑,只依赖标准库)
import os
import sqlite3
import struct

# 与 VectorStore.open() 里的建表语句相同(只留 items 表相关部分)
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

# 与 VectorStore.upsertRow 相同
SQL_UPSERT = """
INSERT INTO items(kind, ref_key, frame_index, space, dim, vec, title, created_at, color)
VALUES(?,?,?,?,?,?,?,?,?)
ON CONFLICT(kind, ref_key, frame_index) DO UPDATE SET
  space=excluded.space, dim=excluded.dim, vec=excluded.vec,
  title=excluded.title, created_at=excluded.created_at, color=excluded.color
"""
# 与 VectorStore 各函数相同(逐条)
SQL_REF_KEYS_WITH_TILES = "SELECT DISTINCT ref_key FROM items WHERE kind = 'photoTile'"
SQL_TILE_BEST = """
SELECT ref_key, frame_index, dim, vec FROM items
WHERE kind = 'photoTile' AND space = ? AND frame_index >= 0 AND ref_key IN (%s)
"""
SQL_REPLACE_DELETE = "DELETE FROM items WHERE kind = 'photoTile' AND ref_key = ?"
SQL_REMOVE_ALL_TILES = "DELETE FROM items WHERE kind = 'photoTile'"
SQL_WIPE_CLIP = "DELETE FROM items WHERE space = 'clip'"
SQL_MARK_DELETE = "DELETE FROM items WHERE kind = 'photo' AND space = 'clip' AND frame_index = -1"
SQL_MARK_UPDATE = "UPDATE items SET frame_index = -1 WHERE kind = 'photo' AND space = 'clip'"
SQL_REMOVE_REFS = "DELETE FROM items WHERE kind IN (%s) AND ref_key = ?"
SQL_COUNTS = """
SELECT kind, COUNT(DISTINCT ref_key) FROM items
WHERE kind NOT IN ('photoLabel','userTag','photoTile') GROUP BY kind
"""
SQL_CLIP_DIM = "SELECT dim FROM items WHERE space = 'clip' LIMIT 1"
SQL_NEEDING_ENRICH = """
SELECT ref_key FROM items
WHERE kind = 'photo' AND space = 'clip'
  AND (frame_index = -1
       OR ref_key NOT IN (SELECT ref_key FROM ocr_text)
       OR color IS NULL)
"""

DIM = 4
CLIP = "clip"


class Store:
    """只装被模拟的那几个函数;参数校验与 Swift 版相同"""

    def __init__(self):
        # isolation_level=None:关掉 Python 的隐式事务,显式 BEGIN / COMMIT 与 Swift 侧(C API)同行为
        self.db = sqlite3.connect(":memory:", isolation_level=None)
        self.db.executescript(DDL_ITEMS)
        self.db.execute(DDL_INDEX)
        self.db.execute(DDL_OCR)

    def upsert_row(self, kind, ref, frame, space, vec, title=None, created=0.0, color=None):
        blob = struct.pack("<%df" % len(vec), *vec)
        self.db.execute(SQL_UPSERT, (kind, ref, frame, space, len(vec), blob, title, created, color))

    def upsert_photo(self, ref, vec, frame=0, color=None):
        self.upsert_row("photo", ref, frame, CLIP, vec, None, 1.0, color)
        self.db.execute("INSERT OR REPLACE INTO ocr_text(ref_key, text) VALUES(?, '')", (ref,))

    def ref_keys_with_tiles(self):
        return {r[0] for r in self.db.execute(SQL_REF_KEYS_WITH_TILES)}

    def tile_best(self, space, ref_keys, query):
        out = {}
        if not ref_keys or not query:
            return out
        for start in range(0, len(ref_keys), 400):          # IN 列表分片(同 Swift)
            part = list(ref_keys[start:start + 400])
            marks = ",".join("?" * len(part))
            rows = self.db.execute(SQL_TILE_BEST % marks, [space] + part).fetchall()
            for ref, frame, dim, blob in rows:
                if dim != len(query) or len(blob) != dim * 4:   # 坏行跳过(同 Swift)
                    continue
                vec = struct.unpack("<%df" % dim, blob)
                score = sum(a * b for a, b in zip(vec, query))
                if ref not in out or out[ref][0] < score:
                    out[ref] = (score, frame)
        return out

    def replace_photo_tiles(self, ref, space, dim, created, tiles):
        if dim <= 0 or any(len(v) != dim for _, v in tiles):   # 任一块维度不对:整批不写
            raise ValueError("分块向量维度不对")
        self.db.execute("BEGIN IMMEDIATE")
        try:
            self.db.execute(SQL_REPLACE_DELETE, (ref,))
            self.upsert_row("photoTile", ref, -1, space, [0.0] * dim, None, created, None)
            for idx, vec in tiles:
                self.upsert_row("photoTile", ref, idx, space, vec, None, created, None)
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise

    def remove_all_photo_tiles(self):
        self.db.execute(SQL_REMOVE_ALL_TILES)

    def wipe_clip_vectors(self):
        self.db.execute(SQL_WIPE_CLIP)

    def mark_all_photos_for_enrichment(self):
        self.db.execute(SQL_MARK_DELETE)
        self.db.execute(SQL_MARK_UPDATE)

    def remove_refs(self, kinds, keep):
        existing = {r[0] for r in self.db.execute(
            "SELECT DISTINCT ref_key FROM items WHERE kind IN (%s)" % ",".join("?" * len(kinds)), kinds)}
        marks = ",".join("?" * len(kinds))
        for ref in existing - set(keep):
            self.db.execute(SQL_REMOVE_REFS % marks, list(kinds) + [ref])

    def counts(self):
        return dict(self.db.execute(SQL_COUNTS).fetchall())

    def clip_vector_dim(self):
        row = self.db.execute(SQL_CLIP_DIM).fetchone()
        return row[0] if row else 0

    def needing_enrichment(self):
        return {r[0] for r in self.db.execute(SQL_NEEDING_ENRICH)}


def rows_for(s, kind, ref):
    return sorted(r[0] for r in s.db.execute(
        "SELECT frame_index FROM items WHERE kind = ? AND ref_key = ?", (kind, ref)))


passed = 0


def expect(ok, what):
    global passed
    if not ok:
        raise SystemExit("FAIL: " + what)
    passed += 1


s = Store()
# 两张普通照片 + 一张截图(整图向量已落库)
s.upsert_photo("P1", [1.0, 0, 0, 0])
s.upsert_photo("P2", [0, 1.0, 0, 0])
s.upsert_photo("S1", [0.5, 0.5, 0.5, 0.5])

# 1. 写入:记账行 + 三个块行;refKeysWithTiles 只含它
s.replace_photo_tiles("S1", CLIP, DIM, 2.0, [(0, [1.0, 0, 0, 0]), (3, [0, 1.0, 0, 0]), (5, [0.6, 0.8, 0, 0])])
expect(rows_for(s, "photoTile", "S1") == [-1, 0, 3, 5], "写入后 S1 的 photoTile 行 = 记账行 -1 + 块 0 / 3 / 5")
expect(s.ref_keys_with_tiles() == {"S1"}, "refKeysWithTiles 只含 S1")

# 2. 重算且块数变少:旧块不残留(先删后写)
s.replace_photo_tiles("S1", CLIP, DIM, 3.0, [(0, [0, 0, 1.0, 0]), (3, [0, 0, 0, 1.0])])
expect(rows_for(s, "photoTile", "S1") == [-1, 0, 3], "重算后只剩记账行 + 块 0 / 3,旧的块 5 不残留")
expect(s.db.execute("SELECT created_at FROM items WHERE kind='photoTile' AND ref_key='S1' AND frame_index=-1").fetchone()[0] == 3.0,
       "记账行随重算刷新")

# 3. 最高块:只看块行,取点积最大的那块并带回块号;记账行(零向量)不参与
best = s.tile_best(CLIP, ["S1"], [0, 0, 0.3, 0.7])
expect(abs(best["S1"][0] - 0.7) < 1e-6 and best["S1"][1] == 3, "最高块 = 块 3(0.7)")
best = s.tile_best(CLIP, ["S1"], [1.0, 0, 0, 0])
expect(abs(best["S1"][0] - 0.0) < 1e-6 and best["S1"][1] == 0, "零点积也带回块号(块 0),不会被当成「没有块」")

# 4. 没有块记录的 ref 不出现;空间不对查不到
expect("P1" not in s.tile_best(CLIP, ["S1", "P1"], [1, 0, 0, 0]), "没有块记录的 P1 不出现")
expect(s.tile_best("gemma", ["S1"], [1, 0, 0, 0]) == {}, "空间不对查不到")
expect(s.tile_best(CLIP, [], [1, 0, 0, 0]) == {} and s.tile_best(CLIP, ["S1"], []) == {}, "空入参返回空")

# 5. 全空白块截图:只有记账行——算过、但最高块查不到
s.upsert_photo("S2", [0.1, 0.2, 0.3, 0.4])
s.replace_photo_tiles("S2", CLIP, DIM, 4.0, [])
expect(rows_for(s, "photoTile", "S2") == [-1], "全空白截图只有记账行")
expect(s.ref_keys_with_tiles() == {"S1", "S2"}, "全空白截图也算「算过」(不会每轮重算)")
expect("S2" not in s.tile_best(CLIP, ["S1", "S2"], [1, 0, 0, 0]), "全空白截图没有最高块")

# 6. 坏行跳过:dim 与查询维度不一致、blob 字节数与 dim 不一致
s.db.execute("INSERT INTO items(kind, ref_key, frame_index, space, dim, vec) VALUES('photoTile','S1',7,?,8,?)",
             (CLIP, struct.pack("<8f", *[1.0] * 8)))
s.db.execute("INSERT INTO items(kind, ref_key, frame_index, space, dim, vec) VALUES('photoTile','S1',8,?,?,?)",
             (CLIP, DIM, struct.pack("<2f", 1.0, 1.0)))
best = s.tile_best(CLIP, ["S1"], [1, 0, 0, 0])
expect(best["S1"][1] == 0, "维度不符 / 字节不够的块行跳过,不影响正常块(实际:%s)" % (best,))

# 7. 维度不对的批次整批不写:抛错,已有行原样不动
try:
    s.replace_photo_tiles("S1", CLIP, DIM, 9.0, [(0, [1.0, 0, 0])])
    raise SystemExit("FAIL: 维度不对应当抛错")
except ValueError:
    pass
expect(sorted(r[0] for r in s.db.execute("SELECT frame_index FROM items WHERE kind='photoTile' AND ref_key='S1'")) == [-1, 0, 3, 7, 8],
       "抛错后 S1 的行原样不动(没有半套)")
passed += 1

# 8. 事务中途失败回滚:写到一半抛错 → 整批回滚,旧行保留(记账行也不会单独留下)
#    (upsert 是 ON CONFLICT 更新,块号重复不会撞 UNIQUE——tileWork 的块号来自枚举,本就不会重复;
#    这里在写第二块时人为注入失败,走 Swift 侧 catch → ROLLBACK 那条路)
orig_upsert = s.upsert_row
calls = {"n": 0}


def flaky_upsert(kind, ref, frame, space, vec, title=None, created=0.0, color=None):
    if kind == "photoTile" and frame == 3:
        raise sqlite3.OperationalError("injected")
    return orig_upsert(kind, ref, frame, space, vec, title, created, color)


s.upsert_row = flaky_upsert
try:
    s.replace_photo_tiles("S1", CLIP, DIM, 9.0, [(0, [1.0, 0, 0, 0]), (3, [0, 1.0, 0, 0])])
    raise SystemExit("FAIL: 中途失败应当抛错")
except sqlite3.OperationalError:
    pass
finally:
    s.upsert_row = orig_upsert
expect(sorted(r[0] for r in s.db.execute("SELECT frame_index FROM items WHERE kind='photoTile' AND ref_key='S1'")) == [-1, 0, 3, 7, 8],
       "回滚后 S1 的行原样不动(没有只剩记账行的半套)")
passed += 1

# 9. 清掉坏行,继续后面的场景
s.db.execute("DELETE FROM items WHERE kind='photoTile' AND ref_key='S1' AND frame_index IN (7,8)")
s.replace_photo_tiles("S1", CLIP, DIM, 5.0, [(0, [1.0, 0, 0, 0]), (3, [0, 1.0, 0, 0]), (5, [0.6, 0.8, 0, 0])])

# 10. 全量重建的 -1 标记只碰 kind='photo':块行的块号与记账行都不变
s.mark_all_photos_for_enrichment()
expect(rows_for(s, "photo", "P1") == [-1] and rows_for(s, "photoTile", "S1") == [-1, 0, 3, 5],
       "markAllPhotosForEnrichment 不碰块行")
expect(s.needing_enrichment() == {"P1", "P2", "S1", "S2"}, "待富集判据只看 kind='photo',块行不干扰")

# 11. 资料库页计数不含 photoTile
s.upsert_row("photoLabel", "P1", 0, "gemma", [1.0] * DIM)
counts = s.counts()
expect("photoTile" not in counts and "photoLabel" not in counts, "counts() 不含 photoTile / photoLabel(实际:%s)" % counts)
expect(counts.get("photo") == 4, "photo 计数 = 4 张(实际:%s)" % counts)

# 12. 库内 clip 维度:有块行时照样取得到(同一空间同维度)
expect(s.clip_vector_dim() == DIM, "clipVectorDim 仍返回 4")

# 13. 删照片连带清块行:removeRefs 的 kinds 里含 photoTile
s.upsert_photo("S3", [0.3, 0.3, 0.3, 0.3])
s.replace_photo_tiles("S3", CLIP, DIM, 6.0, [(2, [1.0, 0, 0, 0])])
s.remove_refs(["photo", "photoLabel", "userTag", "videoFrame", "videoFrameLabel", "face", "photoTile"],
              keep={"P1", "P2", "S1", "S2"})
expect(rows_for(s, "photoTile", "S3") == [] and rows_for(s, "photo", "S3") == [], "被删截图 S3 的块行随整图行一起清掉")
expect(rows_for(s, "photoTile", "S1") == [-1, 0, 3, 5], "保留的截图 S1 块行不动")

# 14. 算法版本变了:removeAllPhotoTiles 只清 photoTile
s.remove_all_photo_tiles()
expect(s.ref_keys_with_tiles() == set() and rows_for(s, "photo", "S1") == [-1], "清掉全部块行,整图行不动")

# 15. 换图像模型:wipeClipVectors 清整个 clip 空间,块行一并清掉;gemma 空间的标签行保留
s.replace_photo_tiles("S1", CLIP, DIM, 7.0, [(0, [1.0, 0, 0, 0])])
s.wipe_clip_vectors()
expect(s.ref_keys_with_tiles() == set(), "换模型后块行也没了")
expect(s.db.execute("SELECT COUNT(*) FROM items WHERE space='gemma'").fetchone()[0] == 1, "gemma 空间的标签行保留")
expect(s.clip_vector_dim() == 0, "clip 空间空了")

# 16. IN 分片:450 张截图跨两片,每张都查得到、各取各的最高块
for i in range(450):
    ref = "T%03d" % i
    s.upsert_row("photoTile", ref, -1, CLIP, [0.0] * DIM)
    s.upsert_row("photoTile", ref, 0, CLIP, [1.0, 0, 0, 0])
    s.upsert_row("photoTile", ref, 1, CLIP, [0, float(i % 7) / 7.0, 0, 0])
best = s.tile_best(CLIP, ["T%03d" % i for i in range(450)], [0.2, 0.8, 0, 0])
expect(len(best) == 450 and abs(best["T006"][0] - 0.8 * 6 / 7.0) < 1e-6 and best["T006"][1] == 1
       and abs(best["T007"][0] - 0.2) < 1e-6 and best["T007"][1] == 0 and best["T000"][1] == 0,
       "450 张跨两片都查得到;块 1 分高的取块 1,其余取块 0(实际:%s / %s)" % (len(best), best.get("T006")))

# 17. 查询计划:tileBest 走 UNIQUE(kind, ref_key, frame_index) 索引,不全表扫
plan = " | ".join(r[3] for r in s.db.execute(
    "EXPLAIN QUERY PLAN " + SQL_TILE_BEST % "?,?,?", (CLIP, "T001", "T002", "T003")).fetchall())
expect("SEARCH" in plan and "SCAN" not in plan, "tileBest 走索引(实际:%s)" % plan)
plan2 = " | ".join(r[3] for r in s.db.execute("EXPLAIN QUERY PLAN " + SQL_REF_KEYS_WITH_TILES).fetchall())
expect("INDEX" in plan2 and "SCAN items" not in plan2, "refKeysWithTiles 走索引(实际:%s)" % plan2)

print("PASS: 截图分块存储模拟 %d 项断言全部通过(记账行 / 重算不残留 / 最高块 / 坏行 / 回滚 / 清理路径 / 分片 / 查询计划)" % passed)
