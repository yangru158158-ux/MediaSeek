#!/usr/bin/env python3
"""labelTokens 全保真 Python 镜像(第四十八批词典直译免疫规则)。

此前两轮本机镜像与 CI 分歧的教训:english(for:) 查两张表(dictionary +
LabelZh.englishFromZh)、多命中按位置排序用空格拼接——镜像漏一环,CI 就红一轮。
本镜像从 Swift 源码直接解析三张表,逐语义复刻,跑 Swift 断言里的标签相关
子集 + 标签词典穷尽(词集级与匹配级,各两个方向)+ 专名/证件桥/繁简对拍。
(批142 更正:此处原写「跑 34 条断言中的…」——34 是创建时点 Swift 侧的
断言总数,此后两边都涨过几轮,那个数早已不是任何一边的口径;批134 验收
low 点名,随本批改动一并更正为不带时点数字的表述。)
"""
import re
import sys

ROOT = "MediaSeek/Core/"
QU = open(ROOT + "QueryUnderstanding.swift", encoding="utf-8").read()
LZ = open(ROOT + "LabelZh.swift", encoding="utf-8").read()
LZE = open(ROOT + "LabelZhExtra.swift", encoding="utf-8").read()

# ---- 解析三张表 ----
dic_block = QU.split("static let dictionary: [(String, String)] = [", 1)[1]
dic_block = dic_block.split("\n    ]", 1)[0]
DICTIONARY = re.findall(r'\("([^"]+)",\s*"([^"]+)"\)', dic_block)

gen_block = QU.split("static let genericTokens: Set<String> = [", 1)[1]
gen_block = gen_block.split("]", 1)[0]
GENERIC = set(re.findall(r'"([a-z_]+)"', gen_block))

syn_block = QU.split("static let synonyms: [String: [String]] = [", 1)[1]
syn_block = syn_block.split("\n    ]", 1)[0]
SYNONYMS = {}
for k, vals in re.findall(r'"([^"]+)":\s*\[([^\]]*)\]', syn_block):
    SYNONYMS[k] = [v.strip().strip('"') for v in vals.split(",") if v.strip()]

base_block = LZ.split("private static let base: [String: String] = [", 1)[1]
base_block = base_block.split("\n    ]", 1)[0]
BASE = dict(re.findall(r'"([^"]+)":\s*"([^"]+)"', base_block))
extra_block = LZE.split("= [", 1)[1]
extra_block = extra_block.split("\n    ]", 1)[0]
EXTRA = dict(re.findall(r'"([^"]+)":\s*"([^"]+)"', extra_block))
ZH = {**EXTRA, **BASE}          # base 优先(merge { a, _ in a })
EN_FROM_ZH = {}
for en, cn in list(EXTRA.items()) + list(BASE.items()):  # base 后写先到先得
    pass
for en, cn in list(BASE.items()) + list(EXTRA.items()):
    EN_FROM_ZH.setdefault(cn, en)
# 批142:反查全集(同中文名的全部键,键排序)——Swift LabelZh.englishKeysFromZh
# 同构。Swift 侧单值表 englishFromZh 重名先到先得、先到哪个随字典遍历顺序
# 变;镜像的 EN_FROM_ZH 是确定的(base 先),所以镜像复现不了那种漂移,
# 只能守「补全后全部键都在词集」
EN_KEYS_FROM_ZH = {}
for en, cn in list(BASE.items()) + list(EXTRA.items()):
    EN_KEYS_FROM_ZH.setdefault(cn, []).append(en)
EN_KEYS_FROM_ZH = {cn: sorted(keys) for cn, keys in EN_KEYS_FROM_ZH.items()}


def term_coverage(term):
    """第六十二批与 Swift termCoverage 同构:碎片匹配→长度降序贪心选区间
    (只剔严格内含,同区间多译词都留)→连接字容忍的覆盖判定。
    返回 (kind, longest_run, spans):kind=no(零命中)/partial(盖不满,
    longest_run=最长连续生字符段,连接字与已覆盖字符断开计数)/complete。"""
    CONNECTIVES = set("的了与和及或在是")
    matches = []  # (start, end, en) 字符偏移
    tables = list(DICTIONARY) + list(EN_FROM_ZH.items())
    for zh, en in tables:
        if len(zh) == 1:
            if term == zh:
                matches.append((0, len(term), en))
            continue
        pos = term.find(zh)
        if pos >= 0:
            matches.append((pos, pos + len(zh), en))
    if not matches:
        return ("no", 0, [])
    matches.sort(key=lambda m: (-(m[1] - m[0]), m[0]))
    spans = []
    for m in matches:
        if any(s[0] <= m[0] and m[1] <= s[1] and (s[1] - s[0]) > (m[1] - m[0])
               for s in spans):
            continue
        spans.append(m)
    covered = set()
    for s in spans:
        covered.update(range(s[0], s[1]))
    longest_run = run = 0
    for i, c in enumerate(term):
        if i not in covered and c not in CONNECTIVES:
            run += 1
            longest_run = max(longest_run, run)
        else:
            run = 0
    if longest_run > 0:
        return ("partial", longest_run, spans)
    return ("complete", 0, sorted(spans, key=lambda m: (m[0], m[1])))


