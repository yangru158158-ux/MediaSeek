# -*- coding: utf-8 -*-
"""批195:名字标签「来源」的 SQL 同构模拟(VectorStore.swift 里 user_tag_origin 相关的几条语句),
用 Python 的 sqlite3 走一遍真实执行——PeopleView 本机编不了,SQL 写错(拼错别名、条件永远为假)
只能靠这里先抓一道。这里的 SQL 与 VectorStore.swift 里的逐字相同。

背景(用户 2026-11-30 夜:「不可能靠人脸识别正确划分、只能我手动,你要负责把用户设置保存下来,正确合并」
「里面为什么还残留青青的名字,去不掉吗,都重新归组过还有残留」):每个名字标签记下是哪来的——
  photo = 用户亲手指定(照片详情页的「我的标签」、搜索页批量打标签、把一组命名成「A×B」)
  name  = 给整组命名时跟着打的
  auto  = 归组完成后自动补的
来源只升不降(photo > name > auto);残留清理只动 name / auto;没有记录的旧行不自动删。
"""
import sqlite3
import sys

PHOTO, NAME, AUTO = "photo", "name", "auto"

SET_ORIGIN_SQL = ("INSERT INTO user_tag_origin(ref_key, tag, origin) VALUES(?, ?, ?) "
                  "ON CONFLICT(ref_key, tag) DO UPDATE SET origin = excluded.origin "
                  "WHERE (CASE excluded.origin WHEN 'photo' THEN 3 WHEN 'name' THEN 2 ELSE 1 END) "
                  ">= (CASE origin WHEN 'photo' THEN 3 WHEN 'name' THEN 2 ELSE 1 END)")
BY_TAG_ALL_SQL = "SELECT DISTINCT ref_key FROM items WHERE kind = 'userTag' AND title = ?"


def by_tag_sql(origins, include_legacy):
    marks = "('" + "','".join(sorted(origins)) + "')"
    legacy = " OR o.origin IS NULL" if include_legacy else ""
    return ("SELECT DISTINCT i.ref_key FROM items i LEFT JOIN user_tag_origin o ON o.ref_key = i.ref_key AND o.tag = i.title "
            "WHERE i.kind = 'userTag' AND i.title = ? AND (o.origin IN " + marks + legacy + ")")


WITH_ORIGIN_SQL = ("SELECT i.ref_key, i.title, o.origin FROM items i LEFT JOIN user_tag_origin o "
                   "ON o.ref_key = i.ref_key AND o.tag = i.title WHERE i.kind = 'userTag' AND i.ref_key IN (?,?)")
DELETE_TAG_SQL = "DELETE FROM items WHERE kind = 'userTag' AND title = ? AND ref_key IN (?,?)"
DELETE_ORIGIN_SQL = "DELETE FROM user_tag_origin WHERE tag = ? AND ref_key IN (?,?)"


def build():
    db = sqlite3.connect(":memory:", isolation_level=None)
    db.execute("CREATE TABLE items(kind TEXT NOT NULL, ref_key TEXT NOT NULL, title TEXT)")
    db.execute("CREATE TABLE user_tag_origin(ref_key TEXT NOT NULL, tag TEXT NOT NULL, origin TEXT NOT NULL, "
               "PRIMARY KEY(ref_key, tag))")
    return db


def tag(db, ref, name, origin=None):
    db.execute("INSERT INTO items(kind, ref_key, title) VALUES('userTag', ?, ?)", (ref, name))
    if origin:
        db.execute(SET_ORIGIN_SQL, (ref, name, origin))


def by_tag(db, name, origins=None, include_legacy=False):
    if origins:
        rows = db.execute(by_tag_sql(origins, include_legacy), (name,)).fetchall()
    else:
        rows = db.execute(BY_TAG_ALL_SQL, (name,)).fetchall()
    return sorted(r for (r,) in rows)


