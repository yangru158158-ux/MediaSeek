# -*- coding: utf-8 -*-
"""批189:合影补认缓存的「改挂」SQL(VectorStore.renameRecoverCache)与取缓存时的清理
(loadRecoverCache 的 DELETE)同构模拟。这里的 SQL 与 VectorStore.swift 里的逐字相同;
用 Python 的 sqlite3 走一遍真实执行。

背景(用户 2026-11-30:「这是增量吗感觉从头开始?」):批186 起补认缓存的版本 = 指纹 + "-t" + 标签摘要,
而摘要是在那一轮归组**开始**时算的,归组结束时自动补了名字标签,摘要就变了。批188 升级后按
「当前摘要」去找整串,一行都没对上,旧缓存被当成过期删掉,3 (49) 第一次归组全量。
批189 改成 LIKE 模式「<数据版本>-b%-t%」:同一份人脸数据 / 模型 / 算法下的旧行都改挂,
排除数、标签不同都没关系(哪些照片要重算由 PeopleIncremental 决定)。
"""
import sqlite3
import sys

DATA_VER = "a26-m174383860B-f2895.4321"          # 人脸数据 + 模型 + 算法(不带排除数)
PATTERN = DATA_VER + "-b%-t%"

RENAME_SQL = "UPDATE recover_cache SET ver = ? WHERE ver LIKE ?"
LOAD_DELETE_SQL = "DELETE FROM recover_cache WHERE ver != ?"


def rename(db, pattern, to):
    cur = db.cursor()
    cur.execute(RENAME_SQL, (to, pattern))
    return cur.rowcount


def load_keep_only(db, ver):
    cur = db.cursor()
    cur.execute(LOAD_DELETE_SQL, (ver,))
    return cur.rowcount


def build():
    db = sqlite3.connect(":memory:", isolation_level=None)
    db.execute("CREATE TABLE recover_cache(ref_key TEXT PRIMARY KEY, matched TEXT NOT NULL, "
               "unexplained INTEGER NOT NULL, ver TEXT NOT NULL)")
    rows = [
        # 批186 的格式:指纹(含排除数 -b) + "-t" + 归组开始时的标签摘要
        ("P1", "0,8", 0, DATA_VER + "-b10.15-tstart1234"),
        ("P2", "0", 1, DATA_VER + "-b10.15-tstart1234"),
        ("P3", "29", 0, DATA_VER + "-b3.9-tolder9999"),          # 更早一轮(排除数不同)也是同一份脸
        ("P4", "0", 0, DATA_VER + "-b10.15-tstart1234"),
        # 人脸数据变了(多了新照片)的行:不能改挂
        ("N1", "0", 0, "a26-m174383860B-f3000.4500-b10.15-tstart1234"),
        # 相近但不相同的数据版本(2895 ≠ 28950)
        ("N2", "0", 0, "a26-m174383860B-f28950.4321-b10.15-tstart1234"),
        # 旧算法盐的行:不能改挂
        ("O1", "0", 0, "a25-m174383860B-f2895.4321-b10.15-tstart1234"),
        # 已经是新格式(批188 起)的行
        ("Q1", "0", 0, DATA_VER),
    ]
    db.executemany("INSERT INTO recover_cache VALUES(?,?,?,?)", rows)
    return db


def main():
    passed = 0

    def expect(cond, msg):
        nonlocal passed
        if not cond:
            print("FAIL: " + msg)
            sys.exit(1)
        passed += 1

    db = build()

    # 批188 的做法:按当前摘要找整串(归组结束时摘要已变成 end5678)→ 一行都对不上
    expect(rename(db, DATA_VER + "-b10.15-tend5678", DATA_VER) == 0, "按当前摘要找整串对不上(3 (49) 全量的原因)")

    n = rename(db, PATTERN, DATA_VER)
    expect(n == 4, "按模式找:同一份脸的 4 行(含更早一轮的)都改挂,实际 %d" % n)
    vers = dict(db.execute("SELECT ref_key, ver FROM recover_cache"))
    expect(all(vers[r] == DATA_VER for r in ("P1", "P2", "P3", "P4")), "改挂后这 4 行都是新版本")
    expect(vers["N1"].startswith("a26-m174383860B-f3000.4500-b"), "人脸数据变了的行不动")
    expect(vers["N2"].startswith("a26-m174383860B-f28950.4321-b"), "相近但不同的数据版本不动")
    expect(vers["O1"].startswith("a25-"), "旧算法盐的行不动")
    expect(vers["Q1"] == DATA_VER, "已是新格式的行不动")

    # 取缓存(loadRecoverCache)会把别的版本删掉:这里只剩新格式的 5 行
    deleted = load_keep_only(db, DATA_VER)
    expect(deleted == 3, "取缓存时删掉 3 行别的内容的(实际 %d)" % deleted)
    left = sorted(r for (r,) in db.execute("SELECT ref_key FROM recover_cache"))
    expect(left == ["P1", "P2", "P3", "P4", "Q1"], "留下的正是改挂过来的 + 本来就是新格式的")

    expect(rename(db, PATTERN, DATA_VER) == 0, "再改挂一次:没有可改的")
    expect(rename(db, "", DATA_VER) == 0, "空模式:不动")
    print("PASS: 补认缓存改挂 SQL 同构模拟 %d 项断言全部通过" % passed)


if __name__ == "__main__":
    main()
