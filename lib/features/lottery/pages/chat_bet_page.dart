import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show ScrollCacheExtent, ScrollDirection;
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:go_router/go_router.dart';
import '../../../config/router/route_paths.dart';
import '../../../config/theme/app_colors.dart';
import '../../../core/network/api_exception.dart';
import '../../../core/network/session_store.dart';
import '../../../core/utils/request_id.dart';
import '../../../core/utils/submit_guard.dart';
import '../../../data/models/chat_message_model.dart';
import '../../../data/models/lottery_game_model.dart';
import '../../../data/repositories/providers.dart';
import '../../../shared/format/display_number.dart';
import '../../../shared/format/game_series.dart';
import '../../../shared/widgets/emulator_safe_dialog.dart';
import '../../../shared/widgets/emulator_safe_text_field.dart';
import '../../../shared/widgets/score_apply_sheet.dart';
import '../../../shared/widgets/page_app_bar.dart';
import '../../auth/providers/auth_session_provider.dart';
import '../utils/bet_receipt_format.dart';
import '../../../shared/widgets/app_back.dart';
import '../../room/pages/customer_service_page.dart';
import '../../wallet/pages/apply_records_page.dart';
import '../../wallet/pages/bet_records_page.dart';
import '../../wallet/pages/points_change_page.dart';
import '../../wallet/pages/welfare_report_page.dart';
import '../services/bet_executor.dart';
import '../services/chat_diag.dart';
import '../services/chat_push_cache.dart';
import '../services/chat_timeline_sorter.dart';
import '../providers/lottery_live_provider.dart';
import '../utils/chat_timeline.dart';
import '../utils/draw_history_rows.dart';
import '../utils/lottery_period_ui.dart';
import '../utils/bet_play_codec.dart';
import '../utils/bet_repeat_helper.dart';
import '../widgets/bet_action_menu_panel.dart';
import '../widgets/bet_confirm_dialog.dart';
import '../widgets/bet_input_bar.dart';
import '../widgets/bet_keypad_panel.dart';
import '../widgets/bet_slip_panel.dart';
import '../widgets/chat_message_item.dart';
import '../widgets/history_draw_panel.dart';
import '../widgets/live_period_widgets.dart';
import '../widgets/long_dragon_panel.dart';
import '../widgets/switch_game_dialog.dart';
import 'market_bet_page.dart';
import '../../../shared/widgets/app_page_loading.dart';

enum _BottomPanel { none, keypad, menu, quickBet }
enum _TopPanel { none, betSlip, longDragon }

/// 大厅 Overlay Offstage 可见性，供 ChatBetPage 在隐藏时收起盘口。
class ChatOverlayVisibility extends InheritedWidget {
  const ChatOverlayVisibility({
    super.key,
    required this.visible,
    required super.child,
  });

  final bool visible;

  static ChatOverlayVisibility? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<ChatOverlayVisibility>();
  }

  @override
  bool updateShouldNotify(ChatOverlayVisibility oldWidget) =>
      visible != oldWidget.visible;
}

class ChatBetPage extends ConsumerStatefulWidget {
  const ChatBetPage({
    super.key,
    required this.roomId,
    required this.gameId,
    this.onClose,
    this.onSwitchGame,
  });

  final String roomId;
  final String gameId;

  /// 非空时表示由大厅 Overlay 打开：关闭只卸 Overlay，不动路由/大厅。
  final VoidCallback? onClose;

  /// 大厅 Overlay 模式：切换彩种由大厅换页保活，不在本页改 gameId。
  final ValueChanged<String>? onSwitchGame;

  @override
  ConsumerState<ChatBetPage> createState() => _ChatBetPageState();
}

