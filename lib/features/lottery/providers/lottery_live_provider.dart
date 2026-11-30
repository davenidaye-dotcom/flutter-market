import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/audio/bgm_prompt.dart';
import '../../../core/network/flyroom_ws_client.dart';
import '../../../core/security/shield_gate.dart';
import '../../../core/network/member_ws_session.dart';
import '../../../core/network/session_kick.dart';
import '../../../core/network/session_store.dart';
import '../../../core/testing/regression_test_flags.dart';
import '../../../data/models/chat_message_model.dart';
import '../../../data/models/lottery_game_model.dart';
import '../../../data/repositories/lottery_repository.dart';
import '../../../data/repositories/providers.dart';
import '../../../shared/format/game_series.dart';
import '../../auth/providers/auth_session_provider.dart';
import '../../host/providers/host_apply_notice_provider.dart';
import '../../room/cs_unread.dart';
import '../engine/lottery_period_engine.dart';
import '../hall_title.dart';
import '../services/bet_executor.dart';
import '../services/chat_diag.dart';
import '../services/chat_push_cache.dart';
import '../utils/bet_receipt_format.dart';
import '../utils/check_card_format.dart';
import '../utils/draw_history_rows.dart';
import '../utils/lottery_period_ui.dart';
import '../utils/chat_timeline.dart';
import '../widgets/history_draw_panel.dart';
import '../../../core/time/server_clock.dart';

export '../services/chat_push_cache.dart' show LotteryChatPush;

/// Room lottery live session shared by hall / chat / market.
class RoomLotteryLiveState {
  const RoomLotteryLiveState({
    this.games = const [],
    this.announcement = '\u6b22\u8fce\u8fdb\u5165\u672c\u623f\u95f4',
    this.points = 0,
    this.turnover = 0,
    this.winLoss = 0,
    this.rebate = 0,
    this.isTrialAccount = false,
    this.ready = false,
    this.loadError,
    this.drawCacheEpoch = 0,
    this.uiTick = 0,
    this.interactionPaused = false,
    this.betConfirm = false,
    this.showQuick = true,
    this.longDragonEpoch = 0,
  });

  final List<LotteryGameModel> games;
  final String announcement;
  /// 顶栏金额：保留小数，展示侧用 displayNumber 抹零。
  final num points;
  final num turnover;
  final num winLoss;
  final num rebate;
  /// 本房会员 playMode=TRIAL（试玩号）
  final bool isTrialAccount;
  final bool ready;
  final String? loadError;
  /// 本地开奖缓存变更代次，供历史面板刷新
  final int drawCacheEpoch;
  /// 房间级 1s 节拍：倒计时 UI 只监听此字段，避免 N 个 Timer + 全量 games 重建
  final int uiTick;
  /// 聊天/键盘交互中：暂停 ticker、磁盘落盘
  final bool interactionPaused;
  /// 房主「下注确认」开关
  final bool betConfirm;
  /// 房主「显示快捷」。关则聊天页不显示盘口入口。
  final bool showQuick;
  /// 长龙 WS/HTTP 更新代次
  final int longDragonEpoch;

  LotteryGameModel? gameById(String id) {
    for (final g in games) {
      if (g.id == id) return g;
    }
    return null;
  }

  RoomLotteryLiveState copyWith({
    List<LotteryGameModel>? games,
    String? announcement,
    num? points,
    num? turnover,
    num? winLoss,
    num? rebate,
    bool? isTrialAccount,
    bool? ready,
    String? loadError,
    bool clearLoadError = false,
    int? drawCacheEpoch,
    int? uiTick,
    bool? interactionPaused,
    bool? betConfirm,
    bool? showQuick,
    int? longDragonEpoch,
  }) {
    return RoomLotteryLiveState(
      games: games ?? this.games,
      announcement: announcement ?? this.announcement,
      points: points ?? this.points,
      turnover: turnover ?? this.turnover,
      winLoss: winLoss ?? this.winLoss,
      rebate: rebate ?? this.rebate,
      isTrialAccount: isTrialAccount ?? this.isTrialAccount,
      ready: ready ?? this.ready,
      loadError: clearLoadError ? null : (loadError ?? this.loadError),
      drawCacheEpoch: drawCacheEpoch ?? this.drawCacheEpoch,
      uiTick: uiTick ?? this.uiTick,
      interactionPaused: interactionPaused ?? this.interactionPaused,
      betConfirm: betConfirm ?? this.betConfirm,
      showQuick: showQuick ?? this.showQuick,
      longDragonEpoch: longDragonEpoch ?? this.longDragonEpoch,
    );
  }
}

class RoomLotteryLiveNotifier extends StateNotifier<RoomLotteryLiveState> {
  RoomLotteryLiveNotifier(this._ref, this.roomId)
      : super(RoomLotteryLiveState(
          showQuick: SessionStore.instance.showQuick,
          betConfirm: SessionStore.instance.betConfirm,
        )) {
    ShieldGate.addPortListener(_onShieldPortChanged);
    ChatDiag.startFrames();
  }

  void _onShieldPortChanged() {
    if (_wsDisposed || _ws == null || _wsShared) return;
    unawaited(_connectWsImpl(isHost: _wsIsHost, games: state.games, isReconnect: true));
  }

  final Ref _ref;
  final String roomId;
  final _engine = LotteryPeriodEngine();

  Timer? _ticker;
  Future<void>? _loading;
  FlyroomWsClient? _ws;
  StreamSubscription? _wsSub;
  bool _wsConnected = false;
  bool _wsDisposed = false;
  Timer? _wsReconnectTimer;
  int _wsReconnectAttempt = 0;
  bool _wsIsHost = false;
  bool _wsShared = false;
  bool _sessionHeld = false;
  VoidCallback? _sharedLost;
  int _wsConnectGen = 0;
  /// 推送代际。推送写入后，更早发出的公告/房间请求不能把入口写回去。
  int _showQuickRev = 0;
  /// 下注确认推送代际。和显示快捷同一条房间消息，单独防 HTTP 回写。
  int _betConfirmRev = 0;
  /// 顶栏积分代际。推送或本地点改之后，更早发出的钱包查询不能盖回去。
  int _pointsRev = 0;
  /// 已写入的钱包帧序号。更小的 WALLET_DELTA / 房间合计丢掉。
  int _appliedWalletSeq = 0;
  /// 只让最后一次拉开关的请求落盘，避免进房请求盖住重连对齐。
  int _showQuickHttpSeq = 0;
  int _betConfirmHttpSeq = 0;
  Timer? _showQuickPoll;
  Future<void>? _wsConnectInflight;
  final Set<String> _wsSubscribedTopics = {};
  bool _dashSubscribed = false;
  final _dashSnapController = StreamController<Map<String, dynamic>>.broadcast();
  final _chatPushController = StreamController<LotteryChatPush>.broadcast();
  /// RESYNC 后台补拉完成：页面据此整表重算（gameId 或 '*'）。
  final _chatResyncController = StreamController<String>.broadcast();
  /// CONNECTED 事件宣告的服务端能力，如 BET。
  Set<String> _wsFeatures = const {};
  final Map<String, DateTime> _resyncLastAt = {};
  final Map<String, Timer> _resyncTimers = {};
  static const _resyncMinGap = Duration(seconds: 5);
  final Map<String, _ChatHistoryState> _chatHistory = {};
  /// CHECK_SELF 先于核对卡到达时暂存。
  final List<_PendingCheckSelf> _pendingCheckSelf = [];
  late final BetExecutor _betExecutor = BetExecutor(
    wsAvailable: () =>
        _wsConnected &&
        (_ws?.isConnected ?? false) &&
        _wsFeatures.contains('BET'),
    sendWs: (reqId, body) {
      final ws = _ws;
      if (ws == null || !ws.isConnected) return false;
      final data = Map<String, dynamic>.from(body);
      final token = SessionStore.instance.accessToken;
      if (token != null && token.isNotEmpty) {
        data['token'] = token;
      }
      ws.send({'action': 'BET', 'data': data});
      return true;
    },
    poll: (reqId) =>
        _ref.read(lotteryRepositoryProvider).pollBetByReqId(reqId),
  );
  final _csPushController = StreamController<CsChatPush>.broadcast();
  bool _drawHistoryPreloaded = false;
  final Map<String, Future<void>> _drawLoadByGame = {};
  final Map<String, Future<void>> _gameTimelinePreloadByGame = {};
  final Map<String, List<HistoryDrawRow>> _apiDrawRowsByGame = {};
  final Map<String, int> _drawHistoryPageByGame = {};
  final Map<String, bool> _drawHistoryHasMoreByGame = {};
  Timer? _gamesRefreshDebounce;
  Future<void>? _gamesRefreshInflight;
  bool _gamesRefreshAgain = false;
  DateTime? _gamesRefreshStarted;
  int _gamesRefreshGen = 0;
  static const _periodRefreshTimeout = Duration(seconds: 5);
  static const _periodRefreshStale = Duration(seconds: 3);
  Timer? _drawCacheBumpDebounce;
  final Map<String, Timer> _reconcileDebounceByGame = {};
  int _uiInteractionPause = 0;
  Timer? _drawPollDebounce;
  Timer? _drawWatchdog;
  Completer<void>? _periodSyncCompleter;
  Set<String>? _periodSyncPending;
  /// 进聊天页装载中：禁止封盘抢先上屏。
  final Set<String> _chatBootstrapping = {};
  /// 当前打开的彩种。空表示人在大厅，只订轻量期态。
  String? _openGameId;
  /// 防 SETTLE_RESULT 重复乐观加分（多实例/重推）
  final Set<String> _settleOptimisticApplied = {};
  /// 这一期结算的顶栏快照。查询和仍是结算前的合计都不能盖住它。
  _SettleHeaderWatch? _settleWatch;
  Timer? _settleWatchTimer;
  int _settleWatchGen = 0;
  static const _settleProbeAt = <Duration>[
    Duration(milliseconds: 500),
    Duration(seconds: 2),
    Duration(seconds: 6),
  ];
  /// WIN_LIST 若早于开奖卡片到达，先挂起，等 DRAW 上屏后再推，避免核对插在开奖上方闪一下。
  final Map<String, _PendingWinList> _pendingWinListByKey = {};
  /// 开奖卡或封盘线已上屏、同期核对卡还没到时，每期只补拉一次聊天页。
  final Map<String, Timer> _checkCardPullTimers = {};
  final Set<String> _checkCardPullOnce = {};
  /// 封盘预警、封盘线、核对补拉每期只做一次。每秒重写会整表扫缓存。
  final Set<String> _ceremonyOnce = {};
  /// gameType → 近50期长龙 items（与后端 LONG_DRAGON / HTTP 同源）
  final Map<String, List<Map<String, dynamic>>> _longDragonByGame = {};

  Stream<LotteryChatPush> get chatPushes => _chatPushController.stream;

  Stream<String> get chatResyncs => _chatResyncController.stream;

  /// 一次用户下注：WS 优先（BET_ACK ≤3s）→ HTTP 兜底 → 按 reqId 轮询。
  /// 同一次下注的重试必须传同一个 [requestId]。
  Future<BetSubmitResult> submitBetRouted({
    required String gameId,
    required String command,
    String? issueNo,
    List<Map<String, dynamic>>? items,
    required String requestId,
  }) {
    final repo = _ref.read(lotteryRepositoryProvider);
    return _betExecutor.submit(
      requestId,
      LotteryRepository.buildBetBody(
        gameId: gameId,
        command: command,
        issueNo: issueNo,
        items: items,
        requestId: requestId,
        roomId: _pageNumeric(),
      ),
      () => repo.submitBet(
        roomId: roomId,
        gameId: gameId,
        command: command,
        issueNo: issueNo,
        items: items,
        requestId: requestId,
      ),
    );
  }

  List<Map<String, dynamic>>? longDragonItems(String gameId) {
    final id = gameId.trim();
    if (id.isEmpty) return null;
    return _longDragonByGame[id];
  }

  void cacheLongDragon(String gameId, List<Map<String, dynamic>> items) {
    final id = gameId.trim();
    if (id.isEmpty) return;
    _longDragonByGame[id] = List<Map<String, dynamic>>.from(items);
    if (!mounted) return;
    state = state.copyWith(longDragonEpoch: state.longDragonEpoch + 1);
  }

  Stream<CsChatPush> get csPushes => _csPushController.stream;

  bool get drawHistoryPreloaded => _drawHistoryPreloaded;

  // ── interaction pause ──

  void pauseForInteraction() {
    _uiInteractionPause++;
    // 只暂停聊天落盘。期态秒针在节拍里照走，下注页不能停表。
    ChatPushCache.instance.suspendPersist();
    if (_uiInteractionPause == 1) {
      state = state.copyWith(interactionPaused: true);
    }
  }

  void resumeFromInteraction() {
    if (_uiInteractionPause > 0) _uiInteractionPause--;
    if (_uiInteractionPause == 0) {
      ChatPushCache.instance.resumePersist();
      state = state.copyWith(interactionPaused: false);
      _ensureTickerRunning();
    }
  }

  Stream<Map<String, dynamic>> get dashSnapshots => _dashSnapController.stream;

  /// 管理中心可见才订 room:{id}:dash。离开 Tab 必须关掉。
  void setDashSubscribed(bool on) {
    if (_dashSubscribed == on) return;
    _dashSubscribed = on;
    _syncWsSubscriptions();
  }

  /// 打开一个彩种：先订这个彩种的房间频道。空则回到大厅轻量期态。
  void setOpenGameId(String? gameId) {
    final next = (gameId ?? '').trim();
    final normalized = next.isEmpty ? null : next;
    if (_openGameId == normalized) return;
    _openGameId = normalized;
    _syncWsSubscriptions();
    _syncDrawingWatchdog();
    if (normalized != null && mounted) {
      _ensureLiveCeremony(normalized);
    }
  }

  // ── public period APIs ──

  int countdownFor(String gameId) =>
      _engine.countdownFor(gameId, ServerClock.now());

  LotteryGameModel? displayGameFor(String gameId) {
    final named = state.gameById(gameId);
    final g = _engine.displayGame(gameId, ServerClock.now());
    if (g.id.isEmpty && named == null) return null;
    return g.copyWith(
      name: named?.name.isNotEmpty == true ? named!.name : g.name,
    );
  }

  Future<void> ensureLoaded() {
    if (state.ready && state.loadError == null) {
      _ensureTickerRunning();
      _ensureShowQuickPoll();
      if (!_wsDisposed && _isCurrentSessionRoom()) {
        final isHost = _ref.read(authSessionProvider).isHostSide;
        if (!_wsConnected || _wsIsHost != isHost) {
          unawaited(_reconnectIfNeeded());
        }
      }
      return Future.value();
    }
    return _loading ??= _load();
  }

  Future<void> _reconnectIfNeeded() async {
    if (!mounted || _wsDisposed || state.games.isEmpty) return;
    final isHost = _ref.read(authSessionProvider).isHostSide;
    if (_wsConnected && _wsIsHost == isHost) return;
    await _connectWs(isHost: isHost, games: state.games, isReconnect: true);
  }

