import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../core/llm_defaults.dart';
import '../core/theme.dart';
import '../data/llm_chat.dart';
import '../data/llm_mapper.dart';
import '../data/repository.dart';
import '../state/library_state.dart';

/// 全局强调色,与主题 seed 一致。
const _kAccentColor = Color(0xFF00CC36);

/// 错误气泡用色,和设置页「清除全部数据」同一红色系,视觉上是一套语言。
const _kErrorColor = Color(0xFFFF6B6B);

/// kv 键。模型列表 / 当前模型 / 聊天记录都存设置 kv 表。
/// 接口地址和密钥不另存一份,继续跟随设置页的 llm_* 配置 ——
/// 两处各存一份密钥,迟早会出现「改了这边忘了那边」。
const _kModelsKey = 'ai_models';
const _kModelKey = 'ai_model';
const _kMessagesKey = 'ai_messages';

/// 聊天记录持久化上限,超出丢最旧。kv 是单行文本,不适合无限增长;
/// 100 条对日常问答足够,发给模型的上下文另有更小的窗口。
const _kMaxMessages = 100;

/// 每次请求携带的最近历史条数。带太多会让请求变大、响应变慢,
/// 20 条足够模型接住就近的上下文。
const _kHistoryWindow = 20;

const _kSystemPrompt = '你是 AllVideo 的内置 AI 助手,用中文简洁准确地回答用户的任何问题。';

enum _MsgState { done, typing, error }

/// 屏幕上的一条消息。比 [ChatMessage] 多一个 UI 状态:
/// typing 是「正在输入…」占位,error 是失败气泡。
/// 这两种都是临时态,只有 done 会落库。
class _Msg {
  _Msg({required this.role, required this.content, this.state = _MsgState.done});

  final String role;
  String content;
  _MsgState state;
}

class AiScreen extends StatefulWidget {
  const AiScreen({super.key});

  @override
  State<AiScreen> createState() => _AiScreenState();
}

class _AiScreenState extends State<AiScreen> {
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();

  /// 惰性初始化:第一次访问发生在首帧后的回调里,那时组件树已就绪,
  /// 避免在 initState 里查祖先。listen:false 不建依赖 ——
  /// AI 页只借道拿 Repository,片库变化不需要跟着重建。
  late final Repository _repository =
      LibraryState.of(context, listen: false).repository;

  bool _loading = true;

  /// 有请求在飞。等待期间禁用发送 / 清空 / 重试,防止并发请求把气泡顺序搅乱。
  bool _busy = false;

  String _endpoint = '';
  String _apiKey = '';
  LlmProtocol _protocol = LlmProtocol.auto;

  List<String> _models = const [];
  String _model = '';

  List<_Msg> _messages = [];