class _ChatBetPageState extends ConsumerState<ChatBetPage>
    with WidgetsBindingObserver {
  /// 短于这个时间的切后台不重拉。挂起超过这段，推送已经断了，回来用历史整页盖上。
  static const _backgroundReloadAfter = Duration(seconds: 30);
  final _messagesNotifier = _ChatListNotifier();
  final _betSlipsNotifier = ValueNotifier<List<BetSlipRow>>([]);
  final _betCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  late String _gameId;
  final _gameIdNotifier = ValueNotifier<String>('');
  final _messagesLoadingNotifier = ValueNotifier(false);
  _BottomPanel _panel = _BottomPanel.none;
  bool _overlayWasVisible = true;
  late final AppBackLayer _backLayer = AppBackLayer(_consumeBackStep, overlay: true);
  final _panelNotifier = ValueNotifier<_BottomPanel>(_BottomPanel.none);
  final _topPanelNotifier = ValueNotifier<_TopPanel>(_TopPanel.none);
  final _historyExpandedNotifier = ValueNotifier(false);
  /// 历史面板首次打开后保活，避免每次展开重建 EasyRefresh 卡顿。
  final _historyPanelMounted = ValueNotifier(false);
  final _historyLoadingNotifier = ValueNotifier(false);
  final _longDragonRowsNotifier = ValueNotifier<List<LongDragonRow>?>(null);
  final _longDragonLoadingNotifier = ValueNotifier(false);
  final _fabSelectedNotifier = ValueNotifier<int?>(null);
  final _marketReadyNotifier = ValueNotifier(false);
  final _dockPaddingNotifier = ValueNotifier(0.0);
  DateTime? _lastPanelToggleAt;
  final _chatHiddenNotifier = ValueNotifier(false);
  final _messageIds = <String>{};
  final _historyDisplayRowsNotifier = ValueNotifier<List<HistoryDrawRow>>(const []);
  final _betGuard = SubmitGuard(debounce: const Duration(milliseconds: 300));
  final _betBusy = ValueNotifier(false);
  /// 当前彩种聊天通道是否有可重复注单
  final _chatRepeatAvailable = ValueNotifier(false);
  final _walletGuard = SubmitGuard();
  bool _walletDialogOpen = false;
  bool _rebateDialogOpen = false;
  StreamSubscription<LotteryChatPush>? _chatPushSub;
  StreamSubscription<String>? _chatResyncSub;
  /// 本帧要并入列表的推送：每帧最多处理一次，只通知一次 _messagesNotifier。
  final List<ChatMessageModel> _pendingPushes = [];
  bool _frameFlushQueued = false;
  bool _fullSyncRequested = false;
  int _timelineSortGen = 0;
  bool _timelineSortBusy = false;
  bool _timelineSortAgain = false;
  bool _timelineSortForceScroll = false;
  bool _timelineSortSkipMerge = false;
  /// 自上次整表同步后 O(1) 追加的条数；到一定量且钉在底部时整表重算以回收被淘汰的旧消息。
  int _appendedSinceSync = 0;
  static const _appendTrimThreshold = 64;
  bool _loadingOlder = false;

  int _msgLoadGen = 0;
  Future<void>? _msgLoadInflight;
  int _longDragonLoadGen = 0;
  int _historyReadyGen = 0;
  String? _longDragonLoadedGameId;
  bool _pinnedToBottom = true;
  DateTime? _backgroundedAt;
  final _showJumpBottomNotifier = ValueNotifier(false);
  Timer? _draftSaveTimer;
  Timer? _historyRowsDebounce;
  DateTime? _overlayIgnoreDismissUntil;
  bool _disposed = false;
  int _chatSubGen = 0;
  String _accountId = '';
  String? _lastTimelineSig;
  bool _bottomJumpWait = false;
  bool _olderIdleWait = false;
  int _olderEmptyStreak = 0;
  /// 这次手势已经顶到头，或列表短到滑不上去。松手弹回底部也要补历史。
  bool _pulledOlder = false;
  List<ChatMessageModel>? _publishAfterScroll;
  bool _publishAfterScrollForce = false;
  bool _publishScrollWait = false;
  /// 只有手指把列表滑离底部之后，才允许往上补历史。键盘撑高列表不算。
  bool _historyScrollArmed = false;
  /// 这一下朝旧消息滑已经记过，松手后再滑才再记，避免一次手势连拉多页。
  bool _historyPullLatched = false;
  /// 藏在大厅后面时先记下整表刷新，露出来再做一次，避免四个聊天页同时重建。
  bool _resyncWhenShown = false;
  /// reverse 列表下标：stable key → itemBuilder 下标，插入新消息时复用已有格子。
  final _childIndexByKey = <String, int>{};

  void _onScrollChanged() {
    if (!_scrollCtrl.hasClients) return;
    final pinned = _scrollCtrl.offset <= 64;
    final wasPinned = _pinnedToBottom;
    _pinnedToBottom = pinned;
    final showJump = !pinned;
    if (_showJumpBottomNotifier.value != showJump) {
      _showJumpBottomNotifier.value = showJump;
    }
    if (pinned && !wasPinned && _appendedSinceSync >= _appendTrimThreshold) {
      _applyTimelineFromCache();
    }
    final pos = _scrollCtrl.position;
    // reverse 列表：pixels 增大（ScrollDirection.forward）才是往更早的消息。
    // reverse 方向是滑回最新。短列表拉不动也会回弹到底部，这一下仍要记上。
    if (pos.userScrollDirection == ScrollDirection.idle) {
      _historyPullLatched = false;
    } else if (pos.userScrollDirection == ScrollDirection.forward &&
        !_historyPullLatched) {
      final short = pos.maxScrollExtent < 200 ||
          pos.maxScrollExtent + 8 < pos.viewportDimension;
      final nearTop = pos.maxScrollExtent - pos.pixels < 160;
      if (!pinned || short) _historyScrollArmed = true;
      if (_historyScrollArmed && (nearTop || short)) {
        _pulledOlder = true;
        _historyPullLatched = true;
      }
    }
    _requestOlderPage(fromPull: _pulledOlder);
  }

  bool _onChatScrollNotification(ScrollNotification n) {
    if (n.depth != 0) return false;
    final m = n.metrics;
    final atOlderEnd = m.pixels >= m.maxScrollExtent - 160 ||
        m.maxScrollExtent < 200;
    if (n is OverscrollNotification && m.pixels >= m.maxScrollExtent - 1) {
      _historyScrollArmed = true;
      _pulledOlder = true;
    }
    if (n is ScrollEndNotification && atOlderEnd) {
      _historyScrollArmed = true;
      _pulledOlder = true;
      _requestOlderPage(fromPull: true);
    }
    return false;
  }

  /// 停在底部或还在滑时不拉历史。手指朝旧消息拉过之后，回弹到底部仍算这一次。
  void _requestOlderPage({bool fromPull = false}) {
    if (_disposed || !mounted || !_historyScrollArmed) return;
    if (_pinnedToBottom && !fromPull) return;
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final short = pos.maxScrollExtent < 200;
    if (!short && pos.maxScrollExtent - pos.pixels >= 160) return;
    if (pos.isScrollingNotifier.value) {
      if (!_olderIdleWait) {
        _olderIdleWait = true;
        pos.isScrollingNotifier.addListener(_onScrollIdleForOlder);
      }
      return;
    }
    _releaseOlderIdle();
    unawaited(_loadOlderPage());
  }

  void _releaseOlderIdle() {
    if (_olderIdleWait && _scrollCtrl.hasClients) {
      _scrollCtrl.position.isScrollingNotifier.removeListener(_onScrollIdleForOlder);
    }
    _olderIdleWait = false;
  }

  void _onScrollIdleForOlder() {
    if (_disposed || !mounted || !_scrollCtrl.hasClients) {
      _olderIdleWait = false;
      return;
    }
    if (_scrollCtrl.position.isScrollingNotifier.value) return;
    _releaseOlderIdle();
    _requestOlderPage(fromPull: _pulledOlder);
  }

  /// 顶部加载上一页（≤500 条总量）。列表 reverse 且锚在底部，older 加到高 index 一端，
  /// 已显示内容的偏移不变，不需要手动补偿滚动位置。
  Future<void> _loadOlderPage() async {
    if (_loadingOlder || _disposed || !mounted) return;
    final live = ref.read(roomLotteryLiveProvider(widget.roomId).notifier);
    final gameId = _gameId;
    if (!live.chatHistoryHasMore(gameId)) {
      ChatDiag.event('older-stop', {'game': gameId, 'reason': 'no-more'});
      return;
    }
    _loadingOlder = true;
    _pulledOlder = false;
    final started = DateTime.now();
    try {
      final added = await live.loadOlderChatMessages(gameId);
      ChatDiag.event('older', {
        'game': gameId,
        'added': added,
        'ms': DateTime.now().difference(started).inMilliseconds,
        'pinned': _pinnedToBottom,
        'armed': _historyScrollArmed,
      });
      if (_disposed || !mounted || gameId != _gameId) return;
      final more = live.chatHistoryHasMore(gameId);
      if (added > 0) {
        _olderEmptyStreak = 0;
        _lastTimelineSig = null;
        _syncMessagesFromCache();
      } else {
        _olderEmptyStreak++;
      }
      if (!more || _olderEmptyStreak >= 2) return;
      // 仍贴在顶部且已经停住才再补一页。滑动中或列表短就别连环加载。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_disposed || !mounted || !_scrollCtrl.hasClients) return;
        if (!_historyScrollArmed || _pinnedToBottom) return;
        final pos = _scrollCtrl.position;
        if (pos.isScrollingNotifier.value) return;
        final nearTop = pos.maxScrollExtent - pos.pixels < 160;
        if (nearTop) unawaited(_loadOlderPage());
      });
    } finally {
      _loadingOlder = false;
    }
  }

  /// 首页撑不满一屏时后台补一页，不要等用户滑动再加载。
  Future<void> _fillShortChatIfNeeded() async {
    if (_disposed || !mounted || _historyScrollArmed || !_pinnedToBottom) {
      return;
    }
    if (_loadingOlder || _messagesNotifier.value.length >= 16) return;
    final live = ref.read(roomLotteryLiveProvider(widget.roomId).notifier);
    final gameId = _gameId;
    if (!live.chatHistoryHasMore(gameId)) return;
    final added = await live.loadOlderChatMessages(gameId);
    if (_disposed || !mounted || gameId != _gameId || added <= 0) return;
    if (_historyScrollArmed && !_pinnedToBottom) return;
    _lastTimelineSig = null;
    _syncMessagesFromCache(forceScroll: _pinnedToBottom);
  }

  /// 已在底部不跳。手指还在滑或惯性未停时不 jump，避免和滚动抢位置。
  void _scrollToBottom({bool animated = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !mounted) return;
      _jumpToBottomIfPinned(animated: animated);
    });
  }

  /// 用户点右下角按钮：强制滚到底并重新钉住底部。
  void _forceScrollToBottom() {
    _pinnedToBottom = true;
    _showJumpBottomNotifier.value = false;
    if (!_scrollCtrl.hasClients) return;
    _scrollCtrl.animateTo(
      0,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
  }

  void _jumpToBottomIfPinned({bool animated = false}) {
    if (_disposed || !mounted || !_scrollCtrl.hasClients) return;
    if (!_pinnedToBottom) return;
    if (_scrollCtrl.offset <= 1) return;
    if (_scrollCtrl.position.isScrollingNotifier.value) {
      if (_bottomJumpWait) return;
      _bottomJumpWait = true;
      _scrollCtrl.position.isScrollingNotifier.addListener(_onScrollIdleForBottom);
      return;
    }
    if (animated) {
      _scrollCtrl.animateTo(
        0,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    } else {
      _scrollCtrl.jumpTo(0);
    }
  }

  void _onScrollIdleForBottom() {
    if (_disposed || !mounted || !_scrollCtrl.hasClients) {
      _bottomJumpWait = false;
      return;
    }
    if (_scrollCtrl.position.isScrollingNotifier.value) return;
    _scrollCtrl.position.isScrollingNotifier.removeListener(_onScrollIdleForBottom);
    _bottomJumpWait = false;
    _jumpToBottomIfPinned();
  }

  /// 记正序下标：尾部追加只需写新增项，不用整表重算；reverse 下标在查询时换算。
  void _rebuildChildIndex(List<ChatMessageModel> messages) {
    _childIndexByKey.clear();
    for (var i = 0; i < messages.length; i++) {
      _childIndexByKey[stableChatItemKey(messages[i])] = i;
    }
  }

  int? _findChildIndex(Key key) {
    if (key is! ValueKey<String>) return null;
    final forward = _childIndexByKey[key.value];
    if (forward == null) return null;
    return _messagesNotifier.value.length - 1 - forward;
  }

  /// 长度 + 队尾 + 缓存版本号：缓存里任何内容变化版本都会递增，不再拼整表字符串。
  String _timelineSig(List<ChatMessageModel> messages) {
    if (messages.isEmpty) return '';
    final last = messages.last;
    final version =
        ChatPushCache.instance.timelineVersion(widget.roomId, _gameId);
    return '${messages.length}|${last.id}|${last.content.length}|$version';
  }

  void _setMessages(List<ChatMessageModel> messages) {
    final prev = _messagesNotifier.value;
    if (messages.length == prev.length) {
      var same = true;
      for (var i = 0; i < messages.length; i++) {
        final a = messages[i];
        final b = prev[i];
        if (a.id != b.id ||
            a.content != b.content ||
            a.issueNo != b.issueNo ||
            a.avatarUrl != b.avatarUrl ||
            !listEquals(a.drawRanks, b.drawRanks)) {
          same = false;
          break;
        }
      }
      if (same && _messageIds.length == messages.length) return;
    }
    _messageIds
      ..clear()
      ..addAll(messages.map((m) => m.id));
    _rebuildChildIndex(messages);
    _appendedSinceSync = 0;
    _messagesNotifier.value = messages;
  }

  /// 请求整表重算（卡片/回执升级/乐观消息等），合并进下一帧。
  void _applyTimelineFromCache() {
    if (_disposed || !mounted) return;
    _lastTimelineSig = null;
    _fullSyncRequested = true;
    _scheduleFrameFlush();
  }

  /// WS 推送入队，每帧最多处理一次。
  void _onChatPush(ChatMessageModel message) {
    if (_disposed || !mounted) return;
    _pendingPushes.add(message);
    // 后台没有帧时队列不能无限涨：太多就丢掉，改成帧到时整表重算。
    if (_pendingPushes.length > 600) {
      _pendingPushes.clear();
      _fullSyncRequested = true;
    }
    _scheduleFrameFlush();
  }

  void _scheduleFrameFlush() {
    if (_frameFlushQueued) return;
    _frameFlushQueued = true;
    // scheduleFrameCallback 会确保排一帧，并在该帧 build 之前执行，所以同帧就能上屏。
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _frameFlushQueued = false;
      _flushChatFrame();
    });
  }

  void _flushChatFrame() {
    if (_disposed || !mounted) return;
    final pushes = List<ChatMessageModel>.of(_pendingPushes);
    _pendingPushes.clear();
    var needFull = _fullSyncRequested;
    _fullSyncRequested = false;
    var appended = 0;
    var inserted = false;
    if (!needFull && pushes.isNotEmpty) {
      final items = _messagesNotifier.value;
      for (final m in pushes) {
        if (_sealLineHiddenNow(m)) continue;
        if (_messageIds.contains(m.id)) {
          // 已在列表：内容没变就忽略，变了（核对卡补名次等）整表重算
          final idx = _childIndexByKey[stableChatItemKey(m)];
          if (idx == null || idx >= items.length || items[idx].content != m.content) {
            needFull = true;
            break;
          }
          continue;
        }
        if (appendsAtTimelineTail(items, m)) {
          items.add(m);
          _messageIds.add(m.id);
          _childIndexByKey[stableChatItemKey(m)] = items.length - 1;
          appended++;
          continue;
        }
        // 封盘、开奖、核对卡就插在队尾附近，打开键盘时不再整表重排。
        final index = timelineNearTailIndex(items, m);
        if (index == null) {
          needFull = true;
          break;
        }
        items.insert(index, m);
        _messageIds.add(m.id);
        _rebuildChildIndex(items);
        inserted = true;
      }
      _appendedSinceSync += appended;
    }
    if (needFull) {
      _lastTimelineSig = null;
      _syncMessagesFromCache();
      return;
    }
    if (appended == 0 && !inserted) return;
    if (_pinnedToBottom && _appendedSinceSync >= _appendTrimThreshold) {
      // 回收缓存已淘汰的旧消息（离屏顶部，不影响当前位置）
      _lastTimelineSig = null;
      _syncMessagesFromCache();
      return;
    }
    _messagesNotifier.changed();
    if (_pinnedToBottom && appended > 0) _scrollToBottom();
  }

  void _syncMessagesFromCache({
    bool forceScroll = false,
    bool skipLiveMerge = false,
  }) {
    if (_disposed || !mounted) return;
    if (_timelineSortBusy) {
      _timelineSortAgain = true;
      _timelineSortSkipMerge = skipLiveMerge;
      if (forceScroll) _timelineSortForceScroll = true;
      ChatDiag.event('sync-queued', {'game': _gameId, 'force': forceScroll});
      return;
    }
    final peeked =
        ChatPushCache.instance.peekTimeline(widget.roomId, _gameId);
    final raw = peeked ??
        ChatPushCache.instance.messagesForGameTimeline(widget.roomId, _gameId);
    // 切彩种时禁止把上一彩种 live 封盘 merge 进来
    final extras =
        skipLiveMerge ? const <ChatMessageModel>[] : _liveSealExtras(raw);
    if (peeked != null && extras.isEmpty) {
      _publishTimeline(peeked, forceScroll: forceScroll);
      return;
    }
    final input = extras.isEmpty ? raw : <ChatMessageModel>[...raw, ...extras];
    if (input.length > ChatTimelineSorter.syncLimit &&
        _messagesNotifier.value.isEmpty) {
      final start = input.length - ChatTimelineSorter.syncLimit;
      _applyPublish(
        buildChatTimeline(
          input.sublist(start),
          gameId: _gameId,
          syntheticSeals: true,
        ),
        forceScroll: forceScroll,
      );
    }
    if (input.length <= ChatTimelineSorter.syncLimit) {
      _publishTimeline(
        buildChatTimeline(input, gameId: _gameId, syntheticSeals: true),
        forceScroll: forceScroll,
      );
      return;
    }
    final gen = ++_timelineSortGen;
    final gameId = _gameId;
    final structure =
        ChatPushCache.instance.structureVersion(widget.roomId, gameId);
    final appendedAtStart = _appendedSinceSync;
    _timelineSortBusy = true;
    _timelineSortAgain = false;
    _timelineSortSkipMerge = skipLiveMerge;
    _timelineSortForceScroll = forceScroll;
    unawaited(_finishTimelineSort(
      gen: gen,
      gameId: gameId,
      structure: structure,
      appendedAtStart: appendedAtStart,
      input: input,
      forceScroll: forceScroll,
    ));
  }

  Future<void> _finishTimelineSort({
    required int gen,
    required String gameId,
    required int structure,
    required int appendedAtStart,
    required List<ChatMessageModel> input,
    required bool forceScroll,
  }) async {
    List<ChatMessageModel> sorted;
    final started = DateTime.now();
    try {
      sorted = await ChatTimelineSorter.sort(input, gameId: gameId);
    } catch (_) {
      if (_disposed || !mounted || gen != _timelineSortGen || gameId != _gameId) {
        return;
      }
      sorted = buildChatTimeline(input, gameId: gameId, syntheticSeals: true);
    }
    if (_disposed || !mounted || gen != _timelineSortGen || gameId != _gameId) {
      return;
    }
    final structureNow =
        ChatPushCache.instance.structureVersion(widget.roomId, gameId);
    ChatDiag.event('sort', {
      'game': gameId,
      'n': input.length,
      'out': sorted.length,
      'ms': DateTime.now().difference(started).inMilliseconds,
      'stale': structureNow != structure || _timelineSortAgain,
    });
    final stale = structureNow != structure || _timelineSortAgain;
    final scroll = _timelineSortForceScroll || forceScroll;
    final skip = _timelineSortSkipMerge;
    _timelineSortBusy = false;
    _timelineSortAgain = false;
    _timelineSortForceScroll = false;
    if (stale) {
      _syncMessagesFromCache(forceScroll: scroll, skipLiveMerge: skip);
      return;
    }
    final list = List<ChatMessageModel>.of(sorted);
    if (_appendedSinceSync != appendedAtStart) {
      final seen = <String>{for (final m in list) m.id};
      for (final m in _messagesNotifier.value) {
        if (seen.contains(m.id)) continue;
        if (list.isNotEmpty && !appendsAtTimelineTail(list, m)) continue;
        list.add(m);
        seen.add(m.id);
      }
    }
    _publishTimeline(list, forceScroll: forceScroll);
  }

  void _publishTimeline(
    List<ChatMessageModel> merged, {
    required bool forceScroll,
  }) {
    if (_disposed || !mounted) return;
    final scrolling = _scrollCtrl.hasClients &&
        _scrollCtrl.position.isScrollingNotifier.value &&
        _messagesNotifier.value.isNotEmpty;
    if (scrolling) {
      _publishAfterScroll = merged;
      if (forceScroll) _publishAfterScrollForce = true;
      ChatDiag.event('publish-hold', {
        'game': _gameId,
        'n': merged.length,
        'force': forceScroll,
      });
      if (!_publishScrollWait) {
        _publishScrollWait = true;
        _scrollCtrl.position.isScrollingNotifier
            .addListener(_onScrollIdleForPublish);
      }
      return;
    }
    _applyPublish(merged, forceScroll: forceScroll);
  }

  void _onScrollIdleForPublish() {
    if (_disposed || !mounted) {
      _publishScrollWait = false;
      return;
    }
    if (_scrollCtrl.hasClients &&
        _scrollCtrl.position.isScrollingNotifier.value) {
      return;
    }
    if (_scrollCtrl.hasClients) {
      _scrollCtrl.position.isScrollingNotifier
          .removeListener(_onScrollIdleForPublish);
    }
    _publishScrollWait = false;
    final pending = _publishAfterScroll;
    _publishAfterScroll = null;
    final force = _publishAfterScrollForce;
    _publishAfterScrollForce = false;
    if (pending == null) return;
    _applyPublish(pending, forceScroll: force);
  }

  void _applyPublish(
    List<ChatMessageModel> merged, {
    required bool forceScroll,
  }) {
    if (_disposed || !mounted) return;
    final kept = _withBufferedCeremony(merged);
    final sig = _timelineSig(kept);
    if (sig == _lastTimelineSig) return;
    final prevTailId = _messagesNotifier.value.isNotEmpty
        ? _messagesNotifier.value.last.id
        : null;
    _lastTimelineSig = sig;
    ChatPushCache.instance.rememberTimeline(widget.roomId, _gameId, kept);
    final shown = _hideSealLineStillBetting(kept);
    ChatDiag.event('publish', {
      'game': _gameId,
      'n': kept.length,
      'shown': shown.length,
      'force': forceScroll,
      'pinned': _pinnedToBottom,
      'tail': _tailBrief(shown),
    });
    _setMessages(shown);
    final newTailId = shown.isNotEmpty ? shown.last.id : null;
    if (_pinnedToBottom && (forceScroll || newTailId != prevTailId)) {
      _scrollToBottom();
    }
  }

  /// 缓冲区里已有、这次快照漏掉的封盘预警和封盘线，按原相位插回去再记住。
  /// 否则下一次相同 key 的推送不会再进时间线，封盘线就一直缺。
  List<ChatMessageModel> _withBufferedCeremony(List<ChatMessageModel> merged) {
    final buffer =
        ChatPushCache.instance.bufferedForGame(widget.roomId, _gameId);
    if (buffer.isEmpty) return merged;
    final current = issueCompareKey(
      ref.read(roomLotteryLiveProvider(widget.roomId)).gameById(_gameId)?.currentIssue ??
          '',
    );
    final seen = <String>{for (final message in merged) message.id};
    var list = merged;
    for (final message in buffer) {
      if (message.type != ChatMessageType.system) continue;
      final content = message.content;
      final line = content.contains('封盘线') || content.contains('停止战斗');
      final warn = !line && content.contains('封盘');
      if (!line && !warn) continue;
      if (!_ceremonyIssueNear(current, issueCompareKey(message.issueNo ?? ''))) {
        continue;
      }
      if (!seen.add(message.id)) continue;
      if (identical(list, merged)) list = List<ChatMessageModel>.of(merged);
      final near = timelineNearTailIndex(list, message);
      var index = near ?? list.length;
      if (near == null) {
        while (index > 0 &&
            compareTimelineOrder(message, list[index - 1]) < 0) {
          index--;
        }
      }
      list.insert(index, message);
    }
    return list;
  }

  /// 只补当前期、上一期、刚滚到的下一期，不把更早的封盘塞回 500 条窗口。
  bool _ceremonyIssueNear(int current, int issue) {
    if (current <= 0 || issue <= 0) return false;
    var diff = (issue - current) % 10000;
    if (diff < 0) diff += 10000;
    return diff == 0 || diff == 1 || diff == 9999;
  }

  /// 倒计时还在走时，这一期的封盘线先不画。注单仍留在预警前面。
  bool _sealLineHiddenNow(ChatMessageModel message) {
    if (message.type != ChatMessageType.system) return false;
    if (!message.content.contains('封盘线') &&
        !message.content.contains('停止战斗')) {
      return false;
    }
    final issue = extractIssue(message);
    if (issue == null || issue.isEmpty) return false;
    final game =
        ref.read(roomLotteryLiveProvider(widget.roomId)).gameById(_gameId);
    if (game == null || game.currentIssue.trim().isEmpty) return false;
    final cmp = compareIssueNo(issue, game.currentIssue);
    if (cmp > 0) return true;
    if (cmp < 0) return false;
    return LotteryPeriodHelper.phaseOf(game) == LotteryDisplayPhase.betting &&
        LotteryPeriodHelper.bettingCountdownSeconds(game) > 0;
  }

  List<ChatMessageModel> _hideSealLineStillBetting(List<ChatMessageModel> list) {
    if (list.isEmpty) return list;
    var hidden = false;
    final kept = <ChatMessageModel>[];
    for (final message in list) {
      if (_sealLineHiddenNow(message)) {
        hidden = true;
        continue;
      }
      kept.add(message);
    }
    if (hidden) {
      ChatDiag.event('seal-hide', {
        'game': _gameId,
        'n': list.length - kept.length,
        'issue': ref
                .read(roomLotteryLiveProvider(widget.roomId))
                .gameById(_gameId)
                ?.currentIssue ??
            '',
      });
    }
    return hidden ? kept : list;
  }

  String _tailBrief(List<ChatMessageModel> list) {
    if (list.isEmpty) return '-';
    final start = list.length > 6 ? list.length - 6 : 0;
    final parts = <String>[];
    for (final message in list.skip(start)) {
      final issue = extractIssue(message) ?? '';
      final short = issue.length > 4 ? issue.substring(issue.length - 4) : issue;
      final kind = message.content.contains('封盘线') ||
              message.content.contains('停止战斗')
          ? 'line'
          : message.content.contains('距离封盘')
              ? 'warn'
              : message.type.name;
      parts.add('$kind:$short');
    }
    return parts.join('>');
  }

  List<ChatMessageModel> _liveSealExtras(List<ChatMessageModel> timeline) {
    var maxDrawKey = 0;
    final sealedInTimeline = <int>{};
    final warnInTimeline = <int>{};
    for (final m in timeline) {
      final issue = extractIssue(m);
      if (issue == null || issue.isEmpty) continue;
      final key = issueCompareKey(issue);
      if (key <= 0) continue;
      if (m.type == ChatMessageType.resultCard) {
        maxDrawKey = math.max(maxDrawKey, key);
      } else if (m.type == ChatMessageType.system) {
        if (m.content.contains('封盘线') || m.content.contains('停止战斗')) {
          sealedInTimeline.add(key);
        } else if (m.content.contains('封盘')) {
          warnInTimeline.add(key);
        }
      }
    }
    final game = ref.read(roomLotteryLiveProvider(widget.roomId)).gameById(_gameId);
    final currentKey = issueCompareKey(game?.currentIssue ?? '');
    final extras = <ChatMessageModel>[];
    for (final m in _messagesNotifier.value) {
      if (m.type != ChatMessageType.system) continue;
      final issue = extractIssue(m);
      if (issue == null || issue.isEmpty) continue;
      final key = issueCompareKey(issue);
      if (key <= 0 || key != currentKey || key <= maxDrawKey) continue;
      final isLine =
          m.content.contains('封盘线') || m.content.contains('停止战斗');
      final isWarn = m.content.contains('封盘');
      if (isLine && !sealedInTimeline.contains(key)) {
        extras.add(m);
        sealedInTimeline.add(key);
      } else if (!isLine && isWarn && !warnInTimeline.contains(key)) {
        extras.add(m);
        warnInTimeline.add(key);
      }
    }
    return extras;
  }

  /// 写入缓存后统一走时间线，避免只 append 导致期序乱。
  void _publishChatMessage(ChatMessageModel message, {required String dedupeKey}) {
    ChatPushCache.instance.pushOnce(
      roomId: widget.roomId,
      dedupeKey: dedupeKey,
      gameId: _gameId,
      message: message,
    );
    // 指令和确认卡、以及随后的 WS 回声，合并成一次时间线刷新。
    _applyTimelineFromCache();
  }

  void _syncDockLayout() {
    if (!mounted) return;
    final nextPad = _dockBottomPadding(_panel);
    if (_dockPaddingNotifier.value != nextPad) {
      _dockPaddingNotifier.value = nextPad;
    }
    final hidden =
        _panel == _BottomPanel.quickBet && _marketReadyNotifier.value;
    if (_chatHiddenNotifier.value != hidden) {
      _chatHiddenNotifier.value = hidden;
    }
  }

  bool _acceptPanelToggle() {
    final now = DateTime.now();
    final last = _lastPanelToggleAt;
    if (last != null && now.difference(last).inMilliseconds < 120) {
      return false;
    }
    _lastPanelToggleAt = now;
    return true;
  }

  void _dismissTopPanel() {
    if (_topPanelNotifier.value != _TopPanel.none) {
      _topPanelNotifier.value = _TopPanel.none;
    }
  }

  void _markOverlayOpened() {
    // 忽略同一手指抬起落到遮罩上；遮罩立即显示，不人为卡顿
    _overlayIgnoreDismissUntil =
        DateTime.now().add(const Duration(milliseconds: 200));
  }

  void _dismissOverlays() {
    final until = _overlayIgnoreDismissUntil;
    if (until != null && DateTime.now().isBefore(until)) return;
    // 历史下拉只由顶栏球号行再点一次关闭，点聊天/输入不关
    _dismissTopPanel();
  }

  void _toggleHistoryPanel() {
    if (_historyExpandedNotifier.value) {
      _historyExpandedNotifier.value = false;
      return;
    }
    // 按下即展开：先灌缓存再翻状态，网络刷新丢到帧后
    if (_topPanelNotifier.value != _TopPanel.none) {
      _topPanelNotifier.value = _TopPanel.none;
    }
    _refreshHistoryRows();
    if (!_historyPanelMounted.value) {
      _historyPanelMounted.value = true;
    }
    _historyExpandedNotifier.value = true;
    _markOverlayOpened();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !mounted || !_historyExpandedNotifier.value) return;
      unawaited(_ensureHistoryPanelReady());
    });
  }

  /// 首帧挂载后才能读 MediaQuery（initState 里调用会崩）。
  void _scheduleDockLayoutSync() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncDockLayout();
    });
  }

  void _setPanel(_BottomPanel panel) {
    if (_panel == panel) return;
    _panel = panel;
    _panelNotifier.value = panel;
    if (panel == _BottomPanel.quickBet && !_marketReadyNotifier.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _marketReadyNotifier.value = true;
          _syncDockLayout();
        }
      });
    } else if (panel != _BottomPanel.quickBet) {
      _marketReadyNotifier.value = false;
    }
    _syncDockLayout();
  }

  double _betInputBarHeight() => 10.h + 44.h + 10.h;

  double _maxBottomPanelHeight() {
    final keypadH = BetKeypadPanel.heightFor(canada: GameSeries.isPc28(_gameId));
    final menuH = BetActionMenuPanel.panelHeight(context);
    return keypadH > menuH ? keypadH : menuH;
  }

  double _dockBottomPadding(_BottomPanel panel) {
    final bottomSafe = MediaQuery.viewPaddingOf(context).bottom;
    final inputH = _betInputBarHeight();
    const extra = 12.0;
    if (panel == _BottomPanel.keypad || panel == _BottomPanel.menu) {
      return inputH + _maxBottomPanelHeight() + bottomSafe + extra;
    }
    return inputH + bottomSafe + extra;
  }

  String? _pendingLocalBetId;

  String _publishOptimisticBet(String command) {
    final user = ref.read(authSessionProvider).user;
    final sender =
        (user?.nickname.isNotEmpty == true) ? user!.nickname : '我';
    final issue = ref
            .read(roomLotteryLiveProvider(widget.roomId))
            .gameById(_gameId)
            ?.currentIssue ??
        '';
    final id = 'local-bet-$_gameId-${DateTime.now().microsecondsSinceEpoch}';
    _pendingLocalBetId = id;
    _publishChatMessage(
      ChatMessageModel(
        id: id,
        sender: sender,
        content: command,
        time: TimeOfDay.now().format(context),
        issueNo: issue.isNotEmpty ? issue : null,
        isSelf: true,
        avatarUrl: user?.avatarUrl,
        accountId: user?.id,
      ),
      dedupeKey: id,
    );
    return id;
  }

  void _dropOptimisticBet(String localId) {
    if (_pendingLocalBetId == localId) _pendingLocalBetId = null;
    ChatPushCache.instance.dropMessage(
      roomId: widget.roomId,
      gameId: _gameId,
      dedupeKey: localId,
    );
    _applyTimelineFromCache();
  }

  void _completeOptimisticBet(String localId, String command, List<String> orderIds) {
    if (_pendingLocalBetId == localId) _pendingLocalBetId = null;
    if (localId.isEmpty) {
      _appendLocalMessage(command, orderIds: orderIds);
      return;
    }
    if (orderIds.isNotEmpty) {
      ChatPushCache.instance.adoptLocalBet(
        roomId: widget.roomId,
        gameId: _gameId,
        localId: localId,
        orderId: orderIds.first,
      );
      _applyTimelineFromCache();
    }
    // 机器人回执等房间 WS 的 BET_RECEIPT / CHAT，不再本地生成
  }

  void _appendLocalMessage(String command, {List<String> orderIds = const []}) {
    final user = ref.read(authSessionProvider).user;
    final sender =
        (user?.nickname.isNotEmpty == true) ? user!.nickname : '我';
    final issue = ref
            .read(roomLotteryLiveProvider(widget.roomId))
            .gameById(_gameId)
            ?.currentIssue ??
        '';
    final id = orderIds.isNotEmpty
        ? 'bet-chat-$_gameId-${orderIds.first}'
        : 'bet-chat-$_gameId-${DateTime.now().millisecondsSinceEpoch}';
    final message = ChatMessageModel(
      id: id,
      sender: sender,
      content: command,
      time: TimeOfDay.now().format(context),
      issueNo: issue.isNotEmpty ? issue : null,
      isSelf: true,
      avatarUrl: user?.avatarUrl,
      accountId: user?.id,
    );
    _publishChatMessage(message, dedupeKey: id);
  }

  void _appendLocalReceipt(
    String command, {
    List<String> orderIds = const [],
    String? sender,
    String? issue,
    String? time,
  }) {
    final user = ref.read(authSessionProvider).user;
    final mention = sender ??
        ((user?.nickname.isNotEmpty == true) ? user!.nickname : '我');
    final issueNo = issue ??
        (ref
                .read(roomLotteryLiveProvider(widget.roomId))
                .gameById(_gameId)
                ?.currentIssue ??
            '');
    final stamp = time ?? TimeOfDay.now().format(context);
    final receiptId = orderIds.isNotEmpty
        ? 'bet-receipt-$_gameId-${orderIds.first}'
        : 'bet-receipt-$_gameId-${DateTime.now().millisecondsSinceEpoch}';
    final isCancel = command.trim() == '取消';
    final receipt = ChatMessageModel(
      id: receiptId,
      sender: '机器人',
      content: isCancel
          ? _cancelSuccessText(mention: mention, issue: issueNo)
          : formatBetReceiptText(
              mention: mention,
              issue: issueNo,
              fallbackContent: command,
            ),
      time: stamp,
      type: ChatMessageType.betReceipt,
      issueNo: issueNo.isNotEmpty ? issueNo : null,
    );
    _publishChatMessage(receipt, dedupeKey: receipt.id);
  }

  String _cancelSuccessText({required String mention, required String issue}) {
    return _cancelNoticeText(mention: mention, issue: issue, amount: '', detail: '');
  }

  /// 房间里的取消卡：跟在已有注单后面，不再插一条会排到下注前面的「取消」。
  void _publishCancelNotices(List<BetSlipRow> rows) {
    final user = ref.read(authSessionProvider).user;
    final mention =
        (user?.nickname.isNotEmpty == true) ? user!.nickname : '我';
    for (final row in rows) {
      final issue = row.issue.trim();
      final orderId = row.orderId?.trim() ?? '';
      final id = orderId.isNotEmpty
          ? 'bet-cancel-$_gameId-$orderId'
          : 'bet-cancel-$_gameId-${issue.isEmpty ? 'x' : issue}-${DateTime.now().microsecondsSinceEpoch}';
      _publishChatMessage(
        ChatMessageModel(
          id: id,
          sender: '机器人',
          content: _cancelNoticeText(
            mention: mention,
            issue: issue,
            amount: row.amount,
            detail: row.detail,
          ),
          time: _hhmm(),
          type: ChatMessageType.betReceipt,
          issueNo: issue.isNotEmpty ? issue : null,
          seq: _tailChatSeq(),
        ),
        dedupeKey: id,
      );
    }
  }

  String _cancelNoticeText({
    required String mention,
    required String issue,
    required String amount,
    required String detail,
  }) {
    final lines = <String>[];
    final name = mention.trim();
    if (name.isNotEmpty && name != '机器人') lines.add('@$name');
    final iss = issue.trim();
    lines.add(iss.isEmpty ? '取消成功' : '$iss期取消成功');
    final amt = amount.trim();
    if (amt.isNotEmpty && amt != '—') lines.add('总金额:$amt');
    final extra = detail.trim();
    if (extra.isNotEmpty && extra != amt && !extra.contains('期取消成功')) {
      lines.add(extra);
    }
    return lines.join('\n');
  }

  int _tailChatSeq() {
    var maxSeq = 0;
    for (final m
        in ChatPushCache.instance.bufferedForGame(widget.roomId, _gameId)) {
      if (m.seq > maxSeq) maxSeq = m.seq;
    }
    return maxSeq + 1;
  }

  String _hhmm() {
    final n = DateTime.now();
    return '${n.hour.toString().padLeft(2, '0')}:${n.minute.toString().padLeft(2, '0')}';
  }

  void _appendBetSlip(String command, {List<String> orderIds = const []}) {
    final issue = ref
            .read(roomLotteryLiveProvider(widget.roomId))
            .gameById(_gameId)
            ?.currentIssue ??
        '-';
    final canCancel = _canCancelBetsNow();
    final detail = command.trim();
    final amount = betSlipTotalFromText(detail) ??
        _guessBetAmountText(detail) ??
        '—';
    final rows = <BetSlipRow>[];
    if (orderIds.isEmpty) {
      rows.add(BetSlipRow(
        issue: issue,
        amount: amount,
        detail: detail,
        canCancel: canCancel,
      ));
    } else {
      for (final id in orderIds) {
        rows.add(BetSlipRow(
          issue: issue,
          amount: amount,
          detail: detail,
          orderId: id,
          canCancel: canCancel,
        ));
      }
    }
    _betSlipsNotifier.value = [
      ...rows,
      ..._betSlipsNotifier.value,
    ];
  }

  bool _canCancelBetsNow() {
    final game = ref
        .read(roomLotteryLiveProvider(widget.roomId).notifier)
        .displayGameFor(_gameId);
    if (game == null) return false;
    return LotteryPeriodHelper.canBetNow(game);
  }

  Future<void> _cancelCurrentIssueBets() async {
    if (!ref.read(authSessionProvider).canPlaceBet) return;
    final game = ref
        .read(roomLotteryLiveProvider(widget.roomId).notifier)
        .displayGameFor(_gameId);
    if (game == null) {
      AppToast.info('彩种信息加载中');
      return;
    }
    if (!LotteryPeriodHelper.canBetNow(game)) {
      AppToast.info('已封盘，不能取消');
      return;
    }
    final issueNo = game.currentIssue;
    if (issueNo.isEmpty) {
      AppToast.info('期号无效');
      return;
    }
    if (_betGuard.isBusy) return;
    try {
      final cancelled = await _betGuard.run((requestId) async {
        return ref.read(lotteryRepositoryProvider).cancelIssueBets(
              gameId: _gameId,
              issueNo: issueNo,
              requestId: requestId,
            );
      });
      if (!mounted) return;
      unawaited(
        ref.read(roomLotteryLiveProvider(widget.roomId).notifier).refreshWallet(),
      );
      final pending = _betSlipsNotifier.value
          .where((r) => r.issue == issueNo)
          .toList();
      _betSlipsNotifier.value = _betSlipsNotifier.value
          .where((r) => r.issue != issueNo)
          .toList();
      _clearBetText();
      if ((cancelled ?? 0) <= 0) {
        AppToast.info('当前期暂无可取消注单');
        return;
      }
      _publishCancelNotices(
        pending.isEmpty
            ? [BetSlipRow(issue: issueNo, amount: '—')]
            : pending,
      );
      AppToast.success('已取消 $cancelled 笔注单');
    } catch (e) {
      AppToast.error(e.toString());
    }
  }

  Future<void> _cancelBetSlipRow(int index) async {
    if (!ref.read(authSessionProvider).canPlaceBet) return;
    final rows = _betSlipsNotifier.value;
    if (index < 0 || index >= rows.length) return;
    final row = rows[index];
    if (!row.canCancel) {
      AppToast.info('已封盘，不能取消');
      return;
    }
    final orderId = row.orderId;
    if (orderId == null || orderId.isEmpty) {
      await _cancelCurrentIssueBets();
      return;
    }
    if (_betGuard.isBusy) return;
    try {
      final done = await _betGuard.run((requestId) async {
        await ref.read(lotteryRepositoryProvider).cancelBetOrder(
              orderId: orderId,
              requestId: requestId,
            );
        return true;
      });
      if (done != true || !mounted) return;
      unawaited(
        ref.read(roomLotteryLiveProvider(widget.roomId).notifier).refreshWallet(),
      );
      final next = List<BetSlipRow>.from(rows)..removeAt(index);
      _betSlipsNotifier.value = next;
      _publishCancelNotices([row]);
      AppToast.success('已取消注单');
    } catch (e) {
      AppToast.error(e.toString());
    }
  }

  void _rememberSuccessfulBet(String command) {
    unawaited(() async {
      await BetRepeatStore.save(
        roomId: widget.roomId,
        gameId: _gameId,
        accountId: _accountId,
        channel: BetRepeatChannel.chat,
        command: command,
      );
      await _refreshChatRepeatAvailable();
    }());
  }

  Future<void> _refreshChatRepeatAvailable() async {
    final ok = await BetRepeatStore.has(
      roomId: widget.roomId,
      gameId: _gameId,
      accountId: _accountId,
      channel: BetRepeatChannel.chat,
    );
    if (!mounted) return;
    _chatRepeatAvailable.value = ok;
  }

  void _scheduleBetDraftSave() {
    _draftSaveTimer?.cancel();
    _draftSaveTimer = Timer(const Duration(milliseconds: 400), () {
      if (!mounted) return;
      unawaited(
        BetDraftStore.save(
          roomId: widget.roomId,
          gameId: _gameId,
          accountId: _accountId,
          draft: _betCtrl.text,
        ),
      );
    });
  }

  Future<void> _restoreBetDraft() async {
    final draft = await BetDraftStore.read(
      roomId: widget.roomId,
      gameId: _gameId,
      accountId: _accountId,
    );
    if (!mounted || draft == null || draft.isEmpty) return;
    _betCtrl.value = TextEditingValue(
      text: draft,
      selection: TextSelection.collapsed(offset: draft.length),
    );
  }

  Future<void> _restoreBetSlipsFromServer() async {
    final game =
        ref.read(roomLotteryLiveProvider(widget.roomId)).gameById(_gameId);
    if (game == null) return;
    final issue = game.currentIssue;
    if (issue.isEmpty) return;
    try {
      final data = await ref.read(walletRepositoryProvider).getBets(
            issueNo: issue,
            pageSize: 100,
          );
      final raw = data['rows'];
      if (raw is! List || !mounted) return;
      final canCancel = _canCancelBetsNow();
      final slips = <BetSlipRow>[];
      for (final item in raw.whereType<Map>()) {
        final row = Map<String, dynamic>.from(item);
        if ('${row['status'] ?? ''}' != 'PENDING') continue;
        final gameType = '${row['gameType'] ?? row['game_type'] ?? ''}';
        if (gameType != _gameId) continue;
        final orderIssue = '${row['issueNo'] ?? row['issue_no'] ?? ''}';
        if (orderIssue != issue) continue;
        final orderId = '${row['orderId'] ?? row['order_id'] ?? ''}';
        final content = '${row['content'] ?? ''}'.trim();
        final playName =
            '${row['playName'] ?? row['play_name'] ?? row['playCode'] ?? ''}';
        final amountRaw = row['amount'] ?? row['totalAmount'];
        final label = content.isNotEmpty
            ? content
            : (playName.isNotEmpty ? '$playName/$amountRaw' : '$amountRaw');
        final totalRaw = amountRaw ?? row['totalAmount'] ?? row['total_amount'];
        final total = totalRaw != null && '${totalRaw}'.trim().isNotEmpty
            ? '${totalRaw}'.trim()
            : (betSlipTotalFromText(label) ?? '—');
        slips.add(
          BetSlipRow(
            issue: issue,
            amount: total,
            detail: label,
            orderId: orderId.isNotEmpty ? orderId : null,
            canCancel: canCancel,
          ),
        );
      }
      if (slips.isNotEmpty) {
        _betSlipsNotifier.value = slips.reversed.toList();
      }
    } catch (_) {}
  }

  Future<void> _repeatLastBet() async {
    final command = await BetRepeatStore.read(
      roomId: widget.roomId,
      gameId: _gameId,
      accountId: _accountId,
      channel: BetRepeatChannel.chat,
    );
    if (!mounted) return;
    if (command == null || command.isEmpty) {
      AppToast.info('暂无可重复注单');
      _chatRepeatAvailable.value = false;
      return;
    }
    final current = _betCtrl.text.trim();
    if (current.isNotEmpty && current != command) {
      final overwrite = await showEmulatorSafeDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('覆盖当前输入？'),
          content: Text('用上一笔「$command」覆盖输入框'),
          actions: [
            TextButton(onPressed: safeDialogPop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: safeDialogPop(ctx, true), child: const Text('覆盖')),
          ],
        ),
      );
      if (overwrite != true || !mounted) return;
    }
    _betCtrl.value = TextEditingValue(
      text: command,
      selection: TextSelection.collapsed(offset: command.length),
    );
    unawaited(
      BetDraftStore.save(
        roomId: widget.roomId,
        gameId: _gameId,
        accountId: _accountId,
        draft: command,
      ),
    );
  }

  void _hydrateMessagesFromCacheIfReady() {
    _messagesLoadingNotifier.value = false;
    final cache = ChatPushCache.instance;
    final live = ref.read(roomLotteryLiveProvider(widget.roomId).notifier);
    final hasBuffered =
        cache.bufferedForGame(widget.roomId, _gameId).isNotEmpty ||
        cache.hasDrawsForGame(widget.roomId, _gameId) ||
        live.isChatTimelineWarm(_gameId);
    if (!hasBuffered) return;
    _lastTimelineSig = null;
    _syncMessagesFromCache(forceScroll: true);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _accountId = ref.read(authSessionProvider).user?.id ?? '';
    _scrollCtrl.addListener(_onScrollChanged);
    _betCtrl.addListener(_scheduleBetDraftSave);
    _gameId = widget.gameId;
    _gameIdNotifier.value = widget.gameId;
    ChatDiag.startFrames();
    ChatDiag.event('chat-open', {'game': _gameId, 'room': widget.roomId});
    // 竞品路径：首帧绝不转圈；内存有货立刻画。
    _messagesLoadingNotifier.value = false;
    _hydrateMessagesFromCacheIfReady();
    _scheduleDockLayoutSync();
    unawaited(_refreshChatRepeatAvailable());
    final subGen = ++_chatSubGen;
    Future.microtask(() async {
      if (_disposed || subGen != _chatSubGen) return;
      final live = ref.read(roomLotteryLiveProvider(widget.roomId).notifier);
      // 磁盘缓冲先上屏，不等人房间全彩种预载。
      await live.ensureChatBufferLoaded();
      if (_disposed || subGen != _chatSubGen) return;
      _messagesLoadingNotifier.value = false;
      _hydrateMessagesFromCacheIfReady();

      // 房间态 / 全彩种预拉全部后台，不挡首屏。
      unawaited(live.ensureLoaded());
      unawaited(live.ensureDrawHistoryPreloaded());
      unawaited(live.refreshWallet());

      if (_disposed || subGen != _chatSubGen) return;
      _chatPushSub?.cancel();
      _chatPushSub = live.chatPushes.listen((push) {
        if (_disposed || !mounted || push.gameId != _gameId) return;
        _onChatPush(push.message);
      });
      _chatResyncSub?.cancel();
      _chatResyncSub = live.chatResyncs.listen((gameId) {
        if (_disposed || !mounted) return;
        if (gameId == '*' || gameId == _gameId) {
          if (!_overlayWasVisible) {
            _resyncWhenShown = true;
            return;
          }
          _applyTimelineFromCache();
        }
      });
      if (_disposed || subGen != _chatSubGen) {
        _chatPushSub?.cancel();
        _chatPushSub = null;
        _chatResyncSub?.cancel();
        _chatResyncSub = null;
        return;
      }
      // 当前彩种后台核对，永不盖转圈。
      unawaited(
        _loadMessages(showLoadingOverlay: false, silent: true),
      );
      unawaited(_restoreBetDraft());
      unawaited(_restoreBetSlipsFromServer());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncDockLayout();
    final visible = ChatOverlayVisibility.maybeOf(context)?.visible ?? true;
    _syncBackLayer(visible);
    final becameVisible = visible && !_overlayWasVisible;
    if (_overlayWasVisible && !visible) {
      if (_panel != _BottomPanel.none) {
        _setPanel(_BottomPanel.none);
      }
      _topPanelNotifier.value = _TopPanel.none;
      _historyExpandedNotifier.value = false;
      _fabSelectedNotifier.value = null;
    }
    _overlayWasVisible = visible;
    if (becameVisible && _resyncWhenShown) {
      _resyncWhenShown = false;
      _lastTimelineSig = null;
      _syncMessagesFromCache(forceScroll: _pinnedToBottom);
    }
  }

  @override
  void didUpdateWidget(covariant ChatBetPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.gameId != widget.gameId && widget.gameId != _gameId) {
      _switchToGame(widget.gameId);
    }
  }

  /// 一次返回只关一层：子页和弹窗在最上面，然后才是面板，最后关聊天。
  bool _consumeBackStep() {
    if (!mounted || widget.onClose == null) return false;
    final overlayVisible =
        ChatOverlayVisibility.maybeOf(context)?.visible ?? true;
    if (!overlayVisible) return false;
    final nav = Navigator.of(context);
    // 客服等子页盖在聊天上时，本页路由已经不是当前页。先把子页退掉。
    if (popNavigatorPopup(nav)) return true;
    if (nav.canPop() && tryAppBackLayers(overlay: false, onlyNavigator: nav)) {
      return true;
    }
    if (nav.canPop()) {
      nav.pop();
      return true;
    }
    if (!appBackLayerActive(context)) return false;
    if (_topPanelNotifier.value != _TopPanel.none) {
      _topPanelNotifier.value = _TopPanel.none;
      _fabSelectedNotifier.value = null;
      return true;
    }
    if (_historyExpandedNotifier.value) {
      _historyExpandedNotifier.value = false;
      return true;
    }
    if (_panel != _BottomPanel.none) {
      _setPanel(_BottomPanel.none);
      return true;
    }
    unregisterAppBackLayer(_backLayer);
    widget.onClose!.call();
    return true;
  }

  void _syncBackLayer(bool visible) {
    if (widget.onClose != null && visible) {
      registerAppBackLayer(_backLayer);
    } else {
      unregisterAppBackLayer(_backLayer);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _backgroundedAt ??= DateTime.now();
      return;
    }
    if (state != AppLifecycleState.resumed) return;
    final since = _backgroundedAt;
    _backgroundedAt = null;
    if (since == null) return;
    if (DateTime.now().difference(since) < _backgroundReloadAfter) return;
    unawaited(_reloadChatAfterBackground());
  }

  /// 和重新登录同一条历史。先拉到再盖上，失败时原来的消息还在。
  Future<void> _reloadChatAfterBackground() async {
    final gameId = _gameId;
    final live = ref.read(roomLotteryLiveProvider(widget.roomId).notifier);
    await live.replaceChatAfterBackground(gameId);
    if (_disposed || !mounted || gameId != _gameId) return;
    _pinnedToBottom = true;
    _historyScrollArmed = false;
    _lastTimelineSig = null;
    _syncMessagesFromCache(forceScroll: true);
    _scheduleHistoryRowsRefresh();
  }

  @override
  void dispose() {
    ChatDiag.event('chat-close', {'game': _gameId});
    WidgetsBinding.instance.removeObserver(this);
    unregisterAppBackLayer(_backLayer);
    _disposed = true;
    _chatSubGen++;
    _timelineSortGen++;
    _chatPushSub?.cancel();
    _chatPushSub = null;
    _chatResyncSub?.cancel();
    _chatResyncSub = null;
    _draftSaveTimer?.cancel();
    _historyRowsDebounce?.cancel();
    _betCtrl.removeListener(_scheduleBetDraftSave);
    final accountId = _accountId;
    final draft = _betCtrl.text;
    unawaited(
      BetDraftStore.save(
        roomId: widget.roomId,
        gameId: _gameId,
        accountId: accountId,
        draft: draft,
      ),
    );
    _gameIdNotifier.dispose();
    if (_bottomJumpWait && _scrollCtrl.hasClients) {
      _scrollCtrl.position.isScrollingNotifier.removeListener(_onScrollIdleForBottom);
    }
    _releaseOlderIdle();
    if (_publishScrollWait && _scrollCtrl.hasClients) {
      _scrollCtrl.position.isScrollingNotifier
          .removeListener(_onScrollIdleForPublish);
    }
    _scrollCtrl.removeListener(_onScrollChanged);
    _scrollCtrl.dispose();
    _betCtrl.dispose();
    _messagesNotifier.dispose();
    _betSlipsNotifier.dispose();
    _messagesLoadingNotifier.dispose();
    _panelNotifier.dispose();
    _topPanelNotifier.dispose();
    _historyExpandedNotifier.dispose();
    _historyPanelMounted.dispose();
    _historyLoadingNotifier.dispose();
    _longDragonRowsNotifier.dispose();
    _longDragonLoadingNotifier.dispose();
    _fabSelectedNotifier.dispose();
    _marketReadyNotifier.dispose();
    _dockPaddingNotifier.dispose();
    _historyDisplayRowsNotifier.dispose();
    _chatHiddenNotifier.dispose();
    _showJumpBottomNotifier.dispose();
    _betBusy.dispose();
    _chatRepeatAvailable.dispose();
    super.dispose();
  }

  /// 切彩种：不转圈。有缓冲立刻换时间线；无缓冲暂留旧列表，后台静默拉完再替换。
  void _switchToGame(String gameId) {
    if (gameId == _gameId) return;
    ChatDiag.event('switch', {'from': _gameId, 'to': gameId});
    // 先回到底部并解除翻页，避免上一个游戏停在顶部时把新游戏当成要拉历史。
    _historyScrollArmed = false;
    _historyPullLatched = false;
    _pinnedToBottom = true;
    _pulledOlder = false;
    _olderEmptyStreak = 0;
    _releaseOlderIdle();
    if (_scrollCtrl.hasClients) {
      _scrollCtrl.jumpTo(0);
    }
    _timelineSortGen++;
    _timelineSortBusy = false;
    _timelineSortAgain = false;
    _gameId = gameId;
    _gameIdNotifier.value = gameId;
    _lastTimelineSig = null;
    _messageIds.clear();
    _pendingPushes.clear();
    _fullSyncRequested = false;
    _longDragonLoadedGameId = null;
    _longDragonRowsNotifier.value = null;
    _setPanel(_BottomPanel.none);
    _topPanelNotifier.value = _TopPanel.none;
    _historyExpandedNotifier.value = false;
    _fabSelectedNotifier.value = null;
    _messagesLoadingNotifier.value = false;
    unawaited(_refreshChatRepeatAvailable());

    final live = ref.read(roomLotteryLiveProvider(widget.roomId).notifier);
    final warm = live.isChatTimelineWarm(gameId);
    final hasBuffered =
        ChatPushCache.instance.bufferedForGame(widget.roomId, gameId).isNotEmpty ||
        ChatPushCache.instance.hasDrawsForGame(widget.roomId, gameId);
    if (warm || hasBuffered) {
      _syncMessagesFromCache(forceScroll: true, skipLiveMerge: true);
    } else {
      // 冷切：清空旧彩种列表，勿把上一彩种内容留到新彩种（不转圈）。
      _messagesNotifier.value = <ChatMessageModel>[];
      _messageIds.clear();
      _childIndexByKey.clear();
    }
    unawaited(
      _loadMessages(
        forceReload: !warm,
        silent: true,
        showLoadingOverlay: false,
      ),
    );
  }

  Future<void> _loadMessages({
    bool silent = false,
    bool forceReload = false,
    bool showLoadingOverlay = false,
  }) {
    // 每次新开（含切彩）：靠 _msgLoadGen 丢弃过期结果，勿用 ??= 卡住后续彩种。
    final future = _loadMessagesImpl(
      silent: silent,
      forceReload: forceReload,
      showLoadingOverlay: showLoadingOverlay,
    );
    _msgLoadInflight = future;
    return future.whenComplete(() {
      if (identical(_msgLoadInflight, future)) {
        _msgLoadInflight = null;
      }
    });
  }

  Future<void> _loadMessagesImpl({
    bool silent = false,
    bool forceReload = false,
    bool showLoadingOverlay = false,
  }) async {
    final gen = ++_msgLoadGen;
    final liveNotifier =
        ref.read(roomLotteryLiveProvider(widget.roomId).notifier);

    final warm =
        !forceReload && liveNotifier.isChatTimelineWarm(_gameId);
    final hasCache = ChatPushCache.instance
        .hasDrawsForGame(widget.roomId, _gameId);
    final hasVisibleMessages = _messagesNotifier.value.isNotEmpty;
    // 竞品：有内容可画就不转圈；默认也不转圈（仅显式要求且空列表时才转）。
    if (showLoadingOverlay &&
        !silent &&
        !warm &&
        !hasVisibleMessages &&
        !hasCache) {
      _messagesLoadingNotifier.value = true;
    } else {
      _messagesLoadingNotifier.value = false;
      if (warm || hasVisibleMessages || hasCache) {
        _lastTimelineSig = null;
        _syncMessagesFromCache(forceScroll: true);
      }
    }

    try {
      await liveNotifier.ensureChatBufferLoaded();
      if (!mounted || gen != _msgLoadGen) return;

      await liveNotifier.prepareChatTimeline(
        _gameId,
        forceNetwork: forceReload || (!warm && !hasCache),
      );

      if (!mounted || gen != _msgLoadGen) return;
      _lastTimelineSig = null;
      _syncMessagesFromCache(forceScroll: _pinnedToBottom);
      _scheduleHistoryRowsRefresh();
      unawaited(_fillShortChatIfNeeded());

      if (!silent && _pinnedToBottom) {
        unawaited(_restoreBetDraft());
        unawaited(_restoreBetSlipsFromServer());
        _setPanel(_BottomPanel.none);
        _topPanelNotifier.value = _TopPanel.none;
        _historyExpandedNotifier.value = false;
        _fabSelectedNotifier.value = null;
        _marketReadyNotifier.value = false;
        _syncDockLayout();
        _historyScrollArmed = false;
        _scrollToBottom();
      } else if (!silent) {
        unawaited(_restoreBetDraft());
        unawaited(_restoreBetSlipsFromServer());
      }
    } catch (e) {
      if (!mounted || gen != _msgLoadGen) return;
      AppToast.error(e.toString());
    } finally {
      if (mounted && gen == _msgLoadGen) {
        _messagesLoadingNotifier.value = false;
      }
    }
  }

  Future<void> _openSwitchGame() async {
    final live = ref.read(roomLotteryLiveProvider(widget.roomId));
    if (live.games.isEmpty) return;
    final selected = await showSwitchGameDialog(
      context: context,
      games: live.games,
      currentGameId: _gameId,
    );
    if (!mounted) return;
    // 先清 FAB 高亮，避免与切 Overlay 同帧叠重建
    _fabSelectedNotifier.value = null;
    if (selected == null || selected.id == _gameId) return;

    final targetId = selected.id;
    final switchViaHall = widget.onSwitchGame;
    // 再等一帧：弹窗 route 已卸完，本帧布局稳定后再换保活页
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (switchViaHall != null) {
        switchViaHall(targetId);
        return;
      }
      _switchToGame(targetId);
    });
  }

  void _insertText(String text) {
    final value = _betCtrl.text;
    final canada = GameSeries.isPc28(_gameId);
    if (canada) {
      if (BetKeypadPanel.isPc28MutexBlocked(value, text)) return;
    } else if (BetKeypadPanel.isPlayMutexBlocked(value, text)) {
      return;
    }
    if (text == ' ') return;
    final gyhSideRepeat = !canada &&
        BetKeypadPanel.gyhSides.contains(text) &&
        BetKeypadPanel.inGyhSideField(value);
    if (!canada &&
        BetKeypadPanel.noRepeatTokens.contains(text) &&
        value.endsWith(text) &&
        !gyhSideRepeat) {
      return;
    }
    // 刚点完冠亚和就点大小单双时补上斜杠：冠亚和 + 大 → 冠亚和/大
    final insert = gyhSideRepeat && value.endsWith('冠亚和') ? '/$text' : text;
    final next = '$value$insert';
    _betCtrl.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
  }

  void _backspace() {
    final value = _betCtrl.text;
    if (value.isEmpty) return;
    final next = value.substring(0, value.length - 1);
    _betCtrl.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
  }

  void _clearBetText() {
    _betCtrl.value = const TextEditingValue(
      text: '',
      selection: TextSelection.collapsed(offset: 0),
    );
  }

  Future<void> _handleAction(String action) async {
    if ((action == '上分' || action == '下分') &&
        ref.read(roomLotteryLiveProvider(widget.roomId)).isTrialAccount) {
      AppToast.info('试玩账号不可$action');
      return;
    }
    switch (action) {
      case '取消':
      case '重复':
      case '梭哈':
        final game = ref
            .read(roomLotteryLiveProvider(widget.roomId).notifier)
            .displayGameFor(_gameId);
        if (game == null || !LotteryPeriodHelper.canBetNow(game)) {
          // 封盘 / 开奖中键盘仍可写。梭哈只写入草稿；重复不发单；取消不撤单。
          if (action == '梭哈') {
            _insertText('梭哈');
            return;
          }
          if (action == '重复') {
            AppToast.info('当前状态不允许注单');
            return;
          }
          AppToast.info('已封盘，不能取消');
          return;
        }
        if (action == '取消') {
          _betCtrl.value = const TextEditingValue(
            text: '取消',
            selection: TextSelection.collapsed(offset: 2),
          );
          return;
        }
        if (action == '重复') {
          await _repeatLastBet();
          return;
        }
        _insertText('梭哈');
        return;
      case '上分':
        await _submitWalletApplication('UP');
        return;
      case '下分':
        await _submitWalletApplication('DOWN');
        return;
    }
  }

  Future<void> _submitWalletApplication(String applyType) async {
    if (!ref.read(authSessionProvider).canPlaceBet) return;
    if (ref.read(roomLotteryLiveProvider(widget.roomId)).isTrialAccount) {
      AppToast.info(applyType == 'UP' ? '试玩账号不可上分' : '试玩账号不可下分');
      return;
    }
    if (_walletGuard.isBusy || _walletDialogOpen) return;
    _walletDialogOpen = true;
    final label = applyType == 'UP' ? '上分' : '下分';
    // 关掉自定义键盘/菜单，避免挡住弹窗或抢走输入焦点（下分在键盘最右侧更易误触）
    _setPanel(_BottomPanel.none);
    _fabSelectedNotifier.value = null;
    try {
      final amountText = await showScoreApplySheet(context, label: label);
      if (amountText == null) return;
      final amount = double.tryParse(amountText);
      if (amount == null || amount <= 0) {
        AppToast.info('请输入有效金额');
        return;
      }
      final live = ref.read(roomLotteryLiveProvider(widget.roomId).notifier);
      final pointsRev = live.pointsRev;
      final done = await _walletGuard.run((requestId) async {
        await ref.read(walletRepositoryProvider).submitApplication(
              applyType: applyType,
              amount: amount,
              remark: '房间-$label',
              requestId: requestId,
            );
        return true;
      });
      if (done != true || !mounted) return;
      AppToast.success('$label申请已提交');
      // 上分要等房主通过才入账。下分提交即冻结：推送没到就先减顶栏，旧查询不能盖回去。
      if (applyType == 'DOWN') {
        final nudged = live.applyAvailableDeltaIfUnchanged(pointsRev, -amount);
        if (nudged) unawaited(live.refreshWallet());
      }
    } catch (e) {
      AppToast.error(e.toString());
    } finally {
      _walletDialogOpen = false;
    }
  }

  Future<void> _claimRebate() async {
    if (ref.read(roomLotteryLiveProvider(widget.roomId)).isTrialAccount) {
      AppToast.info('试玩账号不可自助回水');
      return;
    }
    if (_rebateDialogOpen) return;
    _rebateDialogOpen = true;
    _setPanel(_BottomPanel.none);
    try {
      final pendingData = await ref.read(walletRepositoryProvider).getRebatePending();
      if (!mounted) return;
      final pending = _money(pendingData['pending']);
      final confirmed = await showRebateClaimDialog(
        context: context,
        businessDate: _businessDateText(pendingData['businessDate']),
        turnover: displayNumber(pendingData['pendingTurnover']),
        count: displayNumber(pendingData['pendingCount']),
        amount: displayNumber(pending),
        canClaim: pending > 0,
      );
      if (!confirmed || !mounted || pending <= 0) return;
      final data = await ref.read(walletRepositoryProvider).claimRebate();
      final claimed = _money(data['claimed']);
      if (!mounted) return;
      if (claimed > 0) {
        AppToast.success('已领取回水 ${displayNumber(claimed)}');
      } else {
        AppToast.info('暂无可领取回水');
      }
      unawaited(
        ref.read(roomLotteryLiveProvider(widget.roomId).notifier).refreshWallet(),
      );
    } catch (e) {
      if (!mounted) return;
      AppToast.error(e.toString());
    } finally {
      _rebateDialogOpen = false;
    }
  }

  double _money(dynamic raw) {
    if (raw is num) return raw.toDouble();
    return double.tryParse('$raw') ?? 0;
  }

  String _businessDateText(dynamic value) {
    if (value is List && value.length >= 3) {
      final month = '${value[1]}'.padLeft(2, '0');
      final day = '${value[2]}'.padLeft(2, '0');
      return '${value[0]}-$month-$day';
    }
    final text = value?.toString().trim() ?? '';
    if (text.isEmpty) return '-';
    return text.length >= 10 ? text.substring(0, 10) : text;
  }

  void _onMenuItem(String label) {
    _setPanel(_BottomPanel.none);
    final trialBlocked = const {'上分', '下分', '申请记录', '自助回水'};
    if (trialBlocked.contains(label) &&
        ref.read(roomLotteryLiveProvider(widget.roomId)).isTrialAccount) {
      AppToast.info('试玩账号不可$label');
      return;
    }
    if (label == '上分' || label == '下分') {
      _submitWalletApplication(label == '上分' ? 'UP' : 'DOWN');
      return;
    }
    if (label == '自助回水') {
      unawaited(_claimRebate());
      return;
    }
    final page = switch (label) {
      '申请记录' => const ApplyRecordsPage(),
      '积分账变' => const PointsChangePage(),
      '福利报表' => const WelfareReportPage(),
      '竞猜报表' => const BetRecordsPage(),
      _ => null,
    };
    if (page == null) {
      AppToast.info('暂不支持「$label」');
      return;
    }
    pushLocalPage(context, page);
  }

  Future<void> _submitBet() async {
    if (!ref.read(authSessionProvider).canPlaceBet) return;
    final game = ref
        .read(roomLotteryLiveProvider(widget.roomId).notifier)
        .displayGameFor(_gameId);
    if (game == null) {
      AppToast.info('彩种信息加载中');
      return;
    }
    if (!LotteryPeriodHelper.canBetNow(game)) {
      AppToast.info('当前状态不允许注单');
      return;
    }
    final command = _betCtrl.text.trim();
    if (command.isEmpty) {
      AppToast.info('请输入下注指令');
      return;
    }
    if (command == '取消') {
      await _cancelCurrentIssueBets();
      return;
    }
    if (command == '重复') {
      await _repeatLastBet();
      return;
    }
    if (isMachinePlayCode(command)) {
      AppToast.info('请使用指令格式，例如 1/大/100');
      return;
    }

    final live = ref.read(roomLotteryLiveProvider(widget.roomId));
    final needConfirm = live.betConfirm || SessionStore.instance.betConfirm;
    var submitCommand = command;
    List<Map<String, dynamic>>? submitItems;
    if (needConfirm) {
      final game = ref
          .read(roomLotteryLiveProvider(widget.roomId).notifier)
          .displayGameFor(_gameId);
      final issue = game?.currentIssue ?? '';
      final confirmed = await showBetConfirmDialog(
        context: context,
        issueNo: issue,
        loadLines: () async {
          final rows = await ref.read(lotteryRepositoryProvider).previewBet(
                gameId: _gameId,
                command: command,
                issueNo: issue,
              );
          return rows
              .map(
                (e) => BetConfirmLine(
                  playCode: '${e['playCode'] ?? ''}'.trim(),
                  label: '${e['label'] ?? e['playName'] ?? e['playCode'] ?? ''}'.trim(),
                  oddsText: displayNumber(e['odds'], maxDecimals: 4),
                  amount: num.tryParse('${e['amount']}') ?? 0,
                ),
              )
              .where((e) => e.playCode.isNotEmpty)
              .toList();
        },
      );
      if (confirmed == null || !mounted) return;
      // 梭哈必须走后端按份数整除重算，不带确认框改后的 items。
      if (command.contains('梭哈')) {
        submitItems = null;
      } else {
        submitItems = confirmed.items;
        // 改额后气泡不再沿用原文（如 12345/100），混额用 1234/100 5/200
        final next = confirmed.command.trim();
        if (next.isNotEmpty) {
          submitCommand = next;
        }
      }
    }

    final localId = _publishOptimisticBet(submitCommand);
    _betCtrl.clear();
    unawaited(
      BetDraftStore.clear(
        roomId: widget.roomId,
        gameId: _gameId,
        accountId: _accountId,
      ),
    );
    unawaited(_dispatchBet(localId, submitCommand, submitItems));
  }

  /// 发送后立刻放开输入。频率只由服务端每秒 5 笔卡住，这里不等回执。
  Future<void> _dispatchBet(
    String localId,
    String submitCommand,
    List<Map<String, dynamic>>? submitItems,
  ) async {
    try {
      final done = await ref
          .read(roomLotteryLiveProvider(widget.roomId).notifier)
          .submitBetRouted(
            gameId: _gameId,
            command: submitCommand,
            items: submitItems,
            requestId: newRequestId(),
          );
      if (!mounted) {
        _dropOptimisticBet(localId);
        return;
      }
      unawaited(
        ref.read(roomLotteryLiveProvider(widget.roomId).notifier).refreshWallet(),
      );
      _completeOptimisticBet(localId, submitCommand, done.orderIds);
      ref
          .read(roomLotteryLiveProvider(widget.roomId).notifier)
          .applyBetAckReceipt(_gameId, done);
      _rememberSuccessfulBet(submitCommand);
      final slip = done.content.trim().isNotEmpty ? done.content.trim() : submitCommand;
      _appendBetSlip(slip, orderIds: done.orderIds);
      AppToast.success('下注成功');
    } catch (e) {
      _dropOptimisticBet(localId);
      if (mounted) AppToast.error(_betFailToast(e));
    }
  }

  /// 不对玩家展示「飞单失败」细节；代理额度不足后端已静默跳过飞单。
  String _betFailToast(Object e) {
    final msg = e is ApiException ? betErrorMessage(e) : e.toString();
    if (msg.contains('飞单失败') ||
        msg.contains('FLIGHT_CREDIT_INSUFFICIENT') ||
        msg.contains('代理会员可用额度不足')) {
      return '注单失败';
    }
    return msg;
  }

  String? _guessBetAmountText(String command) {
    // 1/大/10  大/100  大100  多个指令空格分隔时汇总数字段
    final shorthand = RegExp(r'^[大小单双]([1-9]\d*)$');
    final parts = command.split(RegExp(r'\s+'));
    final amounts = <String>[];
    for (final p in parts) {
      final segs = p.split('/');
      if (segs.length >= 2) {
        final last = segs.last.trim();
        if (num.tryParse(last) != null) amounts.add(last);
        continue;
      }
      final hit = shorthand.firstMatch(p.trim());
      if (hit != null) amounts.add(hit.group(1)!);
    }
    if (amounts.isEmpty) return null;
    if (amounts.length == 1) return amounts.first;
    return amounts.join('+');
  }

  Future<void> _loadLongDragon({bool force = false}) async {
    if (!force &&
        _longDragonLoadedGameId == _gameId &&
        _longDragonRowsNotifier.value != null) {
      return;
    }
    // 优先用 WS 缓存（近50期）
    if (!force) {
      final cached = ref
          .read(roomLotteryLiveProvider(widget.roomId).notifier)
          .longDragonItems(_gameId);
      if (cached != null) {
        _applyLongDragonItems(cached);
        _longDragonLoadedGameId = _gameId;
        return;
      }
    }
    if (_longDragonLoadingNotifier.value) return;
    final gen = ++_longDragonLoadGen;
    _longDragonLoadingNotifier.value = true;
    try {
      final isHost = ref.read(authSessionProvider).isHostSide;
      final items = await ref.read(lotteryRepositoryProvider).getLongDragon(
            gameId: _gameId,
            limit: 50,
            asOwner: isHost,
          );
      if (!mounted || gen != _longDragonLoadGen) return;
      ref
          .read(roomLotteryLiveProvider(widget.roomId).notifier)
          .cacheLongDragon(_gameId, items);
      _applyLongDragonItems(items);
      _longDragonLoadedGameId = _gameId;
    } catch (_) {
      if (!mounted || gen != _longDragonLoadGen) return;
      _longDragonRowsNotifier.value = const [];
    } finally {
      if (mounted && gen == _longDragonLoadGen) {
        _longDragonLoadingNotifier.value = false;
      }
    }
  }

  void _applyLongDragonItems(List<Map<String, dynamic>> items) {
    final mapped = _mapLongDragonItems(items)
      ..sort((a, b) => b.streak.compareTo(a.streak));
    _longDragonRowsNotifier.value =
        mapped.where((e) => e.streak >= 2).take(LongDragonPanel.maxRows).toList();
  }

  void _syncLongDragonFromLive() {
    if (_topPanelNotifier.value != _TopPanel.longDragon) return;
    final cached = ref
        .read(roomLotteryLiveProvider(widget.roomId).notifier)
        .longDragonItems(_gameId);
    if (cached == null) return;
    _applyLongDragonItems(cached);
    _longDragonLoadedGameId = _gameId;
  }

  List<LongDragonRow> _mapLongDragonItems(List<Map<String, dynamic>> items) {
    Color? colorForSide(String side) {
      final s = side.toUpperCase();
      if (s.contains('BIG') || s.contains('ODD') || s.contains('DRAGON')) {
        return const Color(0xFFE53935);
      }
      if (s.contains('SMALL') || s.contains('EVEN') || s.contains('TIGER')) {
        return const Color(0xFF1E88E5);
      }
      return null;
    }

    String sideLabel(String side) {
      switch (side.toUpperCase()) {
        case 'BIG':
          return '大';
        case 'SMALL':
          return '小';
        case 'ODD':
          return '单';
        case 'EVEN':
          return '双';
        case 'DRAGON':
          return '龙';
        case 'TIGER':
          return '虎';
        default:
          return side;
      }
    }

    return items
        .map(
          (e) => LongDragonRow(
            position: e['categoryName']?.toString() ?? '',
            result: sideLabel('${e['side'] ?? ''}'),
            streak: int.tryParse('${e['streak'] ?? 0}') ?? 0,
            resultColor: colorForSide('${e['side'] ?? ''}'),
          ),
        )
        .toList();
  }

  List<HistoryDrawRow> _mergeLiveHistoryHead(
    LotteryGameModel game,
    List<HistoryDrawRow> rows,
  ) {
    final pending = LotteryPeriodHelper.awaitingDrawRow(game);
    final missed = LotteryPeriodHelper.missedDrawIssue(game);
    final prevIssue = game.previousIssue?.trim() ?? '';
    final pc28 = GameSeries.isPc28(game.id);
    final balls = pc28
        ? game.previousResults.where((n) => n >= 0).toList()
        : game.previousResults.where((n) => n > 0).toList();
    // 未开奖期不进历史表。顶栏球号行显示上一期已开出的号码。
    final placeholderIssue = missed ??
        (pending && game.currentIssue.trim().isNotEmpty
            ? game.currentIssue.trim()
            : '');
    if (placeholderIssue.isNotEmpty) {
      rows = rows
          .where((row) => !sameIssueNo(row.issue, placeholderIssue))
          .toList(growable: false);
    }
    HistoryDrawRow? liveHead;
    if (prevIssue.isNotEmpty && balls.isNotEmpty) {
      liveHead = HistoryDrawRow(
        issue: prevIssue,
        numbers: balls,
        summary: pc28 && balls.length >= 3
            ? '${balls[0] + balls[1] + balls[2]}'
            : (balls.length >= 2 ? '${balls[0] + balls[1]}' : ''),
      );
    }
    if (liveHead == null) {
      return rows.take(HistoryDrawPanel.maxCachedRows).toList(growable: false);
    }
    // 历史面板要能上拉翻页：只做表头顶条合并，不能用断档截断 / 首页 pageSize 上限
    final out = <HistoryDrawRow>[liveHead];
    for (final row in rows) {
      if (sameIssueNo(row.issue, liveHead.issue)) continue;
      out.add(row);
      if (out.length >= HistoryDrawPanel.maxCachedRows) break;
    }
    return out;
  }

  void _scheduleHistoryRowsRefresh() {
    _historyRowsDebounce?.cancel();
    _historyRowsDebounce = Timer(const Duration(milliseconds: 400), () {
      if (_disposed || !mounted) return;
      _refreshHistoryRows();
    });
  }

  void _refreshHistoryRows() {
    final live = ref.read(roomLotteryLiveProvider(widget.roomId));
    final game = live.gameById(_gameId);
    final cached = ref
        .read(roomLotteryLiveProvider(widget.roomId).notifier)
        .drawHistoryForGame(_gameId);
    _historyDisplayRowsNotifier.value = game != null
        ? _mergeLiveHistoryHead(game, cached)
        : cached;
  }

  Future<void> _ensureHistoryPanelReady() async {
    final gen = ++_historyReadyGen;
    final hasRows = _historyDisplayRowsNotifier.value.isNotEmpty;
    // 有缓存先上屏，不盖转圈；无缓存才 loading
    if (!hasRows) _historyLoadingNotifier.value = true;
    try {
      await ref
          .read(roomLotteryLiveProvider(widget.roomId).notifier)
          .refreshDrawHistoryRows(_gameId);
      if (mounted && gen == _historyReadyGen) {
        _refreshHistoryRows();
      }
    } finally {
      if (mounted && gen == _historyReadyGen) {
        _historyLoadingNotifier.value = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // 根 build 不 setState：倒计时/键盘/面板各自 ValueNotifier + Consumer select
    final canPlaceBet =
        ref.watch(authSessionProvider.select((s) => s.canPlaceBet));
    // 玩家封盘 / 开奖中仍可写草稿。真正下单在 _submitBet / 重复里拦。
    if (!canPlaceBet &&
        (_panel == _BottomPanel.keypad || _panel == _BottomPanel.menu)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_disposed || !mounted) return;
        if (_panel == _BottomPanel.keypad || _panel == _BottomPanel.menu) {
          _setPanel(_BottomPanel.none);
        }
      });
    }
    final isTrialAccount = ref.watch(
      roomLotteryLiveProvider(widget.roomId).select((s) => s.isTrialAccount),
    );
    final showQuick = ref.watch(
      roomLotteryLiveProvider(widget.roomId).select((s) => s.showQuick),
    );
    ref.listen<bool>(
      roomLotteryLiveProvider(widget.roomId).select((s) => s.showQuick),
      (prev, next) {
        if (_disposed || !mounted || next || prev == next) return;
        if (_panel == _BottomPanel.quickBet) {
          _setPanel(_BottomPanel.none);
        }
        if (_fabSelectedNotifier.value == 2) {
          _fabSelectedNotifier.value = null;
        }
      },
    );
    ref.listen<String?>(
      roomLotteryLiveProvider(widget.roomId).select((s) {
        final g = s.gameById(_gameId);
        if (g == null) return null;
        return normalizedGameChatMeta(
          currentIssue: g.currentIssue,
          previousIssue: g.previousIssue,
          previousResults: g.previousResults,
        );
      }),
      (prev, next) {
        if (_disposed || !mounted || next == null || prev == next) return;
        ref
            .read(roomLotteryLiveProvider(widget.roomId).notifier)
            .scheduleReconcileChatDraws(_gameId);
        _scheduleHistoryRowsRefresh();
      },
    );
    ref.listen<String>(
      roomLotteryLiveProvider(widget.roomId).select((s) {
        final g = s.gameById(_gameId);
        if (g == null) return '';
        return '${issueCompareKey(g.currentIssue)}|${LotteryPeriodHelper.phaseOf(g).name}';
      }),
      (prev, next) {
        if (_disposed || !mounted || prev == null || prev == next || next.isEmpty) {
          return;
        }
        if (!_overlayWasVisible) {
          _resyncWhenShown = true;
          return;
        }
        _lastTimelineSig = null;
        _syncMessagesFromCache();
      },
    );
    // 开奖后 LONG_DRAGON WS：面板打开时即时刷新近50期
    ref.listen<int>(
      roomLotteryLiveProvider(widget.roomId).select((s) => s.longDragonEpoch),
      (prev, next) {
        if (_disposed || !mounted || prev == next) return;
        _syncLongDragonFromLive();
      },
    );
    return AppPageScaffold(
      resizeToAvoidBottomInset: false,
      backgroundColor: Colors.white,
      body: ValueListenableBuilder<String>(
        valueListenable: _gameIdNotifier,
        builder: (context, activeGameId, _) {
          return Column(
        children: [
          Consumer(
            builder: (context, ref, _) {
              final gameName = ref.watch(
                roomLotteryLiveProvider(widget.roomId).select(
                  (s) => GameSeries.displayName(
                    activeGameId,
                    s.gameById(activeGameId)?.name ?? '',
                  ),
                ),
              );
              return _ChatHeader(
                gameName: gameName,
                roomId: widget.roomId,
                onBack: () {
                  if (_consumeBackStep()) return;
                  final nav = Navigator.of(context);
                  if (nav.canPop()) {
                    nav.pop();
                    return;
                  }
                  appHandleBack(context);
                },
                onTapTitle: _openSwitchGame,
              );
            },
          ),
          _ChatGameStatusSection(
            key: ValueKey('chat-status-$activeGameId'),
            roomId: widget.roomId,
            gameId: activeGameId,
            topPanelListenable: _topPanelNotifier,
            historyExpandedListenable: _historyExpandedNotifier,
            onToggleHistory: _toggleHistoryPanel,
            onBetSlip: () {
              final next = _topPanelNotifier.value == _TopPanel.betSlip
                  ? _TopPanel.none
                  : _TopPanel.betSlip;
              _topPanelNotifier.value = next;
              _historyExpandedNotifier.value = false;
              if (next != _TopPanel.none) _markOverlayOpened();
              if (_panel != _BottomPanel.none) _setPanel(_BottomPanel.none);
              _fabSelectedNotifier.value = null;
            },
            onLongDragon: () {
              final open = _topPanelNotifier.value != _TopPanel.longDragon;
              _topPanelNotifier.value = open ? _TopPanel.longDragon : _TopPanel.none;
              _historyExpandedNotifier.value = false;
              if (open) _markOverlayOpened();
              if (_panel != _BottomPanel.none) _setPanel(_BottomPanel.none);
              _fabSelectedNotifier.value = null;
              if (open) unawaited(_loadLongDragon(force: true));
            },
          ),
          // 紧贴顶栏下方：不浮在聊天上，避免缝里透出消息
          _StatusDropdownSlot(
            roomId: widget.roomId,
            gameId: activeGameId,
            historyExpandedListenable: _historyExpandedNotifier,
            historyMountedListenable: _historyPanelMounted,
            topPanelListenable: _topPanelNotifier,
            rowsListenable: _historyDisplayRowsNotifier,
            historyLoadingListenable: _historyLoadingNotifier,
            betSlipsListenable: _betSlipsNotifier,
            longDragonRowsListenable: _longDragonRowsNotifier,
            longDragonLoadingListenable: _longDragonLoadingNotifier,
            onHistoryRetry: () => unawaited(_ensureHistoryPanelReady()),
            onHistoryEpochChange: _refreshHistoryRows,
            onCancelBetSlipRow: _cancelBetSlipRow,
          ),
          Expanded(
            child: Stack(
              clipBehavior: Clip.hardEdge,
              children: [
                // 消息区：仅监听 padding / 消息，不跟键盘面板联动重建
                Positioned.fill(
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _chatHiddenNotifier,
                    builder: (_, hidden, __) {
                      if (hidden) return const SizedBox.shrink();
                      return ValueListenableBuilder<double>(
                        valueListenable: _dockPaddingNotifier,
                        builder: (_, bottomPad, __) {
                          return ValueListenableBuilder<bool>(
                            valueListenable: _messagesLoadingNotifier,
                            builder: (_, loading, __) {
                              return ValueListenableBuilder<List<ChatMessageModel>>(
                                valueListenable: _messagesNotifier,
                                builder: (_, messages, __) {
                                  if (loading && messages.isEmpty) {
                                    return const AppPageLoading();
                                  }
                                  final list = ListView.builder(
                                    reverse: true,
                                    controller: _scrollCtrl,
                                    scrollCacheExtent:
                                        const ScrollCacheExtent.pixels(480),
                                    addAutomaticKeepAlives: false,
                                    addRepaintBoundaries: true,
                                    findChildIndexCallback: _findChildIndex,
                                    // 左右同宽：与开奖结果卡同一内容区右缘。
                                    padding: EdgeInsets.fromLTRB(
                                      12.w,
                                      12.h,
                                      12.w,
                                      bottomPad,
                                    ),
                                    itemCount: messages.length,
                                    itemBuilder: (_, i) {
                                      final m =
                                          messages[messages.length - 1 - i];
                                      final rawName = ref
                                              .read(roomLotteryLiveProvider(
                                                  widget.roomId))
                                              .gameById(activeGameId)
                                              ?.name ??
                                          '';
                                      return ChatMessageItem(
                                        key: ValueKey(stableChatItemKey(m)),
                                        message: m,
                                        gameName: GameSeries.displayName(
                                          activeGameId,
                                          rawName,
                                        ),
                                        roomId: widget.roomId,
                                        gameId: activeGameId,
                                      );
                                    },
                                  );
                                  final wrapped = NotificationListener<ScrollNotification>(
                                    onNotification: _onChatScrollNotification,
                                    child: list,
                                  );
                                  if (!loading || messages.isEmpty) {
                                    return wrapped;
                                  }
                                  return Stack(
                                    children: [
                                      wrapped,
                                      ColoredBox(
                                        color: Colors.white
                                            .withValues(alpha: 0.72),
                                        child: const AppPageLoading(),
                                      ),
                                    ],
                                  );
                                },
                              );
                            },
                          );
                        },
                      );
                    },
                  ),
                ),
                // 上滑离开底部时：右下角回到最新
                Positioned(
                  right: 12.w,
                  bottom: 0,
                  child: ValueListenableBuilder<double>(
                    valueListenable: _dockPaddingNotifier,
                    builder: (_, bottomPad, __) {
                      return Padding(
                        padding: EdgeInsets.only(bottom: bottomPad + 10.h),
                        child: ValueListenableBuilder<bool>(
                          valueListenable: _chatHiddenNotifier,
                          builder: (_, hidden, __) {
                            if (hidden) return const SizedBox.shrink();
                            return ValueListenableBuilder<_BottomPanel>(
                              valueListenable: _panelNotifier,
                              builder: (_, panel, __) {
                                if (panel == _BottomPanel.quickBet) {
                                  return const SizedBox.shrink();
                                }
                                return ValueListenableBuilder<bool>(
                                  valueListenable: _showJumpBottomNotifier,
                                  builder: (_, show, __) {
                                    return AnimatedOpacity(
                                      opacity: show ? 1 : 0,
                                      duration: const Duration(milliseconds: 160),
                                      child: IgnorePointer(
                                        ignoring: !show,
                                        child: Material(
                                          color: AppColors.navBlue,
                                          elevation: 3,
                                          shadowColor: Colors.black26,
                                          shape: const CircleBorder(),
                                          child: InkWell(
                                            customBorder: const CircleBorder(),
                                            onTap: _forceScrollToBottom,
                                            child: SizedBox(
                                              width: 40.w,
                                              height: 40.w,
                                              child: Icon(
                                                Icons.keyboard_arrow_down_rounded,
                                                size: 26.sp,
                                                color: Colors.white,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                );
                              },
                            );
                          },
                        ),
                      );
                    },
                  ),
                ),
                // 盘口全屏层：Positioned 必须是 Stack 直接子节点
                Positioned.fill(
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _marketReadyNotifier,
                    builder: (_, marketReady, __) {
                      return ValueListenableBuilder<_BottomPanel>(
                        valueListenable: _panelNotifier,
                        builder: (_, panel, __) {
                          if (panel != _BottomPanel.quickBet || !marketReady) {
                            return const SizedBox.shrink();
                          }
                          return MarketBetPage(
                            key: ValueKey('market-$activeGameId'),
                            roomId: widget.roomId,
                            gameId: activeGameId,
                            embedded: true,
                            onBetStart: _publishOptimisticBet,
                            onBetFailed: _dropOptimisticBet,
                            onBetSuccess: (localId, command, orderIds, content) {
                              _completeOptimisticBet(localId, command, orderIds);
                              _rememberSuccessfulBet(command);
                              final slip = content.trim().isNotEmpty ? content.trim() : command;
                              _appendBetSlip(slip, orderIds: orderIds);
                            },
                          );
                        },
                      );
                    },
                  ),
                ),
                // 底部输入 dock：盘口模式由 MarketBetPage 自带底栏
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _betBusy,
                    builder: (_, submitting, __) {
                      return ValueListenableBuilder<bool>(
                        valueListenable: _chatRepeatAvailable,
                        builder: (_, repeatAvailable, __) {
                          return ValueListenableBuilder<_BottomPanel>(
                            valueListenable: _panelNotifier,
                            builder: (_, panel, __) {
                              if (panel == _BottomPanel.quickBet) {
                                return const SizedBox.shrink();
                              }
                              return _ChatBetDock(
                                toolsEnabled: canPlaceBet,
                                canada: GameSeries.isPc28(_gameId),
                                isTrialAccount: isTrialAccount,
                                submitting: submitting,
                                panel: panel,
                                controller: _betCtrl,
                                repeatAvailable: repeatAvailable,
                                onTapInput: () {
                                  if (!canPlaceBet || !_acceptPanelToggle()) return;
                                  if (_panel == _BottomPanel.keypad) {
                                    _setPanel(_BottomPanel.none);
                                  } else {
                                    _setPanel(_BottomPanel.keypad);
                                  }
                                  _fabSelectedNotifier.value = null;
                                  // 历史下拉保持展开，仅再点顶栏球号行才关
                                },
                                onToggleMenu: () {
                                  if (!canPlaceBet || !_acceptPanelToggle()) return;
                                  _setPanel(
                                    panel == _BottomPanel.menu
                                        ? _BottomPanel.none
                                        : _BottomPanel.menu,
                                  );
                                  _fabSelectedNotifier.value = null;
                                  // 历史下拉保持展开
                                },
                                onSend: _submitBet,
                                onInsert: _insertText,
                                onBackspace: _backspace,
                                onClearAll: _clearBetText,
                                onAction: _handleAction,
                                onMenuItem: _onMenuItem,
                              );
                            },
                          );
                        },
                      );
                    },
                  ),
                ),
                Positioned(
                  right: 0,
                  top: 40.h,
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _historyExpandedNotifier,
                    builder: (_, historyOpen, __) {
                      if (historyOpen) return const SizedBox.shrink();
                      return ValueListenableBuilder<int?>(
                    valueListenable: _fabSelectedNotifier,
                    builder: (_, fabSelected, __) {
                      return _FloatingActions(
                        selectedIndex: fabSelected,
                        showMarket: showQuick,
                        onSwitchGame: () async {
                          _fabSelectedNotifier.value = 0;
                          if (_panel == _BottomPanel.quickBet) {
                            _setPanel(_BottomPanel.none);
                          }
                          await _openSwitchGame();
                        },
                        onService: () {
                          _fabSelectedNotifier.value = 1;
                          if (_panel == _BottomPanel.quickBet) {
                            _setPanel(_BottomPanel.none);
                          }
                          final isHost =
                              ref.read(authSessionProvider).isHostSide;
                          if (isHost) {
                            // 房主必须进经营端客服，不能走会员 /member/cs
                            widget.onClose?.call();
                            context.go(RoutePaths.hostService(widget.roomId));
                            return;
                          }
                          pushLocalPage(
                            context,
                            CustomerServicePage(roomId: widget.roomId, cover: true),
                          );
                        },
                        onMarket: () {
                          final open = _panel != _BottomPanel.quickBet;
                          if (open) {
                            _setPanel(_BottomPanel.quickBet);
                          } else {
                            _setPanel(_BottomPanel.none);
                          }
                          _fabSelectedNotifier.value = open ? 2 : null;
                          _historyExpandedNotifier.value = false;
                          _topPanelNotifier.value = _TopPanel.none;
                        },
                      );
                    },
                  );
                    },
                  ),
                ),
                // 仅注单/长龙展开时：点聊天区关闭。历史下拉不盖遮罩，点输入框可正常下注。
                Positioned.fill(
                  child: ValueListenableBuilder<_TopPanel>(
                    valueListenable: _topPanelNotifier,
                    builder: (_, topPanel, __) {
                      if (topPanel == _TopPanel.none) {
                        return const SizedBox.shrink();
                      }
                      return GestureDetector(
                        onTap: _dismissOverlays,
                        behavior: HitTestBehavior.opaque,
                        child: const ColoredBox(color: Color(0x03000000)),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ],
      );
        },
      ),
    );
  }
}

/// 玩法锁定没变时不重建整块键盘。数字连点只改输入栏。
class _StableBetKeypad extends StatefulWidget {
  const _StableBetKeypad({
    required this.text,
    required this.canada,
    required this.enabled,
    required this.walletEnabled,
    required this.disabledActions,
    required this.onInsert,
    required this.onBackspace,
    required this.onClearAll,
    required this.onAction,
  });

  final String text;
  final bool canada;
  final bool enabled;
  final bool walletEnabled;
  final Set<String> disabledActions;
  final ValueChanged<String> onInsert;
  final VoidCallback onBackspace;
  final VoidCallback onClearAll;
  final ValueChanged<String> onAction;

  @override
  State<_StableBetKeypad> createState() => _StableBetKeypadState();
}

class _StableBetKeypadState extends State<_StableBetKeypad> {
  String? _lock;
  String? _flags;
  Widget? _panel;

  @override
  Widget build(BuildContext context) {
    final lock = BetKeypadPanel.lockOf(widget.text, canada: widget.canada);
    final flags =
        '${widget.canada}|${widget.enabled}|${widget.walletEnabled}|${widget.disabledActions.join(',')}';
    if (_panel != null && _lock == lock && _flags == flags) return _panel!;
    _lock = lock;
    _flags = flags;
    _panel = BetKeypadPanel(
      canada: widget.canada,
      enabled: widget.enabled,
      walletEnabled: widget.walletEnabled,
      disabledActions: widget.disabledActions,
      currentText: widget.text,
      onInsert: widget.onInsert,
      onBackspace: widget.onBackspace,
      onClearAll: widget.onClearAll,
      onAction: widget.onAction,
    );
    return _panel!;
  }
}

/// 底部输入 dock：浮在聊天列表上，带阴影，抬高可见区域
class _ChatBetDock extends StatelessWidget {
  const _ChatBetDock({
    required this.toolsEnabled,
    this.canada = false,
    required this.isTrialAccount,
    required this.submitting,
    required this.panel,
    required this.controller,
    required this.repeatAvailable,
    required this.onTapInput,
    required this.onToggleMenu,
    required this.onSend,
    required this.onInsert,
    required this.onBackspace,
    required this.onClearAll,
    required this.onAction,
    required this.onMenuItem,
  });

  /// 玩家可写草稿、上分下分。房主不可下注时为 false。
  final bool toolsEnabled;
  final bool canada;
  final bool isTrialAccount;
  final bool submitting;
  final _BottomPanel panel;
  final TextEditingController controller;
  final bool repeatAvailable;
  final VoidCallback onTapInput;
  final VoidCallback onToggleMenu;
  final VoidCallback onSend;
  final ValueChanged<String> onInsert;
  final VoidCallback onBackspace;
  final VoidCallback onClearAll;
  final ValueChanged<String> onAction;
  final ValueChanged<String> onMenuItem;

  static const _trialDisabled = {'上分', '下分', '申请记录', '自助回水'};

  @override
  Widget build(BuildContext context) {
    final keypadH = BetKeypadPanel.heightFor(canada: canada);
    final menuH = BetActionMenuPanel.panelHeight(context);
    final maxPanelH = keypadH > menuH ? keypadH : menuH;
    final showPanel = toolsEnabled &&
        (panel == _BottomPanel.keypad || panel == _BottomPanel.menu);
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    final trialDisabled = isTrialAccount ? _trialDisabled : const <String>{};
    final keypadDisabled = <String>{
      ...trialDisabled,
      if (!repeatAvailable) '重复',
    };

    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.08),
            blurRadius: 12,
            offset: const Offset(0, -2),
          ),
        ],
      ),
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            BetInputBar(
              controller: controller,
              enabled: toolsEnabled,
              menuEnabled: toolsEnabled,
              submitting: submitting,
              menuOpen: panel == _BottomPanel.menu,
              keypadOpen: panel == _BottomPanel.keypad,
              onTapInput: onTapInput,
              onToggleMenu: onToggleMenu,
              onSend: onSend,
            ),
            if (toolsEnabled)
              Offstage(
                offstage: !showPanel,
                child: ClipRect(
                  child: SizedBox(
                    height: maxPanelH,
                    width: double.infinity,
                    child: IndexedStack(
                      index: panel == _BottomPanel.menu ? 1 : 0,
                      sizing: StackFit.expand,
                      children: [
                        ValueListenableBuilder<TextEditingValue>(
                          valueListenable: controller,
                          builder: (_, value, __) {
                            return _StableBetKeypad(
                              text: value.text,
                              canada: canada,
                              enabled: toolsEnabled,
                              walletEnabled: toolsEnabled,
                              disabledActions: keypadDisabled,
                              onInsert: onInsert,
                              onBackspace: onBackspace,
                              onClearAll: onClearAll,
                              onAction: onAction,
                            );
                          },
                        ),
                        BetActionMenuPanel(
                          onItemTap: onMenuItem,
                          disabledLabels: trialDisabled,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ChatHeader extends ConsumerWidget {
  const _ChatHeader({
    required this.gameName,
    required this.roomId,
    required this.onBack,
    required this.onTapTitle,
  });

  final String gameName;
  final String roomId;
  final VoidCallback onBack;
  final VoidCallback onTapTitle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final wallet = ref.watch(
      roomLotteryLiveProvider(roomId).select(
        (s) => (s.points, s.turnover, s.winLoss, s.rebate),
      ),
    );
    final isHost = ref.watch(authSessionProvider.select((s) => s.isHostSide));
    // 彩种名先占一整行。剩下的宽度再平分给两列，金额写不下的后半截换行。
    final pointsLabel = isHost ? '总积分' : '积分';
    final turnoverLabel = isHost ? '总流水' : '流水';
    final winLossLabel = isHost ? '总输赢' : '输赢';
    final rebateLabel = isHost ? '总回水' : '回水';
    final baseStyle = DefaultTextStyle.of(context).style;
    final statStyle = baseStyle.merge(TextStyle(
      fontSize: isHost ? 10.sp : 11.sp,
      color: AppColors.textPrimary,
      height: 1.2,
    ));
    final titleStyle = baseStyle.merge(TextStyle(
      fontSize: 15.sp,
      fontWeight: FontWeight.w600,
      color: AppColors.textPrimary,
      height: 1.1,
    ));
    final pointsText = displayNumber(wallet.$1);
    final turnoverText = displayNumber(wallet.$2);
    final winLossText = displayNumber(wallet.$3);
    final rebateText = displayNumber(wallet.$4);
    final statsRight = isHost ? 0.0 : 24.w;
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [AppColors.bgGradientStart, AppColors.primaryLight],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(4.w, 0, 8.w, 8.h),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              IconButton(
                icon: Icon(Icons.arrow_back_ios, size: 18.sp),
                onPressed: onBack,
              ),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    GestureDetector(
                      onTap: onTapTitle,
                      behavior: HitTestBehavior.opaque,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            gameName,
                            maxLines: 1,
                            softWrap: false,
                            style: titleStyle,
                          ),
                          Icon(
                            Icons.arrow_drop_down,
                            size: 20.sp,
                            color: AppColors.textPrimary,
                          ),
                        ],
                      ),
                    ),
                    SizedBox(width: 6.w),
                    Expanded(
                      child: Padding(
                        padding: EdgeInsets.only(right: statsRight),
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            final gap = 6.w;
                            final inner = math.max(0.0, constraints.maxWidth - gap);
                            final leftW = inner / 2;
                            final rightW = inner - leftW;
                            return Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _headerStatRow(
                                  leftW: leftW,
                                  rightW: rightW,
                                  gap: gap,
                                  style: statStyle,
                                  leftLabel: pointsLabel,
                                  leftAmount: pointsText,
                                  rightLabel: turnoverLabel,
                                  rightAmount: turnoverText,
                                ),
                                SizedBox(height: 2.h),
                                _headerStatRow(
                                  leftW: leftW,
                                  rightW: rightW,
                                  gap: gap,
                                  style: statStyle,
                                  leftLabel: winLossLabel,
                                  leftAmount: winLossText,
                                  rightLabel: rebateLabel,
                                  rightAmount: rebateText,
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _headerStatRow({
    required double leftW,
    required double rightW,
    required double gap,
    required TextStyle style,
    required String leftLabel,
    required String leftAmount,
    required String rightLabel,
    required String rightAmount,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: leftW,
          child: _HeaderStatLine(
            label: leftLabel,
            amount: leftAmount,
            style: style,
          ),
        ),
        SizedBox(width: gap),
        SizedBox(
          width: rightW,
          child: _HeaderStatLine(
            label: rightLabel,
            amount: rightAmount,
            style: style,
          ),
        ),
      ],
    );
  }
}

double _singleLineWidth(BuildContext context, String text, TextStyle style) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    maxLines: 1,
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width;
}

/// 同一列里先写「标签:金额」。这一列写不下的后半截换到下一行，不再裁掉。
class _HeaderStatLine extends StatelessWidget {
  const _HeaderStatLine({
    required this.label,
    required this.amount,
    required this.style,
  });

  final String label;
  final String amount;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final text = '$label:$amount';
    return LayoutBuilder(
      builder: (context, constraints) {
        final box = constraints.maxWidth;
        if (!box.isFinite || _singleLineWidth(context, text, style) <= box + 0.5) {
          return Text(text, maxLines: 1, softWrap: false, style: style);
        }
        final cut = _prefixThatFits(context, text, style, box);
        if (cut <= 0 || cut >= text.length) {
          return Text(
            text,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: style,
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              text.substring(0, cut),
              maxLines: 1,
              softWrap: false,
              style: style,
            ),
            Text(
              text.substring(cut),
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ],
        );
      },
    );
  }
}

int _prefixThatFits(
  BuildContext context,
  String text,
  TextStyle style,
  double maxWidth,
) {
  var lo = 0;
  var hi = text.length;
  while (lo < hi) {
    final mid = (lo + hi + 1) >> 1;
    if (_singleLineWidth(context, text.substring(0, mid), style) <= maxWidth) {
      lo = mid;
    } else {
      hi = mid - 1;
    }
  }
  return lo;
}

/// 游戏状态条：只读当前 [gameId] 的 live 态，展示用短号（后4位）。
class _ChatGameStatusSection extends ConsumerWidget {
  const _ChatGameStatusSection({
    super.key,
    required this.roomId,
    required this.gameId,
    required this.topPanelListenable,
    required this.historyExpandedListenable,
    required this.onToggleHistory,
    required this.onBetSlip,
    required this.onLongDragon,
  });

  final String roomId;
  final String gameId;
  final ValueListenable<_TopPanel> topPanelListenable;
  final ValueListenable<bool> historyExpandedListenable;
  final VoidCallback onToggleHistory;
  final VoidCallback onBetSlip;
  final VoidCallback onLongDragon;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final currentIssue = ref.watch(
      roomLotteryLiveProvider(roomId).select((s) {
        final g = s.gameById(gameId);
        if (g == null) return '';
        final issue = LotteryPeriodHelper.missedDrawIssue(g) ?? g.currentIssue;
        return issue.isEmpty ? '' : compactIssueNo(issue);
      }),
    );
    if (currentIssue.isEmpty &&
        ref.read(roomLotteryLiveProvider(roomId)).gameById(gameId) == null) {
      return SizedBox(height: 56.h);
    }

    return _GameStatusBar(
      roomId: roomId,
      gameId: gameId,
      currentIssue: currentIssue,
      topPanelListenable: topPanelListenable,
      historyExpandedListenable: historyExpandedListenable,
      onToggleHistory: onToggleHistory,
      onBetSlip: onBetSlip,
      onLongDragon: onLongDragon,
    );
  }
}

/// 期号列宽固定，使「距封盘/封盘中」与下行第一个开奖球左对齐
class _StatusIssueColumn extends StatelessWidget {
  const _StatusIssueColumn({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: HistoryDrawLayout.issueW(),
      child: Text(
        label.isEmpty ? '--' : label,
        textAlign: TextAlign.right,
        maxLines: 1,
        softWrap: false,
        style: HistoryDrawLayout.issueStyle(),
      ),
    );
  }
}

class _GameStatusBar extends StatelessWidget {
  const _GameStatusBar({
    required this.roomId,
    required this.gameId,
    required this.currentIssue,
    required this.topPanelListenable,
    required this.historyExpandedListenable,
    required this.onToggleHistory,
    required this.onBetSlip,
    required this.onLongDragon,
  });

  final String roomId;
  final String gameId;
  final String currentIssue;
  final ValueListenable<_TopPanel> topPanelListenable;
  final ValueListenable<bool> historyExpandedListenable;
  final VoidCallback onToggleHistory;
  final VoidCallback onBetSlip;
  final VoidCallback onLongDragon;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        historyExpandedListenable,
        topPanelListenable,
      ]),
      builder: (_, __) {
        final flushBottom = historyExpandedListenable.value ||
            topPanelListenable.value != _TopPanel.none;
        return Container(
          color: Colors.white,
          padding: EdgeInsets.fromLTRB(
            HistoryDrawLayout.leftPad(),
            8.h,
            HistoryDrawLayout.hPad(),
            // 下拉展开时去掉底 padding，与面板顶边贴死
            flushBottom ? 0 : 8.h,
          ),
          child: Column(
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _StatusIssueColumn(label: currentIssue),
                  SizedBox(width: HistoryDrawLayout.issueGap()),
                  Expanded(
                    child: LiveLotteryPeriodCountdownRow(
                      roomId: roomId,
                      gameId: gameId,
                      showIssue: false,
                      countdownColor: AppColors.countdownGreen,
                    ),
                  ),
                  ValueListenableBuilder<_TopPanel>(
                    valueListenable: topPanelListenable,
                    builder: (_, topPanel, __) {
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          GestureDetector(
                            onTap: onBetSlip,
                            behavior: HitTestBehavior.opaque,
                            child: _pillBtn(
                              '注单',
                              active: topPanel == _TopPanel.betSlip,
                            ),
                          ),
                          SizedBox(width: 6.w),
                          GestureDetector(
                            onTap: onLongDragon,
                            behavior: HitTestBehavior.opaque,
                            child: _pillBtn(
                              '长龙',
                              active: topPanel == _TopPanel.longDragon,
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ],
              ),
              SizedBox(height: 6.h),
              SizedBox(
                height: GameSeries.isPc28(gameId) ? HistoryDrawPanel.pc28RowHeight : HistoryDrawLayout.rowHeight(),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    GameSeries.isPc28(gameId)
                        ? Row(
                            children: [
                              SizedBox(
                                width: HistoryDrawLayout.issueW(),
                                child: Align(
                                  alignment: Alignment.centerRight,
                                  child: LiveLatestDrawIssueText(
                                    roomId: roomId,
                                    gameId: gameId,
                                    compact: true,
                                    emptyLabel: '--',
                                    pendingPlaceholder: false,
                                    style: HistoryDrawLayout.issueStyle(),
                                  ),
                                ),
                              ),
                              SizedBox(width: HistoryDrawLayout.issueGap()),
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: LiveLatestDrawBalls(
                                    roomId: roomId,
                                    gameId: gameId,
                                    pendingPlaceholder: false,
                                    ballSize: 26,
                                    gap: 3,
                                  ),
                                ),
                              ),
                              _historyChevron(),
                            ],
                          )
                        : Pk10AlignRow(
                            issue: LiveLatestDrawIssueText(
                              roomId: roomId,
                              gameId: gameId,
                              compact: true,
                              emptyLabel: '--',
                              pendingPlaceholder: false,
                              style: HistoryDrawLayout.issueStyle(),
                            ),
                            middle: LiveLatestDrawBalls(
                              roomId: roomId,
                              gameId: gameId,
                              pinEdges: true,
                              pendingPlaceholder: false,
                              ballSize: HistoryDrawLayout.ballSize(),
                              digitFontSize: HistoryDrawLayout.ballDigitSize(),
                              gap: HistoryDrawLayout.ballGap(),
                            ),
                            gy: LiveLatestDrawSumText(
                              roomId: roomId,
                              gameId: gameId,
                              prefix: '',
                              pendingPlaceholder: false,
                              style: TextStyle(
                                fontSize: 11.sp,
                                height: 1.1,
                                color: AppColors.danger,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            dt: _historyChevron(),
                          ),
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onToggleHistory,
                        child: const ColoredBox(color: Color(0x00000000)),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _historyChevron() {
    return GestureDetector(
      onTap: onToggleHistory,
      behavior: HitTestBehavior.opaque,
      child: ValueListenableBuilder<bool>(
        valueListenable: historyExpandedListenable,
        builder: (_, expanded, __) {
          return Icon(
            expanded ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
            color: AppColors.primary,
            size: 18.sp,
          );
        },
      ),
    );
  }

  Widget _pillBtn(String text, {bool active = false}) {
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 10.w, vertical: 4.h),
      decoration: BoxDecoration(
        color: active
            ? AppColors.navBlue
            : AppColors.navBlue.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(12.r),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11.sp,
          color: active ? Colors.white : AppColors.navBlue,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

class _FloatingActions extends StatelessWidget {
  const _FloatingActions({
    required this.onSwitchGame,
    required this.onService,
    required this.onMarket,
    this.selectedIndex,
    this.showMarket = true,
  });

  final VoidCallback onSwitchGame;
  final VoidCallback onService;
  final VoidCallback onMarket;
  final int? selectedIndex;
  final bool showMarket;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        _fab(0, Icons.swap_vert, AppColors.navBlue, onSwitchGame),
        SizedBox(height: 10.h),
        _fab(1, Icons.headset_mic, AppColors.navBlue, onService),
        if (showMarket) ...[
          SizedBox(height: 10.h),
          _fab(2, Icons.grid_view, AppColors.navBlue, onMarket),
        ],
      ],
    );
  }

  Widget _fab(int index, IconData icon, Color color, VoidCallback onTap) {
    final selected = selectedIndex == index;
    final size = 40.w;

    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        // 固定槽位，避免选中胶囊撑开把下面按钮顶下去
        height: size,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.centerRight,
          children: [
            if (selected)
              Positioned(
                right: 0,
                top: -6.h,
                bottom: -6.h,
                child: Container(
                  padding: EdgeInsets.fromLTRB(10.w, 6.h, 8.w, 6.h),
                  decoration: BoxDecoration(
                    color: const Color(0xFFD4E9F8),
                    borderRadius: BorderRadius.horizontal(left: Radius.circular(24.r)),
                  ),
                  alignment: Alignment.center,
                  child: SizedBox(width: size, height: size),
                ),
              ),
            Padding(
              padding: EdgeInsets.only(right: 8.w),
              child: Container(
                width: size,
                height: size,
                decoration: BoxDecoration(
                  color: color,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: color.withValues(alpha: 0.35),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: Icon(icon, color: Colors.white, size: 20.sp),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 顶栏正下方下拉槽：历史/注单/长龙紧贴状态栏，不浮在聊天上（避免缝里透消息）。
class _StatusDropdownSlot extends ConsumerWidget {
  const _StatusDropdownSlot({
    required this.roomId,
    required this.gameId,
    required this.historyExpandedListenable,
    required this.historyMountedListenable,
    required this.topPanelListenable,
    required this.rowsListenable,
    required this.historyLoadingListenable,
    required this.betSlipsListenable,
    required this.longDragonRowsListenable,
    required this.longDragonLoadingListenable,
    required this.onHistoryRetry,
    required this.onHistoryEpochChange,
    required this.onCancelBetSlipRow,
  });

  final String roomId;
  final String gameId;
  final ValueListenable<bool> historyExpandedListenable;
  final ValueListenable<bool> historyMountedListenable;
  final ValueListenable<_TopPanel> topPanelListenable;
  final ValueListenable<List<HistoryDrawRow>> rowsListenable;
  final ValueListenable<bool> historyLoadingListenable;
  final ValueListenable<List<BetSlipRow>> betSlipsListenable;
  final ValueListenable<List<LongDragonRow>?> longDragonRowsListenable;
  final ValueListenable<bool> longDragonLoadingListenable;
  final VoidCallback onHistoryRetry;
  final VoidCallback onHistoryEpochChange;
  final Future<void> Function(int index) onCancelBetSlipRow;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        historyExpandedListenable,
        historyMountedListenable,
        topPanelListenable,
      ]),
      builder: (_, __) {
        final hist = historyExpandedListenable.value;
        final top = topPanelListenable.value;
        if (!hist && top == _TopPanel.none) {
          return const SizedBox.shrink();
        }

        Widget panel;
        if (hist) {
          if (!historyMountedListenable.value) {
            return const SizedBox.shrink();
          }
          panel = _HistoryOverlayPanel(
            roomId: roomId,
            gameId: gameId,
            rowsListenable: rowsListenable,
            loadingListenable: historyLoadingListenable,
            onRetry: onHistoryRetry,
            onEpochChange: onHistoryEpochChange,
          );
        } else if (top == _TopPanel.betSlip) {
          panel = ValueListenableBuilder<List<BetSlipRow>>(
            valueListenable: betSlipsListenable,
            builder: (_, rows, __) {
              final issue = ref
                      .read(roomLotteryLiveProvider(roomId))
                      .gameById(gameId)
                      ?.currentIssue ??
                  '';
              final pending = rows
                  .where((r) => issue.isEmpty || r.issue == issue)
                  .toList();
              return BetSlipPanel(
                rows: pending,
                onCancelRow: onCancelBetSlipRow,
              );
            },
          );
        } else {
          panel = ValueListenableBuilder<bool>(
            valueListenable: longDragonLoadingListenable,
            builder: (_, loading, __) {
              if (loading &&
                  (longDragonRowsListenable.value?.isEmpty ?? true)) {
                return SizedBox(
                  height: LongDragonPanel.panelHeight(context),
                  child: const ColoredBox(
                    color: Colors.white,
                    child: AppPageLoading(),
                  ),
                );
              }
              return ValueListenableBuilder<List<LongDragonRow>?>(
                valueListenable: longDragonRowsListenable,
                builder: (_, rows, __) {
                  return LongDragonPanel(rows: rows ?? const []);
                },
              );
            },
          );
        }

        // 白底顶条盖住与状态栏的接缝，滚动时不会透出聊天
        return ColoredBox(
          color: Colors.white,
          child: panel,
        );
      },
    );
  }
}

/// 历史面板：仅在 epoch / 实时态变化时刷新行数据，不在每次 build 重算。
class _HistoryOverlayPanel extends ConsumerStatefulWidget {
  const _HistoryOverlayPanel({
    required this.roomId,
    required this.gameId,
    required this.rowsListenable,
    required this.loadingListenable,
    required this.onRetry,
    required this.onEpochChange,
  });

  final String roomId;
  final String gameId;
  final ValueListenable<List<HistoryDrawRow>> rowsListenable;
  final ValueListenable<bool> loadingListenable;
  final VoidCallback onRetry;
  final VoidCallback onEpochChange;

  @override
  ConsumerState<_HistoryOverlayPanel> createState() => _HistoryOverlayPanelState();
}

class _HistoryOverlayPanelState extends ConsumerState<_HistoryOverlayPanel> {
  Future<void> _onRefresh() async {
    await ref
        .read(roomLotteryLiveProvider(widget.roomId).notifier)
        .refreshDrawHistoryRows(widget.gameId);
    if (mounted) widget.onEpochChange();
  }

  Future<bool> _onLoadMore() async {
    final hasMore = await ref
        .read(roomLotteryLiveProvider(widget.roomId).notifier)
        .loadMoreDrawHistoryRows(widget.gameId);
    if (mounted) widget.onEpochChange();
    return hasMore;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      roomLotteryLiveProvider(widget.roomId).select((s) => s.drawCacheEpoch),
      (_, __) {
        if (mounted) widget.onEpochChange();
      },
    );
    ref.listen(
      roomLotteryLiveProvider(widget.roomId).select((s) {
        final g = s.gameById(widget.gameId);
        if (g == null) return '';
        return latestDrawWatchKey(
          currentIssue: g.currentIssue,
          previousIssue: g.previousIssue,
          previousResults: g.previousResults,
          pendingDraw: LotteryPeriodHelper.missedDrawIssue(g) != null ||
              LotteryPeriodHelper.awaitingDrawRow(g),
        );
      }),
      (_, __) {
        if (mounted) widget.onEpochChange();
      },
    );
    return ValueListenableBuilder<bool>(
      valueListenable: widget.loadingListenable,
      builder: (_, loading, __) {
        return ValueListenableBuilder<List<HistoryDrawRow>>(
          valueListenable: widget.rowsListenable,
          builder: (_, rows, __) {
            return HistoryDrawPanel(
              rows: rows,
              gameId: widget.gameId,
              loading: loading && rows.isEmpty,
              error: false,
              onRetry: widget.onRetry,
              onRefresh: _onRefresh,
              onLoadMore: _onLoadMore,
            );
          },
        );
      },
    );
  }
}

/// 消息列表：持有可原地追加的 List。追加后调用 [changed] 只通知一次，
/// 整表替换走 [value] setter。
class _ChatListNotifier extends ChangeNotifier
    implements ValueListenable<List<ChatMessageModel>> {
  List<ChatMessageModel> _items = <ChatMessageModel>[];

  @override
  List<ChatMessageModel> get value => _items;

  set value(List<ChatMessageModel> next) {
    // 必须是可增长的：帧合并路径会原地 add
    _items = next.isEmpty ? <ChatMessageModel>[] : next;
    notifyListeners();
  }

  void changed() => notifyListeners();
}