  /// 冷启动 / 重进房：等全部彩种 WS 首期 tick，避免 HTTP 整期秒数闪一下。
  Future<void> awaitPeriodLiveSync({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_engine.allWsSynced) return;
    final deadline = DateTime.now().add(timeout);
    while (mounted && !_engine.allWsSynced) {
      if (DateTime.now().isAfter(deadline)) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  void _completePeriodSync() {
    _periodSyncPending = null;
    final c = _periodSyncCompleter;
    if (c != null && !c.isCompleted) c.complete();
    _periodSyncCompleter = null;
  }

  Future<void> _finishPeriodLiveSyncInBackground() async {
    await awaitPeriodLiveSync();
    _completePeriodSync();
  }

  bool isGameWsSynced(String gameId) => _engine.isGameWsSynced(gameId);

  void applyShowQuick(bool on) {
    _showQuickRev++;
    _writeShowQuick(on);
  }

  void applyBetConfirm(bool on) {
    _betConfirmRev++;
    _writeBetConfirm(on);
  }

  void _writeShowQuick(bool on) {
    if (state.showQuick != on) {
      state = state.copyWith(showQuick: on);
    }
    unawaited(SessionStore.instance.setShowQuick(on));
  }

  void _writeBetConfirm(bool on) {
    if (state.betConfirm != on) {
      state = state.copyWith(betConfirm: on);
    }
    unawaited(SessionStore.instance.setBetConfirm(on));
  }

  Future<void> retryLoad() async {
    _loading = null;
    _drawHistoryPreloaded = false;
    _gameTimelinePreloadByGame.clear();
    _engine.reset();
    state = RoomLotteryLiveState(
      showQuick: SessionStore.instance.showQuick,
      betConfirm: SessionStore.instance.betConfirm,
    );
    await ensureLoaded();
  }

  void debugInjectWsEvent(Map<String, dynamic> event) {
    _onWsEvent(event);
  }

  void applyServerPatch(LotteryGameModel patch, {DateTime? sealAt}) {
    if (!mounted) return;
    _engine.patchGame(patch, ServerClock.now());
    _publishGames();
    _ensureShownDraw(patch.id);
    _ensureTickerRunning();
  }

  int get pointsRev => _pointsRev;

  /// 下分刚冻结、推送还没到时先减顶栏。推送若已写入则不再减，返回 false。
  bool applyAvailableDeltaIfUnchanged(int seenRev, num delta) {
    if (!mounted || seenRev != _pointsRev) return false;
    _pointsRev++;
    final next = state.points + delta;
    state = state.copyWith(points: next < 0 ? 0 : next);
    return true;
  }

  /// [seenRev] 用发出查询之前的顶栏代际。这期间来过资金帧，整包丢掉，避免旧数盖住结算推送。
  Future<void> refreshWallet({int? seenRev}) async {
    if (!mounted) return;
    final rev = seenRev ?? _pointsRev;
    if (_ref.read(authSessionProvider).isHostSide) {
      try {
        final header = await _ref.read(ownerRepositoryProvider).getHeaderSummary();
        if (!mounted || rev != _pointsRev) return;
        state = state.copyWith(
          points: _toNum(header['balance']),
          turnover: _toNum(header['turnover']),
          winLoss: _toNum(header['playerWinLoss'] ?? header['winLoss']),
          rebate: _toNum(header['rebate']),
        );
      } catch (_) {}
      return;
    }
    try {
      final wallet = await _ref.read(walletRepositoryProvider).getSummary(roomId);
      if (!mounted || rev != _pointsRev) return;
      // 房间顶栏只用 available；总资产给钱包/申请记录
      state = state.copyWith(
        points: wallet.availablePoints,
        turnover: wallet.todayTurnover,
        winLoss: wallet.todayWinLoss,
        rebate: wallet.paidRebate,
        isTrialAccount: wallet.isTrial,
      );
    } catch (_) {}
  }

  // ── draw history (chat cache only, never mutates engine) ──

  List<HistoryDrawRow> drawHistoryForGame(String gameId) {
    final api = _apiDrawRowsByGame[gameId] ?? const <HistoryDrawRow>[];
    // 面板翻页以 API 页为准；有 API 数据时不再用聊天缓存顶满，否则上拉更老期会被 take 丢掉
    if (api.isNotEmpty) {
      return api.take(HistoryDrawPanel.maxCachedRows).toList(growable: false);
    }
    final local = ChatPushCache.instance.historyDrawRowsForGame(
      roomId,
      gameId,
      maxRows: HistoryDrawPanel.maxCachedRows,
    );
    return local;
  }

  bool drawHistoryHasMore(String gameId) =>
      _drawHistoryHasMoreByGame[gameId] ?? true;

  Future<void> refreshDrawHistoryRows(String gameId) async {
    if (gameId.isEmpty) return;
    final inflight = _drawLoadByGame[gameId];
    if (inflight != null) {
      await inflight;
      return;
    }
    // 用户下拉刷新：重置到第 1 页
    final future = _fetchDrawHistoryRowsFromApi(
      gameId,
      pageNum: 1,
      append: false,
      resetPages: true,
    );
    _drawLoadByGame[gameId] = future;
    try {
      await future;
    } finally {
      _drawLoadByGame.remove(gameId);
    }
  }

  /// 上拉加载更多历史期。返回 false 表示没有更多了。
  Future<bool> loadMoreDrawHistoryRows(String gameId) async {
    if (gameId.isEmpty) return false;
    if (!(_drawHistoryHasMoreByGame[gameId] ?? true)) return false;
    final inflight = _drawLoadByGame[gameId];
    if (inflight != null) {
      await inflight;
      if (!(_drawHistoryHasMoreByGame[gameId] ?? false)) return false;
    }
    final nextPage = (_drawHistoryPageByGame[gameId] ?? 1) + 1;
    final future = _fetchDrawHistoryRowsFromApi(
      gameId,
      pageNum: nextPage,
      append: true,
      resetPages: false,
    );
    _drawLoadByGame[gameId] = future;
    try {
      await future;
    } finally {
      _drawLoadByGame.remove(gameId);
    }
    return _drawHistoryHasMoreByGame[gameId] ?? false;
  }

  Future<void> _fetchDrawHistoryRowsFromApi(
    String gameId, {
    required int pageNum,
    required bool append,
    bool resetPages = false,
  }) async {
    try {
      final isHost = _ref.read(authSessionProvider).isHostSide;
      final page = await _ref.read(lotteryRepositoryProvider).getDrawHistory(
            gameId: gameId,
            asOwner: isHost,
            pageNum: pageNum,
            pageSize: HistoryDrawPanel.pageSize,
          );
      if (!mounted) return;
      final rows = drawHistoryRowsFromApi(
        page.rows,
        keepZero: GameSeries.isPc28(gameId),
      );
      final existing = _apiDrawRowsByGame[gameId] ?? const <HistoryDrawRow>[];
      final List<HistoryDrawRow> next;
      if (append) {
        next = _mergeApiHistoryByExactIssue(existing, rows);
      } else if (resetPages || existing.isEmpty) {
        next = rows;
      } else {
        // 后台回补：只把第 1 页最新并进去，保留已翻页的更老数据
        next = _mergeApiHistoryByExactIssue(rows, existing);
      }
      final capped =
          next.take(HistoryDrawPanel.maxCachedRows).toList(growable: false);
      _apiDrawRowsByGame[gameId] = capped;
      if (resetPages || !append) {
        if (resetPages || existing.isEmpty) {
          _drawHistoryPageByGame[gameId] = pageNum;
        }
      } else {
        _drawHistoryPageByGame[gameId] = pageNum;
      }
      final loaded = capped.length;
      final total = page.total;
      // 以服务端 total 为准；total 缺失时仅当本页满页才继续
      if (total > 0) {
        _drawHistoryHasMoreByGame[gameId] =
            loaded < HistoryDrawPanel.maxCachedRows && loaded < total;
      } else {
        _drawHistoryHasMoreByGame[gameId] =
            loaded < HistoryDrawPanel.maxCachedRows &&
            rows.length >= HistoryDrawPanel.pageSize;
      }
      if (!append && rows.isNotEmpty) {
        applyServerDraws(
          gameId: gameId,
          draws: drawRowsToResultMessages(rows, gameId: gameId),
          bumpCache: false,
        );
      }
      _bumpDrawCache();
    } catch (_) {
      if (!append && resetPages) rethrow;
    }
  }

  /// API 翻页去重：按完整期号，避免后四位碰撞把新页吃掉。
  List<HistoryDrawRow> _mergeApiHistoryByExactIssue(
    List<HistoryDrawRow> primary,
    List<HistoryDrawRow> secondary,
  ) {
    final seen = <String>{};
    final out = <HistoryDrawRow>[];
    for (final row in [...primary, ...secondary]) {
      final key = row.issue.trim();
      if (key.isEmpty || seen.contains(key)) continue;
      seen.add(key);
      out.add(row);
    }
    out.sort((a, b) {
      final ai = int.tryParse(a.issue) ?? 0;
      final bi = int.tryParse(b.issue) ?? 0;
      if (ai != bi) return bi.compareTo(ai);
      return b.issue.length.compareTo(a.issue.length);
    });
    return out;
  }

  void applyServerDraws({
    required String gameId,
    required List<ChatMessageModel> draws,
    bool bumpCache = true,
  }) {
    if (draws.isEmpty) return;
    ChatPushCache.instance.syncDrawsFromApi(
      roomId: roomId,
      gameId: gameId,
      draws: draws,
    );
    for (final d in draws) {
      final issue = extractIssue(d);
      if (issue != null && issue.isNotEmpty) {
        _flushPendingWinList(gameId, issue);
      }
    }
    if (bumpCache) _bumpDrawCache();
  }

  Future<void> ensureDrawHistoryForGame(String gameId) async {
    await refreshDrawHistoryRows(gameId);
  }

  /// 开奖历史面板可按需拉 HTTP；聊天时间线不再补开奖卡。
  Future<void> reconcileChatDraws(String gameId) async {
    if (gameId.isEmpty || !mounted) return;
    if (_engine.hasHeldDraws(gameId)) return;
    await _fetchDrawHistoryRowsFromApi(
      gameId,
      pageNum: 1,
      append: false,
      resetPages: false,
    );
  }

  void scheduleReconcileChatDraws(String gameId) {
    if (gameId.isEmpty) return;
    _reconcileDebounceByGame[gameId]?.cancel();
    _reconcileDebounceByGame[gameId] = Timer(const Duration(milliseconds: 600), () {
      _reconcileDebounceByGame.remove(gameId);
      if (!mounted) return;
      // 仅刷新开奖历史面板数据，不往聊天补开奖结果卡
      unawaited(reconcileChatDraws(gameId));
    });
  }

  void _bumpDrawCache() {
    if (!mounted) return;
    _drawCacheBumpDebounce?.cancel();
    _drawCacheBumpDebounce = Timer(const Duration(milliseconds: 400), () {
      _drawCacheBumpDebounce = null;
      if (!mounted) return;
      state = state.copyWith(drawCacheEpoch: state.drawCacheEpoch + 1);
    });
  }

  // ── chat timeline ──

  Future<void> ensureDrawHistoryPreloaded() async {
    // 进房不再预拉全部彩种。磁盘缓冲够首屏；点开哪个再 HTTP 拉哪个。
    await ensureChatBufferLoaded();
    _drawHistoryPreloaded = true;
  }

  Future<void> ensureGameTimelinePreloaded(String gameId) async {
    if (gameId.isEmpty) return;
    await ensureChatBufferLoaded();
    await _preloadGameTimeline(gameId);
  }

  Future<void> ensureChatBufferLoaded() =>
      ChatPushCache.instance.ensureRoomLoaded(roomId);

  List<ChatMessageModel> bufferedChatForGame(String gameId) {
    return ChatPushCache.instance.bufferedForGame(roomId, gameId);
  }

  List<ChatMessageModel> timelineForGame(String gameId) {
    return ChatPushCache.instance.timelineForGame(
      roomId,
      gameId,
      syntheticSeals: true,
    );
  }

  List<ChatMessageModel> freshTimelineForGame(String gameId) {
    return ChatPushCache.instance.freshTimelineForGame(
      roomId,
      gameId,
      syntheticSeals: true,
    );
  }

  Future<List<ChatMessageModel>> timelineForGameAsync(String gameId) {
    return ChatPushCache.instance.timelineForGameAsync(
      roomId,
      gameId,
      syntheticSeals: true,
    );
  }

  Future<void> prepareChatTimeline(
    String gameId, {
    bool forceNetwork = false,
  }) async {
    if (gameId.isEmpty) return;
    _chatBootstrapping.add(gameId);
    try {
      await ensureChatBufferLoaded();
      if (!mounted) return;
      // 先用缓存 seq 垫一档，首页 HTTP 再用响应头盖成精确游标。
      // 暖启动也不能跳过首页：不上网就没有 X-Chat-Next-Before-Seq，上拉会停住。
      _ensureChatHistoryCursor(gameId);
      await Future.wait([
        refreshDrawHistoryRows(gameId),
        loadChatMessagesFromServer(gameId),
      ]);
    } finally {
      _chatBootstrapping.remove(gameId);
      if (mounted) _ensureLiveCeremony(gameId);
    }
  }

  bool isChatTimelineWarm(String gameId) {
    if (gameId.isEmpty) return false;
    // 有任意已推送消息即暖。不在这里排时间线，避免进聊天为了一个布尔值卡住界面。
    return ChatPushCache.instance
        .messagesForGameTimeline(roomId, gameId)
        .isNotEmpty;
  }

  /// 后台挂起太久再回来：旧连接多半已经半开，先强制重连，再丢掉该彩种内存消息，用历史接口整页盖上。
  Future<void> replaceChatAfterBackground(String gameId) async {
    if (!mounted || gameId.isEmpty) return;
    if (!_wsDisposed) {
      await _connectWs(
        isHost: _ref.read(authSessionProvider).isHostSide,
        games: state.games,
        isReconnect: true,
        force: true,
      );
      _ensureTickerRunning();
    }
    if (!mounted) return;
    try {
      final isHost = _ref.read(authSessionProvider).isHostSide;
      final page = await _ref.read(lotteryRepositoryProvider).getChatPage(
            roomId: roomId,
            gameId: gameId,
            asOwner: isHost,
            limit: ChatPushCache.chatHistoryIssueLimit,
          );
      if (!mounted || page.messages.isEmpty) return;
      ChatPushCache.instance.dropGame(roomId, gameId);
      _chatHistory.remove(gameId);
      _ingestServerChatMessages(gameId, page.messages);
      _noteNewestPage(
        gameId,
        page.messages,
        nextBeforeSeq: page.nextBeforeSeq,
        hasMore: page.hasMore,
      );
      _bumpDrawCache();
      if (!_chatResyncController.isClosed) {
        _chatResyncController.add(gameId);
      }
    } catch (_) {}
  }

  /// 最新一页（≤50 条 + 开奖卡）。会员接口用响应头里的游标记下"往上翻"的起点。
  Future<void> loadChatMessagesFromServer(String gameId) async {
    try {
      final isHost = _ref.read(authSessionProvider).isHostSide;
      final page = await _ref.read(lotteryRepositoryProvider).getChatPage(
            roomId: roomId,
            gameId: gameId,
            asOwner: isHost,
            limit: ChatPushCache.chatHistoryIssueLimit,
          );
      if (!mounted) return;
      _ingestServerChatMessages(gameId, page.messages);
      _noteNewestPage(
        gameId,
        page.messages,
        nextBeforeSeq: page.nextBeforeSeq,
        hasMore: page.hasMore,
      );
      _bumpDrawCache();
    } catch (_) {}
  }

  /// 进房：每彩种只要最新一页。
  Future<void> loadAllChatMessagesFromServer() async {
    try {
      final grouped = await _ref
          .read(lotteryRepositoryProvider)
          .getAllRoomDrawMessages(roomId: roomId);
      if (!mounted) return;
      for (final entry in grouped.entries) {
        _ingestServerChatMessages(entry.key, entry.value);
        // /all 没有响应头：没有更精确游标时，用本页最小 seq+1（不含卡片）兜底
        _noteNewestPage(entry.key, entry.value, derivedOnly: true);
      }
      _bumpDrawCache();
    } catch (_) {}
  }

  int? _minBetSeq(List<ChatMessageModel> msgs) {
    int? min;
    for (final m in msgs) {
      if (m.seq <= 0) continue;
      if (m.type != ChatMessageType.text &&
          m.type != ChatMessageType.betReceipt) {
        continue;
      }
      if (min == null || m.seq < min) min = m.seq;
    }
    return min;
  }

  void _noteNewestPage(
    String gameId,
    List<ChatMessageModel> msgs, {
    int? nextBeforeSeq,
    bool? hasMore,
    bool derivedOnly = false,
  }) {
    final prev = _chatHistory[gameId];
    // 已经往上翻过：后台最新页不能把游标拨回去
    if (prev != null && prev.advanced) return;
    // 有头的精确游标优先；/all 兜底不覆盖已有的精确游标
    if (derivedOnly && prev != null && prev.exact) return;
    final min = _minBetSeq(msgs) ?? _minAnySeq(msgs);
    if (nextBeforeSeq != null) {
      final cursor = nextBeforeSeq > 0 ? nextBeforeSeq : (min ?? 0);
      _chatHistory[gameId] = _ChatHistoryState(
        nextBeforeSeq: cursor,
        hasMore: hasMore ?? cursor > 0,
        exact: nextBeforeSeq > 0,
      );
      return;
    }
    // 首页只物化近几期，条数不到 50 不等于没有更早。没带头时有 seq 就当还能翻。
    _chatHistory[gameId] = _ChatHistoryState(
      nextBeforeSeq: min ?? 0,
      hasMore: min != null && min > 0 && (hasMore ?? true),
    );
  }

  int? _minAnySeq(List<ChatMessageModel> msgs) {
    int? min;
    for (final m in msgs) {
      if (m.seq <= 0) continue;
      if (min == null || m.seq < min) min = m.seq;
    }
    return min;
  }

  /// 首页 HTTP 回来前：用缓存里最小 seq 垫游标，避免上拉被当成没有更多。
  void _ensureChatHistoryCursor(String gameId) {
    if (gameId.isEmpty || _chatHistory[gameId] != null) return;
    final msgs = ChatPushCache.instance.messagesForGameTimeline(roomId, gameId);
    if (msgs.isEmpty) return;
    final min = _minBetSeq(msgs) ?? _minAnySeq(msgs);
    if (min == null || min <= 0) return;
    _chatHistory[gameId] = _ChatHistoryState(
      nextBeforeSeq: min,
      hasMore: true,
    );
  }

  bool chatHistoryHasMore(String gameId) {
    _ensureChatHistoryCursor(gameId);
    final st = _chatHistory[gameId];
    if (st == null || !st.hasMore) return false;
    return ChatPushCache.instance.windowedCount(roomId, gameId) <
        ChatPushCache.chatWindowSize;
  }

  /// 滚到顶：加载上一页并并入缓存最前面。返回本次新增条数（0 = 没有更多）。
  Future<int> loadOlderChatMessages(String gameId) {
    _ensureChatHistoryCursor(gameId);
    final st = _chatHistory[gameId];
    if (st == null || !chatHistoryHasMore(gameId)) return Future.value(0);
    return st.inflight ??= _loadOlderChat(gameId, st).whenComplete(() {
      st.inflight = null;
    });
  }

  Future<int> _loadOlderChat(String gameId, _ChatHistoryState st) async {
    try {
      final isHost = _ref.read(authSessionProvider).isHostSide;
      final page = await _ref.read(lotteryRepositoryProvider).getChatPage(
            roomId: roomId,
            gameId: gameId,
            asOwner: isHost,
            beforeSeq: st.nextBeforeSeq,
            size: LotteryRepository.chatPageSize,
          );
      if (!mounted) return 0;
      final tagged = [for (final m in page.messages) _tagSelfBetMessage(m)];
      final added = ChatPushCache.instance.prependHistory(
        roomId: roomId,
        gameId: gameId,
        older: tagged,
      );
      st.advanced = true;
      final next = page.nextBeforeSeq ?? _minBetSeq(page.messages);
      st.nextBeforeSeq = next ?? 0;
      st.hasMore = page.messages.isNotEmpty &&
          next != null &&
          next > 0 &&
          (page.hasMore ?? true);
      if (ChatPushCache.instance.windowedCount(roomId, gameId) >=
          ChatPushCache.chatWindowSize) {
        st.hasMore = false;
      }
      return added;
    } catch (_) {
      return 0;
    }
  }

  /// 自己的注单文字标 isSelf（靠右）；优先 accountId，其次昵称兜底。
  /// 标为自己后若头像为空，回填当前登录用户头像。
  ChatMessageModel _tagSelfBetMessage(
    ChatMessageModel m, {
    String accountId = '',
  }) {
    if (m.type != ChatMessageType.text) return m;
    final user = _ref.read(authSessionProvider).user;
    final myId = (user?.id ?? '').trim();
    final aid = accountId.trim().isNotEmpty
        ? accountId.trim()
        : (m.accountId ?? '').trim();
    var tagged = m;
    if (!m.isSelf) {
      if (myId.isNotEmpty && aid.isNotEmpty && aid == myId) {
        tagged = m.copyWith(isSelf: true, accountId: aid);
      } else {
        final nick = (user?.nickname ?? '').trim();
        if (aid.isEmpty && nick.isNotEmpty && m.sender.trim() == nick) {
          tagged = m.copyWith(isSelf: true);
        }
      }
    }
    if (!tagged.isSelf) return tagged;
    final existingAv = tagged.avatarUrl?.trim() ?? '';
    if (existingAv.isNotEmpty) return tagged;
    final mine = (user?.avatarUrl ?? '').trim();
    if (mine.isEmpty) return tagged;
    return tagged.copyWith(avatarUrl: mine);
  }

  void _ingestServerChatMessages(
    String gameId,
    List<ChatMessageModel> msgs,
  ) {
    if (msgs.isEmpty) return;
    final cache = ChatPushCache.instance;
    // 先开奖卡、再其它、最后中奖核对：同批 HTTP 内也能 flush pending。
    final ordered = [...msgs]..sort((a, b) {
        int rank(ChatMessageModel m) {
          if (m.type == ChatMessageType.resultCard) return 0;
          if (m.type == ChatMessageType.winCheck) return 2;
          return 1;
        }

        return rank(a).compareTo(rank(b));
      });
    for (final raw in ordered) {
      final m = _tagSelfBetMessage(raw);
      final issue = extractIssue(m);
      final String key;
      if (m.type == ChatMessageType.resultCard &&
          issue != null &&
          issue.isNotEmpty) {
        key = drawChatMessageId(gameId, issue);
      } else {
        key = m.id.isNotEmpty
            ? m.id
            : 'api-${m.type.name}-${issue ?? ''}-${m.content.hashCode}';
      }
      cache.pushOnce(
        roomId: roomId,
        dedupeKey: key,
        gameId: gameId,
        message: m,
      );
      if (m.type == ChatMessageType.resultCard &&
          issue != null &&
          issue.isNotEmpty) {
        _flushPendingWinList(gameId, issue);
      }
    }
    _dropChatOlderThanServerWindow(gameId, msgs);
    _drainPendingCheckSelf(gameId);
  }

  /// 进房历史以服务器这批期号为准，丢掉更早的本地消息。
  void _dropChatOlderThanServerWindow(
    String gameId,
    List<ChatMessageModel> msgs,
  ) {
    String? oldest;
    for (final m in msgs) {
      // 只拿卡片的期号当窗口：下注页可能全是当前期，不能据此丢更早的开奖/核对卡。
      if (m.type == ChatMessageType.text ||
          m.type == ChatMessageType.betReceipt ||
          m.type == ChatMessageType.image) {
        continue;
      }
      final issue = extractIssue(m);
      if (issue == null || issue.isEmpty) continue;
      if (oldest == null || compareIssueNo(issue, oldest) < 0) {
        oldest = issue;
      }
    }
    if (oldest == null) return;
    ChatPushCache.instance.dropOlderThanIssue(
      roomId: roomId,
      gameId: gameId,
      oldestIssue: oldest,
    );
  }

  Future<void> _preloadGameTimeline(String gameId) async {
    if (gameId.isEmpty || !mounted) return;

    final inflight = _gameTimelinePreloadByGame[gameId];
    if (inflight != null) {
      await inflight;
      return;
    }

    final future = _preloadGameTimelineImpl(gameId);
    _gameTimelinePreloadByGame[gameId] = future;
    try {
      await future;
    } finally {
      if (identical(_gameTimelinePreloadByGame[gameId], future)) {
        _gameTimelinePreloadByGame.remove(gameId);
      }
    }
  }

  Future<void> _preloadGameTimelineImpl(String gameId) async {
    if (!mounted) return;
    await Future.wait([
      refreshDrawHistoryRows(gameId),
      loadChatMessagesFromServer(gameId),
    ]);
  }

  // ── load / HTTP refresh ──

  Future<void> _load() async {
    final warm = _engine.hasLiveState;
    try {
      if (!warm) _engine.reset();
      final isHost = _ref.read(authSessionProvider).isHostSide;
      if (!isHost) await _rememberPageRoom();
      if (!mounted) return;
      final games = await _ref
          .read(lotteryRepositoryProvider)
          .getGames(roomId, asOwner: isHost);
      if (!mounted) return;

      final now = ServerClock.now();
      if (warm) {
        _engine.syncCatalog(games, now);
        if (!state.ready) {
          // 保留已有积分等字段，勿 new State 清零
          state = state.copyWith(games: _engine.games, ready: true, clearLoadError: true);
        } else {
          _publishGames();
        }
        _ensureTickerRunning();
        _ensureShowQuickPoll();
        if (!_wsConnected) {
          unawaited(_loadMetaAndWs(isHost: isHost, games: games));
        } else if (!isHost) {
          // WS 已连时仍刷新钱包，避免顶栏积分过期
          unawaited(refreshWallet());
        }
        _syncWsSubscriptions();
        return;
      }

      _engine.bootstrap(games, now);
      _periodSyncPending = games
          .map((g) => g.id)
          .where((id) => id.isNotEmpty)
          .toSet();
      _periodSyncCompleter = Completer<void>();
      // 钱包/公告/仪表盘/WS 首 tick 全部后台；HTTP 彩种一到就 ready，避免登录后一直转圈
      unawaited(_loadMetaAndWs(isHost: isHost, games: games));
      if (!mounted) return;
      state = state.copyWith(
        games: _engine.games,
        ready: true,
        clearLoadError: true,
      );
      _ensureTickerRunning();
      if (!_ref.read(regressionSkipLiveWsProvider)) {
        unawaited(_finishPeriodLiveSyncInBackground());
      } else {
        _completePeriodSync();
      }
      if (games.any((g) => g.previousResults.isEmpty)) {
        _scheduleRefreshGamesFromServer();
      }
      _drawHistoryPreloaded = false;
      unawaited(ensureDrawHistoryPreloaded());
      // member/owner games 常缺 seal 字段：公开期数对齐 web，避免假 10s 封盘窗
      unawaited(_enrichSealFromPublic(games));
    } catch (_) {
      if (!mounted) return;
      state = RoomLotteryLiveState(
        ready: true,
        loadError: '彩种加载失败，请重试',
        showQuick: state.showQuick,
        betConfirm: state.betConfirm,
      );
    } finally {
      _loading = null;
    }
  }

  Future<void> _loadMetaAndWs({
    required bool isHost,
    required List<LotteryGameModel> games,
  }) async {
    if (!mounted) return;

    // 先连 WS（开奖/封盘推送）；倒计时以 HTTP openAt 锚定，WS 仅单调校正。
    // 聊天页开着时每秒对一次开关：推送先到就马上收起，推送丢掉也在一秒内跟上。
    _ensureShowQuickPoll();
    unawaited(_connectWs(isHost: isHost, games: games));

    String announcement = state.announcement;
    final pointsRev = _pointsRev;
    var points = state.points;
    var turnover = state.turnover;
    var winLoss = state.winLoss;
    var rebate = state.rebate;
    var isTrialAccount = state.isTrialAccount;
    bool? fetchedShowQuick;
    bool? fetchedBetConfirm;
    var showQuickSeen = _showQuickRev;
    var showQuickHttpSeq = 0;
    var betConfirmSeen = _betConfirmRev;
    var betConfirmHttpSeq = 0;

    if (isHost) {
      try {
        final notices = await _ref.read(ownerRepositoryProvider).getNotices();
        if (notices.isNotEmpty) {
          announcement = notices
              .map((e) => e['content']?.toString() ?? '')
              .where((s) => s.isNotEmpty)
              .join('  ');
          if (announcement.isEmpty) {
            announcement = '\u6b22\u8fce\u8fdb\u5165\u672c\u623f\u95f4';
          }
        }
      } catch (_) {}
      try {
        final header = await _ref.read(ownerRepositoryProvider).getHeaderSummary();
        points = _toNum(header['balance']);
        turnover = _toNum(header['turnover']);
        winLoss = _toNum(header['playerWinLoss'] ?? header['winLoss']);
        rebate = _toNum(header['rebate']);
      } catch (_) {}
      showQuickHttpSeq = ++_showQuickHttpSeq;
      showQuickSeen = _showQuickRev;
      betConfirmHttpSeq = ++_betConfirmHttpSeq;
      betConfirmSeen = _betConfirmRev;
      try {
        final room = await _ref.read(ownerRepositoryProvider).getRoom();
        if (room.containsKey('betConfirm')) {
          fetchedBetConfirm = _flagEnabled(room['betConfirm']);
        }
        if (room.containsKey('showQuick')) {
          fetchedShowQuick = _flagEnabled(room['showQuick']);
        }
      } catch (_) {}
    } else {
      // 必须 await：若 unawaited 先写回积分，随后再用初始 0 的 copyWith 会覆盖掉真实余额
      final w = await _loadWalletSummary();
      points = w.$1;
      turnover = w.$2;
      winLoss = w.$3;
      rebate = w.$4;
      isTrialAccount = w.$5;
      showQuickHttpSeq = ++_showQuickHttpSeq;
      showQuickSeen = _showQuickRev;
      betConfirmHttpSeq = ++_betConfirmHttpSeq;
      betConfirmSeen = _betConfirmRev;
      try {
        final ann = await _ref.read(memberRepositoryProvider).getRoomAnnouncement();
        final c = ann['content']?.toString();
        if (c != null && c.isNotEmpty) announcement = c;
        if (ann.containsKey('betConfirm')) {
          fetchedBetConfirm = _flagEnabled(ann['betConfirm']);
        }
        if (ann.containsKey('showQuick')) {
          fetchedShowQuick = _flagEnabled(ann['showQuick']);
        }
      } catch (_) {}
    }

    if (!mounted) return;
    final applyFetched = fetchedShowQuick != null &&
        showQuickHttpSeq != 0 &&
        _showQuickRev == showQuickSeen &&
        showQuickHttpSeq == _showQuickHttpSeq;
    final applyBetConfirm = fetchedBetConfirm != null &&
        betConfirmHttpSeq != 0 &&
        _betConfirmRev == betConfirmSeen &&
        betConfirmHttpSeq == _betConfirmHttpSeq;
    if (applyFetched) {
      unawaited(SessionStore.instance.setShowQuick(fetchedShowQuick));
    }
    if (applyBetConfirm) {
      unawaited(SessionStore.instance.setBetConfirm(fetchedBetConfirm));
    }
    final walletFresh = pointsRev == _pointsRev;
    state = state.copyWith(
      announcement: announcement,
      points: walletFresh ? points : null,
      turnover: walletFresh ? turnover : null,
      winLoss: walletFresh ? winLoss : null,
      rebate: walletFresh ? rebate : null,
      isTrialAccount: isTrialAccount,
      betConfirm: applyBetConfirm ? fetchedBetConfirm : null,
      showQuick: applyFetched ? fetchedShowQuick : null,
    );
  }

  Future<(num, num, num, num, bool)> _loadWalletSummary() async {
    try {
      final wallet = await _ref.read(walletRepositoryProvider).getSummary(roomId);
      return (
        wallet.availablePoints,
        wallet.todayTurnover,
        wallet.todayWinLoss,
        wallet.paidRebate,
        wallet.isTrial,
      );
    } catch (_) {
      return (
        state.points,
        state.turnover,
        state.winLoss,
        state.rebate,
        state.isTrialAccount,
      );
    }
  }

  void _scheduleRefreshGamesFromServer({bool immediate = false}) {
    _gamesRefreshDebounce?.cancel();
    if (immediate) {
      _gamesRefreshDebounce = null;
      unawaited(_refreshGamesFromServer());
      return;
    }
    _gamesRefreshDebounce = Timer(const Duration(milliseconds: 800), () {
      _gamesRefreshDebounce = null;
      unawaited(_refreshGamesFromServer());
    });
  }

  Future<void> _refreshGamesFromServer() async {
    final inflight = _gamesRefreshInflight;
    if (inflight != null) {
      final started = _gamesRefreshStarted;
      final age = started == null
          ? Duration.zero
          : DateTime.now().difference(started);
      if (age <= _periodRefreshStale) {
        _gamesRefreshAgain = true;
        await inflight;
        return;
      }
    }
    final gen = ++_gamesRefreshGen;
    _gamesRefreshStarted = DateTime.now();
    final future = _refreshGamesFromServerImpl(gen);
    _gamesRefreshInflight = future;
    try {
      await future;
    } finally {
      if (_gamesRefreshGen == gen && identical(_gamesRefreshInflight, future)) {
        _gamesRefreshInflight = null;
        _gamesRefreshStarted = null;
      }
      if (_gamesRefreshAgain && _gamesRefreshGen == gen) {
        _gamesRefreshAgain = false;
        unawaited(_refreshGamesFromServer());
      }
    }
  }

  Future<void> _refreshGamesFromServerImpl(int gen) async {
    if (!mounted) return;
    if (!SessionStore.instance.hasToken) {
      _cancelDrawWatchdog();
      return;
    }
    try {
      final isHost = _ref.read(authSessionProvider).isHostSide;
      if (!isHost) await _rememberPageRoom();
      if (!mounted) return;
      final games = await _ref.read(lotteryRepositoryProvider).getGames(
            roomId,
            asOwner: isHost,
            receiveTimeout: _periodRefreshTimeout,
          );
      if (!mounted || gen != _gamesRefreshGen) return;
      final now = ServerClock.now();
      final issuesBefore = {
        for (final g in _engine.games) g.id: _timelineIssueKey(g),
      };
      // 必须 syncCatalog：关则移除、开则加回（merge 不会删）
      _engine.syncCatalog(games, now);
      for (final g in games) {
        // 本地「开奖中」时一律用服务端期态补丁（含 openAt heal），避免只认 countdown>0 漏修
        if (_engine.isDrawingPhase(g.id, now)) {
          _engine.patchGame(g, now);
        }
      }
      _publishGames();
      for (final g in games) {
        _ensureShownDraw(g.id);
      }
      // 只重连当前登录房间。别的房间残留的连接不能改成房主身份。
      if (_isCurrentSessionRoom() &&
          state.games.isNotEmpty &&
          (!_wsConnected || _wsIsHost != isHost)) {
        unawaited(_reconnectIfNeeded());
      } else if (_wsConnected) {
        _syncWsSubscriptions();
      }
      _ensureTickerRunning();
      // 开奖中看门狗每秒都会走到这里：期号没动的彩种不再重拉历史/消息，免得把服务端期态锁挤满。
      for (final g in games) {
        final after = _engine.gameById(g.id);
        if (after != null && issuesBefore[g.id] == _timelineIssueKey(after)) continue;
        scheduleReconcileChatDraws(g.id);
        unawaited(ensureGameTimelinePreloaded(g.id));
      }
      unawaited(_enrichSealFromPublic(games));
    } catch (_) {}
  }

  static String _timelineIssueKey(LotteryGameModel g) =>
      '${g.currentIssue}|${g.previousIssue ?? ''}';

  /// 用公开期数补 sealSeconds/sealAt（不改倒计时，不对齐会跳秒）。
  Future<void> _enrichSealFromPublic(List<LotteryGameModel> games) async {
    if (!mounted || games.isEmpty) return;
    final repo = _ref.read(lotteryRepositoryProvider);
    final now = ServerClock.now();
    var touched = false;
    await Future.wait(games.map((g) async {
      if (g.id.isEmpty) return;
      if (LotteryPeriodRules.hasSealConfig(g)) return;
      final period = await repo.getPublicPeriod(g.id);
      if (!mounted || period == null) return;
      final sealSec = period.sealSeconds ?? 0;
      final sealAt = period.sealAt ?? 0;
      if (sealSec <= 0 && sealAt <= 0) return;
      _engine.applySealConfig(
        g.id,
        sealSeconds: sealSec > 0 ? sealSec : null,
        sealAtEpochMs: sealAt > 0 ? sealAt : null,
        now: now,
      );
      touched = true;
    }));
    if (mounted && touched) {
      _publishGames();
      _bumpUiTick();
    }
  }

  /// 彩种开关变更后立刻重拉目录（房主保存 / WS 推送）
  Future<void> reloadGamesCatalog() => _refreshGamesFromServer();

  void _publishGames() {
    if (!mounted) return;
    final next = _engine.games.map((g) {
      final named = state.gameById(g.id);
      return g.copyWith(
        name: named?.name.isNotEmpty == true ? named!.name : g.name,
      );
    }).toList();
    if (!listEquals(state.games, next)) {
      state = state.copyWith(games: next);
    }
  }

  // ── engine result → chat + state ──

  /// 顶栏或近期开奖历史里有号码、聊天里还没有开奖卡时补上。房主和玩家同一条路径。
  /// 聊天还是空的先等历史接口，避免进房时用当前时间盖掉服务端时间。
  /// 范围是当前期、上一期、再上一期。上一期用正余数认，避免 Dart 把 -1 当成太旧。
  void _ensureShownDraw(String gameId) {
    if (!mounted || gameId.isEmpty) return;
    final game = _engine.gameById(gameId);
    if (game == null) return;
    final cache = ChatPushCache.instance;
    if (cache.bufferedForGame(roomId, gameId).isEmpty) return;
    final keepZero = GameSeries.isPc28(gameId);
    final targets = <String, List<int>>{};
    final prev = (game.previousIssue ?? '').trim();
    if (prev.isNotEmpty && _isRecentIssue(gameId, prev)) {
      final ranks = _keptRanks(game.previousResults, keepZero);
      if (ranks.isNotEmpty) targets[prev] = ranks;
    }
    for (final row in _apiDrawRowsByGame[gameId] ?? const <HistoryDrawRow>[]) {
      if (!_isRecentIssue(gameId, row.issue)) continue;
      final ranks = _keptRanks(row.numbers, keepZero);
      if (ranks.isEmpty) continue;
      targets.putIfAbsent(row.issue, () => ranks);
    }
    for (final entry in targets.entries) {
      final issue = entry.key;
      if (!_drawCardHasRanks(gameId, issue)) {
        _pushDrawChat(gameId, issue, entry.value);
        continue;
      }
      if (!cache.hasDedupeKey(roomId, winListChatMessageId(gameId, issue)) ||
          !_hasRankCard(gameId, issue)) {
        _scheduleMissingCheckCardPull(gameId, issue, win: true);
      }
    }
  }

  List<int> _keptRanks(List<int> raw, bool keepZero) {
    return (keepZero ? raw.where((n) => n >= 0) : raw.where((n) => n > 0))
        .toList(growable: false);
  }

  bool _drawCardHasRanks(String gameId, String issue) {
    final target = issueCompareKey(issue);
    if (target <= 0) return false;
    for (final message in ChatPushCache.instance.bufferedForGame(roomId, gameId)) {
      if (message.type != ChatMessageType.resultCard) continue;
      final extracted = extractIssue(message);
      if (extracted == null || issueCompareKey(extracted) != target) continue;
      final have = message.drawRanks;
      if (have != null && have.isNotEmpty) return true;
    }
    return false;
  }

  void _applyEngineResult(String gameId, PeriodTickResult result) {
    _markPeriodSynced(gameId);
    for (final draw in result.draws) {
      final gid = draw.gameId.isNotEmpty ? draw.gameId : gameId;
      // 回补只由 _finalizeDrawChatPush 负责，避免与 scheduleReconcile 双路 HTTP。
      _pushDrawChat(gid, draw.issue, draw.ranks);
    }
    if (result.changed) {
      _publishGames();
      _bumpUiTick();
    }
    _ensureLiveCeremony(gameId);
    // 开奖瞬间不刷钱包：避免与开奖卡上屏抢同一帧；余额以 SETTLE_RESULT 对齐。
    _ensureTickerRunning();
    _syncDrawingWatchdog();
  }

  void _applySecondTickResult(
    PeriodTickResult result, {
    bool publishGames = false,
  }) {
    for (final draw in result.draws) {
      _pushDrawChat(draw.gameId, draw.issue, draw.ranks);
    }
    // 倒计时每秒变，不能因此 copyWith games：大厅会整表通知两次。
    if (publishGames || result.draws.isNotEmpty) {
      _publishGames();
    }
    _bumpUiTick();
  }

  String _phaseKey(DateTime now) {
    final b = StringBuffer();
    for (final g in state.games) {
      b
        ..write(g.id)
        ..write(':')
        ..write(_engine.gameById(g.id)?.currentIssue ?? '')
        ..write(':')
        ..write(_engine.isDrawingPhase(g.id, now) ? 1 : 0)
        ..write(';');
    }
    return b.toString();
  }

  void _bumpUiTick() {
    if (!mounted) return;
    state = state.copyWith(uiTick: state.uiTick + 1);
  }

  void _markPeriodSynced(String gameId) {
    final pending = _periodSyncPending;
    if (pending == null || gameId.isEmpty) return;
    pending.remove(gameId);
    if (pending.isEmpty) {
      final c = _periodSyncCompleter;
      if (c != null && !c.isCompleted) c.complete();
    }
  }

  // ── WS ──

  Future<void> _connectWs({
    required bool isHost,
    required List<LotteryGameModel> games,
    bool isReconnect = false,
    bool force = false,
  }) {
    if (_wsDisposed) return Future.value();
    if (force) {
      _wsReconnectTimer?.cancel();
      _wsReconnectTimer = null;
      _wsReconnectAttempt = 0;
      // 作废挂起期间没走完的连接，避免回来还等着那条已经死掉的握手。
      _wsConnectGen++;
      _wsConnectInflight = null;
    } else if (_wsConnectInflight != null) {
      return _wsConnectInflight!;
    }
    late final Future<void> tracked;
    tracked = _connectWsImpl(
      isHost: isHost,
      games: games,
      isReconnect: isReconnect,
    ).whenComplete(() {
      if (identical(_wsConnectInflight, tracked)) {
        _wsConnectInflight = null;
      }
    });
    _wsConnectInflight = tracked;
    return tracked;
  }

  Future<void> _connectWsImpl({
    required bool isHost,
    required List<LotteryGameModel> games,
    bool isReconnect = false,
  }) async {
    if (_ref.read(regressionSkipLiveWsProvider)) return;
    final gen = ++_wsConnectGen;
    _wsIsHost = isHost;
    try {
      await _wsSub?.cancel();
      _wsSub = null;
      _wsConnected = false;
      final old = _ws;
      _ws = null;
      if (old != null && !_wsShared) {
        await old.dispose();
      }
      if (!mounted || _wsDisposed || gen != _wsConnectGen) return;

      late final FlyroomWsClient client;
      if (!isHost) {
        _wsShared = true;
        if (!_sessionHeld) {
          _sessionHeld = true;
          await MemberWsSession.instance.acquire();
        }
        if (!mounted || _wsDisposed || gen != _wsConnectGen) return;
        if (_sharedLost != null) {
          MemberWsSession.instance.removeDisconnectListener(_sharedLost!);
        }
        _sharedLost = () => _onWsTransportLost(gen);
        MemberWsSession.instance.addDisconnectListener(_sharedLost!);
        client = await MemberWsSession.instance.ensureConnected();
      } else {
        _wsShared = false;
        client = FlyroomWsClient(
          role: FlyroomWsRole.owner,
          onDisconnected: () => _onWsTransportLost(gen),
        );
        await client.connect();
      }
      if (!mounted || _wsDisposed || gen != _wsConnectGen) {
        if (!_wsShared) await client.dispose();
        return;
      }

      _ws = client;
      _wsConnected = true;
      _wsReconnectAttempt = 0;
      _wsReconnectTimer?.cancel();
      _wsReconnectTimer = null;
      _wsSubscribedTopics.clear();
      _wsSub = client.events.listen(_onWsEvent);
      if (_wsShared) {
        _wsFeatures = MemberWsSession.instance.features;
      }
      _syncWsSubscriptions();
      unawaited(_pullShowQuick());
      if (isReconnect) {
        unawaited(_refreshGamesFromServer());
        // 资金帧不重放。重连补一次整表，人留在房间里仍靠结算完成的推送。
        unawaited(refreshWallet());
        _emitCs(const CsChatPush(resync: true));
      }
    } catch (_) {
      if (!mounted || _wsDisposed || gen != _wsConnectGen) return;
      _markWsTransportDown(gen);
      _scheduleRefreshGamesFromServer(immediate: true);
      _scheduleWsReconnect();
    }
  }

  void _onWsTransportLost(int gen) {
    if (!mounted || _wsDisposed || gen != _wsConnectGen) return;
    _markWsTransportDown(gen);
    _scheduleRefreshGamesFromServer(immediate: true);
    _scheduleWsReconnect();
    _ensureTickerRunning();
  }

  void _markWsTransportDown(int gen) {
    if (gen != _wsConnectGen) return;
    _wsConnected = false;
    _wsFeatures = const {};
    _wsSub?.cancel();
    _wsSub = null;
    _wsSubscribedTopics.clear();
    final dead = _ws;
    _ws = null;
    if (dead != null && !_wsShared) {
      unawaited(dead.dispose());
    }
  }

  void _scheduleWsReconnect() {
    if (_wsDisposed || _wsConnected || _wsConnectInflight != null) return;
    if (_wsReconnectTimer != null) return;
    final seconds = math.min(30, 1 << _wsReconnectAttempt);
    _wsReconnectTimer = Timer(Duration(seconds: seconds), () {
      _wsReconnectTimer = null;
      if (!mounted || _wsDisposed || _wsConnected || _wsConnectInflight != null) {
        return;
      }
      _wsReconnectAttempt = math.min(_wsReconnectAttempt + 1, 5);
      unawaited(
        _connectWs(
          isHost: _ref.read(authSessionProvider).isHostSide,
          games: state.games,
          isReconnect: true,
        ),
      );
    });
  }

  void applyBetAckReceipt(String gameId, BetSubmitResult ack) {
    if (gameId.isEmpty && ack.gameType.isEmpty) return;
    final receipt = ack.receipt;
    _onBetReceiptWs(ack.gameType.isNotEmpty ? ack.gameType : gameId, {
      'orderId': ack.orderIds.isNotEmpty ? ack.orderIds.first : '',
      'issueNo': ack.issueNo,
      'mentionName': ack.mentionName,
      'receipt': receipt,
      'text': receipt,
      'content': receipt.isNotEmpty ? receipt : ack.content,
      'totalAmount': ack.totalAmount,
      'items': ack.items,
      'senderName': '机器人',
      // 注单记在当前进房。别的房间页面不画这张本地回执。
      'roomId': SessionStore.instance.roomId ?? '',
    });
  }

  /// 这条直播连接是不是当前登录的房间。房主路由用房间号，会话里同时有数字 id。
  bool _isCurrentSessionRoom() {
    final route = roomId.trim();
    if (route.isEmpty) return false;
    final code = SessionStore.instance.roomCode?.trim() ?? '';
    final id = SessionStore.instance.roomId?.trim() ?? '';
    if (code.isNotEmpty && route == code) return true;
    if (id.isNotEmpty && route == id) return true;
    return false;
  }

  /// 服务端房间频道要求数字 roomId。玩家订本页房间，房主仍订自己那一间。
  String _wsRoomKey() {
    if (_wsIsHost) {
      final stored = SessionStore.instance.roomId?.trim() ?? '';
      if (int.tryParse(stored) != null) return stored;
      return '';
    }
    return _pageNumeric();
  }

  String _pageNumeric() => SessionStore.instance.numericForRoute(roomId) ?? '';

  bool _pageRoomResolving = false;

  Future<void> _rememberPageRoom() async {
    if (_pageNumeric().isNotEmpty) return;
    final route = roomId.trim();
    if (route.isEmpty) return;
    try {
      final room = await _ref.read(roomRepositoryProvider).verifyRoom(route);
      SessionStore.instance.rememberRoom(
        roomCode: room.roomCode,
        roomId: room.numericId,
      );
    } catch (_) {}
  }

  Future<void> _resolvePageRoomId() async {
    if (_pageRoomResolving || _wsDisposed) return;
    _pageRoomResolving = true;
    try {
      await _rememberPageRoom();
    } finally {
      _pageRoomResolving = false;
    }
    if (!mounted || _wsDisposed) return;
    if (_pageNumeric().isNotEmpty) _syncWsSubscriptions();
  }

  /// 注单消息带了别的房间就丢掉。没有房间号的开奖、封盘仍保留。
  bool _roomBetVisible(Map<String, dynamic> payload) {
    final got = '${payload['roomId'] ?? ''}'.trim();
    if (got.isEmpty) return true;
    if (_wsIsHost) {
      final id = SessionStore.instance.roomId?.trim() ?? '';
      return id.isNotEmpty && got == id;
    }
    final page = _pageNumeric();
    if (page.isEmpty) return false;
    return got == page;
  }

  bool _hostRoomResolving = false;
  Timer? _hostRoomRetry;

  /// 房主会话里没有数字 roomId（旧版本登录、登录包没带房间）：向服务端要本房间再订阅。
  Future<void> _resolveHostRoomId() async {
    if (_hostRoomResolving || _wsDisposed) return;
    _hostRoomResolving = true;
    var ok = false;
    try {
      final room = await _ref.read(ownerRepositoryProvider).getRoom();
      final id = '${room['roomId'] ?? ''}'.trim();
      if (int.tryParse(id) != null && mounted && !_wsDisposed) {
        final code = '${room['roomCode'] ?? ''}'.trim();
        final name = room['roomName']?.toString();
        await SessionStore.instance.setRoom(
          roomId: id,
          roomCode: code.isNotEmpty ? code : SessionStore.instance.roomCode,
          roomName: name,
        );
        ok = true;
      }
    } catch (_) {
    } finally {
      _hostRoomResolving = false;
    }
    if (!mounted || _wsDisposed) return;
    if (ok) {
      _syncWsSubscriptions();
      return;
    }
    _hostRoomRetry?.cancel();
    _hostRoomRetry = Timer(const Duration(seconds: 3), () {
      _hostRoomRetry = null;
      if (mounted && !_wsDisposed) _syncWsSubscriptions();
    });
  }

  void _syncWsSubscriptions() {
    final client = _ws;
    if (!_wsConnected || client == null) return;
    final roomNumeric = _wsRoomKey();
    if (roomNumeric.isEmpty) {
      if (_wsIsHost) {
        unawaited(_resolveHostRoomId());
      } else {
        unawaited(_resolvePageRoomId());
      }
      return;
    }
    final open = _openGameId?.trim() ?? '';
    final desired = <String>{
      'room:$roomNumeric:sys',
      // 申请里有金额和账号，只给房主连接订。玩家走 user 频道也收不到这间房的审核。
      if (_wsIsHost) 'room:$roomNumeric:apply',
      if (_wsIsHost && _dashSubscribed) 'room:$roomNumeric:dash',
      if (open.isNotEmpty)
        'room:$roomNumeric:game:$open'
      else
        'room:$roomNumeric:hall',
    };
    for (final t in _wsSubscribedTopics.difference(desired)) {
      client.unsubscribe(t);
    }
    for (final t in desired.difference(_wsSubscribedTopics)) {
      client.subscribe(t);
    }
    _wsSubscribedTopics
      ..clear()
      ..addAll(desired);
  }

  /// 订阅被服务端拒绝（进房状态还没写好 / 租户上下文等）：不能当作已订阅，否则永远收不到房间推送。
  final Map<String, int> _denialRetries = {};
  final Map<String, Timer> _denialTimers = {};

  void _onSubscribeDenied(String topic) {
    if (topic.isEmpty) return;
    _wsSubscribedTopics.remove(topic);
    final n = (_denialRetries[topic] ?? 0) + 1;
    _denialRetries[topic] = n;
    if (n > 4) {
      // 持续被拒：交给 HTTP 周期补拉兜底，不再刷屏重试
      _scheduleResync(null);
      return;
    }
    _denialTimers[topic]?.cancel();
    _denialTimers[topic] = Timer(Duration(milliseconds: 1000 * n), () {
      _denialTimers.remove(topic);
      if (mounted) _syncWsSubscriptions();
    });
  }

  void _onWsEvent(Map<String, dynamic> event) {
    if (!mounted) return;
    final payload = _wsPayload(event);
    final type = (payload['event'] ?? payload['type'] ?? '').toString().toUpperCase();

    if (type == 'SESSION_KICKED') {
      final message = payload['message']?.toString() ?? '';
      final token = _ws?.sessionToken;
      if (token != null && token.isNotEmpty) {
        SessionKick.signal(token, message: message);
      }
      return;
    }

    if (type == 'CONNECTED') {
      final f = payload['features'];
      _wsFeatures = {
        if (f is List) for (final e in f) '$e'.toUpperCase(),
      };
      return;
    }

    if (type == 'BET_ACK') {
      _betExecutor.onAck(payload);
      return;
    }

    if (type == 'SUBSCRIBE_DENIED') {
      _onSubscribeDenied('${payload['topic'] ?? ''}');
      return;
    }

    if (type == 'SUBSCRIBED') {
      final t = '${payload['topic'] ?? ''}';
      if (_denialRetries.remove(t) != null) {
        // 之前被拒过又订上了：这段时间的开奖 / 核对卡 / 封盘都没收到，补拉最新一页
        _scheduleResync(null);
      }
      return;
    }

    if (type == 'CHECK_SELF') {
      if (!_roomBetVisible(payload)) return;
      _onCheckSelf(event, payload);
      return;
    }

    // 房间级：彩种开关变更 → 立刻重拉大厅目录
    if (type == 'ROOM_GAMES_CHANGED') {
      unawaited(reloadGamesCatalog());
      return;
    }

    if (type == 'ROOM_FLAGS') {
      _applyRoomFlagsPayload(payload);
      return;
    }

    if (type == 'ROOM_NAME') {
      final name = (payload['roomName'] ?? '').toString().trim();
      final got = '${payload['roomId'] ?? ''}'.trim();
      final id = SessionStore.instance.roomId?.trim() ?? '';
      final code = SessionStore.instance.roomCode?.trim() ?? '';
      final sameRoom = got.isEmpty ||
          got == id ||
          (code.isNotEmpty && got == code) ||
          got == roomId.trim();
      if (name.isNotEmpty && sameRoom && _isCurrentSessionRoom()) {
        unawaited(_ref.read(hallRoomTitleProvider.notifier).show(name));
      }
      return;
    }

    // 房主：上下分/进房。房间频道和 user:{房主} 都会到，只收当前房间。
    if (type == 'APPLY_NOTICE') {
      if (_acceptApplyNotice(payload)) {
        unawaited(_forwardApplyNotice(payload));
      }
      return;
    }

    // 客服私聊：user 频道，没有彩种。先于 gameType 判断，避免被当成游戏事件丢掉。
    if (type == 'CS_MESSAGE') {
      final push = _csPushFrom(payload);
      _emitCs(push);
      // 只看当前登录的身份，不看这条连接上次是不是房主。连错了会变成一边响、另一边永远不响。
      final host = _ref.read(authSessionProvider).isHostSide;
      final dir = push.direction.trim().toUpperCase();
      final incoming = host ? dir == 'IN' : dir == 'OUT';
      if (incoming) {
        final id = push.messageId.trim().isNotEmpty
            ? push.messageId.trim()
            : '${push.accountId}|${push.createdAt}|${push.content}';
        BgmPrompt.playMessage('cs|$id');
      }
      return;
    }

    if (type == 'UNREAD_CS') {
      _onCsUnread(payload);
      return;
    }

    if (type == 'SITE_NOTICE') {
      final text = payload['content']?.toString() ?? '';
      final removed = payload['removed'] == true;
      if (removed) {
        if (text.isNotEmpty && state.announcement.contains(text)) {
          var next = state.announcement
              .replaceFirst(text, '')
              .replaceAll(RegExp(r'[ \t]{2,}'), ' ')
              .trim();
          if (next.isEmpty) next = '欢迎进入本房间';
          state = state.copyWith(announcement: next);
        }
        return;
      }
      if (text.isNotEmpty && !state.announcement.contains(text)) {
        final current = state.announcement.trim();
        state = state.copyWith(
          announcement: current.isEmpty ? text : '$current  $text',
        );
      }
      return;
    }

    // 资金变动：user 频道，无 gameType。上分/下分/回水/结算入账后刷新顶栏。
    if (type == 'WALLET_DELTA') {
      _onWalletDelta(payload);
      return;
    }

    // 房主顶栏全房汇总：room:{id}:sys，无 gameType。
    if (type == 'ROOM_WALLET_SUMMARY') {
      _onRoomWalletSummary(payload);
      return;
    }

    if (type == 'OWNER_DASH_SNAPSHOT') {
      _onOwnerDashSnapshot(payload);
      return;
    }

    final gameType = _gameTypeFromEvent(event, payload);
    if (gameType == null || gameType.isEmpty) {
      if (type == 'RESYNC') {
        _scheduleResync(null);
      }
      return;
    }

    if (type == 'RESYNC') {
      _scheduleResync(gameType);
      return;
    }

    if (type == 'ROOM_EVENTS') {
      final events = payload['events'];
      if (events is List) {
        for (final raw in events) {
          if (raw is Map) {
            _onWsEvent(Map<String, dynamic>.from(raw));
          }
        }
      }
      return;
    }

    if (type == 'PERIOD_TICK' || type == 'PERIOD_SNAPSHOT') {
      final issue = payload['issueNo']?.toString() ??
          payload['latestIssueNo']?.toString() ??
          '';
      // 先校准服务器时钟，再算倒计时：所有玩家按同一时间轴倒数，不受手机时钟偏差影响
      ServerClock.observe(_toInt(payload['serverNowMs']));
      final seconds = _toInt(payload['countdownSeconds']);
      final openAtMs = _toInt(payload['openAtEpochMs']);
      var sealAtMs = _toInt(payload['sealAtEpochMs']);
      var sealSeconds = _toInt(payload['sealSeconds']);
      // 包里没有 sealSeconds 时，用开奖/封盘时刻差补配置。不反过来用秒数改写 sealAt。
      if (sealSeconds <= 0 && openAtMs > 0 && sealAtMs > 0 && openAtMs > sealAtMs) {
        sealSeconds = ((openAtMs - sealAtMs) / 1000).round();
      }
      final lastRanks = _parseRanks(
        payload['lastRanks'] ?? payload['ranks'],
        keepZero: GameSeries.isPc28(gameType),
      );
      final lastIssue = payload['lastIssueNo']?.toString() ?? '';
      final result = _engine.onPeriodTick(
        gameType,
        issue: issue,
        seconds: seconds,
        openAtEpochMs: openAtMs > 0 ? openAtMs : null,
        sealAtEpochMs: sealAtMs > 0 ? sealAtMs : null,
        sealSeconds: sealSeconds > 0 ? sealSeconds : null,
        // 没带 = 后台没配封盘时间窗；始终传值（0）才能把已清除的窗口同步掉
        closeStartEpochMs: _toInt(payload['closeStartEpochMs']),
        closeEndEpochMs: _toInt(payload['closeEndEpochMs']),
        lastIssue: lastIssue,
        lastRanks: lastRanks,
      );
      _applyEngineResult(gameType, result);
      return;
    }

    if (type == 'SEAL_WARN' || type == 'SEALED') {
      // 只看这个彩种的封盘开关。消息开关、别的彩种都不响。
      if (type == 'SEALED') {
        BgmPrompt.playSeal(roomId, gameType, payload['issueNo']?.toString() ?? '');
      }
      _applySealEvent(type, gameType, payload);
      if (type == 'SEALED') {
        _scheduleMissingCheckCardPull(
          gameType,
          payload['issueNo']?.toString() ?? '',
          win: false,
        );
      }
      return;
    }

    if (type == 'CHAT') {
      if (!_roomBetVisible(payload)) return;
      final issue = payload['issueNo']?.toString() ?? '';
      final content =
          (payload['content'] ?? payload['text'] ?? '').toString().trim();
      if (content.isEmpty) return;
      final sender = (payload['senderName'] ?? '会员').toString();
      final orderId = payload['orderId']?.toString() ?? '';
      final accountId = '${payload['accountId'] ?? ''}'.trim();
      final key = orderId.isNotEmpty
          ? 'bet-chat-$gameType-$orderId'
          : 'chat-$gameType-${DateTime.now().millisecondsSinceEpoch}';
      _pushChatOnce(
        key,
        gameType,
        _tagSelfBetMessage(
          ChatMessageModel(
            id: key,
            sender: sender,
            content: content,
            time: _nowTime(),
            type: ChatMessageType.text,
            isAdmin: false,
            issueNo: issue.isNotEmpty ? issue : null,
            avatarUrl: (payload['avatarUrl'] ?? payload['avatar'])?.toString(),
            accountId: accountId.isEmpty ? null : accountId,
            seq: _seqOf(payload),
            pair: _pairOf(payload),
          ),
        ),
      );
      return;
    }

    // 封盘后竞猜列表核对（后端 RoomSealRankService → BET_RANK）
    if (type == 'BET_RANK' ||
        type == 'BET_LIST_CHECK' ||
        type == 'GUESS_LIST_CHECK' ||
        type == 'SEAL_BET_LIST') {
      if (!_roomBetVisible(payload)) return;
      _onBetRankWs(gameType, payload);
      return;
    }

    // 开奖后中奖列表核对（后端 SettleExecutor → WIN_LIST）
    if (type == 'WIN_LIST' || type == 'WIN_CHECK' || type == 'WIN_LIST_CHECK') {
      if (!_roomBetVisible(payload)) return;
      _onWinListWs(gameType, payload);
      return;
    }

    // 他人/本机机器人确认卡 / 投注失败卡
    if (type == 'BET_RECEIPT' || type == 'BET_FAIL' || type == 'BET_CANCEL_NOTICE') {
      if (!_roomBetVisible(payload)) return;
      _onBetReceiptWs(gameType, payload);
      return;
    }

    if (type == 'DRAW_RESULT') {
      final ranks = _parseRanks(
        payload['ranks'] ?? payload['lastRanks'],
        keepZero: GameSeries.isPc28(gameType),
      );
      final issue = payload['issueNo']?.toString() ?? '';
      if (ranks.isEmpty) return;
      // 只看这个彩种的开奖开关。消息开关、别的彩种都不响。
      BgmPrompt.playDraw(roomId, gameType, issue);
      final result = _engine.onDrawResult(
        gameType,
        issue: issue,
        ranks: ranks,
      );
      _applyEngineResult(gameType, result);
      // 期态可能已经把号码写进顶栏。这里仍按期号补卡：没有卡就插入，空卡就补号码。
      _pushDrawChat(
        gameType,
        issue,
        ranks,
        seq: _seqOf(payload),
        pair: _pairOf(payload),
      );
      _scheduleMissingCheckCardPull(gameType, issue, win: true);
      // 官方出号后立即拉期态：服务端已换期时退出「开奖中」，勿等下一次 watchdog
      _scheduleRefreshGamesFromServer(immediate: true);
      _scheduleDrawWatchdog();
      return;
    }

    if (type == 'LONG_DRAGON') {
      _onLongDragonWs(gameType, payload);
      return;
    }

    if (type == 'SETTLE_RESULT') {
      _onSettleResult(gameType, payload);
      return;
    }
  }

  void _onLongDragonWs(String gameType, Map<String, dynamic> payload) {
    final raw = payload['items'];
    if (raw is! List) return;
    final items = <Map<String, dynamic>>[];
    for (final e in raw) {
      if (e is Map) items.add(Map<String, dynamic>.from(e));
    }
    cacheLongDragon(gameType, items);
  }

  void _onSettleResult(String gameType, Map<String, dynamic> payload) {
    final myIdStr = _ref.read(authSessionProvider).user?.id ?? '';
    final myId = int.tryParse(myIdStr);
    final issue = payload['issueNo']?.toString() ?? '';
    final accounts = payload['accounts'];
    final truncated = payload['accountsTruncated'] == true;
    var touched = false;
    final optKey = '$gameType|$issue|$myIdStr';
    final alreadyOptimistic = _settleOptimisticApplied.contains(optKey);
    final hostHeader = _wsIsHost || _ref.read(authSessionProvider).isHostSide;
    num myWin = 0;
    num myLoss = 0;
    var inList = false;
    if (accounts is List && myId != null) {
      for (final raw in accounts) {
        if (raw is! Map) continue;
        final aid = raw['accountId'];
        final id = aid is num ? aid.toInt() : int.tryParse('$aid');
        if (id != myId) continue;
        inList = true;
        myWin = _toNum(raw['winAmount']);
        myLoss = _toNum(raw['winLoss']);
        break;
      }
    }
    final snapPoints = state.points;
    final snapTurnover = state.turnover;
    final snapWinLoss = state.winLoss;
    // 房主四个数是全房合计，等 ROOM_WALLET_SUMMARY。这里只给玩家预改自己的积分和输赢。
    if (!hostHeader && !alreadyOptimistic && inList) {
      if (myWin != 0) {
        state = state.copyWith(points: state.points + myWin);
      }
      if (myLoss != 0) {
        state = state.copyWith(winLoss: state.winLoss + myLoss);
      }
      touched = true;
      _settleOptimisticApplied.add(optKey);
      if (_settleOptimisticApplied.length > 64) {
        _settleOptimisticApplied.remove(_settleOptimisticApplied.first);
      }
    }
    final sameRound = _settleWatch != null &&
        !_settleWatch!.aligned &&
        _settleWatch!.gameType == gameType &&
        _settleWatch!.issue == issue;
    final follow = hostHeader
        ? _roomSettleMovesHeader(accounts, truncated)
        : ((inList && (myWin != 0 || myLoss != 0)) ||
            (truncated && !inList && _selfHasIssueBet(gameType, issue)));
    if (follow && !sameRound) {
      _openSettleWatch(
        gameType: gameType,
        issue: issue,
        host: hostHeader,
        points: snapPoints,
        turnover: snapTurnover,
        winLoss: snapWinLoss,
      );
    }
    if (touched || truncated || alreadyOptimistic) {
      _bumpUiTick();
    }
  }

  bool _roomSettleMovesHeader(Object? accounts, bool truncated) {
    if (truncated) return true;
    if (accounts is! List) return false;
    for (final raw in accounts) {
      if (raw is! Map) continue;
      if (_toNum(raw['winAmount']) != 0 || _toNum(raw['winLoss']) != 0) {
        return true;
      }
    }
    return false;
  }

  bool _selfHasIssueBet(String gameType, String issue) {
    final target = issueCompareKey(issue);
    if (target <= 0) return false;
    final myId = _ref.read(authSessionProvider).user?.id ?? '';
    for (final message in ChatPushCache.instance.bufferedForGame(roomId, gameType)) {
      if (message.type != ChatMessageType.betReceipt) continue;
      final mine = message.isSelf ||
          (myId.isNotEmpty && (message.accountId ?? '') == myId);
      if (!mine) continue;
      final got = extractIssue(message);
      if (got != null && issueCompareKey(got) == target) return true;
    }
    return false;
  }

  void _openSettleWatch({
    required String gameType,
    required String issue,
    required bool host,
    required num points,
    required num turnover,
    required num winLoss,
  }) {
    _settleWatchTimer?.cancel();
    final watch = _SettleHeaderWatch(
      gen: ++_settleWatchGen,
      gameType: gameType,
      issue: issue,
      points: points,
      turnover: turnover,
      winLoss: winLoss,
      started: DateTime.now(),
      host: host,
    );
    _settleWatch = watch;
    _armSettleProbe(watch, 0);
  }

  void _armSettleProbe(_SettleHeaderWatch watch, int index) {
    if (!mounted || watch.aligned || index >= _settleProbeAt.length) return;
    if (!identical(watch, _settleWatch)) return;
    final gen = watch.gen;
    final wait = watch.started.add(_settleProbeAt[index]).difference(DateTime.now());
    _settleWatchTimer?.cancel();
    _settleWatchTimer = Timer(wait.isNegative ? Duration.zero : wait, () {
      unawaited(_runSettleProbe(gen, index));
    });
  }

  Future<void> _runSettleProbe(int gen, int index) async {
    final watch = _settleWatch;
    if (!mounted || watch == null || watch.gen != gen || watch.aligned) return;
    try {
      if (watch.host) {
        final header = await _ref.read(ownerRepositoryProvider).getHeaderSummary();
        if (!mounted || _settleWatch?.gen != gen || _settleWatch!.aligned) return;
        final turn = _toNum(header['turnover']);
        final wl = _toNum(header['playerWinLoss'] ?? header['winLoss']);
        if (_sameMoney(turn, watch.turnover) && _sameMoney(wl, watch.winLoss)) {
          _armSettleProbe(watch, index + 1);
          return;
        }
        state = state.copyWith(
          points: _toNum(header['balance']),
          turnover: turn,
          winLoss: wl,
          rebate: _toNum(header['rebate']),
        );
      } else {
        final wallet = await _ref.read(walletRepositoryProvider).getSummary(roomId);
        if (!mounted || _settleWatch?.gen != gen || _settleWatch!.aligned) return;
        if (_sameMoney(wallet.todayTurnover, watch.turnover) &&
            _sameMoney(wallet.todayWinLoss, watch.winLoss)) {
          _armSettleProbe(watch, index + 1);
          return;
        }
        state = state.copyWith(
          points: watch.pointsPushed ? null : wallet.availablePoints,
          turnover: wallet.todayTurnover,
          winLoss: wallet.todayWinLoss,
          rebate: wallet.paidRebate,
          isTrialAccount: wallet.isTrial,
        );
      }
      _finishSettleWatch();
    } catch (_) {
      if (!mounted || _settleWatch?.gen != gen || (_settleWatch?.aligned ?? true)) {
        return;
      }
      _armSettleProbe(watch, index + 1);
    }
  }

  /// 个人帧或全房合计。流水或输赢离开结算前快照才结束这一期核对。
  void _noteSettleFunds({
    required bool forHost,
    bool available = false,
    num? turnover,
    num? winLoss,
  }) {
    final watch = _settleWatch;
    if (watch == null || watch.aligned || watch.host != forHost) return;
    if (available && !forHost) watch.pointsPushed = true;
    final turnMoved = turnover != null && !_sameMoney(turnover, watch.turnover);
    final wlMoved = winLoss != null && !_sameMoney(winLoss, watch.winLoss);
    if (!turnMoved && !wlMoved) return;
    _finishSettleWatch();
  }

  void _finishSettleWatch() {
    final watch = _settleWatch;
    if (watch == null || watch.aligned) return;
    watch.aligned = true;
    _settleWatchTimer?.cancel();
    _settleWatchTimer = null;
  }

  bool _sameMoney(num a, num b) => (a - b).abs() < 0.000001;

  /// 每个彩种（或全部）至多每 5s 处理一次 RESYNC，窗口内多发的合并成一次尾随补拉，
  /// 只取最新一页并按 id 合并。
  void _scheduleResync(String? gameType) {
    final key = gameType ?? '*';
    if (_resyncTimers.containsKey(key)) return;
    final last = _resyncLastAt[key];
    final wait = last == null
        ? Duration.zero
        : _resyncMinGap - DateTime.now().difference(last);
    if (wait <= Duration.zero) {
      _runResync(key);
      return;
    }
    _resyncTimers[key] = Timer(wait, () {
      _resyncTimers.remove(key);
      if (mounted) _runResync(key);
    });
  }

  void _runResync(String key) {
    _resyncLastAt[key] = DateTime.now();
    // 队列把期次帧丢掉时只会打 RESYNC。不补期态的话，人还停在房间里就会一直开奖中。
    _scheduleRefreshGamesFromServer(immediate: true);
    final future = key == '*'
        ? loadAllChatMessagesFromServer()
        : loadChatMessagesFromServer(key);
    unawaited(future.then((_) {
      if (mounted && !_chatResyncController.isClosed) {
        _chatResyncController.add(key);
      }
    }));
  }

  /// 自己的名次 / 未中奖：按 cardId（或 msgType+gameType+issue 还原出的卡 id）并进核对卡。
  void _onCheckSelf(Map<String, dynamic> event, Map<String, dynamic> payload) {
    final gameType = _gameTypeFromEvent(event, payload);
    if (gameType == null || gameType.isEmpty) return;
    final msgType = '${payload['msgType'] ?? ''}'.toUpperCase();
    final issue = '${payload['issueNo'] ?? ''}'.trim();
    final isWin = msgType.contains('WIN');
    final ids = <String>[
      if ('${payload['cardId'] ?? ''}'.isNotEmpty) '${payload['cardId']}',
      if (issue.isNotEmpty)
        isWin
            ? winListChatMessageId(gameType, issue)
            : betRankChatMessageId(gameType, issue),
    ];
    if (ids.isEmpty) return;
    final rowRaw = payload['row'];
    final pending = _PendingCheckSelf(
      gameType: gameType,
      cardIds: ids,
      rank: int.tryParse('${payload['rank']}'),
      row: rowRaw is Map ? Map<String, dynamic>.from(rowRaw) : null,
      lost: payload['lost'] == true,
      at: DateTime.now(),
    );
    if (!_applyCheckSelf(pending)) {
      // 卡还没到（或房间缓存还没读盘）：先缓冲，卡上屏后再合并
      _pendingCheckSelf.add(pending);
      if (_pendingCheckSelf.length > 32) _pendingCheckSelf.removeAt(0);
    }
  }

  bool _applyCheckSelf(_PendingCheckSelf p) {
    final updated = ChatPushCache.instance.applyCheckSelf(
      roomId: roomId,
      gameId: p.gameType,
      cardIds: p.cardIds,
      rank: p.rank,
      row: p.row,
      lost: p.lost,
    );
    if (updated == null) return false;
    if (!_chatPushController.isClosed) {
      _chatPushController.add(LotteryChatPush(gameId: p.gameType, message: updated));
    }
    return true;
  }

  void _drainPendingCheckSelf(String gameType) {
    if (_pendingCheckSelf.isEmpty) return;
    final now = DateTime.now();
    _pendingCheckSelf.removeWhere((p) {
      if (now.difference(p.at) > const Duration(seconds: 60)) return true;
      if (p.gameType != gameType) return false;
      return _applyCheckSelf(p);
    });
  }

  void _onBetRankWs(String gameType, Map<String, dynamic> payload) {
    final issue = (payload['issueNo'] ?? '').toString().trim();
    final content = (payload['content'] ?? payload['text'] ?? '').toString();
    final rankings = payload['rankings'] is List ? payload['rankings'] as List : null;
    final card = rankings != null ? parseCheckCard(payload, isWin: false) : null;
    final text = (card != null
            ? composeCheckCardText(data: card, issue: issue)
            : formatBetRankText(
                issue: issue,
                content: content,
                rankings: rankings,
              ))
        .trim();
    if (text.isEmpty) return;
    final key = issue.isNotEmpty
        ? betRankChatMessageId(gameType, issue)
        : 'bet-rank-$gameType-${DateTime.now().millisecondsSinceEpoch}';
    var sender = (payload['senderName'] ?? '机器人').toString().trim();
    if (sender.isEmpty || sender == '管理员') sender = '机器人';
    _pushChatOnce(
      key,
      gameType,
      ChatMessageModel(
        id: key,
        sender: sender,
        content: text,
        time: _nowTime(),
        type: ChatMessageType.betListCheck,
        isAdmin: false,
        issueNo: issue.isNotEmpty ? issue : null,
        seq: _seqOf(payload),
        pair: _pairOf(payload),
        checkCard: card,
      ),
    );
    _drainPendingCheckSelf(gameType);
  }

  void _onWinListWs(String gameType, Map<String, dynamic> payload) {
    final issue = (payload['issueNo'] ?? '').toString().trim();
    final content = (payload['content'] ?? payload['text'] ?? '').toString();
    final winnersRaw = payload['winners'] is List ? payload['winners'] as List : null;
    final card = winnersRaw != null ? parseCheckCard(payload, isWin: true) : null;
    final text = (card != null
            ? composeCheckCardText(data: card, issue: issue)
            : formatWinCheckText(
                issue: issue,
                content: content,
                winners: parseWinCheckWinners(winnersRaw),
              ))
        .trim();
    if (text.isEmpty) return;
    final key = issue.isNotEmpty
        ? winListChatMessageId(gameType, issue)
        : 'win-list-$gameType-${DateTime.now().millisecondsSinceEpoch}';
    var sender = (payload['senderName'] ?? '机器人').toString().trim();
    if (sender.isEmpty || sender == '管理员') sender = '机器人';
    final message = ChatMessageModel(
      id: key,
      sender: sender,
      content: text,
      time: _nowTime(),
      type: ChatMessageType.winCheck,
      isAdmin: false,
      issueNo: issue.isNotEmpty ? issue : null,
      seq: _seqOf(payload),
      pair: _pairOf(payload),
      checkCard: card,
    );
    _pushChatOnce(key, gameType, message);
    _drainPendingCheckSelf(gameType);
  }

  void _flushPendingWinList(String gameType, String issue) {
    final issueKey = issueCompareKey(issue);
    if (issueKey <= 0) return;
    final pendingKey = '$gameType|$issueKey';
    final pending = _pendingWinListByKey.remove(pendingKey);
    if (pending == null) return;
    _pushChatOnce(pending.dedupeKey, pending.gameType, pending.message);
  }

  void _onBetReceiptWs(String gameType, Map<String, dynamic> payload) {
    final orderId = (payload['orderId'] ?? '').toString().trim();
    final issue = (payload['issueNo'] ?? '').toString().trim();
    final fallback = (payload['receipt'] ??
            payload['text'] ??
            payload['content'] ??
            '')
        .toString()
        .trim();
    // 服务端已拼好的确认卡 / 失败卡直接用；否则本地按 items 拼
    final content = fallback.contains('投注失败') ||
            fallback.contains('投注成功') ||
            fallback.contains('取消成功')
        ? fallback
        : formatBetReceiptText(
            mention: (payload['mentionName'] ?? '').toString(),
            issue: issue,
            total: payload['totalAmount'],
            items: payload['items'] is List ? payload['items'] as List : null,
            fallbackContent: fallback,
          ).trim();
    if (content.isEmpty) return;
    final cancel = content.contains('取消成功');
    final key = orderId.isNotEmpty
        ? (cancel
            ? 'bet-cancel-$gameType-$orderId'
            : 'bet-receipt-$gameType-$orderId')
        : (issue.isNotEmpty
            ? 'bet-fail-$gameType-$issue-${content.hashCode}'
            : 'bet-receipt-$gameType-${DateTime.now().millisecondsSinceEpoch}');
    var sender = (payload['senderName'] ?? '机器人').toString().trim();
    if (sender.isEmpty || sender == '管理员') sender = '机器人';
    final avatar =
        (payload['avatarUrl'] ?? payload['avatar'])?.toString().trim();
    _pushChatOnce(
      key,
      gameType,
      ChatMessageModel(
        id: key,
        sender: sender,
        content: content,
        time: _nowTime(),
        type: ChatMessageType.betReceipt,
        isAdmin: false,
        issueNo: issue.isNotEmpty ? issue : null,
        avatarUrl: (avatar != null && avatar.isNotEmpty) ? avatar : null,
        seq: _seqOf(payload),
        pair: _pairOf(payload),
      ),
    );
  }

  void _onCsUnread(Map<String, dynamic> payload) {
    final audience = (payload['audience'] ?? '').toString().toUpperCase();
    final topic = (payload['topic'] ?? '').toString();
    final forOwner = audience == 'OWNER' || (audience.isEmpty && !topic.startsWith('user:'));
    final forMember = audience == 'MEMBER';
    if (_wsIsHost) {
      if (!forOwner) return;
    } else if (!forMember) {
      return;
    }
    _ref.read(csUnreadCountProvider.notifier).applyMap(payload);
  }

  void _emitCs(CsChatPush push) {
    if (_csPushController.isClosed) return;
    if (!push.resync && !_csRoomMatches(push.roomId)) return;
    _csPushController.add(push);
  }

  CsChatPush _csPushFrom(Map<String, dynamic> payload) {
    return CsChatPush(
      messageId: '${payload['messageId'] ?? payload['id'] ?? ''}',
      accountId: '${payload['accountId'] ?? ''}',
      roomId: '${payload['roomId'] ?? ''}',
      direction: '${payload['direction'] ?? ''}'.toUpperCase(),
      content: payload['content']?.toString() ?? '',
      msgType: '${payload['msgType'] ?? 'TEXT'}'.toUpperCase(),
      mediaId: '${payload['mediaId'] ?? ''}',
      refType: '${payload['refType'] ?? ''}',
      refId: '${payload['refId'] ?? ''}',
      createdAt: payload['createdAt']?.toString() ?? '',
    );
  }

  bool _csRoomMatches(String got) {
    if (got.isEmpty) return true;
    final numeric = SessionStore.instance.roomId ?? '';
    if (numeric.isNotEmpty && got == numeric) return true;
    return got == roomId;
  }

  bool _acceptApplyNotice(Map<String, dynamic> payload) {
    final host =
        _wsIsHost || _ref.read(authSessionProvider).isHostSide;
    if (!host || !_isCurrentSessionRoom()) return false;
    final got = '${payload['roomId'] ?? ''}'.trim();
    // 旧服务端没带 roomId：只信房主这条连接，避免别的房间残留连接误弹。
    if (got.isEmpty) return _wsIsHost;
    final id = SessionStore.instance.roomId?.trim() ?? '';
    final code = SessionStore.instance.roomCode?.trim() ?? '';
    return got == id ||
        (code.isNotEmpty && got == code) ||
        got == roomId.trim();
  }

  Future<void> _forwardApplyNotice(Map<String, dynamic> payload) async {
    try {
      await _ref
          .read(hostApplyNoticeProvider.notifier)
          .onWsApplyNotice(payload);
    } catch (_) {}
  }

  void _applyRoomFlagsPayload(Map<String, dynamic> payload) {
    if (payload.containsKey('showQuick')) {
      applyShowQuick(_flagEnabled(payload['showQuick']));
    }
    if (payload.containsKey('betConfirm')) {
      applyBetConfirm(_flagEnabled(payload['betConfirm']));
    }
  }

  /// false / 0 / "false" / "0" 才关。缺字段的旧包不当成关。
  bool _flagEnabled(dynamic v) {
    if (v == false || v == 0) return false;
    final s = '$v'.trim().toLowerCase();
    return s != 'false' && s != '0';
  }

  /// 退出登录后停掉房间轮询。这个 provider 有 keepAlive，离开页面也不会自己销毁。
  void stopRemotePolls() {
    _showQuickPoll?.cancel();
    _showQuickPoll = null;
    _cancelDrawWatchdog();
    _wsReconnectTimer?.cancel();
    _wsReconnectTimer = null;
    _hostRoomRetry?.cancel();
    _hostRoomRetry = null;
    _gamesRefreshDebounce?.cancel();
    _gamesRefreshDebounce = null;
  }

  bool get _sessionLive =>
      SessionStore.instance.hasToken && _ref.read(authSessionProvider).isLoggedIn;

  /// 人在房间里就每秒问一次。推送到达会先把代际拨走，这次查询不会把新状态盖回去。
  void _ensureShowQuickPoll() {
    if (_showQuickPoll != null || _wsDisposed || !mounted || !_sessionLive) return;
    unawaited(_pullShowQuick());
    _showQuickPoll = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _wsDisposed || !_sessionLive) {
        stopRemotePolls();
        return;
      }
      unawaited(_pullShowQuick());
    });
  }

  /// 连上房间频道后对齐一次开关。断线期间错过的推送，重连马上补上。
  Future<void> _pullShowQuick() async {
    if (!mounted || _wsDisposed || !_sessionLive) return;
    final isHost = _wsIsHost || _ref.read(authSessionProvider).isHostSide;
    final httpSeq = ++_showQuickHttpSeq;
    final seen = _showQuickRev;
    final betSeq = ++_betConfirmHttpSeq;
    final betSeen = _betConfirmRev;
    try {
      final Map<String, dynamic> src = isHost
          ? await _ref.read(ownerRepositoryProvider).getRoom()
          : await _ref.read(memberRepositoryProvider).getRoomAnnouncement();
      if (!mounted || _wsDisposed) return;
      if (_showQuickRev == seen &&
          httpSeq == _showQuickHttpSeq &&
          src.containsKey('showQuick')) {
        _writeShowQuick(_flagEnabled(src['showQuick']));
      }
      if (_betConfirmRev == betSeen &&
          betSeq == _betConfirmHttpSeq &&
          src.containsKey('betConfirm')) {
        _writeBetConfirm(_flagEnabled(src['betConfirm']));
      }
    } catch (_) {}
  }

  /// 上分/下分/回水/结算等入账：即时写顶栏四字段（payload 已带 available/turnover/winLoss/rebate）。
  void _onWalletDelta(Map<String, dynamic> payload) {
    final rid = '${payload['roomId'] ?? ''}'.trim();
    if (rid.isNotEmpty && !_csRoomMatches(rid)) return;
    _applyRoomFlagsPayload(payload);
    // 房主顶栏等 ROOM_WALLET_SUMMARY（全房合计），不套用个人 available。
    if (_wsIsHost || _ref.read(authSessionProvider).isHostSide) {
      return;
    }
    if (!_takeWalletSeq(payload)) return;
    final hasAvailable = payload.containsKey('available');
    final hasTurnover = payload.containsKey('turnover');
    final hasWinLoss = payload.containsKey('winLoss');
    final hasRebate =
        payload.containsKey('rebate') || payload.containsKey('paidRebate');
    if (!hasAvailable && !hasTurnover && !hasWinLoss && !hasRebate) {
      unawaited(refreshWallet());
      return;
    }
    final nextTurnover = hasTurnover ? _toNum(payload['turnover']) : null;
    final nextWinLoss = hasWinLoss ? _toNum(payload['winLoss']) : null;
    state = state.copyWith(
      points: hasAvailable ? _toNum(payload['available']) : null,
      turnover: nextTurnover,
      winLoss: nextWinLoss,
      rebate: hasRebate
          ? _toNum(payload['paidRebate'] ?? payload['rebate'])
          : null,
    );
    _noteSettleFunds(
      forHost: false,
      available: hasAvailable,
      turnover: nextTurnover,
      winLoss: nextWinLoss,
    );
  }

  /// 房主「玩家总*」扩展 payload：balance/turnover/winLoss/rebate（多别名），零 HTTP。
  /// 同一条也带 showQuick / betConfirm：房主和房间内玩家都收。
  void _onRoomWalletSummary(Map<String, dynamic> payload) {
    final rid = '${payload['roomId'] ?? ''}'.trim();
    if (rid.isNotEmpty && !_csRoomMatches(rid)) return;
    _applyRoomFlagsPayload(payload);
    if (!_wsIsHost && !_ref.read(authSessionProvider).isHostSide) {
      return;
    }
    if (!_takeWalletSeq(payload)) return;
    final balRaw = payload['balance'] ?? payload['available'] ?? payload['points'];
    final turnRaw = payload['turnover'];
    final wlRaw = payload['playerWinLoss'] ?? payload['winLoss'];
    final rbRaw = payload['paidRebate'] ?? payload['rebate'];
    final hasBalance = balRaw != null;
    final hasTurnover = turnRaw != null;
    final hasWinLoss = wlRaw != null;
    final hasRebate = rbRaw != null;
    if (!hasBalance && !hasTurnover && !hasWinLoss && !hasRebate) {
      if (!payload.containsKey('showQuick') && !payload.containsKey('betConfirm')) {
        unawaited(refreshWallet());
      }
      return;
    }
    final nextTurnover = hasTurnover ? _toNum(turnRaw) : null;
    final nextWinLoss = hasWinLoss ? _toNum(wlRaw) : null;
    state = state.copyWith(
      points: hasBalance ? _toNum(balRaw) : null,
      turnover: nextTurnover,
      winLoss: nextWinLoss,
      rebate: hasRebate ? _toNum(rbRaw) : null,
    );
    _noteSettleFunds(
      forHost: true,
      turnover: nextTurnover,
      winLoss: nextWinLoss,
    );
  }

  void _onOwnerDashSnapshot(Map<String, dynamic> payload) {
    if (!_dashSubscribed) return;
    if (!_wsIsHost && !_ref.read(authSessionProvider).isHostSide) {
      return;
    }
    final rid = '${payload['roomId'] ?? ''}'.trim();
    if (rid.isNotEmpty && !_csRoomMatches(rid)) return;
    if (_dashSnapController.isClosed) return;
    _dashSnapController.add(Map<String, dynamic>.from(payload));
  }

  Map<String, dynamic> _wsPayload(Map<String, dynamic> event) {
    final merged = Map<String, dynamic>.from(event);
    final data = event['data'];
    if (data is Map) {
      merged.addAll(Map<String, dynamic>.from(data));
    }
    return merged;
  }

  String? _gameTypeFromEvent(
    Map<String, dynamic> event,
    Map<String, dynamic> payload,
  ) {
    final direct = payload['gameType']?.toString();
    if (direct != null && direct.isNotEmpty) return direct;
    final topic = event['topic']?.toString();
    if (topic == null || topic.isEmpty) return null;
    const marker = ':game:';
    final idx = topic.indexOf(marker);
    if (idx >= 0) return topic.substring(idx + marker.length);
    if (topic.startsWith('game:')) return topic.substring(5);
    if (topic.endsWith(':hall')) return null;
    return topic.split(':').lastOrNull;
  }

  int _seqOf(Map<String, dynamic> payload) =>
      int.tryParse('${payload['seq']}') ?? 0;

  int _pairOf(Map<String, dynamic> payload) =>
      int.tryParse('${payload['pair']}') ?? 0;

  List<int> _parseRanks(dynamic ranks, {bool keepZero = false}) {
    if (ranks is! List) return const [];
    return ranks
        .map((x) => int.tryParse('$x'))
        .whereType<int>()
        .where((x) => keepZero ? x >= 0 : x > 0)
        .toList();
  }

  // ── chat push ──

  void _applySealEvent(
    String type,
    String gameType,
    Map<String, dynamic> payload,
  ) {
    final text = (payload['text'] ?? payload['content'] ?? '').toString().trim();
    if (text.isEmpty) return;
    final issue = (payload['issueNo']?.toString() ?? '').trim();
    ChatDiag.event('seal-ws', {
      'type': type,
      'game': gameType,
      'issue': issue,
      'text': text.replaceAll('\n', ' '),
    });
    final key = issue.isEmpty
        ? '${type.toLowerCase()}-$gameType-0'
        : (type == 'SEAL_WARN'
            ? sealWarnChatMessageId(gameType, issue)
            : sealedChatMessageId(gameType, issue));
    final sender = (payload['senderName'] ?? '机器人').toString().trim();
    _pushChatOnce(
      key,
      gameType,
      ChatMessageModel(
        id: key,
        sender: sender.isEmpty || sender == '管理员' ? '机器人' : sender,
        content: text,
        time: _nowTime(),
        type: ChatMessageType.system,
        isAdmin: true,
        issueNo: issue.isNotEmpty ? issue : null,
        seq: _seqOf(payload),
        pair: _pairOf(payload),
      ),
    );
  }

  void _pushDrawChat(
    String gameType,
    String issue,
    List<int> ranks, {
    int seq = 0,
    int pair = 0,
  }) {
    final fullIssue = issue.trim();
    final msgId = fullIssue.isNotEmpty
        ? drawChatMessageId(gameType, issue)
        : 'draw-$gameType-unknown';
    _pushChatOnce(
      msgId,
      gameType,
      ChatMessageModel(
        id: msgId,
        sender: '机器人',
        content: fullIssue.isNotEmpty ? '第$fullIssue期开奖' : '开奖结果',
        time: _nowTime(),
        type: ChatMessageType.resultCard,
        isAdmin: true,
        issueNo: fullIssue.isNotEmpty ? fullIssue : null,
        drawRanks: ranks,
        seq: seq,
        pair: pair,
      ),
    );
    // 开奖先落盘后再放行挂起的中奖核对，保证同帧顺序：开奖 → 核对。
    if (fullIssue.isNotEmpty) {
      _flushPendingWinList(gameType, fullIssue);
      _scheduleMissingCheckCardPull(gameType, fullIssue, win: true);
    }
  }

  /// 封盘线或开奖卡已经在，同期核对卡还没有：补拉一次聊天页（历史接口会按注单补卡）。
  void _scheduleMissingCheckCardPull(
    String gameType,
    String issue, {
    required bool win,
  }) {
    final trimmed = issue.trim();
    if (gameType.isEmpty || trimmed.isEmpty || !_isRecentIssue(gameType, trimmed)) {
      return;
    }
    if (_hasCheckCard(gameType, trimmed, win: win)) return;
    final id = '${win ? 'win' : 'rank'}|$gameType|${issueCompareKey(trimmed)}';
    if (!_checkCardPullOnce.add(id)) return;
    _checkCardPullTimers[id]?.cancel();
    _checkCardPullTimers[id] = Timer(Duration(seconds: win ? 4 : 2), () {
      _checkCardPullTimers.remove(id);
      if (!mounted) return;
      unawaited(_pullCheckCardIfMissing(gameType, trimmed, win: win, followUp: win));
    });
  }

  bool _isRecentIssue(String gameType, String issue) {
    final currentIssue = (state.gameById(gameType)?.currentIssue ?? '').trim();
    if (int.tryParse(issue.trim()) == null || int.tryParse(currentIssue) == null) {
      return false;
    }
    final key = issueCompareKey(issue.trim());
    final current = issueCompareKey(currentIssue);
    // 后四位按环比较。Dart 的负数取余仍是负数，上一期必须先加 10000 才是 9999。
    var diff = (key - current) % 10000;
    if (diff < 0) diff += 10000;
    // 当前、刚滚到的下一期、上一期、再上一期
    return diff == 0 || diff == 1 || diff == 9999 || diff == 9998;
  }

  /// 开奖那一次拉取同时看两张卡：封盘时竞猜卡漏了，这里也一起补。
  bool _hasCheckCard(String gameType, String issue, {required bool win}) {
    if (!_hasRankCard(gameType, issue)) return false;
    if (!win) return true;
    return ChatPushCache.instance
        .hasDedupeKey(roomId, winListChatMessageId(gameType, issue));
  }

  /// 竞猜卡在且不是「暂无下注」配上本期已有下注回执的情况。
  bool _hasRankCard(String gameType, String issue) {
    final cache = ChatPushCache.instance;
    if (!cache.hasDedupeKey(roomId, betRankChatMessageId(gameType, issue))) {
      return false;
    }
    final target = issueCompareKey(issue);
    var emptyCard = false;
    var hasReceipt = false;
    for (final m in cache.bufferedForGame(roomId, gameType)) {
      final mIssue = extractIssue(m);
      if (mIssue == null || issueCompareKey(mIssue) != target) continue;
      if (m.type == ChatMessageType.betListCheck) {
        final card = m.checkCard;
        if (card != null && card.rows.isEmpty) emptyCard = true;
      } else if (m.type == ChatMessageType.betReceipt) {
        hasReceipt = true;
      }
    }
    return !(emptyCard && hasReceipt);
  }

  Future<void> _pullCheckCardIfMissing(
    String gameType,
    String issue, {
    required bool win,
    required bool followUp,
  }) async {
    if (_hasCheckCard(gameType, issue, win: win)) return;
    await loadChatMessagesFromServer(gameType);
    if (!mounted || _chatResyncController.isClosed) return;
    _chatResyncController.add(gameType);
    if (!followUp || _hasCheckCard(gameType, issue, win: win)) return;
    final id = 'win-again|$gameType|${issueCompareKey(issue)}';
    if (!_checkCardPullOnce.add(id)) return;
    _checkCardPullTimers[id]?.cancel();
    _checkCardPullTimers[id] = Timer(const Duration(seconds: 6), () {
      _checkCardPullTimers.remove(id);
      if (!mounted) return;
      unawaited(_pullCheckCardIfMissing(gameType, issue, win: true, followUp: false));
    });
  }

  bool _pushChatOnce(
    String key,
    String gameId,
    ChatMessageModel message, {
    bool persist = true,
  }) {
    final bool added;
    if (persist) {
      added = ChatPushCache.instance.pushOnce(
        roomId: roomId,
        dedupeKey: key,
        gameId: gameId,
        message: message,
      );
    } else {
      added = ChatPushCache.instance.emitLive(
        roomId: roomId,
        dedupeKey: key,
        gameId: gameId,
        message: message,
      );
    }
    if (!added) return false;
    if (message.type == ChatMessageType.system &&
        (message.content.contains('封盘线') ||
            message.content.contains('停止战斗')) &&
        _sealLineWaitsForSeal(gameId, message.issueNo ?? '')) {
      ChatDiag.event('seal-hold', {
        'game': gameId,
        'issue': message.issueNo ?? '',
      });
      return true;
    }
    // 开奖先立刻上屏，HTTP 缺口回补放到后台，避免等 reconcile 造成「开奖结果」晚闪/跳一下。
    if (!_chatPushController.isClosed) {
      _chatPushController.add(LotteryChatPush(gameId: gameId, message: message));
    }
    if (message.type == ChatMessageType.resultCard) {
      unawaited(_finalizeDrawChatPush(gameId, message));
    }
    return true;
  }

  Future<void> _finalizeDrawChatPush(
    String gameId,
    ChatMessageModel message,
  ) async {
    if (!mounted) return;
    // 实时开奖卡已上屏；缺期不往聊天补卡，只刷新历史面板缓存
    unawaited(reconcileChatDraws(gameId));
    _bumpDrawCache();
  }

  String _nowTime() {
    final n = DateTime.now();
    return '${n.hour.toString().padLeft(2, '0')}:${n.minute.toString().padLeft(2, '0')}';
  }

  // ── ticker / recovery ──

  bool _gameNeedsRecovery(String gameId) {
    final open = _openGameId;
    if (open != null && open.isNotEmpty && gameId != open) return false;
    return _engine.needsDrawRecovery(gameId, ServerClock.now());
  }

  /// 顶栏已经封盘或开奖中，聊天还没有这一期的固定文案时补上。号码仍只来自期态或开奖帧。
  void _ensureLiveCeremony(String gameId) {
    if (gameId.isEmpty || !mounted) return;
    if (_chatBootstrapping.contains(gameId)) return;
    final game = displayGameFor(gameId);
    if (game == null) return;
    final issue = game.currentIssue.trim();
    if (issue.isEmpty || !_isRecentIssue(gameId, issue)) return;
    final now = ServerClock.now();
    final phase = LotteryPeriodHelper.phaseOf(game, now);
    final sealLeft = LotteryPeriodHelper.sealRemainSeconds(game, now);
    final issueKey = issueCompareKey(issue);
    if (phase == LotteryDisplayPhase.betting &&
        sealLeft > 0 &&
        sealLeft <= LotteryPeriodRules.sealWarnSeconds) {
      _onceCeremony(gameId, issueKey, 'warn', () {
        _pushLocalSealWarn(gameId, issue);
      });
      return;
    }
    if (phase == LotteryDisplayPhase.sealed ||
        phase == LotteryDisplayPhase.closed) {
      _onceCeremony(gameId, issueKey, 'warn', () {
        _pushLocalSealWarn(gameId, issue);
      });
      if (_pushLocalSealLine(gameId, issue)) {
        _ceremonyOnce.add('$gameId|$issueKey|line');
      }
      _onceCeremony(gameId, issueKey, 'pull', () {
        _scheduleMissingCheckCardPull(gameId, issue, win: false);
      });
      return;
    }
    if (phase == LotteryDisplayPhase.drawing) {
      // 缺号时当前期号可能已经滚到下一期，封盘线要写在真正开奖的那一期上。
      final missed = LotteryPeriodHelper.missedDrawIssue(game, now);
      final drawIssue = (missed != null && missed.isNotEmpty) ? missed : issue;
      final drawKey = issueCompareKey(drawIssue);
      if (_pushLocalSealLine(gameId, drawIssue)) {
        _ceremonyOnce.add('$gameId|$drawKey|line');
      }
      _onceCeremony(gameId, drawKey, 'pull-win', () {
        _scheduleMissingCheckCardPull(gameId, drawIssue, win: true);
      });
    }
  }

  void _onceCeremony(String gameId, int issueKey, String kind, void Function() run) {
    if (issueKey <= 0) return;
    if (!_ceremonyOnce.add('$gameId|$issueKey|$kind')) return;
    run();
  }

  /// 这一期倒计时还在走，封盘线先不落屏。
  bool _sealLineWaitsForSeal(String gameId, String issue) {
    final trimmed = issue.trim();
    if (trimmed.isEmpty) return false;
    final game = displayGameFor(gameId);
    if (game == null || game.currentIssue.trim().isEmpty) return false;
    final cmp = compareIssueNo(trimmed, game.currentIssue);
    if (cmp > 0) return true;
    if (cmp < 0) return false;
    final now = ServerClock.now();
    return LotteryPeriodHelper.phaseOf(game, now) == LotteryDisplayPhase.betting &&
        LotteryPeriodHelper.bettingCountdownSeconds(game, now) > 0;
  }

  void _pushLocalSealWarn(String gameId, String issue) {
    ChatDiag.event('seal-warn', {'game': gameId, 'issue': issue});
    final message = ChatMessageModel(
      id: sealWarnChatMessageId(gameId, issue),
      sender: '机器人',
      content: freezeSealWarnContent('注意：距离封盘时间还有10秒，封盘之后将不能再投注！'),
      time: _nowTime(),
      type: ChatMessageType.system,
      isAdmin: true,
      issueNo: issue,
    );
    final added = _pushChatOnce(
      sealWarnChatMessageId(gameId, issue),
      gameId,
      message,
    );
    if (!added && !_chatPushController.isClosed) {
      _chatPushController.add(
        LotteryChatPush(gameId: gameId, message: message),
      );
    }
  }

  bool _pushLocalSealLine(String gameId, String issue) {
    if (_ceremonyOnce.contains('$gameId|${issueCompareKey(issue)}|line')) {
      return true;
    }
    if (_sealLineWaitsForSeal(gameId, issue)) {
      ChatDiag.event('seal-line-skip', {'game': gameId, 'issue': issue});
      return false;
    }
    ChatDiag.event('seal-line', {'game': gameId, 'issue': issue});
    final message = ChatMessageModel(
      id: sealedChatMessageId(gameId, issue),
      sender: '机器人',
      content: '======封盘线======\n======停止战斗======',
      time: _nowTime(),
      type: ChatMessageType.system,
      isAdmin: true,
      issueNo: issue,
    );
    final added = _pushChatOnce(
      sealedChatMessageId(gameId, issue),
      gameId,
      message,
    );
    // 缓冲区里已经有这条线，但上次快照把它盖掉了。再送一次，页面按原相位插回去。
    if (!added && !_chatPushController.isClosed) {
      _chatPushController.add(
        LotteryChatPush(gameId: gameId, message: message),
      );
    }
    return true;
  }

  void _scheduleServerSync() {
    if (_wsConnected) {
      _scheduleDrawWatchdog();
      return;
    }
    // 倒计时每秒都会进来。已经排了补拉就别取消，否则 800ms 永远到不了。
    if (_drawPollDebounce != null) return;
    _drawPollDebounce = Timer(const Duration(milliseconds: 800), () {
      _drawPollDebounce = null;
      if (!mounted) return;
      if (state.games.any((g) => _gameNeedsRecovery(g.id))) {
        _scheduleRefreshGamesFromServer(immediate: true);
      }
    });
  }

  void _scheduleDrawWatchdog() {
    if (!state.games.any((g) => _gameNeedsRecovery(g.id))) {
      _drawWatchdog?.cancel();
      _drawWatchdog = null;
      return;
    }
    if (_drawWatchdog != null) return;
    // 一进开奖中就拉，之后每秒再拉。漏掉换期帧时不要再空等两秒。
    _scheduleRefreshGamesFromServer(immediate: true);
    _drawWatchdog = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) {
        _cancelDrawWatchdog();
        return;
      }
      if (!state.games.any((g) => _gameNeedsRecovery(g.id))) {
        _cancelDrawWatchdog();
        return;
      }
      _scheduleRefreshGamesFromServer(immediate: true);
    });
  }

  void _syncDrawingWatchdog() {
    if (state.games.any((g) => _gameNeedsRecovery(g.id))) {
      _scheduleServerSync();
    } else {
      _cancelDrawWatchdog();
    }
  }

  void _cancelDrawWatchdog() {
    _drawWatchdog?.cancel();
    _drawWatchdog = null;
  }

  void _ensureTickerRunning() {
    if (_ticker != null) return;
    if (!_engine.needsAnyTicker()) return;
    _startTicker();
  }

  void _startTicker() {
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !state.ready) return;
      // 先按界面上的「开奖中」决定补拉，再停表。停表不能把补拉一起停掉。
      if (!_engine.needsAnyTicker()) {
        _syncDrawingWatchdog();
        _ticker?.cancel();
        _ticker = null;
        return;
      }

      final now = ServerClock.now();
      // 大厅和聊天同一条秒针：倒计时只 bump uiTick。countdownSeconds 进 == 后，
      // 每秒 _publishGames 会让大厅整表通知两次。
      final before = _phaseKey(now);
      final result = _engine.onSecondTick(now);
      _applySecondTickResult(
        result,
        publishGames:
            result.draws.isNotEmpty || _phaseKey(now) != before,
      );
      final open = _openGameId;
      if (open != null && open.isNotEmpty) {
        _ensureLiveCeremony(open);
      }
      // 人在下注页时倒计时照走。开奖补拉和秒针拆开，换期帧丢掉也不能停。
      _syncDrawingWatchdog();
    });
  }

  /// 倒计时/时间戳/ID 等整数字段。
  int _toInt(dynamic v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    final n = num.tryParse('$v'.trim());
    return n?.toInt() ?? 0;
  }

  /// 余额帧比已显示的更新才收下。没有序号的旧服务端仍照常写，直到出现第一帧序号。
  bool _takeWalletSeq(Map<String, dynamic> payload) {
    final raw = payload['walletSeq'];
    int? seq;
    if (raw is int) {
      seq = raw;
    } else if (raw is num) {
      seq = raw.toInt();
    } else if (raw != null) {
      seq = int.tryParse('$raw'.trim());
    }
    if (seq == null) {
      if (_appliedWalletSeq > 0) return false;
      _pointsRev++;
      return true;
    }
    if (seq <= _appliedWalletSeq) return false;
    _appliedWalletSeq = seq;
    _pointsRev++;
    return true;
  }

  /// 金额字段：接口常为字符串（如 "1280.00"），保留小数，展示侧抹零。
  num _toNum(dynamic v) {
    if (v is num) return v;
    return num.tryParse('$v'.trim()) ?? 0;
  }

  @override
  void dispose() {
    ShieldGate.removePortListener(_onShieldPortChanged);
    _wsDisposed = true;
    _openGameId = null;
    _wsConnectGen++;
    _showQuickPoll?.cancel();
    _showQuickPoll = null;
    _wsReconnectTimer?.cancel();
    _wsReconnectTimer = null;
    _hostRoomRetry?.cancel();
    _hostRoomRetry = null;
    for (final t in _denialTimers.values) {
      t.cancel();
    }
    _denialTimers.clear();
    _ticker?.cancel();
    _drawPollDebounce?.cancel();
    _drawWatchdog?.cancel();
    _gamesRefreshDebounce?.cancel();
    _drawCacheBumpDebounce?.cancel();
    for (final timer in _reconcileDebounceByGame.values) {
      timer.cancel();
    }
    _reconcileDebounceByGame.clear();
    for (final timer in _resyncTimers.values) {
      timer.cancel();
    }
    _resyncTimers.clear();
    _pendingWinListByKey.clear();
    for (final timer in _checkCardPullTimers.values) {
      timer.cancel();
    }
    _checkCardPullTimers.clear();
    _settleWatchTimer?.cancel();
    _settleWatchTimer = null;
    _settleWatch = null;
    _engine.reset();
    _chatBootstrapping.clear();
    _wsSub?.cancel();
    _wsSub = null;
    _wsConnected = false;
    final dead = _ws;
    if (_wsShared && dead != null) {
      for (final topic in _wsSubscribedTopics) {
        dead.unsubscribe(topic);
      }
    }
    _wsSubscribedTopics.clear();
    _ws = null;
    if (_sharedLost != null) {
      MemberWsSession.instance.removeDisconnectListener(_sharedLost!);
      _sharedLost = null;
    }
    if (_sessionHeld) {
      _sessionHeld = false;
      MemberWsSession.instance.release();
    }
    if (dead != null && !_wsShared) {
      unawaited(dead.dispose());
    }
    unawaited(_chatPushController.close());
    unawaited(_chatResyncController.close());
    unawaited(_csPushController.close());
    unawaited(_dashSnapController.close());
    super.dispose();
  }
}

