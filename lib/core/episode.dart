/// 剧集名解析：把「流浪地球 第03集」「xxx S01E05」「xxx E12」这类标题
/// 拆成 剧名 + 季 + 集，供媒体库按剧分组、组内排序、跨集连播使用。
///
/// 只认通用写法，不认任何站点私有的编号规则；解析不出来就返回 null，
/// 调用方把整条标题当剧名平铺，不会丢条目。
library;

class EpisodeInfo {
  const EpisodeInfo({
    required this.seriesName,
    required this.raw,
    this.season,
    this.episode,
  });

  final String seriesName;
  final int? season;
  final int? episode;
  final String raw;

  bool get isEpisode => episode != null;
}

/// 第3集 / 第三集 / 第３集 / 第3话 / 第3期
final _cnEp = RegExp(r'第\s*([0-9０-９]+|[一二三四五六七八九十百零两]+)\s*[集话話期回]');

/// 第二季 / 第2季。中文季号必须单独认，否则「庆余年 第二季第3集」会把
/// 「第二季」粘进剧名，和「庆余年 S02E03」分成两个组。
final _seasonCn = RegExp(r'第\s*([0-9０-９]+|[一二三四五六七八九十]+)\s*季');

/// S01E05 / s1e5。前后都要有边界：否则 'XS01E05X' 这种型号串会被 confidently
/// 错 parse。Dart 的正则不用 lookbehind，用「开头或分隔符」吃掉前边界。
final _sxEy = RegExp(r'(?:^|[\s._\-])([Ss](\d{1,2})\s*[Ee](\d{1,3}))(?![0-9])');

/// 行首或分隔符后的 E12 / EP12 / ep12
final _eOnly = RegExp(r'(?:^|[\s._\-])[Ee][Pp]?(\d{1,3})(?=[\s._\-]|$)');

/// 发行标签和字幕组前缀。不剥掉的话「庆余年 第1集 1080p」和
/// 「庆余年 第2集 720p」会算成两部剧。
final _releaseTags = RegExp(
  r'\[[^\]]*\]|(1080[pP]|720[pP]|2160[pP]|4[KK]|WEB[-_]?DL|HDTV|x26[45]|HEVC|AAC|DTS|BluRay|BDRip|HDR)',
);

EpisodeInfo? parseEpisode(String title) {
  int? season;
  var working = title;

  // 先把中文季号摘出来记着，并从工作串里抹掉，免得粘进剧名
  final sm = _seasonCn.firstMatch(title);
  if (sm != null) {
    season = _parseNumber(sm.group(1)!);
    working = title.replaceRange(sm.start, sm.end, ' ');
  }

  // S01E05 信息最全，优先
  var m = _sxEy.firstMatch(working);
  if (m != null) {
    final inner = m.group(1)!;
    // 捕获组前面可能还有一个分隔符字符，算回内部串的真实起止位置
    final s = m.start + (m.group(0)!.length - inner.length);
    final e = s + inner.length;
    return EpisodeInfo(
      seriesName: _seriesName(working, s, e),
      season: season ?? int.tryParse(m.group(2)!),
      episode: int.tryParse(m.group(3)!),
      raw: title,
    );
  }

  m = _cnEp.firstMatch(working);
  if (m != null) {
    final ep = _parseNumber(m.group(1)!);
    if (ep != null) {
      return EpisodeInfo(
        seriesName: _seriesName(working, m.start, m.end),
        season: season,
        episode: ep,
        raw: title,
      );
    }
  }

  m = _eOnly.firstMatch(working);
  if (m != null) {
    final ep = int.tryParse(m.group(1)!);
    if (ep != null) {
      return EpisodeInfo(
        seriesName: _seriesName(working, m.start, m.end),
        season: season,
        episode: ep,
        raw: title,
      );
    }
  }

  return null;
}

/// 剧名取集数 token「前面」的那段 —— 后面通常跟着画质/发行标签。
/// 前面为空（集数在开头）才退回后面那段。最后剥掉发行标签和字幕组前缀。
String _seriesName(String title, int start, int end) {
  final before = title.substring(0, start).trim();
  final base = before.isNotEmpty ? before : title.substring(end);
  final s = base
      .replaceAll(_releaseTags, ' ')
      .replaceAll(RegExp(r'[\s._\-]+'), ' ')
      .trim();
  return s.isEmpty ? title : s;
}

