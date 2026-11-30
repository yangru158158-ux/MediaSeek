# -*- coding: utf-8 -*-
"""批190 / 191:已排除照片(face_block)的 SQL 同构模拟。这里的 SQL 与 VectorStore.swift 里的逐字相同;
用 Python 的 sqlite3 走一遍真实执行。

背景(用户 2026-11-30):「16 张做一个入口支持恢复或者删除」→「从相册删除,或者别再出现在名单,
除非选择恢复,两种方式兼而有之」。排除行从批191 起带 hidden 列:隐藏 = 照片照样不参与归组,
只是不再出现在「已排除的照片」名单里,点「显示已隐藏的」才找得回来。
"""
import sqlite3
import sys

CREATE = "CREATE TABLE IF NOT EXISTS face_block(ref_key TEXT PRIMARY KEY)"
ALTER = "ALTER TABLE face_block ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0"
BLOCK_SQL = "INSERT OR REPLACE INTO face_block(ref_key) VALUES(?)"
STATES_SQL = "SELECT ref_key, hidden FROM face_block ORDER BY rowid"
COUNT_SQL = "SELECT COUNT(*) FROM face_block WHERE hidden = ?"
UNBLOCK_SQL = "DELETE FROM face_block WHERE ref_key = ?"
HIDE_SQL = "UPDATE face_block SET hidden = ? WHERE ref_key = ?"


def build(refs, migrate=True):
    """模拟 App 启动:旧表先建好(批190 之前没有 hidden 列),再补列"""
    db = sqlite3.connect(":memory:", isolation_level=None)
    db.execute(CREATE)
    for r in refs:
        db.execute(BLOCK_SQL, (r,))
    if migrate:
        db.execute(ALTER)
    return db


def states(db):
    return [(r, h != 0) for (r, h) in db.execute(STATES_SQL)]


def visible(db):
    return [r for (r, hid) in states(db) if not hid]


def hidden(db):
    return [r for (r, hid) in states(db) if hid]


def count(db, hid):
    return db.execute(COUNT_SQL, (1 if hid else 0,)).fetchone()[0]


def main():
    passed = 0

    def expect(cond, msg):
        nonlocal passed
        if not cond:
            print("FAIL: " + msg)
            sys.exit(1)
        passed += 1

    # 升级:批190 之前排除的行(表里没有 hidden 列)补列后默认照常显示
    db = build(["A", "B", "C", "D"])
    expect(states(db) == [("A", False), ("B", False), ("C", False), ("D", False)], "旧表补列后按照排除先后列出,都没隐藏")
    expect(count(db, False) == 4 and count(db, True) == 0, "个数:显示 4、隐藏 0")

    db.execute(BLOCK_SQL, ("B",))            # 重复排除同一张:INSERT OR REPLACE
    expect(visible(db) == ["A", "C", "D", "B"], "重复排除不重复计数,挪到最后一次排除的位置")

    cur = db.execute(HIDE_SQL, (1, "C"))     # 隐藏
    expect(cur.rowcount == 1 and visible(db) == ["A", "D", "B"] and hidden(db) == ["C"], "隐藏:从名单里消失,但排除行还在")
    expect(count(db, False) == 3 and count(db, True) == 1, "个数:显示 3、隐藏 1")

    db.execute(HIDE_SQL, (0, "C"))           # 取消隐藏
    expect(visible(db) == ["A", "C", "D", "B"] and hidden(db) == [], "取消隐藏:回到名单原来的位置(按照排除先后)")

    cur = db.execute(HIDE_SQL, (1, "ZZ"))    # 隐藏一张不在名单里的
    expect(cur.rowcount == 0 and count(db, False) == 4, "隐藏不在名单里的照片:不报错、不变")

    db.execute(HIDE_SQL, (1, "D"))
    db.execute(UNBLOCK_SQL, ("D",))          # 隐藏的照片照样可以恢复(行删掉)
    expect(states(db) == [("A", False), ("C", False), ("B", False)], "恢复一张隐藏的:排除行删掉")
    db.execute(HIDE_SQL, (1, "B"))
    for r in ("A", "B"):                     # 「全部恢复」= 只恢复列出来的那些(这里列出来的是 A 和已点开的 B)
        db.execute(UNBLOCK_SQL, (r,))
    expect(states(db) == [("C", False)], "按名单恢复:只删列出来的行")

    db.execute(UNBLOCK_SQL, ("ZZ",))         # 恢复一张不在名单里的
    expect(states(db) == [("C", False)], "恢复不在名单里的照片:不报错、不变")

    db2 = build(["X"], migrate=False)
    expect([r for (r,) in db2.execute("SELECT ref_key FROM face_block")] == ["X"], "不补列的旧表仍能列出 ref(旧版本的行为)")
    print("PASS: 已排除照片 SQL 同构模拟 %d 项断言全部通过" % passed)


if __name__ == "__main__":
    main()
