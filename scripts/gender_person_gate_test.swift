import Foundation

// 批181:性别词画面前面的两道关(「先得有人」+「中文第二意见」)与单字「男 / 女」归一的确定性断言——
// Windows 本机 swiftc 可跑。数字全是用户相册的真实值:
//   · TestFlight 3 (40) 装机取证表「2024 男人」57 张的牌(2026-11-29 夜,牌的前 4 个标签);
//   · 用户相册校准表(2026-11-27 实测 13,557 张)里「男人」分最高的 20 张与几张户外自拍的「男人 / 女人」两列分数
//     ——这些牌都是 eyeglasses / people / adult,是他本人的自拍(用户 2026-11-30 凌晨:「截图上有男人也算呀,
//     有时候只是找数据不一定专挑相片,你得确保是男的吧」)。

@main
enum GenderPersonGateTest {
    private static var passed = 0
    private static var failed: [String] = []

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { passed += 1 } else { failed.append(message) }
    }

    static func main() {
        let q = QueryUnderstanding.self

        // 1. 前提:单字「男」App 不认识——标签词集只有自己、词典未收、不是性别词
        expect(q.labelTokens("男") == ["男"] && q.english(for: "男") == nil && q.isDictionaryUnknown("男"),
               "单字「男」:标签词集只有自己、没有英文、词典未收")
        expect(q.genderOpposite(of: "男") == nil && q.genderContrast(of: "男") == nil
               && q.genderOpposite(of: "女") == nil,
               "单字「男 / 女」不在性别词表里(所以以前只能走普通单词路)")

        // 2. 归一只认这两个单字
        expect(q.genderAlias(of: "男") == "男人" && q.genderAlias(of: "女") == "女人",
               "「男」→「男人」、「女」→「女人」")
        expect(q.genderAlias(of: "男人") == nil && q.genderAlias(of: "male") == nil && q.genderAlias(of: "男孩") == nil
               && q.genderAlias(of: "") == nil && q.genderAlias(of: "男 ") == nil && q.genderAlias(of: "男士") == nil,
               "别的词一律不归一(多字性别词、英文、空串、带空格、男士)")
        expect(q.genderOpposite(of: q.genderAlias(of: "男") ?? "") == "woman"
               && q.genderContrast(of: q.genderAlias(of: "男") ?? "")?.fwd == "a photo of a man"
               && q.genderChinesePair(of: q.genderAlias(of: "女") ?? "")?.fwd == "女人",
               "归一后的「男人 / 女人」本身就是性别词:对比串与中文对都拿得到")
        expect(q.labelTokens("男人").contains("man") && q.labelTokens("男人").contains("male"),
               "「男人」的标签词集能对上 man / male")

        // 2b. visualTerm:把词交给图片模型之前过的一道(繁→简 + 单字归一)——男女对称,别的词只做繁→简。
        // 用户 2026-11-30 上午:「改…别忘了 女与女人一样逻辑一起改」(3 (41) 装机「杨如 男」语义 76 张 vs「杨如 男人」179 张)
        expect(q.visualTerm("男") == "男人" && q.visualTerm("女") == "女人",
               "visualTerm:「男」→「男人」、「女」→「女人」(男女对称)")
        let others = ["男人", "女人", "美女", "男孩", "女孩", "阳光 沙滩", "2026", "杨如", "駕駛證", "貓", ""]
        expect(others.allSatisfy { q.visualTerm($0) == q.simplified($0) },
               "visualTerm:除了单字男 / 女,一律只做繁→简(多字性别词、短语、数字、人名、繁体、空串)")

        // 3. 牌里有没有人:切法、大小写、无牌
        expect(q.plateHasPerson("people, adult, structure, conveyance") && q.plateHasPerson("People, Adult")
               && q.plateHasPerson("people,child,clothing,jeans") && q.plateHasPerson("structure,people,adult,wood_processed"),
               "people / adult 在牌里任意位置、大小写、逗号后有没有空格都认得")
        expect(!q.plateHasPerson("document, screenshot") && !q.plateHasPerson("document,screenshot,computer,consumer_electronics")
               && !q.plateHasPerson("computer,consumer_electronics,machine,laptop") && !q.plateHasPerson("currency,money")
               && !q.plateHasPerson("structure,furniture,table") && !q.plateHasPerson("structure, wood_processed"),
               "文档 / 截图 / 笔记本 / 钱 / 桌子 / 木结构 = 没有人(structure, wood_processed 那张「男人」分 0.161、男领先 +0.038,是杂音)")
        expect(!q.plateHasPerson(nil) && !q.plateHasPerson("") && !q.plateHasPerson(", "),
               "无牌、空串、只有分隔符 = 没有人")

        // 4. 回放「2024 男人」57 张的牌(前 4 个标签,按显示名次)
        let plates2024 = [
            "document,screenshot", "material,textile,people,adult", "document,screenshot,adult,people", "people,adult",
            "outdoor,sky,cloudy,eyeglasses", "outdoor,eyeglasses,optical_equipment,sky",
            "document,screenshot,people,child", "document,screenshot,people,child",
            "outdoor,sky,cloudy,eyeglasses", "document,screenshot,adult,people", "outdoor,sky,cloudy,structure",
            "document,screenshot", "document,printed_page",
            "document,screenshot,people,adult", "eyeglasses,optical_equipment,people,adult",
            "document,screenshot,adult,people", "document,screenshot,people,adult", "document,screenshot,people,adult",
            "document,screenshot,adult,people", "people,adult,structure,conveyance", "people,adult,structure,conveyance",
            "document,screenshot", "document,screenshot", "document,screenshot", "document,screenshot",
            "currency,money", "document,screenshot", "document,screenshot", "document,screenshot", "document,screenshot",
            "document,screenshot", "document,screenshot", "computer,consumer_electronics,machine,laptop",
            "document,screenshot", "computer,consumer_electronics,machine,laptop", "document,screenshot",
            "consumer_electronics,machine,computer,laptop", "document,screenshot", "document,screenshot",
            "document,handwriting", "document,book,structure,bookshelf", "document,screenshot", "document,screenshot",
            "document,handwriting", "document,handwriting", "document,screenshot", "document,screenshot",
            "document,printed_page", "document,screenshot,computer,consumer_electronics", "document,screenshot",
            "document,screenshot", "structure,furniture,table", "document,screenshot", "document,screenshot",
            "document,screenshot", "document,screenshot,computer,consumer_electronics", "document,screenshot",
        ]
        expect(plates2024.count == 57, "取证表「2024 男人」是 57 张(实际 \(plates2024.count))")
        expect(plates2024.filter { q.plateHasPerson($0) }.count == 14,
               "只看牌的前 4 个:57 张里 14 张有人(实际 \(plates2024.filter { q.plateHasPerson($0) }.count));另 43 张是文档 / 截图 / 笔记本 / 钱 / 桌子")
        // 用户本人那 4 张自拍:前 4 个标签里没有人,全牌里 people 排在第 6~10 个位(校准表同分数的全牌)——所以要看全牌
        let selfieTops = ["outdoor,sky,cloudy,eyeglasses", "outdoor,eyeglasses,optical_equipment,sky",
                          "outdoor,sky,cloudy,structure"]
        let selfieFull = [
            "outdoor, sky, cloudy, eyeglasses, optical_equipment, people, adult, land, hill, plant, palm_tree, tree",
            "outdoor, eyeglasses, optical_equipment, sky, cloudy, people, adult, structure, building, skyscraper, material, raw_glass",
            "outdoor, sky, cloudy, structure, building, skyscraper, eyeglasses, optical_equipment, people, adult, land, grass",
        ]
        expect(selfieTops.allSatisfy { !q.plateHasPerson($0) } && selfieFull.allSatisfy { q.plateHasPerson($0) },
               "本人自拍:只看前 4 个标签会误伤,看全牌people 在第 6~10 个位 → 有人")
        let person2025 = ["eyeglasses,optical_equipment,people,adult", "adult,people,document,screenshot",
                          "adult,people,structure,sign", "document,screenshot,people,adult", "people,adult,machine,vehicle",
                          "people,adult,eyeglasses,optical_equipment", "people,adult,clothing,suit", "people,child,clothing,jeans",
                          "people,structure,wood_processed,adult", "people,child,outdoor,land", "people,adult,container,luggage",
                          "structure,people,adult,wood_processed", "people,adult,structure,conveyance",
                          "people,structure,wood_processed,adult"]
        expect(person2025.allSatisfy { q.plateHasPerson($0) },
               "「2025 男人」前 60 张里有人的 14 种牌(含截图里有人、电视屏里有人)全部认得——截图不剔")

        // 5. 中文对比对:与英文对比对同一套键,正反对称
        expect(q.genderChinesePair(of: "男人")?.fwd == "男人" && q.genderChinesePair(of: "男人")?.opp == "女人"
               && q.genderChinesePair(of: "女人")?.fwd == "女人" && q.genderChinesePair(of: "女人")?.opp == "男人",
               "男人 ↔ 女人")
        expect(q.genderChinesePair(of: "帅哥")?.fwd == "男人" && q.genderChinesePair(of: "帅哥")?.opp == "女人"
               && q.genderChinesePair(of: "母亲")?.fwd == "女人" && q.genderChinesePair(of: "母亲")?.opp == "男人"
               && q.genderChinesePair(of: "男生")?.fwd == "男孩" && q.genderChinesePair(of: "男生")?.opp == "女孩"
               && q.genderChinesePair(of: "女孩")?.fwd == "女孩" && q.genderChinesePair(of: "女孩")?.opp == "男孩"
               && q.genderChinesePair(of: "man")?.fwd == "男人" && q.genderChinesePair(of: " Lady ")?.fwd == "女人",
               "反义词在 genderOpposites 里是英文键的(帅哥 / 母亲 / 男生 / 女孩)、英文键本身、大小写与首尾空格")
        expect(q.genderChinesePair(of: "猫") == nil && q.genderChinesePair(of: "男") == nil && q.genderChinesePair(of: "") == nil,
               "不是性别词 → nil(单字「男」要先归一)")
        let allKeys = Array(q.genderOpposites.keys).sorted()
        expect(allKeys.count == 22 && allKeys.allSatisfy { key in
            let a = q.genderChinesePair(of: key), b = q.genderChinesePair(of: q.genderOpposite(of: key) ?? "")
            return a != nil && b != nil && a?.fwd != a?.opp && a?.fwd == b?.opp && a?.opp == b?.fwd
               && q.genderContrast(of: key) != nil
        }, "性别词表 22 个键:中文对、英文对比串都拿得到,且我的正 = 反义词的反(实际 \(allKeys.count) 个键)")

        // 6. 中文第二意见:容差 0.005;确定是男人的(他本人的自拍、电视里的男人像、门口的男子)一张不剔
        expect(q.genderSecondOpinionTolerance == 0.005, "容差 = 0.005")
        let selfies: [(Float, Float)] = [
            (0.173, 0.135), (0.171, 0.135), (0.170, 0.147), (0.169, 0.140), (0.168, 0.135),
            (0.166, 0.140), (0.166, 0.141), (0.164, 0.130), (0.164, 0.133), (0.163, 0.139),
            (0.163, 0.126), (0.162, 0.134), (0.162, 0.129), (0.162, 0.132), (0.161, 0.154),
            (0.161, 0.146), (0.161, 0.123), (0.161, 0.125), (0.161, 0.122), (0.160, 0.130),
            (0.156, 0.157), (0.155, 0.147), (0.148, 0.145), (0.143, 0.103), (0.135, 0.101),
            (0.141, 0.106), (0.132, 0.099), (0.136, 0.114), (0.135, 0.117),
        ]
        expect(selfies.allSatisfy { !q.genderSecondOpinionRejects(fwd: $0.0, opp: $0.1) },
               "他本人的自拍(男人 / 女人两列分数,共 \(selfies.count) 对,含女人分略高的 0.156 / 0.157)与电视里的男人像、门口的男子一张不剔")
        expect(selfies.filter { $0.1 > $0.0 }.count == 1,
               "那 29 对里只有 1 对女人分略高(+0.001,容差之内)——这是容差不能小于 0.001 的下界")
        expect(q.genderSecondOpinionRejects(fwd: 0.120, opp: 0.130) && !q.genderSecondOpinionRejects(fwd: 0.120, opp: 0.124)
               && !q.genderSecondOpinionRejects(fwd: 0.120, opp: 0.120) && !q.genderSecondOpinionRejects(fwd: 0.130, opp: 0.120),
               "女人分高出 0.010 的剔;高出 0.004 的、持平的、男人分更高的不剔")
        expect(q.genderSecondOpinionRejects(fwd: 0.150, opp: 0.160) && !q.genderSecondOpinionRejects(fwd: 0.160, opp: 0.150),
               "查「女人」时反过来:fwd = 女人分,男人分高出 0.010 的剔")

        if failed.isEmpty {
            print("PASS: 性别词两道关 \(passed) 项断言全部通过(单字归一 / 先得有人 / 2024 男人 57 张回放 / 中文对 22 键对称 / 第二意见不误伤本人)")
        } else {
            print("FAIL: 性别词两道关 \(failed.count) 项失败(通过 \(passed))")
            for f in failed { print("  FAIL  \(f)") }
            exit(1)
        }
    }
}
