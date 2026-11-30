# -*- coding: utf-8 -*-
"""批193:合影补认缓存的取用(VectorStore.loadRecoverCache 的 DELETE + SELECT)与写入
(saveRecoverCache 的 INSERT)同构模拟。这里的 SQL 与 VectorStore.swift 里的逐字相同;
用 Python 的 sqlite3 走一遍真实执行。

背景:批188 做成增量归组以后,缓存版本还带着人脸数据——脸行数一变(新同步进带人脸的照片 / 删了照片)
整份缓存作废、快照失效,归组页变空、重跑全量 2~3 分钟。而且复用的行不回写,还带着更早那一轮的簇号,
多次增量之后和做完的快照的簇对不上。批193 改成:
  - 缓存版本只含「算法盐 + 模型」(ver),哪些照片重算由 PeopleIncremental 按簇的稳定性决定;
  - 每行记「出自哪一轮归组」(run):只有上一轮**做完的**那一轮(run = 快照记的编号)写的行能接着用;
    做完时复用的行换算簇号后回写、换成这一轮的编号;中途被掐死的那一轮写的行下一轮一律清掉;
  - 取缓存时别的版本、别的轮次的行一并清掉;没有上一轮 / 上一轮是旧快照(没有编号)→ 整份作废、全量。
"""
import sys
import sqlite3

SALT = "a26-m174383860B"                       # 算法盐 + 模型(批193 起缓存只认这个)
NO_RUN = "\x01none"                            # PeopleIncremental.noRunId
LEGACY_RUN = "\x01legacy"                      # PeopleIncremental.legacyRunId(旧快照)

LOAD_DELETE_SQL = "DELETE FROM recover_cache WHERE ver != ? OR run != ?"
LOAD_SELECT_SQL = ("SELECT ref_key, matched, unexplained, reason, note, detail FROM recover_cache "
                   "WHERE ver = ? AND run = ?")
SAVE_SQL = ("INSERT OR REPLACE INTO recover_cache(ref_key, matched, unexplained, reason, note, detail, ver, run) "
            "VALUES(?,?,?,?,?,?,?,?)")


def load_keep_only(db, ver, run):
    cur = db.cursor()
    cur.execute(LOAD_DELETE_SQL, (ver, run))
    deleted = cur.rowcount
    cur.execute(LOAD_SELECT_SQL, (ver, run))
    return deleted, {r[0]: tuple(r[1:]) for r in cur.fetchall()}


def save(db, rows, ver, run=""):
    db.executemany(SAVE_SQL, [(r[0], r[1], r[2], r[3], r[4], r[5], ver, run) for r in rows])


def build():
    db = sqlite3.connect(":memory:", isolation_level=None)
    db.execute("CREATE TABLE recover_cache(ref_key TEXT PRIMARY KEY, matched TEXT NOT NULL, "
               "unexplained INTEGER NOT NULL, ver TEXT NOT NULL)")
    db.execute("ALTER TABLE recover_cache ADD COLUMN reason INTEGER NOT NULL DEFAULT 0")
    db.execute("ALTER TABLE recover_cache ADD COLUMN note INTEGER NOT NULL DEFAULT 0")
    db.execute("ALTER TABLE recover_cache ADD COLUMN detail TEXT NOT NULL DEFAULT ''")
    # 批193:旧表补列,旧行为空串
    db.execute("ALTER TABLE recover_cache ADD COLUMN run TEXT NOT NULL DEFAULT ''")
    rows = [
        # 升级前的旧行:批186 的格式(指纹含排除数 + 标签摘要)、批188~192 的格式(指纹含人脸数据),都没有编号
        ("P1", "0,8", 0, SALT + "-f2895.4321-b10.15-tstart1234"),
        ("P2", "0", 1, SALT + "-f2895.4321"),
        ("P3", "29", 0, SALT + "-f2895.4321-b3.9-tolder9999"),
        # 相近但不相同的模型大小、旧算法盐:都不是同一套
        ("N2", "0", 0, "a26-m174383860B2-f2895.4321"),
        ("O1", "0", 0, "a25-m174383860B-f2895.4321"),
    ]
    db.executemany("INSERT INTO recover_cache(ref_key, matched, unexplained, ver) VALUES(?,?,?,?)", rows)
    return db