def english_for(core):
    """第六十批覆盖率规则逐语义复刻(经 term_coverage):盖满才捐,同词
    全 core 全局只捐一次(验收发现曾漏更新,靠捐超集假绿)。"""
    out = []
    seen = set()
    for term in core.split():
        if not term:
            continue
        kind, _, spans = term_coverage(term)
        if kind != "complete":
            continue   # 盖不满/零命中:不捐
        for m in spans:
            if m[2] not in seen:
                seen.add(m[2])
                out.append(m[2])
    return " ".join(out) if out else None


def is_proper_noun(term):
    """第六十二批:连续生字符≥2=专名(华研),整词只走文字通道;
    单生字符(红裙子的红)与零命中(财报)不判,保持原文兜底。"""
    kind, longest_run, _ = term_coverage(term)
    return kind == "partial" and longest_run >= 2


def is_dictionary_unknown(term):
    """第六十四批人名闸判据:真零命中(无任何碎片)。english_for()==None
    比它宽(还涵盖盖不满的修饰词红裙子),闸只认这个窄口径。"""
    kind, _, _ = term_coverage(term)
    return kind == "no"


def is_composite_translation(term):
    """批163:R1 判据(QueryUnderstanding.isCompositeTranslation 同构)——语义:多词里
    「词典直译是不是多词短语」。结果里每个词都是该中文名自己的标签键 → 同义并列,
    不算多词短语;其余与旧判据(english_for 结果里有没有空格)逐一相同。镜像的
    EN_FROM_ZH 是确定的(base 先),复现不了随启动的两词态,那条靠 Swift 测试与
    本机多启动探针。"""
    en = english_for(term)
    if en is None:
        return False
    words = en.lower().split(" ")
    if len(words) < 2:
        return False
    keys = EN_KEYS_FROM_ZH.get(term)
    if keys is not None and all(w in keys for w in words):
        return False
    return True


def expanded(tokens):
    out = set(tokens)
    for t in tokens:
        out |= set(SYNONYMS.get(t, []))
    return out


def label_term_matches(query_tokens, term):
    """牌里单个词的命中判定(Swift labelTermMatches 同构,规则只此一处):
    简单词在词集才命中;复合词整键在词集(批142)或全部片段都在词集(批126)。"""
    if "_" in term:
        if term in query_tokens:
            return True
        return set(term.split("_")) <= query_tokens
    return term in query_tokens


def label_tokens_match_count(query_tokens, label_title):
    """批142:QueryUnderstanding.labelTokensMatchCount 逐语义复刻(标签牌匹配)。
    牌里的词按「, 」拆开逐个判;返回匹配词数。"""
    count = 0
    for term in re.split(r"[, ]", label_title.lower()):
        if term and label_term_matches(query_tokens, term):
            count += 1
    return count


def label_tokens_matched_terms(query_tokens, label_title):
    """批143仪器:QueryUnderstanding.labelTokensMatchedTerms 同构——返回牌里
    实际命中的词(与计数函数共用判定,个数恒等于它)。"""
    return [term for term in re.split(r"[, ]", label_title.lower())
            if term and label_term_matches(query_tokens, term)]


# 第七十二批:繁→简字表解析(定义必须先于 label_tokens 的首次调用)
t2s_block = QU.split("static let t2sChars: [Character: Character] = [", 1)[1]
t2s_block = t2s_block.split("\n    ]", 1)[0]
T2S = dict(re.findall(r'"([^"]+)":\s*"([^"]+)"', t2s_block))
def to_simplified(s):
    return "".join(T2S.get(ch, ch) for ch in s)


