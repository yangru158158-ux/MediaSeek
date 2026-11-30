# -*- coding: utf-8 -*-
"""批190:已排除照片(face_block)的 SQL(VectorStore.blockFacePhotos / blockedFacePhotoRefs /
blockedFacePhotoCount / unblockFacePhoto / unblockAllFacePhotos,以及 removeEverythingForRef 里的那一行)
同构模拟。这里的 SQL 与 VectorStore.swift 里的逐字相同;用 Python 的 sqlite3 走一遍真实执行。

背景(用户 2026-11-30:「16 张做一个入口支持恢复或者删除」):以前只有一行「恢复 N 张已排除照片」
的一键按钮,看不到是哪些照片。现在要按排除的先后列出来,能单张恢复、能删除。
"""
import sqlite3
import sys

CREATE = "CREATE TABLE IF NOT EXISTS face_block(ref_key TEXT PRIMARY KEY)"
BLOCK_SQL = "INSERT OR REPLACE INTO face_block(ref_key) VALUES(?)"
LIST_SQL = "SELECT ref_key FROM face_block ORDER BY rowid"
COUNT_SQL = "SELECT COUNT(*) FROM face_block"
UNBLOCK_ONE_SQL = "DELETE FROM face_block WHERE ref_key = ?"
UNBLOCK_ALL_SQL = "DELETE FROM face_block"


def build(refs):
    db = sqlite3.connect(":memory:", isolation_level=None)
    db.execute(CREATE)
    for r in refs:
        db.execute(BLOCK_SQL, (r,))
    return db


def listed(db):
    return [r for (r,) in db.execute(LIST_SQL)]


def count(db):
    return db.execute(COUNT_SQL).fetchone()[0]


def main():
    passed = 0

    def expect(cond, msg):
        nonlocal passed
        if not cond:
            print("FAIL: " + msg)
            sys.exit(1)
        passed += 1

    db = build(["A", "B", "C"])
    expect(listed(db) == ["A", "B", "C"], "按照排除的先后列出")
    expect(count(db) == 3, "个数")

    db.execute(BLOCK_SQL, ("B",))            # 重复排除同一张:INSERT OR REPLACE
    expect(listed(db) == ["A", "C", "B"] and count(db) == 3, "重复排除不重复计数,挪到最后一次排除的位置")

    db.execute(UNBLOCK_ONE_SQL, ("C",))      # 单张恢复
    expect(listed(db) == ["A", "B"] and count(db) == 2, "单张恢复:只去掉那一张,其余顺序不变")

    db.execute(UNBLOCK_ONE_SQL, ("ZZ",))     # 恢复一张不在名单里的
    expect(count(db) == 2, "恢复不在名单里的照片:不报错、不变")

    db.execute(UNBLOCK_ONE_SQL, ("A",))      # removeEverythingForRef 里也是这一句
    expect(listed(db) == ["B"], "照片从索引里清掉时排除行一并清掉")

    db.execute(UNBLOCK_ALL_SQL, ())          # 全部恢复
    expect(count(db) == 0 and listed(db) == [], "全部恢复:名单清空")

    db2 = build(["X"])
    expect(count(db2) == 1, "新库:排除一张记一张")
    print("PASS: 已排除照片 SQL 同构模拟 %d 项断言全部通过" % passed)


if __name__ == "__main__":
    main()