def main():
    passed = 0

    def expect(cond, msg):
        nonlocal passed
        if not cond:
            print("FAIL: " + msg)
            sys.exit(1)
        passed += 1

    # 旧快照(没有编号):旧缓存行不接着用——批188~192 复用的行带着更早那一轮的簇号,对不上快照的簇
    db = build()
    deleted, refs = load_keep_only(db, SALT, LEGACY_RUN)
    expect(deleted == 5 and refs == {}, "旧快照 + 旧缓存行:5 行全部清掉、全量重算(实际删 %d、留 %s)" % (deleted, sorted(refs)))

    # 第一次运行 / 换过算法:没有上一轮
    db = build()
    deleted, refs = load_keep_only(db, SALT, NO_RUN)
    expect(deleted == 5 and refs == {}, "没有上一轮:缓存行全部作废(实际删 %d)" % deleted)

    # 一轮做完(R1):重算的 2 张、复用回写的 3 张都是 R1 的行;之后被掐死的一轮(K)写了 1 行;还有更早一轮(R0)的 1 行
    db = build()
    save(db, [("P1", "0,8", 0, 0, 2, "c0@0.65"), ("Q1", "0", 0, 4, 1, "")], SALT, "R1")
    save(db, [("P2", "0", 1, 0, 0, ""), ("P3", "29", 0, 0, 0, ""), ("N1", "0", 0, 0, 0, "")], SALT, "R1")
    save(db, [("X0", "3", 0, 0, 0, "")], SALT, "R0")
    save(db, [("P3", "7", 0, 0, 0, "被掐死的那一轮写的")], SALT, "K")
    expect(db.execute("SELECT run FROM recover_cache WHERE ref_key = 'P3'").fetchone()[0] == "K",
           "写入:后写的那一轮覆盖同一张照片的行")

    # 冷启动:快照记的是做完的那一轮 R1 → 只有 R1 的行能用;被掐死的 K 行(P3)、更早的 R0 行(X0)、
    # 没被覆盖的旧行(N2 / O1)一律清掉
    deleted, refs = load_keep_only(db, SALT, "R1")
    expect(deleted == 4 and sorted(refs) == ["N1", "P1", "P2", "Q1"],
           "做完的那一轮(R1)的 4 行接着用;K / R0 / 旧行清掉重算(实际删 %d、留 %s)" % (deleted, sorted(refs)))
    expect(refs["P1"] == ("0,8", 0, 0, 2, "c0@0.65"), "写入的 6 个内容字段原样读回(含理由与明细)")

    # 再做完一轮(R2):复用的行换算簇号后回写成 R2 → 下一轮仍然只有 R2 的行、簇号是 R2 的
    save(db, [(r,) + tuple(v[:2]) + (v[2], v[3], v[4]) for r, v in refs.items()], SALT, "R2")
    deleted, refs2 = load_keep_only(db, SALT, "R2")
    expect(deleted == 0 and sorted(refs2) == ["N1", "P1", "P2", "Q1"], "回写成 R2 之后:4 行都还能接着用")

    # 换了模型 / 算法:版本串不同 → 全部清掉
    deleted, refs3 = load_keep_only(db, "a26-m174383860B2", "R2")
    expect(deleted == 4 and refs3 == {}, "换了模型 / 算法:缓存全部作废(实际删 %d)" % deleted)

    # 不传轮次(旧调用方的默认值)写空串:空串只跟空串配,不会冒充某一轮;版本不对的行照删(N2 / O1)
    db = build()
    save(db, [("X1", "0", 0, 0, 0, "")], SALT)
    expect(db.execute("SELECT run FROM recover_cache WHERE ref_key = 'X1'").fetchone()[0] == "", "不传轮次时写空串")
    deleted, refs4 = load_keep_only(db, SALT, "")
    expect(deleted == 5 and sorted(refs4) == ["X1"],
           "取「空串」的行只拿到同版本的空串行,旧版本的行照删(实际删 %d、留 %s)" % (deleted, sorted(refs4)))
    print("PASS: 补认缓存 SQL 同构模拟 %d 项断言全部通过" % passed)


if __name__ == "__main__":
    main()