def label_tokens(query):
    # 第七十二批二修(验收 low):与 Swift labelTokens 入口同规繁→简归一——
    # 镜像对繁体查询恢复保真,Swift 侧归一行为漂移时此处能拦
    query = to_simplified(query)
    raw = {w for w in re.split(r"\s+", query.lower()) if w}
    # 批143二修(验收 low):整个查询就是一个词表里的键 → 按它的中文名处理
    # (词条=概念:打 billboard 与搜「广告牌」同解)。只管单词查询;中文名归一后
    # 的任一原子又是词表键时不转发(键 dvd 的名是 DVD,小写回去还是 dvd——
    # 转发就是自己调自己)。Swift 同构
    if len(raw) == 1:
        key = next(iter(raw))
        name = ZH.get(key)
        if name is not None:
            atoms = {w for w in re.split(r"\s+", to_simplified(name).lower()) if w}
            if not any(a in ZH for a in atoms):
                return label_tokens(name)
    tokens = set(raw)
    dict_tokens = set()
    # 批143二修/三修:词典英译逐原子、逐区间捐词(覆盖判定与 english_for 同一套)。
    # 区间的中文名下有复合词条键(ice_cream),且这个区间的译法是多个词、每个词
    # 都是该键的片段(ice cream)→ 这几个词不单独进词集,词条由键代表。只看同一
    # 个区间、判据用键全集表(EN_KEYS_FROM_ZH,内容确定)——首版按整条查询的译词
    # 集合判,多词查询里别的词捐出的同形词被一并丢掉,且随单值反查表先捐出哪个
    # 键而变(验收 medium×2)。Swift 同构
    for term in re.split(r"\s+", query):
        if not term:
            continue
        kind, _, spans = term_coverage(term)
        if kind != "complete":
            continue
        for m in spans:
            name = term[m[0]:m[1]]
            compound_keys = [k for k in EN_KEYS_FROM_ZH.get(name, []) if "_" in k]
            words = [t for t in m[2].lower().split(" ") if t]
            if len(words) >= 2 and compound_keys and any(set(words) <= set(k.split("_")) for k in compound_keys):
                continue
            tokens.update(words)
            dict_tokens.update(words)
    # 批142:同名多键补全——Swift labelTokens 沿 english(for:) 实际捐出的碎片
    # 区间,把区间对应中文名下的全部键补进词集并按直译词对待(同享泛化剔除
    # 免疫);镜像同步。位置与 Swift 同:词典英译之后、下划线拆分之前。
    # 判据沿用 term_coverage(二修,验收 medium):盖满才捐、嵌套只留最长、
    # 单字键整词相等才生效——首版只认整词原子,短语里的多键名仍会漂移
    for t in raw:
        kind, _, spans = term_coverage(t)
        if kind != "complete":
            continue
        for m in spans:
            for k in EN_KEYS_FROM_ZH.get(t[m[0]:m[1]], []):
                tokens.add(k)
                dict_tokens.add(k)
    # 批131(批130验收 medium 同步):查询端下划线复合词拆分
    # —Swift 批130 加了(play_card→{play_card,play,card}),镜像同步
    # 批143(用户定「两个都精确」):本身就是词表里的键不拆片段——整键已能命中
    # 自己的牌,拆出的片段只会顺带命中同名的其它牌;词表外的下划线串照旧拆
    for t in raw:
        if "_" in t and t not in ZH:
            for frag in t.split("_"):
                if frag:
                    tokens.add(frag)
    if len(query) >= 3:
        typed = {t for t in raw if all(ord(c) < 128 for c in t)}
        typed_all_generic = bool(typed) and typed.issubset(GENERIC)
        if typed_all_generic:
            tokens = expanded(tokens)
        else:
            tokens = expanded(tokens) - (GENERIC - dict_tokens)
    else:
        # 第五十六批:短词短路只护种子词,扩展注入的泛化词照剔
        seed = set(tokens)
        tokens = expanded(tokens) - (GENERIC - seed)
    return tokens


def expect(cond, msg):
    if not cond:
        print("FAIL:", msg)
        sys.exit(1)


# ---- 标签相关子集(与 Swift 断言同集) ----
expect("machine" in label_tokens("machine"), "machine 本尊保留")
expect("person" in label_tokens("person"), "person 本尊保留")
expect("machine" in label_tokens("机器"), "机器(2字)直译保留")
expect("screenshot" in label_tokens("屏幕截图"), "屏幕截图→screenshot 免疫(5197张)")
expect("machine" in label_tokens("机器设备"), "机器设备混合直译 machine 免疫(1306张)")
expect("screenshot" in label_tokens("网页"), "网页→website screenshot 保留")
expect("people" in label_tokens("朋友"), "朋友→friend people 保留")
expect("document" in label_tokens("pdf"), "pdf→document 保留")
expect("beach" in label_tokens("machine beach"), "machine beach 留 beach")
expect("machine" not in label_tokens("machine beach"), "machine beach 剔 machine(手敲防灌水)")
expect("people" not in label_tokens("people beach photo"), "people beach photo 剔 people")
expect("boy" in expanded({"man"}) and "guy" in expanded({"man"}), "man 扩展含 boy/guy")
expect("lady" in expanded({"woman"}), "woman 扩展含 lady")
expect("adult" not in expanded({"woman"}), "woman 扩展不含 adult")
expect("gentleman" in expanded({"man"}), "man 扩展含 gentleman")

# ---- 穷尽循环排雷(CI 从未跑完) ----
multiword = [en for en in ZH if " " in en]
print(f"多词英文键(含空格,穷尽循环 contains(en) 会误杀): {multiword or '无'}")
zh_to_ens = {}
for en, cn in ZH.items():
    zh_to_ens.setdefault(cn, []).append(en)

fail_en = [en for en in ZH if en not in label_tokens(en)]
expect(not fail_en, f"英文标签直搜被剔除: {fail_en[:5]}")
print(f"英文直搜穷尽: {len(ZH) - len(fail_en)}/{len(ZH)} 全保留")

fail_cn = []
for cn, ens in zh_to_ens.items():
    toks = label_tokens(cn)
    if not any(e in toks for e in ens):
        fail_cn.append((cn, ens))
expect(not fail_cn, f"中文反查哑火: {fail_cn[:5]}")
print(f"中文反查穷尽: {len(zh_to_ens) - len(fail_cn)}/{len(zh_to_ens)} 全命中")