/// 键归一化要抹掉的空白与标点。比 _seriesName 里那组更宽：跨源比较时
/// 「庆余年: 第一季」「庆余年（第一季）」「庆余年」应该是同一个键。
final _keyPunct = RegExp(
  r'''[\s._\-·•:：,，、!！?？~～()（）\[\]【】<>《》'"“”\/\|+*#@$%^&={}]+''',
);

/// 繁→简常用字映射(剧名里常见的三百来对)。归一化键时把繁体折进简体:
/// 「慶餘年」和「庆余年」并成同一部剧。多对一是预期(發/髮→发),
/// 方向只有繁→简,不做反向。纯数据表,不算新依赖。
const _t2sPairs = '愛爱 罷罢 備备 筆笔 幣币 邊边 變变 標标 彆别 賓宾 補补 殘残 慘惨 '
    '蒼苍 層层 嘗尝 長长 償偿 廠厂 車车 徹彻 塵尘 陳陈 稱称 懲惩 遲迟 衝冲 礎础 '
    '處处 觸触 辭辞 聰聪 從从 叢丛 湊凑 竄窜 達达 帶带 貸贷 單单 擔担 膽胆 彈弹 '
    '當当 黨党 導导 島岛 禱祷 燈灯 鄧邓 敵敌 遞递 點点 電电 墊垫 釣钓 調调 諜谍 '
    '疊叠 釘钉 頂顶 訂订 東东 動动 棟栋 獨独 讀读 賭赌 鍍镀 斷断 鍛锻 隊队 對对 '
    '噸吨 頓顿 奪夺 墮堕 鵝鹅 額额 惡恶 兒儿 爾尔 發发 髮发 罰罚 閥阀 膚肤 婦妇 '
    '復复 複复 蓋盖 幹干 乾干 檯台 週周 觀观 廣广 歸归 龜龟 國国 過过 華华 畫画 '
    '匯汇 彙汇 會会 儘尽 盡尽 賤贱 劍剑 膠胶 階阶 驚惊 競竞 舊旧 劇剧 懼惧 捲卷 '
    '覺觉 絕绝 軍军 開开 凱凯 慣惯 結结 僅仅 進进 靜静 舉举 據据 來来 藍蓝 蘭兰 '
    '爛烂 勞劳 淚泪 類类 離离 裏里 麗丽 歷历 曆历 靈灵 領领 樓楼 陸陆 錄录 慮虑 '
    '亂乱 論论 脈脉 貓猫 門门 們们 夢梦 麵面 滅灭 憫悯 鳴鸣 謀谋 納纳 難难 惱恼 '
    '內内 擬拟 鳥鸟 寧宁 農农 濃浓 歐欧 盤盘 賠赔 噴喷 騙骗 飄飘 頻频 貧贫 蘋苹 '
    '評评 鋪铺 譜谱 齊齐 騎骑 豈岂 氣气 啟启 簽签 講讲 錢钱 潛潜 淺浅 槍枪 強强 '
    '親亲 輕轻 傾倾 慶庆 瓊琼 窮穷 趨趋 區区 驅驱 勸劝 卻却 確确 讓让 擾扰 熱热 '
    '認认 榮荣 軟软 薩萨 賽赛 喪丧 殺杀 傷伤 賞赏 燒烧 紹绍 設设 審审 聲声 聖圣 '
    '勝胜 師师 濕湿 詩诗 時时 識识 實实 適适 釋释 飾饰 勢势 視视 試试 壽寿 書书 '
    '數数 誰谁 順顺 說说 絲丝 鬆松 蘇苏 訴诉 雖虽 隨随 歲岁 孫孙 損损 灣湾 網网 '
    '韋韦 違违 維维 偉伟 衛卫 溫温 聞闻 問问 穩稳 烏乌 無无 務务 霧雾 誤误 習习 '
    '險险 現现 線线 憲宪 響响 項项 協协 寫写 興兴 須须 虛虚 緒绪 續续 懸悬 選选 '
    '學学 詢询 訓训 訊讯 遜逊 壓压 鴨鸭 亞亚 嚴严 鹽盐 陽阳 楊杨 揚扬 樣样 葉叶 '
    '業业 醫医 義义 議议 譯译 異异 陰阴 銀银 隱隐 應应 嬰婴 擁拥 憂忧 優优 猶犹 '
    '語语 預预 圓圆 園园 員员 緣缘 遠远 願愿 運运 韻韵 雜杂 災灾 載载 賬账 帳帐 '
    '趙赵 證证 織织 職职 執执 紙纸 質质 鍾钟 鐘钟 種种 眾众 築筑 專专 轉转 賺赚 '
    '妝妆 莊庄 裝装 壯壮 狀状 資资 蹤踪 總总 縱纵 組组 餘余 後后 幾几 麼么 關关 '
    '記记 憶忆 樂乐 藥药 環环 戀恋 場场 腦脑 戶户 曉晓 龍龙 鳳凤 俠侠 雙双 極极 '
    '風风 雲云 韓韩 偵侦 獵猎 鬥斗 紀纪 終终 際际 經经 給给 綺绮 '
    '欄栏 攬揽 覽览 蠟蜡 臘腊 獲获 穫获 臺台 廳厅 塗涂 豐丰 巔巅 顛颠 麥麦';

