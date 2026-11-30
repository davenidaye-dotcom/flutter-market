import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:go_router/go_router.dart';
import '../../../config/env/env_config.dart';
import '../../../config/router/route_paths.dart';
import '../../../config/theme/app_colors.dart';
import '../../../core/network/session_store.dart';
import '../../../data/repositories/providers.dart';
import '../hall_title.dart';
import '../../../shared/widgets/app_back.dart';
import '../../../shared/widgets/app_logo.dart';
import '../../../shared/widgets/page_app_bar.dart';
import '../../auth/providers/auth_session_provider.dart';
import '../providers/lottery_live_provider.dart';
import '../widgets/announcement_marquee.dart';
import '../../../shared/format/game_series.dart';
import '../widgets/live_period_widgets.dart';
import 'chat_bet_page.dart';
import '../../../shared/widgets/app_page_loading.dart';

/// 彩种列表 — Shell IndexedStack 保活 + 房间实时态共享
class LotteryHallPage extends ConsumerStatefulWidget {
  const LotteryHallPage({super.key, required this.roomId});

  final String roomId;

  @override
  ConsumerState<LotteryHallPage> createState() => _LotteryHallPageState();
}

class _LotteryHallPageState extends ConsumerState<LotteryHallPage>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  /// 关闭下注页不销毁，再进同彩种秒开。最多保活 4 个彩种（与当前 PK10 上线数一致）。
  static const _maxKeptChats = 4;
  final Map<String, OverlayEntry> _chatOverlays = {};
  final List<String> _chatLru = [];
  String? _activeChatGameId;

  @override
  void initState() {
    super.initState();
    // 房主壳此前未预拉；大厅自身兜底 ensureLoaded，避免 ready 一直 false
    Future.microtask(() async {
      final live =
          ref.read(roomLotteryLiveProvider(widget.roomId).notifier);
      await live.ensureLoaded();
      // 进房即预热磁盘 + 各彩种 15 期，点开下注页才能秒画。
      unawaited(live.ensureChatBufferLoaded());
      unawaited(live.ensureDrawHistoryPreloaded());
    });
  }

  bool get _chatVisible => _activeChatGameId != null;

  void _hideChat() {
    if (_activeChatGameId == null) return;
    final id = _activeChatGameId!;
    _activeChatGameId = null;
    _chatOverlays[id]?.markNeedsBuild();
    ref
        .read(roomLotteryLiveProvider(widget.roomId).notifier)
        .resumeFromInteraction();
    if (mounted) setState(() {});
  }

  void _touchChatLru(String gameId) {
    _chatLru.remove(gameId);
    _chatLru.add(gameId);
  }

  void _evictChatLru() {
    while (_chatLru.length > _maxKeptChats) {
      final victim = _chatLru.first;
      if (victim == _activeChatGameId) {
        _chatLru.removeAt(0);
        _chatLru.add(victim);
        if (_chatLru.length <= _maxKeptChats) break;
        continue;
      }
      _chatLru.removeAt(0);
      _chatOverlays.remove(victim)?.remove();
    }
  }

  void _openChat(String gameId) {
    final prev = _activeChatGameId;
    if (prev == gameId) return;
    if (prev != null) {
      _chatOverlays[prev]?.markNeedsBuild();
    }

    // 仅从大厅进聊天时暂停 ticker/落盘；保活彩种间切换勿重复 pause（计数堆高会永久停表）
    if (prev == null) {
      ref
          .read(roomLotteryLiveProvider(widget.roomId).notifier)
          .pauseForInteraction();
    }
    _activeChatGameId = gameId;
    _touchChatLru(gameId);

    final existing = _chatOverlays[gameId];
    if (existing != null) {
      existing.markNeedsBuild();
      // 已在聊天里切彩种：只刷 Overlay，大厅 setState 会拖垮整页
      if (prev == null && mounted) setState(() {});
      return;
    }

    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) {
        final visible = _activeChatGameId == gameId;
        return Offstage(
          offstage: !visible,
          child: TickerMode(
            enabled: visible,
            child: IgnorePointer(
              ignoring: !visible,
              child: Material(
                type: visible ? MaterialType.canvas : MaterialType.transparency,
                color: visible ? const Color(0xFFF5F5F5) : Colors.transparent,
                child: AppToastScope(
                  active: visible,
                  child: ChatOverlayVisibility(
                    visible: visible,
                    child: HeroControllerScope.none(
                      child: Navigator(
                        onGenerateRoute: (_) => MaterialPageRoute<void>(
                          builder: (_) => ChatBetPage(
                            key: ValueKey('chat-$gameId'),
                            roomId: widget.roomId,
                            gameId: gameId,
                            onClose: _hideChat,
                            onSwitchGame: _openChat,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    _chatOverlays[gameId] = entry;
    Overlay.of(context, rootOverlay: true).insert(entry);
    _evictChatLru();
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    for (final e in _chatOverlays.values) {
      e.remove();
    }
    _chatOverlays.clear();
    _chatLru.clear();
    _activeChatGameId = null;
    super.dispose();
  }

  void _evictClosedChatOverlays(List<String> gameIds) {
    final removed = _chatOverlays.keys
        .where((id) => !gameIds.contains(id))
        .toList(growable: false);
    if (removed.isEmpty) return;
    for (final id in removed) {
      _chatOverlays.remove(id)?.remove();
      _chatLru.remove(id);
      if (_activeChatGameId == id) {
        _activeChatGameId = null;
        ref
            .read(roomLotteryLiveProvider(widget.roomId).notifier)
            .resumeFromInteraction();
      }
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final liveProvider = roomLotteryLiveProvider(widget.roomId);
    final ready = ref.watch(liveProvider.select((s) => s.ready));
    final loadError = ref.watch(liveProvider.select((s) => s.loadError));
    final announcement = ref.watch(liveProvider.select((s) => s.announcement));
    final gameIdsKey = ref.watch(
      liveProvider.select(
        (s) => s.games.map((g) => g.id).where((id) => id.isNotEmpty).join('|'),
      ),
    );
    final gameIds = gameIdsKey.isEmpty
        ? const <String>[]
        : gameIdsKey.split('|');

    ref.listen<String>(
      liveProvider.select(
        (s) => s.games.map((g) => g.id).where((id) => id.isNotEmpty).join('|'),
      ),
      (prev, next) {
        final ids = next.isEmpty ? const <String>[] : next.split('|');
        _evictClosedChatOverlays(ids);
      },
    );

    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFF8ECAFE), AppColors.bgGradientEnd],
        ),
      ),
      child: SafeArea(
        child: Stack(
          children: [
            Positioned.fill(
              child: IgnorePointer(
                child: Align(
                  alignment: const Alignment(0, 0.15),
                  child: Text(
                    'LOTTERY',
                    style: TextStyle(
                      fontSize: 64.sp,
                      fontWeight: FontWeight.w800,
                      color: Colors.white.withValues(alpha: 0.12),
                      letterSpacing: 4,
                    ),
                  ),
                ),
              ),
            ),
            Column(
              children: [
                _HallHeader(
                  roomCode: widget.roomId,
                  onBack: () => appHandleBack(context),
                ),
                AnnouncementMarquee(
                  text: announcement,
                ),
                Expanded(
                  child: !ready
                      ? const AppPageLoading()
                      : loadError != null
                          ? ListView(
                              padding: EdgeInsets.fromLTRB(12.w, 8.h, 12.w, 12.h),
                              children: [
                                _HallGameBanner(roomId: widget.roomId),
                                SizedBox(height: 16.h),
                                Center(
                                  child: Text(
                                    loadError,
                                    style: TextStyle(fontSize: 14.sp, color: Colors.white),
                                  ),
                                ),
                                SizedBox(height: 12.h),
                                Center(
                                  child: FilledButton(
                                    onPressed: () => ref
                                        .read(roomLotteryLiveProvider(widget.roomId).notifier)
                                        .retryLoad(),
                                    child: const Text('重试'),
                                  ),
                                ),
                              ],
                            )
                          : ListView.separated(
                          key: PageStorageKey<String>('lottery-hall-${widget.roomId}'),
                          padding: EdgeInsets.fromLTRB(12.w, 8.h, 12.w, 12.h),
                          itemCount: gameIds.length + 1,
                          separatorBuilder: (_, _) => SizedBox(height: 10.h),
                          itemBuilder: (_, i) {
                            if (i == 0) {
                              return _HallGameBanner(roomId: widget.roomId);
                            }
                            return _GameCard(
                              roomId: widget.roomId,
                              gameId: gameIds[i - 1],
                              countdownActive: !_chatVisible,
                              onTap: () => _openChat(gameIds[i - 1]),
                            );
                          },
                        ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _HallGameBanner extends ConsumerStatefulWidget {
  const _HallGameBanner({required this.roomId});

  final String roomId;

  @override
  ConsumerState<_HallGameBanner> createState() => _HallGameBannerState();
}

class _HallGameBannerState extends ConsumerState<_HallGameBanner> {
  bool _ready = false;
  bool _visible = false;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
    _poll = Timer.periodic(const Duration(seconds: 8), (_) {
      if (mounted && _visible) _load();
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    var bound = false;
    try {
      final host = ref.read(authSessionProvider.select((s) => s.isHostSide));
      if (host) {
        final room = await ref.read(ownerRepositoryProvider).getRoom();
        bound = room['gameBound'] == true || room['gameBound'] == 1;
        EnvConfig.applyGameHallAccess(
          url: room['hallUrl']?.toString(),
          cookie: room['hallCookie']?.toString(),
          cookieDomain: room['hallCookieDomain']?.toString(),
        );
      } else {
        final room = await ref.read(roomRepositoryProvider).verifyRoom(widget.roomId);
        bound = room.gameBound;
        EnvConfig.applyGameHallAccess(
          url: room.hallUrl,
          cookie: room.hallCookie,
          cookieDomain: room.hallCookieDomain,
        );
      }
      debugPrint('[vg-hall] room host=$host bound=$bound ${EnvConfig.hallAccessTrace()}');
    } catch (e) {
      debugPrint('[vg-hall] verify fail $e');
      bound = false;
    }
    if (!mounted) return;
    setState(() => _ready = true);
  }

  @override
  Widget build(BuildContext context) {
    final current = ModalRoute.of(context)?.isCurrent ?? true;
    final ticking = TickerMode.of(context);
    final show = current && ticking;
    if (show && !_visible) {
      Future.microtask(_load);
    }
    _visible = show;
    if (!_ready) return const SizedBox.shrink();
    return GestureDetector(
      onTap: () => context.push(RoutePaths.videoGameTransfer(widget.roomId)),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8.r),
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: Image.asset(
            'assets/brand/video-game-hall-entry.jpg',
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => Container(
              color: const Color(0xFF12325A),
              alignment: Alignment.center,
              child: Text('娱乐游戏', style: TextStyle(color: Colors.white, fontSize: 18.sp)),
            ),
          ),
        ),
      ),
    );
  }
}

class _HallHeader extends ConsumerStatefulWidget {
  const _HallHeader({required this.roomCode, required this.onBack});

  final String roomCode;
  final VoidCallback onBack;

  @override
  ConsumerState<_HallHeader> createState() => _HallHeaderState();
}

class _HallHeaderState extends ConsumerState<_HallHeader> {
  String _title = '';

  @override
  void initState() {
    super.initState();
    _resolveTitle();
  }

  Future<void> _resolveTitle() async {
    final isHost = ref.read(authSessionProvider.select((s) => s.isHostSide));
    if (isHost) {
      try {
        final data = await ref.read(ownerRepositoryProvider).getRoom();
        final name = (data['roomName'] ?? data['name'] ?? '').toString().trim();
        if (name.isNotEmpty && mounted) {
          await ref.read(hallRoomTitleProvider.notifier).show(name);
        }
      } catch (_) {
        // 保持会话里已有的房间名
      }
      return;
    }

    var title = SessionStore.instance.roomName?.trim() ?? '';
    try {
      final room = await ref.read(roomRepositoryProvider).verifyRoom(widget.roomCode);
      if (room.name.trim().isNotEmpty) {
        title = room.name.trim();
      }
    } catch (_) {
      // 保持进房时记下的房间名
    }
    if (!mounted) return;
    if (title.isNotEmpty) {
      await ref.read(hallRoomTitleProvider.notifier).show(title);
    }
    if (!mounted) return;
    setState(() => _title = title);
  }

  @override
  Widget build(BuildContext context) {
    final watched = ref.watch(hallRoomTitleProvider).trim();
    final title = watched.isNotEmpty ? watched : _title;

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 4.w, vertical: 4.h),
      child: Row(
        children: [
          IconButton(
            icon: Icon(Icons.arrow_back_ios, size: 18.sp, color: Colors.white),
            onPressed: widget.onBack,
          ),
          Expanded(
            child: Center(
              child: AppLogoHeader(
                title: title,
                titleColor: Colors.white,
                showLogo: false,
              ),
            ),
          ),
          Text('已连接', style: TextStyle(fontSize: 12.sp, color: Colors.white)),
          SizedBox(width: 12.w),
        ],
      ),
    );
  }
}

class _GameCard extends ConsumerWidget {
  const _GameCard({
    required this.roomId,
    required this.gameId,
    required this.onTap,
    this.countdownActive = true,
  });

  final String roomId;
  final String gameId;
  final VoidCallback onTap;
  final bool countdownActive;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final game = ref.watch(
      roomLotteryLiveProvider(roomId).select((s) {
        final g = s.gameById(gameId);
        if (g == null) return null;
        return (
          g.name,
          g.currentIssue,
          g.previousIssue?.trim() ?? '',
        );
      }),
    );
    if (game == null) return const SizedBox.shrink();

    final (name, currentIssue, prevIssue) = game;

    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.all(14.w),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.bottomLeft,
            end: Alignment.topRight,
            colors: [Color(0xFFEAF5FD), Color(0xFFC9E3F8), Color(0xFF9FCBEE)],
            stops: [0, 0.38, 1],
          ),
          border: Border.all(color: const Color(0xFFC5CCD4), width: 0.6),
          borderRadius: BorderRadius.circular(12.r),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.05),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    name,
                    style: TextStyle(
                      fontSize: 16.sp,
                      fontWeight: FontWeight.bold,
                      color: const Color(0xFF002D62),
                    ),
                  ),
                ),
                Text(
                  currentIssue.isEmpty
                      ? (prevIssue.isNotEmpty ? '第$prevIssue期' : '等待开奖数据')
                      : '第$currentIssue期',
                  style: TextStyle(fontSize: 12.sp, color: const Color(0xFF3E5164)),
                ),
              ],
            ),
            SizedBox(height: 10.h),
            Row(
              children: [
                LiveLatestDrawIssueText(
                  roomId: roomId,
                  gameId: gameId,
                  pendingPlaceholder: false,
                  style: TextStyle(fontSize: 13.sp, color: const Color(0xFF3E5164)),
                ),
                SizedBox(width: 8.w),
                Expanded(
                  child: LiveHallGameCountdown(
                    roomId: roomId,
                    gameId: gameId,
                    tickEnabled: countdownActive,
                  ),
                ),
              ],
            ),
            SizedBox(height: 10.h),
            Align(
              alignment: Alignment.centerLeft,
              child: LiveLatestDrawBalls(
                roomId: roomId,
                gameId: gameId,
                pendingPlaceholder: false,
                ballSize: GameSeries.isPc28(gameId) ? 26 : null,
                gap: GameSeries.isPc28(gameId) ? 3 : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