# ---- 第六十二批:专名判定对拍(与 Swift 断言同集) ----
expect(is_proper_noun("华研机器人"), "华研机器人:华研 2 连续生字符 → 专名")
expect(not is_proper_noun("机器设备"), "机器设备全覆盖=复合词,非专名")
expect(not is_proper_noun("妈妈的生日"), "连接字不算生字符,非专名")
expect(not is_proper_noun("屏幕和截图"), "「和」连接字,非专名")
expect(not is_proper_noun("机器人"), "词典条目自身全覆盖,非专名")
expect(not is_proper_noun("woman"), "ASCII 零命中非专名")
expect(not is_proper_noun("财报"), "中文零命中非专名(词典没收)")
expect(english_for("红裙子") is None, "红裙子盖不满不捐(60 批规则不变)")
expect(not is_proper_noun("红裙子"), "单生字符「红」=修饰词,不判专名")
# ---- 第六十四批:人名闸零命中判据对拍(与 Swift 断言同集) ----
expect(is_dictionary_unknown("管雯"), "管雯=真零命中(人名)")
expect(is_dictionary_unknown("财报"), "财报=零命中(普通词)")
expect(is_dictionary_unknown("woman"), "裸英文=零命中")
expect(not is_dictionary_unknown("红裙子"), "红裙子=partial,不是零命中")
expect(not is_dictionary_unknown("机器人"), "机器人=complete,不是零命中")
expect(not is_dictionary_unknown("华研机器人"), "华研机器人=专名,不是零命中")
fail_pn = [zh for zh, _ in DICTIONARY if is_proper_noun(zh)] \
    + [zh for zh in EN_FROM_ZH if is_proper_noun(zh)]
expect(not fail_pn, f"词条自身被判专名(覆盖评估回归): {fail_pn[:5]}")
print(f"专名不变量: 词典 {len(DICTIONARY)} 条 + 反查 {len(EN_FROM_ZH)} 词 全部非专名")

# ---- 第六十九批:英文证件桥对拍(与 Swift 断言同集,表从源码解析) ----
cc_block = QU.split("static let chineseCounterparts: [String: String] = [", 1)[1]
COUNTERPARTS = dict(re.findall(r'"([^"]+)":\s*"([^"]+)"', cc_block.split("\n    ]", 1)[0]))
al_block = QU.split("static let ocrAliases: [String: [String]] = [", 1)[1]
al_block = al_block.split("\n    ]", 1)[0]
OCR_ALIASES = {k: re.findall(r'"([^"]+)"', vals)
               for k, vals in re.findall(r'"([^"]+)":\s*\[([^\]]*)\]', al_block)}
expect(COUNTERPARTS.get("id") == "身份证" and COUNTERPARTS.get("ID") is None,
       "镜像口径:表键全小写,id→身份证(大小写归一在函数层)")
expect(COUNTERPARTS.get("identity card") == "身份证"
    and COUNTERPARTS.get("identity document") == "身份证",
       "identity 族短语键在表")
expect(COUNTERPARTS.get("passport") == "护照", "passport→护照")
expect(COUNTERPARTS.get("licence") == "驾照" and COUNTERPARTS.get("license") == "驾照",
       "licence/license→驾照(71 批翻案+74 批美式对称面,用户批准)")
expect("driving" not in COUNTERPARTS and "card" not in COUNTERPARTS,
       "driving/card 泛词不入表")
def bridged_variants(term):
    # 批128收缩(用户确认):只桥中文对应词,不再追加 ocrAliases——
    # 驾照字段出现在所有提及驾照的文档,不只在驾照本体
    zh = COUNTERPARTS.get(term.lower().strip())
    return [zh] if zh else []
expect(bridged_variants("identity") == ["身份证"],
       "bridgedVariants(identity)=[身份证](批128收缩:只桥对应词)")
expect(bridged_variants("licence") == ["驾照"],
       "licence 桥接变体=驾照(批128收缩:去准驾车型/机动车驾驶证)")
expect(bridged_variants("beach") == [], "表外词零追加")
expect(OCR_ALIASES.get("驾照") == OCR_ALIASES.get("驾驶证"),
       "驾照/驾驶证别名同表(兄弟缺口已补)")
expect(dict(DICTIONARY).get("护照") == "passport", "护照词典对已补(语义模板)")

# ---- 第七十二批:繁→简归一对拍(表定义已前置,此处结构不变量守恒) ----
expect(len(T2S) > 150 and all(k != v for k, v in T2S.items()),
       f"字表规模 {len(T2S)} 条,无键值同对的空转换")
expect(not (set(T2S.keys()) & set(T2S.values())),
       "无键同时是另一键的值(单遍无链式,幂等由构造保证)")
expect(to_simplified("駕駛證") == "驾驶证" and to_simplified("證件") == "证件"
    and to_simplified("護照") == "护照" and to_simplified("美團") == "美团",
       "繁→简:证件家族+股票名全链路走通")
expect(to_simplified("动物") == "动物" and to_simplified("美團 存款") == "美团 存款",
       "简体/同形透传,空格保留")