def main():
    passed = 0

    def expect(cond, msg):
        nonlocal passed
        if not cond:
            print("FAIL: " + msg)
            sys.exit(1)
        passed += 1

    db = build()

    # 来源只升不降:auto → name → photo 可以,photo → name / auto 不可以
    db.execute(SET_ORIGIN_SQL, ("P1", "程玉婷", AUTO))
    expect(db.execute("SELECT origin FROM user_tag_origin WHERE ref_key='P1'").fetchone()[0] == AUTO, "记来源:第一笔 auto")
    db.execute(SET_ORIGIN_SQL, ("P1", "程玉婷", NAME))
    expect(db.execute("SELECT origin FROM user_tag_origin WHERE ref_key='P1'").fetchone()[0] == NAME, "升:auto → name")
    db.execute(SET_ORIGIN_SQL, ("P1", "程玉婷", PHOTO))
    expect(db.execute("SELECT origin FROM user_tag_origin WHERE ref_key='P1'").fetchone()[0] == PHOTO, "升:name → photo")
    db.execute(SET_ORIGIN_SQL, ("P1", "程玉婷", AUTO))
    expect(db.execute("SELECT origin FROM user_tag_origin WHERE ref_key='P1'").fetchone()[0] == PHOTO, "不降:photo 不被 auto 覆盖")
    db.execute(SET_ORIGIN_SQL, ("P1", "程玉婷", NAME))
    expect(db.execute("SELECT origin FROM user_tag_origin WHERE ref_key='P1'").fetchone()[0] == PHOTO, "不降:photo 不被 name 覆盖")
    expect(db.execute("SELECT COUNT(*) FROM user_tag_origin").fetchone()[0] == 1, "同一 (照片, 标签) 只有一行")

    # 按来源找标签:photo / name / auto / 旧(没有记录)
    tag(db, "P1", "程玉婷")                         # 已有来源 photo
    tag(db, "P2", "程玉婷", NAME)
    tag(db, "P3", "程玉婷", AUTO)
    tag(db, "P4", "程玉婷")                         # 旧:没有来源记录
    tag(db, "P9", "杨如", PHOTO)                    # 别的名字不混进来
    expect(by_tag(db, "程玉婷") == ["P1", "P2", "P3", "P4"], "不给来源:全部")
    expect(by_tag(db, "程玉婷", {PHOTO}) == ["P1"], "只找亲手指定的")
    expect(by_tag(db, "程玉婷", {AUTO, NAME}) == ["P2", "P3"], "找自动补的 + 给整组命名时打的(归组后要清的那批)")
    expect(by_tag(db, "程玉婷", {AUTO, NAME}, include_legacy=True) == ["P2", "P3", "P4"], "连旧的(没有来源记录)一起找")
    expect(by_tag(db, "杨如") == ["P9"] and by_tag(db, "没人用过的名字") == [], "别的名字 / 没人用过:互不串")
    expect(by_tag(db, "程玉婷", set()) == ["P1", "P2", "P3", "P4"], "来源给了空集合:当没给(全部)")

    # 带来源读一批照片的标签:旧的来源为空
    rows = db.execute(WITH_ORIGIN_SQL, ("P3", "P4")).fetchall()
    expect(sorted(rows) == [("P3", "程玉婷", AUTO), ("P4", "程玉婷", None)], "读来源:旧标签的来源是空(不是 auto)")

    # 删标签连带删来源
    db.execute(DELETE_TAG_SQL, ("程玉婷", "P2", "P3"))
    db.execute(DELETE_ORIGIN_SQL, ("程玉婷", "P2", "P3"))
    expect(by_tag(db, "程玉婷") == ["P1", "P4"], "删标签:标签行没了")
    expect(db.execute("SELECT COUNT(*) FROM user_tag_origin WHERE ref_key IN ('P2','P3')").fetchone()[0] == 0, "删标签:来源记录一并删")
    expect(by_tag(db, "程玉婷", {AUTO, NAME}) == [], "剩下的一个是 photo、一个是旧的")

    print("PASS: 名字标签来源 SQL 同构模拟 %d 项断言全部通过" % passed)


if __name__ == "__main__":
    main()