class _SettleHeaderWatch {
  _SettleHeaderWatch({
    required this.gen,
    required this.gameType,
    required this.issue,
    required this.points,
    required this.turnover,
    required this.winLoss,
    required this.started,
    required this.host,
  });

  final int gen;
  final String gameType;
  final String issue;
  final num points;
  final num turnover;
  final num winLoss;
  final DateTime started;
  final bool host;
  bool pointsPushed = false;
  bool aligned = false;
}

class _ChatHistoryState {
  _ChatHistoryState({
    required this.nextBeforeSeq,
    required this.hasMore,
    this.exact = false,
  });

  int nextBeforeSeq;
  bool hasMore;

  /// 游标来自 X-Chat-Next-Before-Seq（不是从本页最小 seq 推的）
  final bool exact;

  /// 已经向上翻过页：之后的"最新页"刷新不再重置游标
  bool advanced = false;
  Future<int>? inflight;
}

class _PendingCheckSelf {
  const _PendingCheckSelf({
    required this.gameType,
    required this.cardIds,
    required this.rank,
    required this.row,
    required this.lost,
    required this.at,
  });

  final String gameType;
  final List<String> cardIds;
  final int? rank;
  final Map<String, dynamic>? row;
  final bool lost;
  final DateTime at;
}

class _PendingWinList {
  const _PendingWinList({
    required this.gameType,
    required this.dedupeKey,
    required this.message,
  });