expect(OCR_ALIASES.get("证件") == ["身份证", "护照", "驾驶证"],
       "证件入别名表(与 licence 同权,221 装机实测 证件 语义0)")
expect(dict(DICTIONARY).get("驾驶证") == "driver license card",
       "驾驶证词典对补齐(批83 已 document→card,镜像滞后三批实锤)")
print(f"证件桥: 表 {len(COUNTERPARTS)} 键 / 别名 {len(OCR_ALIASES)} 组 对拍一致")

# ---- 批143:查询端下划线处理护栏(与 Swift 断言同集;批134 那条改写) ----
# 批130 加了拆分逻辑但两侧测试都没断言它;批143(用户定「两个都精确」):
# 词表内的键打进来自身要能命中自己的牌(整键),但不再拆片段——拆出的片段会
# 顺带命中同名的其它牌(3 (2) 装机:balloon_hotair 标签=56 对 热气球 标签=7)
pc = label_tokens("play_card")
expect("play_card" in pc and "play" not in pc and "card" not in pc,
       "play_card(词表内的键)整键进词集、不拆片段")
expect(label_tokens_match_count(pc, "play_card") == 1 and label_tokens_match_count(pc, "card") == 0,
       "play_card 命中自己的牌,不命中 card 牌")
idc = label_tokens("id_card")
expect("id" in idc and "card" in idc, "词表外的下划线串照旧拆片段(id_card→id+card)")
# 全量复合键:打进来都命中自己的牌;片段不由拆分注入(豁免:同义表引入的,
# 与同名兄弟键——cake_regular 与 cake 都叫「蛋糕」,批142 有意补进词集)
own_miss = [en for en in ZH if "_" in en and label_tokens_match_count(label_tokens(en), en) == 0]
expect(not own_miss, f"复合键打进来都命中自己的牌(整键): {own_miss[:3]}")
split_leak = []
for en, cn in ZH.items():
    if "_" not in en:
        continue
    toks = label_tokens(en)
    exempt = expanded({en}) | set(EN_KEYS_FROM_ZH.get(cn, []))
    for frag in en.split("_"):
        if frag and frag in toks and frag not in exempt:
            split_leak.append(f"{en}->{frag}")
expect(not split_leak, f"复合键的片段不由拆分注入(同义表引入的除外): {split_leak[:3]}")
term_mismatch = []
for en, cn in ZH.items():
    for toks in (label_tokens(en), label_tokens(cn)):
        if len(label_tokens_matched_terms(toks, en)) != label_tokens_match_count(toks, en):
            term_mismatch.append(en)
expect(not term_mismatch, f"命中词函数与计数函数对全量标签×两个方向恒一致: {term_mismatch[:3]}")
bh = label_tokens("balloon_hotair")
expect(label_tokens_matched_terms(bh, "outdoor, balloon_hotair, balloon") == ["balloon_hotair"],
       "balloon_hotair 只命中自己的牌,同牌上的 balloon 不算(3 (2) 装机同款)")
# 批143二修(验收 low):词条同解——整个查询是词表里的键时按它的中文名处理
expect(label_tokens("balloon_hotair") == label_tokens("热气球"),
       "词条同解:balloon_hotair 与 热气球 词集相同")
ice_cream = label_tokens("冰淇淋")
expect("ice_cream" in ice_cream and "ice" not in ice_cream and "cream" not in ice_cream
       and ice_cream == label_tokens("ice_cream"),
       "词典短语撞词条键时不拆词:冰淇淋/ice_cream 只认 ice_cream(此前带出全部 ice 牌)")
expect("room" not in label_tokens("客厅") and "park" not in label_tokens("游乐园"),
       "客厅 不带 room、游乐园 不带 park(词典译法 living room / amusement park 不拆)")
expect("hotdog" in label_tokens("hot_dog") and "billboards" in label_tokens("billboard"),
       "打进来的是同名多键之一时与中文名同解:hot_dog 认 hotdog、billboard 认 billboards")
dvd_name = ZH.get("dvd", "DVD")
expect(label_tokens("dvd") == label_tokens(dvd_name) and "machine" not in label_tokens("machine beach"),
       "名字只差大小写的键(dvd→DVD)不自己调自己;多词里手敲的英文词照旧剔泛化词")
asymmetric = [en for en, cn in ZH.items() if label_tokens(en) != label_tokens(cn)]
expect(not asymmetric,
       f"全量 {len(ZH)} 个词条同解:打英文键与搜中文名词集相同(不一致: {asymmetric[:3]})")
print(f"词条同解穷举: {len(ZH) - len(asymmetric)}/{len(ZH)}")
# 批143三修(验收 medium×2):「短语撞词条键不拆词」只对同一个词条生效
expect("cat" in label_tokens("猫咪 成年猫") and "car" in label_tokens("跑车 警车")
       and "dog" in label_tokens("热狗 狗狗"),
       "多词查询不丢别的词捐出的同形片段(猫咪 成年猫 / 跑车 警车 / 热狗 狗狗)")
