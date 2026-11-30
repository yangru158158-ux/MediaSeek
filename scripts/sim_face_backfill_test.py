# -*- coding: utf-8 -*-
"""批183:人脸补检的清记账 SQL(VectorStore.resetFaceDoneForFaceless)同构模拟。

闸门放宽(质量分 0.35→0.25、偏转 45°→60°)后,把「已记 face_done、库里一张脸都没有、
而牌上写着有人或带着用户标签」的照片清掉记账,让它们回到人脸补全队列。
这里的 SQL 与 VectorStore.swift 里的逐字相同;用 Python 的 sqlite3 走一遍真实执行,
验证选对了、没选错、做一次就够。用户 2026-11-30「好的按你主意做」。
"""
import sqlite3
import sys

PERSON_WORDS = ["person", "people", "adult", "human", "man", "woman", "child", "boy", "girl",
                "face", "portrait", "crowd", "baby"]

LIKES = " OR ".join(["(', ' || l.title || ', ') LIKE ?"] * len(PERSON_WORDS))
SQL = """
        DELETE FROM face_done WHERE ref_key IN (
            SELECT d.ref_key FROM face_done d
            WHERE NOT EXISTS (SELECT 1 FROM items f WHERE f.kind = 'face' AND f.ref_key = d.ref_key)
              AND (EXISTS (SELECT 1 FROM items l
                           WHERE l.kind = 'photoLabel' AND l.ref_key = d.ref_key AND (%s))
                   OR EXISTS (SELECT 1 FROM items t
                           WHERE t.kind = 'userTag' AND t.ref_key = d.ref_key))
        )
        """ % LIKES


def reset(db):
    cur = db.cursor()
    cur.execute(SQL, ["%%, %s, %%" % w for w in PERSON_WORDS])
    return cur.rowcount


def build():
    db = sqlite3.connect(":memory:", isolation_level=None)
    db.execute("CREATE TABLE items(ref_key TEXT, kind TEXT, title TEXT)")
    db.execute("CREATE TABLE face_done(ref_key TEXT PRIMARY KEY)")
    rows = [
        # (ref, kind, title)
        ("A", "photo", None), ("A", "photoLabel", "people, adult, indoor"),        # 牌上有人、没脸 → 清
        ("B", "photo", None), ("B", "photoLabel", "people, adult"), ("B", "face", None),  # 有脸 → 不清
        ("C", "photo", None), ("C", "photoLabel", "document, screenshot"),          # 牌上没人、无标签 → 不清
        ("D", "photo", None), ("D", "userTag", "青青"),                             # 没牌、带名字标签 → 清
        ("E", "photo", None), ("E", "photoLabel", "outdoor, sky, woman"),          # woman 是整词 → 清
        ("F", "photo", None), ("F", "photoLabel", "manicure"),                     # man 只是子串 → 不清
        ("H", "photo", None), ("H", "photoLabel", "adult"),                        # 单个词、没有分隔符 → 清
        ("I", "photo", None), ("I", "videoFrameLabel", "people, adult"),           # 帧标签不算牌 → 不清
        ("J", "photo", None), ("J", "userTag", "旅行"),                            # 主题标签也算用户标签 → 清
    ]
    db.executemany("INSERT INTO items VALUES(?,?,?)", rows)
    for r in ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"]:
        db.execute("INSERT INTO face_done VALUES(?)", (r,))
    # G 只有记账、没有任何行:不在库里的照片 → 不动(清旧行是别处的事)
    return db


def main():
    passed = 0

    def expect(cond, msg):
        nonlocal passed
        if not cond:
            print("FAIL  " + msg)
            sys.exit(1)
        passed += 1

    db = build()
    n = reset(db)
    expect(n == 5, "第一次清掉 5 张(A / D / E / H / J),实际 %d" % n)
    left = sorted(r[0] for r in db.execute("SELECT ref_key FROM face_done"))
    expect(left == ["B", "C", "F", "G", "I"], "剩下的记账应是 B / C / F / G / I,实际 %s" % left)
    expect("B" in left, "有脸的照片不能被清")
    expect("C" in left, "牌上没人、没标签的不清")
    expect("F" in left, "子串不算:manicure 里没有 man 这个词")
    expect("I" in left, "视频帧标签不是照片的牌")
    expect("J" not in left, "主题标签也算用户标签(调用方只做一次,多检一张无妨)")
    expect("G" in left, "只有记账、没有行的照片不动")
    # 再跑一次:已清的不会再被选中(检测后仍无脸的会重新记账,靠版本串保证不再卷入)
    n2 = reset(db)
    expect(n2 == 0, "第二次没有可清的,返回 0,实际 %d" % n2)
    db.close()
    print("PASS: 人脸补检清记账 SQL 同构模拟 %d 项断言全部通过" % passed)


if __name__ == "__main__":
    main()