final Map<String, String> _t2s = _buildT2s();

Map<String, String> _buildT2s() {
  final m = <String, String>{};
  for (final pair in _t2sPairs.split(RegExp(r'\s+'))) {
    if (pair.length != 2) continue; // 防手滑:不是「繁简」两字符的段落直接跳过
    m[pair[0]] = pair[1];
  }
  return m;
}

/// 键里的繁体折成简体。快路径:绝大多数标题全是简体,先扫一遍,
/// 没有繁体字符就原样返回,不重建字符串。
String _foldTraditional(String s) {
  var hit = false;
  for (final c in s.split('')) {
    if (_t2s.containsKey(c)) {
      hit = true;
      break;
    }
  }
  if (!hit) return s;
  return [for (final c in s.split('')) _t2s[c] ?? c].join();
}

/// 把标题归一化成「跨源分组 / 匹配键」：剥掉集数、季号、发行标签、
/// 大小写、空白与标点，繁体折成简体，只留剧名本体。聚合搜索用它把
/// 不同源里的同一部剧并进一组，播放页换源用它到其他源反查同一部剧。
/// 纯本地字符串计算。
///
/// 已知局限（有意不做）：中英译名、跨站别名会得到不同的键 ——
/// 匹配不上就不硬凑，用户在候选列表里手选，不引入模糊匹配或网络元数据。
/// （模糊匹配错并两部剧的代价,比少并一部高得多。）
String normalizeSeriesKey(String title) {
  final info = parseEpisode(title);
  final base = info != null ? info.seriesName : title;
  var s = base
      .replaceAll(_releaseTags, ' ')
      .replaceAll(_seasonCn, ' ')
      .toLowerCase()
      .replaceAll(_keyPunct, '');
  s = _foldTraditional(s);
  return s.isEmpty ? _foldTraditional(title.trim().toLowerCase()) : s;
}

int? _parseNumber(String s) {
  // 全角数字先转半角
  final ascii = s.replaceAllMapped(
    RegExp('[０-９]'),
    (m) => String.fromCharCode(m.group(0)!.codeUnitAt(0) - 0xFF10 + 0x30),
  );
  final d = int.tryParse(ascii);
  if (d != null) return d;
  return _cnToInt(s);
}

/// 中文数字 -> 整数。覆盖到「九百九十九」足够剧集用了。
int? _cnToInt(String s) {
  const digits = {'零': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9};
  if (s.isEmpty) return null;

  var section = 0;
  var num = 0;
  for (final ch in s.split('')) {
    if (digits.containsKey(ch)) {
      num = digits[ch]!;
    } else if (ch == '十') {
      section += (num == 0 ? 1 : num) * 10;
      num = 0;
    } else if (ch == '百') {
      section += (num == 0 ? 1 : num) * 100;
      num = 0;
    } else {
      return null;
    }
  }
  final total = section + num;
  if (total == 0 && !digits.containsKey(s)) return null;
  return total;
}