_all_words = set(ZH.values()) | {zh for zh, _ in DICTIONARY}
_tokens_by_word = {w: label_tokens(w) for w in _all_words}
_lost_in_phrase = []
_pairs_checked = 0
for n, tn in _tokens_by_word.items():
    frags = {f for t in tn if "_" in t for f in t.split("_")}
    if not frags:
        continue
    for w, tw in _tokens_by_word.items():
        if w == n or w in n or n in w:
            continue
        shared = tw & frags
        if not shared:
            continue
        _pairs_checked += 1
        both = label_tokens(n + " " + w)
        if not shared <= both:
            _lost_in_phrase.append(f"{n}+{w} 丢 {sorted(shared - both)}")
expect(not _lost_in_phrase,
       f"两两组合穷举({_pairs_checked} 对):多词查询不丢任一词单独捐出的同形片段(丢失: {_lost_in_phrase[:3]})")
print(f"两两组合穷举: {_pairs_checked} 对,丢失 {len(_lost_in_phrase)}")

# ---- 批145:概念词截图抑制(与 Swift 断言同集;四张族表从 Swift 源码解析) ----
# 3 (3) 装机:搜 无人机 视觉 46 个里 40 个是文档截图(SigLIP 给截图打 0.16~0.19,
# 刚过第二档线);文档/微信 的截图是真命中,不能一刀切
def _family(marker):
    blk = QU.split(marker, 1)[1].split("]", 1)[0]
    return set(re.findall(r'"([a-z_]+)"', blk))

SCREENSHOT_FAMILY = _family("static let screenshotFamily: Set<String> = [")
DEVICE_FAMILY = _family("static let deviceFamily: Set<String> = [")
PERSON_FAMILY = _family("static let personFamily: Set<String> = [")
FLAT_FAMILY = _family("static let flatFamily: Set<String> = [")
EXEMPT_WORDS = _family("static let floorExemptWords: Set<String> = [")
VOCAB_KEYS = set(ZH)


def is_screenshot_plate(plate):
    """牌里同时有 document 与 screenshot = Vision 把这张图认成了截图
    (按逗号和空格逐字符切,与 Swift 同构)"""
    words = set(plate.lower().replace(",", " ").split())
    return "document" in words and "screenshot" in words


def concept_screenshot_suppressible(tokens, query):
    """截图抑制对这个查询是否适用(Swift 同构):词集里得有词表标签;卡/证件类
    豁免;概念不属截图族/设备族/人像族/平面物族"""
    concept = tokens & VOCAB_KEYS
    if not concept:
        return False
    if any("card" in k or k == "passport" for k in concept):
        return False
    for raw in re.split(r"\s+", query):
        if not raw:
            continue
        t = to_simplified(raw)
        if t in EXEMPT_WORDS or t in OCR_ALIASES or COUNTERPARTS.get(t.lower().strip()):
            return False
        en = english_for(t)
        if en and any(s in en.lower() for s in ("card", "license", "licence", "passport")):
            return False
    return not (concept & (SCREENSHOT_FAMILY | DEVICE_FAMILY | PERSON_FAMILY | FLAT_FAMILY))


def should_suppress_screenshot_hit(tokens, plate, score, strong_line):
    """单个视觉命中要不要因「截图上没认出概念」而剔除(Swift 同构):只在弱档
    (分数低于 strong_line)生效;无牌的命中不动"""
    if plate is None or not score < strong_line or not is_screenshot_plate(plate):
        return False
    return label_tokens_match_count(tokens, plate) == 0


drone = label_tokens("无人机")
expect(concept_screenshot_suppressible(drone, "无人机"),
       "无人机:Vision 认得出(drone 牌)→ 截图抑制适用")
expect(is_screenshot_plate("document,screenshot,people") and is_screenshot_plate("Document, Screenshot")
       and not is_screenshot_plate("document,text") and not is_screenshot_plate("screenshot,people"),
       "截图牌=同时有 document 与 screenshot(大小写不敏感),缺一不算")
expect(should_suppress_screenshot_hit(drone, "document,screenshot,people", 0.171, 0.261),
       "无人机:截图上没认出无人机 → 弱档命中剔除")
expect(not should_suppress_screenshot_hit(drone, "document,screenshot,drone", 0.165, 0.261)
       and not should_suppress_screenshot_hit(drone, "document,screenshot", 0.280, 0.261)
       and not should_suppress_screenshot_hit(drone, None, 0.165, 0.261)
       and not should_suppress_screenshot_hit(drone, "people,adult,plant", 0.165, 0.261),
       "不剔除的四种:截图上认出了概念 / 过了一档强线 / 无牌 / 不是截图")
_wrongly_applicable = [q for q in ["微信", "聊天", "文档", "文字", "网页", "截图", "电脑", "手机", "屏幕",
                                   "人", "老人", "孩子", "身份证", "护照", "驾驶证", "驾照", "证件", "信用卡",
                                   "名片", "发票", "漫画", "地图", "海报"]
                       if concept_screenshot_suppressible(label_tokens(q), q)]