  @override
  void initState() {
    super.initState();
    // initState 里不能 await:kv 读取推迟到首帧之后,加载完成前 body 显示转圈。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _bootstrap();
    });
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------ 加载与配置

  Future<void> _bootstrap() async {
    final results = await Future.wait([
      _repository.getSetting(_kModelsKey), // 0
      _repository.getSetting(_kModelKey), // 1
      _repository.getSetting(_kMessagesKey), // 2
      _repository.getSetting('llm_model'), // 3
      _repository.getSetting('llm_endpoint'), // 4
      _repository.getSetting('llm_key'), // 5
      _repository.getSetting('llm_protocol'), // 6
    ]);
    if (!mounted) return;

    // 模型列表为空时用设置页的 llm_model 做种子(它自己还会回落编译内置值),
    // 保证第一次打开 AI 页就至少有一个可用模型。
    var models = _parseModels(results[0]);
    if (models.isEmpty) {
      final seed = (results[3] ?? '').trim();
      models = [seed.isNotEmpty ? seed : LlmDefaults.model];
      await _repository.setSetting(_kModelsKey, jsonEncode(models));
      if (!mounted) return;
    }

    final endpoint = (results[4] ?? '').trim();
    final key = (results[5] ?? '').trim();
    final savedModel = (results[1] ?? '').trim();

    setState(() {
      _models = models;
      // kv 里存的模型可能已被删掉,不在列表里就退回第一个
      _model = models.contains(savedModel) ? savedModel : models.first;
      _messages = _parseMessages(results[2]);
      _endpoint = endpoint.isNotEmpty ? endpoint : LlmDefaults.endpoint;
      _apiKey = key.isNotEmpty ? key : LlmDefaults.apiKey;
      _protocol = LlmMapper.parseProtocol(results[6]);
      _loading = false;
    });
    _scrollToBottom();
  }

  /// endpoint / key / protocol 以设置页的 llm_* kv 为准,空则回落编译内置值。
  /// 每次发送前都重读一遍:外壳是 IndexedStack,本页常驻内存,
  /// 用户完全可能中途去「设置 → 大模型映射」改了配置再回来发问。
  Future<void> _readConfig() async {
    final results = await Future.wait([
      _repository.getSetting('llm_endpoint'),
      _repository.getSetting('llm_key'),
      _repository.getSetting('llm_protocol'),
    ]);
    if (!mounted) return;
    final endpoint = (results[0] ?? '').trim();
    final key = (results[1] ?? '').trim();
    setState(() {
      _endpoint = endpoint.isNotEmpty ? endpoint : LlmDefaults.endpoint;
      _apiKey = key.isNotEmpty ? key : LlmDefaults.apiKey;
      _protocol = LlmMapper.parseProtocol(results[2]);
    });
  }

  /// 模型列表 JSON 解析。脏数据一律当空处理,宁可重建也不能让页面崩掉。
  static List<String> _parseModels(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final out = <String>[];
      for (final e in decoded) {
        final s = e.toString().trim();
        // 去重:重名模型在 chips 里没法区分选中态
        if (s.isNotEmpty && !out.contains(s)) out.add(s);
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static List<_Msg> _parseMessages(String? raw) {
    if (raw == null || raw.trim().isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      final out = <_Msg>[];
      for (final e in decoded) {
        // 复用 ChatMessage.fromJson 的容错逻辑,元素形状不对也能兜住
        final m = ChatMessage.fromJson(e);
        if (m.content.trim().isEmpty) continue;
        // 界面只有 user / assistant 两种气泡,其他角色一律按 assistant 渲染
        out.add(_Msg(role: m.role == 'user' ? 'user' : 'assistant', content: m.content));
      }
      return out.length > _kMaxMessages ? out.sublist(out.length - _kMaxMessages) : out;
    } catch (_) {
      return [];
    }
  }

  // ------------------------------------------------------------ 发送流程

  Future<void> _send(String raw) async {
    final text = raw.trim();
    if (text.isEmpty || _busy || _loading) return;
    _input.clear();
    setState(() {
      // 旧的错误气泡随新一轮提问清掉,不让失败记录赖在屏幕上
      _messages.removeWhere((m) => m.state == _MsgState.error);
      _messages.add(_Msg(role: 'user', content: text));
      _busy = true;
    });
    _scrollToBottom();
    // user 消息先上屏并立刻落库:后面请求再慢、App 再崩,这半轮也丢不了
    await _persist();
    if (!mounted) return;
    await _requestReply();
  }

  /// 错误气泡上的「重试」:摘掉错误气泡,用同样的历史(结尾还是那条
  /// user 消息)原样再发一次。
  Future<void> _retry(_Msg err) async {
    if (_busy || _loading) return;
    setState(() {
      _messages.remove(err);
      _busy = true;
    });
    await _requestReply();
  }

  Future<void> _requestReply() async {
    final placeholder = _Msg(role: 'assistant', content: '', state: _MsgState.typing);
    setState(() => _messages.add(placeholder));
    _scrollToBottom();

    await _readConfig();
    if (!mounted) return;

    final done = _messages.where((m) => m.state == _MsgState.done).toList();
    final window =
        done.length > _kHistoryWindow ? done.sublist(done.length - _kHistoryWindow) : done;

    try {
      final reply = await LlmChat.send(
        endpoint: _endpoint,
        apiKey: _apiKey,
        model: _model,
        protocol: _protocol,
        system: _kSystemPrompt,
        messages: [for (final m in window) ChatMessage(role: m.role, content: m.content)],
      );
      if (!mounted) return;
      setState(() {
        placeholder.state = _MsgState.done;
        placeholder.content = reply;
        _busy = false;
      });
      _scrollToBottom();
      await _persist();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        placeholder.state = _MsgState.error;
        placeholder.content = _errorText(e);
        _busy = false;
      });
      _scrollToBottom();
    }
  }

  /// 异常 toString 自带「HttpException: 」这类前缀,用户只需要看人话部分。
  String _errorText(Object e) {
    if (e is HttpException) return e.message;
    if (e is FormatException) return e.message;
    return e.toString();
  }

  /// 落库聊天记录:只保留 done 消息,超出上限先丢最旧,
  /// 并同步从屏幕上摘掉 —— 界面显示的和存下来的必须是同一份。
  Future<void> _persist() async {
    var done = _messages.where((m) => m.state == _MsgState.done).toList();
    if (done.length > _kMaxMessages) {
      done = done.sublist(done.length - _kMaxMessages);
      // _Msg 没有重写 ==,Set 按身份比较,正好用来标记「要留下的对象」
      final keep = done.toSet();
      setState(() {
        _messages.removeWhere((m) => m.state == _MsgState.done && !keep.contains(m));
      });
    }
    await _repository.setSetting(
      _kMessagesKey,
      jsonEncode([for (final m in done) {'role': m.role, 'content': m.content}]),
    );
  }

  // ------------------------------------------------------------ 模型管理

  Future<void> _selectModel(String m) async {
    if (m == _model) return;
    setState(() => _model = m);
    await _repository.setSetting(_kModelKey, m);
  }

  Future<void> _openModelManager() async {
    // 对话框里改的是草稿,点「保存」才写回 —— 取消不能留下半个改动
    final draft = List<String>.of(_models);
    final input = TextEditingController();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          void addModel() {
            final name = input.text.trim();
            input.clear();
            // 空名和重名直接忽略,列表尽量保持干净
            if (name.isEmpty || draft.contains(name)) return;
            setDialogState(() => draft.add(name));
          }

          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
            backgroundColor: kElevatedSurfaceColor,
            title: const Text('管理模型'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: input,
                        style: const TextStyle(color: Colors.white, fontSize: 14),
                        decoration: const InputDecoration(isDense: true, hintText: '新模型名'),
                        onSubmitted: (_) => addModel(),
                      ),
                    ),
                    const SizedBox(width: 10),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 42),
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                      ),
                      onPressed: addModel,
                      child: const Text('添加'),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                // AlertDialog 把 content 放在高度无界的滚动区里,这里不能用 Flexible
                // (会触发 RenderFlex 无界断言);改用限高容器让列表区自己滚,
                // 模型少时只占需要的高度
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 240),
                  child: SingleChildScrollView(
                    child: Column(
                      children: [
                        for (final m in draft)
                          Row(
                            children: [
                              if (m == _model)
                                const Padding(
                                  padding: EdgeInsets.only(right: 6),
                                  child: Text('使用中',
                                      style: TextStyle(color: _kAccentColor, fontSize: 11)),
                                ),
                              Expanded(
                                child: Text(
                                  m,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(color: Colors.white, fontSize: 14),
                                ),
                              ),
                              IconButton(
                                tooltip: '删除',
                                icon: const Icon(Icons.close, size: 18, color: Colors.white38),
                                // 至少留一个:只剩一条时删除置灰,模型列表不许删空
                                onPressed: draft.length > 1
                                    ? () => setDialogState(() => draft.remove(m))
                                    : null,
                              ),
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  '接口地址 / 密钥 / 协议请到 我的 → 大模型映射 修改',
                  style: TextStyle(color: Colors.white38, fontSize: 12, height: 1.5),
                ),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
              FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('保存')),
            ],
          );
        },
      ),
    );

    input.dispose();
    if (ok != true || !mounted) return;

    var fallback = false;
    setState(() {
      _models = draft;
      // 正在用的模型被删了就退回第一个
      if (!_models.contains(_model)) {
        _model = _models.first;
        fallback = true;
      }
    });
    await _repository.setSetting(_kModelsKey, jsonEncode(_models));
    if (fallback) await _repository.setSetting(_kModelKey, _model);
  }

  Future<void> _confirmClear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: const Text('清空对话?'),
        content: const Text('当前聊天记录会被删除,无法恢复。',
            style: TextStyle(color: Colors.white54, height: 1.6)),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFFF5C5C)),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _messages.clear());
    await _persist();
  }

  /// 新消息上屏后再滚到底。postFrame 保证布局完成才跳;
  /// 用 jumpTo 不用 animateTo —— 消息连着来时会打断动画,反而滚不到位。
  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  // ------------------------------------------------------------ UI

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('AI'),
        actions: [
          IconButton(
            tooltip: '清空对话',
            icon: const Icon(Icons.delete_outline),
            onPressed: (_loading || _busy || _messages.isEmpty) ? null : _confirmClear,
          ),
        ],
      ),
      body: Column(
        children: [
          // 模型切换条:加载完成前用等高占位,避免加载结束时整页跳一下
          if (_loading) const SizedBox(height: 46) else _modelBar(),
          Expanded(child: _chatArea()),
          _inputBar(),
        ],
      ),
    );
  }

  Widget _modelBar() {
    return SizedBox(
      height: 46,
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  for (final m in _models)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: _modelChip(m),
                    ),
                ],
              ),
            ),
          ),
          TextButton(
            onPressed: _openModelManager,
            child: const Text('管理',
                style: TextStyle(fontSize: 12.5, color: Color(0xFF86E086))),
          ),
          const SizedBox(width: 6),
        ],
      ),
    );
  }

  Widget _modelChip(String m) {
    final selected = m == _model;
    return ChoiceChip(
      label: Text(m),
      selected: selected,
      onSelected: (_) => _selectModel(m),
      showCheckmark: false,
      backgroundColor: kElevatedSurfaceColor,
      selectedColor: _kAccentColor.withValues(alpha: 0.18),
      side: BorderSide(
        color: selected ? _kAccentColor.withValues(alpha: 0.6) : Colors.transparent,
      ),
      labelStyle: TextStyle(
        fontSize: 12.5,
        color: selected ? const Color(0xFF86E086) : Colors.white54,
      ),
      padding: EdgeInsets.zero,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
  }

  Widget _chatArea() {
    if (_loading) {
      return const Center(
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2.5, color: _kAccentColor),
        ),
      );
    }
    if (_messages.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.forum_outlined, size: 56, color: Colors.white12),
            SizedBox(height: 14),
            Text('问问任何事',
                style: TextStyle(
                    color: Colors.white38, fontSize: 16, fontWeight: FontWeight.w600)),
            SizedBox(height: 6),
            Text('找片推荐、使用说明,或者随便聊聊',
                style: TextStyle(color: Colors.white24, fontSize: 12.5)),
          ],
        ),
      );
    }
    return ListView.builder(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 16),
      itemCount: _messages.length,
      itemBuilder: (context, i) => _bubble(_messages[i]),
    );
  }

  Widget _bubble(_Msg m) {
    switch (m.state) {
      case _MsgState.typing:
        return _frame(
          isUser: false,
          child: const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 13,
                height: 13,
                child: CircularProgressIndicator(strokeWidth: 2, color: _kAccentColor),
              ),
              SizedBox(width: 10),
              Text('正在输入…', style: TextStyle(color: Colors.white54, fontSize: 13.5)),
            ],
          ),
        );
      case _MsgState.error:
        return _frame(
          isUser: false,
          border: Border.all(color: _kErrorColor.withValues(alpha: 0.45)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(m.content,
                  style: const TextStyle(color: _kErrorColor, fontSize: 13.5, height: 1.5)),
              const SizedBox(height: 10),
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                  foregroundColor: _kErrorColor,
                  side: const BorderSide(color: _kErrorColor),
                  minimumSize: const Size(0, 30),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  textStyle: const TextStyle(fontSize: 12.5),
                ),
                onPressed: () => _retry(m),
                child: const Text('重试'),
              ),
            ],
          ),
        );
      case _MsgState.done:
        final isUser = m.role == 'user';
        return _frame(
          isUser: isUser,
          // 回复经常要复制出来用,SelectableText 比 Text 实用
          child: SelectableText(
            m.content,
            style: TextStyle(
              color: isUser ? Colors.black : Colors.white,
              fontSize: 14.5,
              height: 1.55,
            ),
          ),
        );
    }
  }

  /// 气泡外壳:user 靠右绿底黑字,assistant 靠左深灰底白字。
  Widget _frame({required bool isUser, required Widget child, BoxBorder? border}) {
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        // 宽度留出对侧空隙,长回复不要把边距顶死,也保留「谁在说话」的方位感
        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.8),
        margin: const EdgeInsets.symmetric(vertical: 5),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
        decoration: BoxDecoration(
          color: isUser ? _kAccentColor : kElevatedSurfaceColor,
          borderRadius: kCardRadius,
          border: border,
        ),
        child: child,
      ),
    );
  }

  Widget _inputBar() {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: kSurfaceColor,
        border: const Border(top: BorderSide(color: Colors.white10)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  controller: _input,
                  minLines: 1,
                  maxLines: 4,
                  // 动作键设成 send,物理键盘回车就会走 onSubmitted —— 回车=发送
                  textInputAction: TextInputAction.send,
                  onSubmitted: _send,
                  style: const TextStyle(color: Colors.white, fontSize: 14.5),
                  decoration: const InputDecoration(
                    isDense: true,
                    hintText: '问问任何事…',
                    hintStyle: TextStyle(color: Colors.white30, fontSize: 14),
                    contentPadding: EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              if (_busy)
                // 等待期间发送按钮换成小转圈:既是「禁用」也是一眼可见的进度提示。
                // 固定 48 宽和 IconButton 一致,切换时输入框不会横向跳
                const SizedBox(
                  width: 48,
                  height: 48,
                  child: Center(
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: _kAccentColor),
                    ),
                  ),
                )
              else
                // 只让按钮跟着输入内容重建,不为了变个颜色每敲一键重绘整页
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: _input,
                  builder: (context, value, _) {
                    final canSend = !_loading && value.text.trim().isNotEmpty;
                    return IconButton(
                      tooltip: '发送',
                      icon: Icon(Icons.send_rounded,
                          color: canSend ? _kAccentColor : Colors.white24),
                      onPressed: canSend ? () => _send(value.text) : null,
                    );
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }
}