  final String gameType;
  final String dedupeKey;
  final ChatMessageModel message;
}

extension on List<String> {
  String? get lastOrNull => isEmpty ? null : last;
}

List<Map<String, dynamic>> mergeCsHistory(
  List<Map<String, dynamic>> server,
  List<Map<String, dynamic>> local,
) {
  // 服务端已隐藏/删除的有 id 消息不得从本地「复活」；只保留无 id 的乐观发送条。
  final extra = local.where((m) {
    final id = (m['id'] ?? '').toString();
    if (id.isNotEmpty) return false;
    final dir = (m['direction'] ?? '').toString().toUpperCase();
    final content = (m['content'] ?? '').toString();
    return !server.any((s) =>
        (s['direction'] ?? '').toString().toUpperCase() == dir &&
        (s['content'] ?? '').toString() == content);
  });
  return [...server, ...extra];
}

class CsChatPush {
  const CsChatPush({
    this.resync = false,
    this.messageId = '',
    this.accountId = '',
    this.roomId = '',
    this.direction = '',
    this.content = '',
    this.msgType = 'TEXT',
    this.mediaId = '',
    this.refType = '',
    this.refId = '',
    this.createdAt = '',
  });

  final bool resync;
  final String messageId;
  final String accountId;
  final String roomId;
  final String direction;
  final String content;
  final String msgType;
  final String mediaId;
  final String refType;
  final String refId;
  final String createdAt;
}

final roomLotteryLiveProvider = StateNotifierProvider.autoDispose
    .family<RoomLotteryLiveNotifier, RoomLotteryLiveState, String>((ref, roomId) {
  ref.keepAlive();
  final notifier = RoomLotteryLiveNotifier(ref, roomId);
  ref.listen<AuthSession>(authSessionProvider, (_, next) {
    if (!next.isLoggedIn) notifier.stopRemotePolls();
  });
  return notifier;
});