expect(not _wrongly_applicable,
       f"截图抑制不适用的词(无标签/截图族/设备族/人像族/平面物族/卡与证件):(误适用: {_wrongly_applicable})")
_wrongly_excluded = [q for q in ["无人机", "热气球", "气球", "小猫", "小狗", "汽车", "蛋糕", "海滩", "热狗"]
                     if not concept_screenshot_suppressible(label_tokens(q), q)]
expect(not _wrongly_excluded, f"截图抑制适用的实物/场景词:(漏适用: {_wrongly_excluded})")
# 批164(3 (23) 装机:语义:厨房 猫 唯一的结果是一张订酒店的截图):「语义:」多词里精确词的
# 「精选」也接这条抑制——厨房 / 猫 / 汽车适用;房源类截图(document+screenshot)对厨房、猫都
# 剔除;牌上有 kitchen / cat 的不剔;无牌的不剔(「无牌的命中不动」)
_kitchen, _cat = label_tokens("厨房"), label_tokens("猫")
_strong_line = 0.25 * 0.87
expect(concept_screenshot_suppressible(_kitchen, "厨房") and concept_screenshot_suppressible(_cat, "猫")
       and concept_screenshot_suppressible(label_tokens("汽车"), "汽车")
       and should_suppress_screenshot_hit(_kitchen, "document,screenshot,text", 0.144, _strong_line)
       and should_suppress_screenshot_hit(_cat, "document,screenshot,text", 0.144, _strong_line)
       and not should_suppress_screenshot_hit(_kitchen, "document,screenshot,kitchen", 0.144, _strong_line)
       and not should_suppress_screenshot_hit(_cat, "document,screenshot,cat", 0.144, _strong_line)
       and not should_suppress_screenshot_hit(_kitchen, None, 0.144, _strong_line),
       "语义:精选接截图抑制:厨房 / 猫 / 汽车适用;房源类截图对厨房、猫都剔除;牌上有 kitchen / cat 的不剔;无牌的不剔")


def should_suppress_refine_screenshot_hit(plate):
    """批165:精选档(SigLIP 分数最高的一批)用的截图抑制(Swift 同构),比弱档那条收窄——
    只剔「整张图只认出纸面」的截图牌:牌上除截图族(document / screenshot / text 这类)什么都没有。
    3 (24) 装机:语义:汽车 海滩 4 张变 1 张(精选档用弱档那条,带画面内容的截图也被剔)"""
    if plate is None or not is_screenshot_plate(plate):
        return False
    return all((not w) or w in SCREENSHOT_FAMILY for w in re.split(r"[, ]+", plate.lower()))


expect(should_suppress_refine_screenshot_hit("document,screenshot")
       and should_suppress_refine_screenshot_hit("Document, Screenshot, text")
       and not should_suppress_refine_screenshot_hit("document,screenshot,machine")
       and not should_suppress_refine_screenshot_hit("document,screenshot,sea")
       and not should_suppress_refine_screenshot_hit(None)
       and not should_suppress_refine_screenshot_hit("people,adult,plant"),
       "精选档截图抑制:纯纸面牌(document+screenshot)剔除;带画面内容的截图牌、无牌、非截图牌都不剔")

# ---- 批142:标签通道匹配级穷举 + 单元面(与 Swift 断言同集) ----
# 第四十七批的两条穷举只断言「词集里有这个词」;牌能不能匹配上是另一段逻辑
# (复合词自批126 起要求全部片段在词集)。Swift 侧探针实测:208 个复合键里
# 203 个中文搜不上自己的牌、5 个连英文直搜都搜不上、25 个同名多键的中文名
# 只能搜到先到先得的那一个。两侧同步升级为匹配级
fail_match_zh = [(cn, en) for en, cn in ZH.items()
                 if label_tokens_match_count(label_tokens(cn), en) == 0]
expect(not fail_match_zh, f"中文搜不到自己的标签牌: {fail_match_zh[:5]}")
fail_match_en = [en for en in ZH if label_tokens_match_count(label_tokens(en), en) == 0]
expect(not fail_match_en, f"英文直搜匹配不上自己的牌: {fail_match_en[:5]}")
print(f"匹配级穷尽: 中文 {len(ZH) - len(fail_match_zh)}/{len(ZH)}  "
      f"英文 {len(ZH) - len(fail_match_en)}/{len(ZH)}")
adult_cat = label_tokens("成年猫")
expect("adult_cat" in adult_cat and "adult" not in adult_cat,
       "「成年猫」词集=整键 adult_cat,不注入片段 adult")
expect(label_tokens_match_count(adult_cat, "adult") == 0,
       "「成年猫」不命中简单词牌 adult(全部人像照不灌入)")
expect(label_tokens_match_count(adult_cat, "person, adult, adult_cat") == 1,
       "「成年猫」命中自己那张牌上的 adult_cat,同牌的 person/adult 不计数")
expect(label_tokens_match_count(label_tokens("热气球"), "outdoor, balloon_hotair") == 1,
       "「热气球」命中 balloon_hotair 牌")
expect(label_tokens_match_count(label_tokens("身份证"), "play_card") == 0,
       "277 事故守卫(批126)不破:「身份证」词集含 card,仍不命中 play_card")
