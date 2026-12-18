import Foundation

/// 最后一道兜底：正常音源（各平台官方 + 自定义源）全都拿不到直链时，
/// 把歌名/歌手/专辑交给 AI 洗一遍——英文译名换回中文原名、繁体转简体、
/// 歌手用国内平台的叫法——再拿洗过的信息把全部音源重走一遍。
///
/// 只在「全部都失败」之后才触发，所以正常能播的歌完全不受影响。
actor AIWash {
    static let shared = AIWash()

    static let defaultEndpoint = "https://open.bigmodel.cn/api/paas/v4/chat/completions"
    static let defaultModel = "glm-4-flash"

    /// `{title}` `{artist}` `{album}` 会被替换成这首歌的信息。
    static let defaultPrompt = """
    这首歌原本来自国外音乐平台，在国内平台（QQ音乐/网易云/酷狗）通常用另一个名字，请给出国内平台的标准写法。
    歌名：{title}
    歌手：{artist}
    专辑：{album}
    规则：
    1. 全部输出简体中文，繁体必须转简体（風衣→风衣，孫燕姿→孙燕姿）；
    2. 这是原版中文歌的英文译名时，必须换回中文原名：Love Confession → 告白气球，Fairy Tale → 童话，Light Years Away → 光年之外；
    3. 歌手用国内平台的叫法：Jay Chou → 周杰伦，Eason Chan → 陈奕迅，JJ Lin → 林俊杰，G.E.M. → 邓紫棋，Stefanie Sun → 孙燕姿；
    4. 本来就没有官方中文名的（Lemon、Shape of You），保留英文原标题，不要自己编；
    5. 去掉 (Live)(Remix)(Acoustic)(Demo)(feat. XX) 这类后缀；多个歌手只取第一位；
    6. 专辑不确定就留空，不要写“未知”“无”；
    只输出一行，用竖线分隔：歌名 | 歌手 | 专辑。不要解释、不要引号。
    """

    /// 调用方读好设置再传进来（SettingsManager 不在这个 actor 里，避免跨隔离访问）。
    struct Configuration: Sendable {
        var endpoint: String
        var key: String
        var model: String
        var prompt: String

        @MainActor
        static var current: Configuration {
            let settings = SettingsManager.shared
            return Configuration(
                endpoint: settings.aiWashEndpoint,
                key: settings.aiWashKey,
                model: settings.aiWashModel,
                prompt: settings.aiWashPrompt
            )
        }
    }

    /// Result 的 Failure 必须满足 Error，不能用裸 String。
    struct WashFailure: Error {
        let reason: String
    }

    struct Washed: Sendable {
        let title: String
        let artists: [String]
        let album: String
    }

    private var cache: [String: Washed] = [:]
    private var misses: Set<String> = []
    private var warnedMissingKey = false

    /// 洗一首歌。没配置、超时、返回看不懂，都返回 nil，调用方照常报失败。
    func wash(title: String, artist: String, album: String, configuration: Configuration) async -> Washed? {
        // 缓存按「地址 + 模型 + Key」分桶：改了任何一项设置，旧结果自动作废。
        let bucket = "\(configuration.endpoint)|\(configuration.model)|\(configuration.key.count)|\(configuration.key.prefix(8))"
        let cacheKey = "\(bucket)#\(title)|\(artist)|\(album)"
        if let hit = cache[cacheKey] {
            PlaybackDiagnostics.note("[AI洗歌] 用上次结果：\(title) / \(artist) → \(hit.title) / \(hit.artists.joined(separator: "/"))")
            return hit
        }
        if misses.contains(cacheKey) {
            PlaybackDiagnostics.note("[AI洗歌] 这首之前洗过没成功，跳过（重启 App 后再试）")
            return nil
        }
        switch await perform(title: title, artist: artist, album: album, configuration: configuration) {
        case .success(let washed):
            cache[cacheKey] = washed
            return washed
        case .failure(let failure):
            PlaybackDiagnostics.note("[AI洗歌] \(failure.reason)")
            if !failure.reason.hasPrefix("请求失败") { misses.insert(cacheKey) }
            return nil
        }
    }

    /// 设置页的「试一次」：不读缓存，把「实际发了什么」和结果一起交回去。
    /// 第一行永远是这次真正用的地址、模型和 Key 状态，改错地址会原样显示出来。
    func probe(configuration: Configuration) async -> String {
        let started = Date()
        let target = configuration.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = configuration.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = configuration.key.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyInfo = key.isEmpty ? "Key 未填" : "Key \(key.prefix(6))… 共 \(key.count) 位"
        let head = "POST \(target.isEmpty ? "(地址为空)" : target)  ·  \(model.isEmpty ? Self.defaultModel : model)  ·  \(keyInfo)"
        let cost = { String(format: "%.2fs", Date().timeIntervalSince(started)) }

        switch await perform(title: "Love Confession", artist: "Jay Chou", album: "", configuration: configuration) {
        case .success(let washed):
            return head + "\n✓ → \(washed.title) / \(washed.artists.joined(separator: " / "))"
                + (washed.album.isEmpty ? "" : " / \(washed.album)")
                + "   总耗时 \(cost())"
        case .failure(let failure):
            return head + "\n✗ \(failure.reason)   总耗时 \(cost())"
        }
    }

    /// 真发一次请求：成功是洗好的名字，失败是给人看的原因。
    private func perform(title: String, artist: String, album: String,
                         configuration: Configuration) async -> Result<Washed, WashFailure> {
        let endpoint = configuration.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty else { return .failure(WashFailure(reason: "没填 API 地址")) }
        guard let url = URL(string: endpoint) else { return .failure(WashFailure(reason: "API 地址不是合法 URL：\(endpoint)")) }

        let apiKey = configuration.key.trimmingCharacters(in: .whitespacesAndNewlines)
        if apiKey.isEmpty, !warnedMissingKey {
            warnedMissingKey = true
            PlaybackDiagnostics.note("[AI洗歌] 没填 API Key：这项接口不带 Key 一般会被拒（401），请到设置里补上")
        }

        let prompt = configuration.prompt.isEmpty ? Self.defaultPrompt : configuration.prompt
        let filled = prompt
            .replacingOccurrences(of: "{title}", with: title)
            .replacingOccurrences(of: "{artist}", with: artist)
            .replacingOccurrences(of: "{album}", with: album)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let model = configuration.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: [String: Any] = [
            "model": model.isEmpty ? Self.defaultModel : model,
            "temperature": 0,
            "max_tokens": 120,
            "messages": [["role": "user", "content": filled]],
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else {
            return .failure(WashFailure(reason: "请求体拼不出来"))
        }
        request.httpBody = payload

        let started = Date()
        func elapsed() -> String { String(format: "%.1fs", Date().timeIntervalSince(started)) }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let text = String(data: data.prefix(160), encoding: .utf8) ?? ""
                return .failure(WashFailure(reason: "请求被拒：HTTP \(http.statusCode) \(text)（\(elapsed())）"))
            }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = object["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let text = message["content"] as? String else {
                let raw = String(data: data.prefix(160), encoding: .utf8) ?? ""
                return .failure(WashFailure(reason: "返回结构不认识：\(raw)（\(elapsed())）"))
            }
            guard let washed = Self.parse(text) else {
                return .failure(WashFailure(reason: "返回看不懂：\(text.prefix(80))（\(elapsed())）"))
            }
            PlaybackDiagnostics.note("[AI洗歌] 洗：\(title) / \(artist) → \(washed.title) / \(washed.artists.joined(separator: "/"))（\(elapsed())）")
            return .success(washed)
        } catch {
            return .failure(WashFailure(reason: "请求失败：\(error.localizedDescription)（\(elapsed())）"))
        }
    }

    /// 解析「歌名 | 歌手 | 专辑」。
    static func parse(_ text: String) -> Washed? {
        let line = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        let raw = line.split(separator: "|", omittingEmptySubsequences: false)
        func clean(_ value: Substring) -> String {
            simplify(String(value))
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'「」《》【】"))
                .trimmingCharacters(in: .whitespaces)
        }
        guard let firstRaw = raw.first else { return nil }
        let title = clean(firstRaw)
            .replacingOccurrences(of: "歌名：", with: "")
            .replacingOccurrences(of: "歌名:", with: "")
            .trimmingCharacters(in: .whitespaces)
        // 模型偶尔会把解释文字整段吐出来，太长的当解析失败，别拿它去搜。
        guard !title.isEmpty, title.count <= 60 else { return nil }

        let artistText = raw.count > 1 ? clean(raw[1]) : ""
        let albumRaw = raw.count > 2 ? clean(raw[2]) : ""
        // 小模型常把「只输出一行」这类指令词当成专辑字段，宁可留空。
        let junk = albumRaw == "未知" || albumRaw == "无"
            || albumRaw.lowercased() == "unknown"
            || albumRaw.contains("只输出") || albumRaw.count > 24
        let album = junk ? "" : albumRaw

        var artists: [String] = []
        if !artistText.isEmpty {
            artists = artistText
                .split(whereSeparator: { $0 == "/" || $0 == "、" || $0 == "," || $0 == "&" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        return Washed(title: title, artists: artists, album: album)
    }

    // MARK: - 繁转简

    /// 歌库里的常见繁体字（歌名、歌手名），AI 没转干净时在这里再兜一次。
    static func simplify(_ text: String) -> String {
        guard text.contains(where: { simplifiedTable[$0] != nil }) else { return text }
        return String(text.compactMap { simplifiedTable[$0] ?? $0 })
    }

    static let simplifiedTable: [Character: Character] = [
        "風": "风", "雲": "云", "電": "电", "陽": "阳", "陰": "阴", "時": "时", "間": "间", "門": "门",
        "問": "问", "閃": "闪", "頭": "头", "顏": "颜", "臉": "脸", "髮": "发", "發": "发", "體": "体",
        "氣": "气", "輕": "轻", "轉": "转", "輪": "轮", "車": "车", "連": "连", "進": "进", "運": "运",
        "達": "达", "選": "选", "錯": "错", "鐘": "钟", "鍾": "钟", "鐵": "铁", "銀": "银", "鋼": "钢",
        "錢": "钱", "鎖": "锁", "鏡": "镜", "閉": "闭", "隊": "队", "階": "阶", "際": "际", "雙": "双",
        "離": "离", "難": "难", "雖": "虽", "靈": "灵", "靜": "静", "頁": "页", "順": "顺", "領": "领",
        "題": "题", "類": "类", "飄": "飘", "飯": "饭", "飲": "饮", "養": "养", "馬": "马", "驗": "验",
        "鬥": "斗", "魚": "鱼", "鳥": "鸟", "麗": "丽", "黃": "黄", "點": "点", "愛": "爱", "記": "记",
        "憶": "忆", "願": "愿", "夢": "梦", "淚": "泪", "說": "说", "聽": "听", "讓": "让", "這": "这",
        "們": "们", "個": "个", "為": "为", "對": "对", "會": "会", "來": "来", "過": "过", "還": "还",
        "開": "开", "關": "关", "斷": "断", "續": "续", "誰": "谁", "麼": "么", "樣": "样", "嗎": "吗",
        "給": "给", "經": "经", "當": "当", "見": "见", "現": "现", "覺": "觉", "總": "总", "無": "无",
        "數": "数", "變": "变", "熱": "热", "聲": "声", "響": "响", "親": "亲", "遠": "远", "邊": "边",
        "飛": "飞", "張": "张", "長": "长", "懷": "怀", "樂": "乐", "與": "与", "學": "学", "國": "国",
        "歲": "岁", "華": "华", "舊": "旧", "歸": "归", "緣": "缘", "紅": "红", "綠": "绿", "藍": "蓝",
        "純": "纯", "妳": "你", "佔": "占", "併": "并", "倉": "仓", "傑": "杰", "儘": "尽", "兇": "凶",
        "凱": "凯", "創": "创", "劃": "划", "勢": "势", "勵": "励", "勸": "劝", "匯": "汇", "區": "区",
        "卻": "却", "厲": "厉", "參": "参", "厭": "厌", "嘆": "叹", "噓": "嘘", "嚮": "向", "嚴": "严",
        "園": "园", "圓": "圆", "壞": "坏", "壯": "壮", "夠": "够", "夾": "夹", "奪": "夺", "奮": "奋",
        "婦": "妇", "媽": "妈", "嬰": "婴", "孫": "孙", "寧": "宁", "實": "实", "寫": "写", "寶": "宝",
        "將": "将", "專": "专", "尋": "寻", "導": "导", "屆": "届", "島": "岛", "嶺": "岭", "峽": "峡",
        "帶": "带", "幫": "帮", "幹": "干", "廣": "广", "廳": "厅", "彎": "弯", "彙": "汇", "從": "从",
        "復": "复", "徹": "彻", "憂": "忧", "懇": "恳", "應": "应", "戲": "戏", "戰": "战", "擊": "击",
        "擔": "担", "擬": "拟", "擁": "拥", "擇": "择", "擋": "挡", "據": "据", "擠": "挤", "擴": "扩",
        "擺": "摆", "攜": "携", "敗": "败", "敵": "敌", "昇": "升", "曉": "晓", "書": "书", "東": "东",
        "極": "极", "標": "标", "樸": "朴", "樹": "树", "橋": "桥", "機": "机", "檢": "检", "權": "权",
        "歡": "欢", "歐": "欧", "歷": "历", "殘": "残", "殺": "杀", "毀": "毁", "漢": "汉", "潔": "洁",
        "潤": "润", "濃": "浓", "濕": "湿", "濟": "济", "濤": "涛", "瀟": "潇", "燈": "灯", "燒": "烧",
        "爺": "爷", "牆": "墙", "獨": "独", "獲": "获", "獻": "献", "環": "环", "產": "产", "畫": "画",
        "畢": "毕", "疊": "叠", "瘋": "疯", "療": "疗", "盡": "尽", "監": "监", "盤": "盘", "確": "确",
        "礙": "碍", "禮": "礼", "禍": "祸", "禪": "禅", "種": "种", "稱": "称", "穩": "稳", "窮": "穷",
        "競": "竞", "筆": "笔", "節": "节", "範": "范", "築": "筑", "簡": "简", "籃": "篮", "籌": "筹",
        "籤": "签", "粵": "粤", "糧": "粮", "紀": "纪", "約": "约", "級": "级", "紙": "纸", "緊": "紧",
        "緒": "绪", "線": "线", "練": "练", "縮": "缩", "績": "绩", "織": "织", "繼": "继", "糾": "纠",
        "紛": "纷", "終": "终", "組": "组", "結": "结", "統": "统", "絲": "丝", "網": "网", "維": "维",
        "綜": "综", "編": "编", "緩": "缓", "縣": "县", "縫": "缝", "繞": "绕", "繪": "绘", "繫": "系",
        "罷": "罢", "羅": "罗", "習": "习", "職": "职", "聯": "联", "聰": "聪", "膽": "胆", "臨": "临",
        "舉": "举", "艱": "艰", "藝": "艺", "蘇": "苏", "處": "处", "號": "号", "蟲": "虫", "衛": "卫",
        "衝": "冲", "補": "补", "裝": "装", "裡": "里", "褲": "裤", "規": "规", "視": "视", "觀": "观",
        "訂": "订", "計": "计", "訊": "讯", "討": "讨", "訓": "训", "講": "讲", "許": "许", "論": "论",
        "設": "设", "訪": "访", "證": "证", "評": "评", "識": "识", "譯": "译", "議": "议", "護": "护",
        "讀": "读", "讚": "赞", "豐": "丰", "豬": "猪", "貝": "贝", "負": "负", "財": "财", "責": "责",
        "賢": "贤", "販": "贩", "貪": "贪", "買": "买", "貸": "贷", "費": "费", "賀": "贺", "資": "资",
        "賞": "赏", "賠": "赔", "賣": "卖", "質": "质", "賴": "赖", "贊": "赞", "趕": "赶", "趨": "趋",
        "跡": "迹", "踐": "践", "蹤": "踪", "軌": "轨", "軍": "军", "軟": "软", "較": "较", "載": "载",
        "輔": "辅", "輛": "辆", "輝": "辉", "輩": "辈", "輸": "输", "轟": "轰", "辦": "办", "農": "农",
        "迴": "回", "週": "周", "遊": "游", "遙": "遥", "適": "适", "遺": "遗", "遼": "辽", "邁": "迈",
        "邏": "逻", "郵": "邮", "鄉": "乡", "鄰": "邻", "醜": "丑", "醫": "医", "釋": "释", "釀": "酿",
        "針": "针", "釘": "钉", "釣": "钓", "鈴": "铃", "鉛": "铅", "銅": "铜", "鋪": "铺", "錄": "录",
        "錦": "锦", "鍵": "键", "鍋": "锅", "鍛": "锻", "鎮": "镇", "鏈": "链", "鑄": "铸", "閒": "闲",
        "閩": "闽", "閱": "阅", "闊": "阔", "闡": "阐", "闢": "辟", "陳": "陈", "陸": "陆", "隨": "随",
        "險": "险", "隱": "隐", "隸": "隶", "雛": "雏", "雜": "杂", "雞": "鸡", "霧": "雾", "頂": "顶",
        "項": "项", "須": "须", "預": "预", "頸": "颈", "頻": "频", "顆": "颗", "額": "额", "顧": "顾",
        "顯": "显", "餘": "余", "館": "馆", "駕": "驾", "騎": "骑", "騙": "骗", "驚": "惊", "鬆": "松",
        "鬧": "闹", "鬱": "郁", "鮮": "鲜", "鳴": "鸣", "鴻": "鸿", "鵝": "鹅", "鷹": "鹰", "麥": "麦",
        "黨": "党", "齒": "齿", "龍": "龙", "龜": "龟", "劉": "刘", "楊": "杨", "趙": "赵", "吳": "吴",
        "鄭": "郑", "馮": "冯", "謝": "谢", "譚": "谭", "葉": "叶", "呂": "吕", "盧": "卢", "蔣": "蒋",
        "蕭": "萧", "龔": "龚", "萬": "万", "韋": "韦", "嶽": "岳", "灑": "洒", "鬍": "胡", "鬚": "须",
        "嚐": "尝", "鄧": "邓", "豔": "艳", "艷": "艳", "醬": "酱", "瀕": "濒", "覽": "览", "觸": "触",
        "臟": "脏", "髒": "脏", "艦": "舰", "藥": "药", "蘊": "蕴", "虛": "虚", "蠟": "蜡", "蠻": "蛮",
        "製": "制", "複": "复", "襪": "袜", "襯": "衬", "襲": "袭", "覓": "觅", "詠": "咏", "詐": "诈",
        "詭": "诡", "詫": "诧", "誠": "诚", "誕": "诞", "詢": "询", "諒": "谅", "誨": "诲", "諫": "谏",
        "謀": "谋", "諜": "谍", "諦": "谛", "諧": "谐", "諺": "谚", "諾": "诺", "謂": "谓", "謊": "谎",
        "謎": "谜", "謗": "谤", "謙": "谦", "謠": "谣", "謹": "谨", "譏": "讥", "譽": "誉", "讒": "谗",
        "貓": "猫", "貞": "贞", "貢": "贡", "貫": "贯", "貨": "货", "貴": "贵", "貶": "贬", "貼": "贴",
        "貿": "贸", "賄": "贿", "賊": "贼", "賓": "宾", "賜": "赐", "賤": "贱", "賦": "赋", "賬": "账",
        "賭": "赌", "賺": "赚", "購": "购", "賽": "赛", "贈": "赠", "贏": "赢", "贓": "赃", "贖": "赎",
        "贛": "赣", "躍": "跃", "躊": "踌", "軋": "轧", "軒": "轩", "軸": "轴", "軼": "轶", "輻": "辐",
        "輿": "舆", "轄": "辖", "轎": "轿", "辭": "辞", "辯": "辩", "違": "违", "遜": "逊", "遞": "递",
        "遲": "迟", "遷": "迁", "鄒": "邹", "醞": "酝", "鑒": "鉴", "鑰": "钥", "鑼": "锣", "鑽": "钻",
        "閘": "闸", "闔": "阖", "闕": "阙", "闖": "闯", "陣": "阵", "陝": "陕", "隕": "陨", "隴": "陇",
        "鞏": "巩", "韌": "韧", "韓": "韩", "韻": "韵", "頌": "颂", "頗": "颇", "頤": "颐", "頹": "颓",
        "顛": "颠", "顫": "颤", "顰": "颦", "顱": "颅", "颯": "飒", "颱": "台", "颳": "刮", "颶": "飓",
        "飆": "飙", "飢": "饥", "飪": "饪", "飽": "饱", "餃": "饺", "飾": "饰", "餅": "饼", "餓": "饿",
        "餵": "喂", "饅": "馒", "饒": "饶", "饞": "馋", "馭": "驭", "馳": "驰", "馴": "驯", "駁": "驳",
        "駐": "驻", "駒": "驹", "駛": "驶", "駝": "驼", "駭": "骇", "駿": "骏", "騁": "骋", "騷": "骚",
        "騰": "腾", "驅": "驱", "驕": "骄", "驛": "驿", "驟": "骤", "驢": "驴", "魯": "鲁", "鮑": "鲍",
        "鯨": "鲸", "鰻": "鳗", "鱗": "鳞", "鱷": "鳄", "鳳": "凤", "鴉": "鸦", "鴛": "鸳", "鴦": "鸯",
        "鴨": "鸭", "鴿": "鸽", "鵑": "鹃", "鵬": "鹏", "鵲": "鹊", "鶯": "莺", "鶴": "鹤", "鷗": "鸥",
        "鷺": "鹭", "鸚": "鹦", "鹹": "咸", "齋": "斋", "齊": "齐", "齡": "龄", "齣": "出", "龕": "龛",
    ]
}

extension Track {
    /// 复制一份歌，只换用来搜索的名字：id、时长、封面、平台句柄全部沿用。
    init(searchCopyOf other: Track, title: String, artists: [ArtistRef], album: AlbumRef) {
        id = other.id
        name = title
        platformSong = other.platformSong
        self.artists = artists
        self.album = album
        durationMS = other.durationMS
        alias = other.alias
        transNames = other.transNames
        fee = other.fee
        mvID = other.mvID
        trackNo = other.trackNo
        disc = other.disc
        noCopyright = other.noCopyright
        isCloud = other.isCloud
        embeddedPrivilege = other.embeddedPrivilege
    }

    /// 用洗过的信息复制一份歌。
    func washed(title: String, artists: [String], album: String) -> Track {
        let names = artists.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let newArtists = names.isEmpty ? self.artists : names.map { ArtistRef(id: 0, name: $0) }
        let newAlbum = album.isEmpty
            ? self.album
            : AlbumRef(id: 0, name: album, picUrl: self.album.picUrl)
        return Track(searchCopyOf: self, title: title, artists: newArtists, album: newAlbum)
    }
}