expect(label_tokens_match_count({"card"}, "play_card, credit_card") == 0,
       "词集只有片段 card 时任何 *_card 牌都不命中")
expect(label_tokens_match_count({"blue"}, "blue_sky") == 0,
       "词集只有片段 blue 时不命中 blue_sky(整键不在词集,仍走片段全中规则)")
expect(label_tokens_match_count(label_tokens("laundry_machine"), "laundry_machine") == 1,
       "laundry_machine 英文直搜命中自己的牌(machine 被当泛化词剔掉后靠整键)")
expect(label_tokens_match_count(label_tokens("天空"), "blue_sky") == 1
       and label_tokens_match_count(label_tokens("文档"), "printed_page") == 1,
       "复合键桥接生效:天空→blue_sky、文档→printed_page")
expect(label_tokens_match_count(label_tokens("电子产品"), "consumer_electronics") == 1
       and label_tokens_match_count(label_tokens("木头"), "wood_processed") == 1,
       "复合键桥接生效:电子产品→consumer_electronics、木头→wood_processed")
billboard = label_tokens("广告牌")
expect("billboard" in billboard and "billboards" in billboard,
       "「广告牌」两个键都在词集(此前先到先得只留一个)")
phone = label_tokens("手机")
expect("cell_phone" in phone and "mobile_phone" in phone, "「手机」两个键都在词集")
drone = label_tokens("无人机")
expect(label_tokens_match_count(drone, "drone") == 1
       and label_tokens_match_count(drone, "drone_machine") == 1,
       "「无人机」两张牌(drone / drone_machine)都命中")
expect(EN_KEYS_FROM_ZH.get("手机") == ["cell_phone", "mobile_phone"]
       and EN_KEYS_FROM_ZH.get("猫") == ["cat"],
       "反查全集:手机=两键且有序;单键名只有一个键")
# 批142 二修(验收 medium):多键名在短语里也要补全;盖不满/嵌套守卫
drone_show = label_tokens("无人机表演")
expect("drone" in drone_show and "drone_machine" in drone_show,
       "短语里的多键名也补全:「无人机表演」两个键都在词集")
billboard_design = label_tokens("广告牌设计")
expect("billboard" in billboard_design and "billboards" in billboard_design,
       "短语里的多键名也补全:「广告牌设计」两个键都在词集")
hybrid_billboard = label_tokens("华研广告牌")
expect("billboard" not in hybrid_billboard and "billboards" not in hybrid_billboard,
       "盖不满的原子词不捐:「华研广告牌」(专名+多键名)两个键都不进词集")
birthday_cake = label_tokens("生日蛋糕")
expect("cake_regular" not in birthday_cake,
       "嵌套只留最长:「生日蛋糕」里的「蛋糕」不单独捐,不带入 cake_regular")
multi_names = sorted(cn for cn, keys in EN_KEYS_FROM_ZH.items() if len(keys) >= 2)
print(f"反查全集: {len(EN_KEYS_FROM_ZH)} 个中文名,其中多键 {len(multi_names)} 个")

# 批163(用户拍板「固定为精确词」):R1 判据不再随启动变。旧判据看 english_for 结果里
# 有没有空格,同名多键名(汽车→car / automobile)每次启动可能拼成一个词、也可能拼成
# 两个同义词,9 个词于是在精确词与 SigLIP 词之间随启动变(装机实测:语义:汽车 海滩
# = 4 / 93 张)。新判据:结果里每个词都是该中文名自己的标签键 → 不算多词短语
expect(all(not is_composite_translation(t) for t in
           ["人", "厨房", "汽车", "浴室", "火车", "眼镜", "耳机", "蛋糕", "面条"]),
       "同名多键名不算多词短语(9 个词的精确词资格不再随启动变)")
composite_multi = [cn for cn in multi_names if is_composite_translation(cn)]
expect(composite_multi == ["手机"],
       f"全部同名多键名里只有「手机」算多词短语(短语词典另捐一个非标签键 smartphone):{composite_multi}")
expect(is_composite_translation("美女") and is_composite_translation("跑车")
       and not is_composite_translation("桥") and not is_composite_translation("猫")
       and not is_composite_translation("海滩") and not is_composite_translation("阳光"),
       "真短语仍算多词短语;单词直译与词典未收词不算")
r1_terms = set(ZH.keys()) | set(ZH.values()) | {z for z, _ in DICTIONARY} | {e for _, e in DICTIONARY}
r1_mismatch = [t for t in sorted(r1_terms) if len(EN_KEYS_FROM_ZH.get(t, [])) < 2
               and is_composite_translation(t) != (" " in (english_for(t) or ""))]
expect(not r1_mismatch and len(r1_terms) > 3000,
       f"R1 新判据与旧判据逐一相同(同名多键名以外的 {len(r1_terms)} 个词;不符:{r1_mismatch[:10]})")

print("PASS: 镜像全绿(词典", len(DICTIONARY), "条/标签", len(ZH), "词/泛化", len(GENERIC), "个)")
