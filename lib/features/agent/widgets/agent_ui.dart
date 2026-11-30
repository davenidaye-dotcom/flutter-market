import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import '../../profile/app_release.dart';
import '../../../config/router/route_paths.dart';
import '../../../config/theme/app_colors.dart';
import '../../../shared/format/display_number.dart';
import '../../../shared/format/game_series.dart';
import '../../../data/repositories/providers.dart';
import '../../../shared/widgets/app_back.dart';
import '../../auth/providers/auth_session_provider.dart';

/// 顶栏余额：GET /agent/credits/account
/// 文档字段：header.displayId / header.balance / header.subordinateBalance
///           + available / totalCredit / occupied
/// 口径：始终是「当前登录代理」本人 available + 其下级树 totalCredit 之和。
/// 一级/二级换号后必须重拉，故 watch 登录 accountId，避免仍显示上一账号缓存。
final agentHeaderProvider = FutureProvider<Map<String, dynamic>>((ref) async {
  final accountId = ref.watch(authSessionProvider.select((s) => s.user?.id));
  if (accountId == null || accountId.isEmpty) {
    return {
      'displayId': '',
      'balance': 0,
      'subordinateBalance': 0,
      'totalCredit': null,
      'occupied': null,
      'available': null,
    };
  }
  final account = await ref.read(agentRepositoryProvider).getCreditAccount();
  final header = account['header'] is Map
      ? Map<String, dynamic>.from(account['header'] as Map)
      : <String, dynamic>{};
  // 严格按 V1.3：顶栏读 header.*；额度读顶层 available/totalCredit/occupied
  final available = account['available'];
  return {
    'displayId': header['displayId']?.toString() ?? accountId,
    'balance': header['balance'] ?? 0,
    'subordinateBalance': header['subordinateBalance'] ?? 0,
    'totalCredit': account['totalCredit'],
    'occupied': account['occupied'],
    'available': available,
  };
});

/// Game tab options from lottery/info PROFILE
final agentGameOptionsProvider = FutureProvider<List<Map<String, String>>>((ref) async {
  final accountId = ref.watch(authSessionProvider.select((s) => s.user?.id));
  if (accountId == null || accountId.isEmpty) return const [];
  final data = await ref.read(agentRepositoryProvider).getLotteryInfo(scene: 'PROFILE');
  final games = data['games'];
  if (games is! List) return const [];
  return [
    for (final g in games)
      if (g is Map)
        {
          'type': (g['type'] ?? '').toString(),
          'typeName': GameSeries.displayName(
            (g['type'] ?? '').toString(),
            (g['typeName'] ?? g['type'] ?? '').toString(),
          ),
        },
  ].where((e) => agentLiveGameTypes.contains(e['type'])).toList();
});

/// Game names from lottery/info PROFILE
final agentGamesProvider = FutureProvider<List<String>>((ref) async {
  final options = await ref.watch(agentGameOptionsProvider.future);
  return options.map((e) => e['typeName'] ?? e['type'] ?? '').where((e) => e.isNotEmpty).toList();
});

/// 账户状态枚举 → 中文
String agentAccountStatusLabel(String? status) {
  switch (status?.toUpperCase()) {
    case 'NORMAL':
      return '正常';
    case 'LOCKED':
      return '锁定';
    case 'FROZEN':
      return '冻结';
    case 'DISABLED':
      return '禁用';
    default:
      return status?.isNotEmpty == true ? status! : '—';
  }
}

/// 账户类型 → 中文。AGENT_MEMBER 展示为「会员」。
String agentAccountTypeLabel(Map<String, dynamic> row) {
  switch (row['accountType']?.toString()) {
    case 'AGENT_MEMBER':
      return '会员';
    case 'AGENT':
      final level = row['agentLevel'];
      if (level is num && level > 0) return '${level.toInt()}级代理';
      final agentName = row['accountTypeName']?.toString();
      if (agentName != null && agentName.endsWith('级代理')) return agentName;
      return '代理';
    case 'AGENT_DELEGATE':
      return '子账号';
  }
  final name = row['accountTypeName']?.toString();
  if (name == '代理会员' || name == '会员') return '会员';
  if (name != null && name.isNotEmpty && !_looksLikeEnum(name)) return name;
  return row['accountType']?.toString() ?? '—';
}

bool _looksLikeEnum(String s) => s.contains('_') && s == s.toUpperCase();

/// 已上线彩种。报表、收付统计、个人信息只显示这些。
const agentLiveGameTypes = {'JS_SC', 'AZXY10', 'TW_BG_Q', 'TW_BG_H', 'JS_FT', 'CA_PC28'};

List<Map<String, dynamic>> agentLiveGames(List<Map<String, dynamic>> games) {
  return [
    for (final g in games)
      if (agentLiveGameTypes.contains('${g['type']}')) g,
  ];
}

String agentBalanceLabel(dynamic balance) {
  if (balance == null) return '0';
  return displayNumber(balance);
}

/// 代理页共用底色和圆角卡，对齐报表查询已落地的卡片。
abstract final class AgentChrome {
  static const pageBg = Color(0xFFF4F7FB);
  static const cardBorder = Color(0xFFE3E8EF);
  static const fieldBg = Color(0xFFF7F9FC);
  static const accent = Color(0xFF4E9BA3);
  static const pnlUp = Color(0xFF2E9E5B);
  static const ink = Color(0xFF222222);
}

class AgentSurface extends StatelessWidget {
  const AgentSurface({super.key, required this.child, this.padding, this.margin});

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: margin ?? EdgeInsets.symmetric(horizontal: 12.w),
      padding: padding ?? EdgeInsets.all(12.w),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12.r),
        border: Border.all(color: AgentChrome.cardBorder),
      ),
      child: child,
    );
  }
}

/// 指标：标签在上，数字不折行。signed 时正数绿、负数红。
class AgentMetric extends StatelessWidget {
  const AgentMetric({
    super.key,
    required this.label,
    required this.value,
    this.signed = false,
    this.alignStart = false,
  });

  final String label;
  final dynamic value;
  final bool signed;
  final bool alignStart;

  @override
  Widget build(BuildContext context) {
    final text = displayNumber(value);
    final n = num.tryParse(text) ?? 0;
    final color = !signed
        ? AgentChrome.ink
        : n > 0
            ? AgentChrome.pnlUp
            : n < 0
                ? AppColors.danger
                : AgentChrome.ink;
    return Column(
      crossAxisAlignment: alignStart ? CrossAxisAlignment.start : CrossAxisAlignment.center,
      children: [
        Text(label, style: TextStyle(fontSize: 11.sp, color: AppColors.textSecondary)),
        SizedBox(height: 4.h),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: alignStart ? Alignment.centerLeft : Alignment.center,
          child: Text(
            text,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(fontSize: 15.sp, fontWeight: FontWeight.w700, color: color),
          ),
        ),
      ],
    );
  }
}

/// 代理侧栏 — 竞品「代理菜单栏.png」
class AgentDrawer extends ConsumerWidget {
  const AgentDrawer({super.key, required this.roomId, required this.currentRoute});

  final String roomId;
  final String currentRoute;

  static const _items = [
    ('个人信息', 'info'),
    ('收付统计', 'payment'),
    ('账户管理', 'accounts'),
    ('报表查询', 'reports'),
    ('游戏报表', 'game-reports'),
    ('额度变动', 'quota'),
    ('我的日志', 'my-logs'),
    ('密码修改', 'password'),
  ];

  String _pathFor(String key) => switch (key) {
        'info' => RoutePaths.agentPersonalInfo(roomId),
        'payment' => RoutePaths.agentPayment(roomId),
        'accounts' => RoutePaths.agentAccounts(roomId),
        'reports' => RoutePaths.agentReports(roomId),
        'game-reports' => RoutePaths.agentGameReports(roomId),
        'quota' => RoutePaths.agentQuota(roomId),
        'my-logs' => RoutePaths.agentMyLogs(roomId),
        'password' => RoutePaths.agentPassword(roomId),
        _ => RoutePaths.agentPersonalInfo(roomId),
      };

  bool _active(String key) {
    if (key == 'info') {
      return currentRoute.contains('/info') || currentRoute.endsWith('/agent/$roomId');
    }
    return currentRoute.contains('/$key');
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(authSessionProvider.select((s) => s.user));
    final username = user?.username ?? '--';

    return Drawer(
      width: 0.42.sw,
      backgroundColor: const Color(0xFF7A9CD5),
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(height: 28.h),
            Center(
              child: Container(
                width: 40.w,
                height: 40.w,
                decoration: BoxDecoration(
                  border: Border.all(color: Colors.white, width: 1.5),
                ),
                child: Icon(Icons.people_outline, color: Colors.white, size: 24.sp),
              ),
            ),
            SizedBox(height: 10.h),
            Text(
              '($username)',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14.sp, color: Colors.white),
            ),
            SizedBox(height: 32.h),
            for (final item in _items)
              InkWell(
                onTap: () {
                  final path = _pathFor(item.$2);
                  // 先取壳上的路径栈（抽屉 pop 后 context 可能失效）
                  final pathBack = AgentShellPathBack.maybeOf(context);
                  Navigator.pop(context);
                  if (pathBack != null) {
                    pathBack.rememberAndGo(path);
                  } else {
                    agentShellPush(context, path);
                  }
                },
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 14.h, horizontal: 20.w),
                  child: Text(
                    item.$1,
                    style: TextStyle(
                      fontSize: 15.sp,
                      color: _active(item.$2) ? const Color(0xFFE8D44A) : Colors.white,
                      fontWeight: _active(item.$2) ? FontWeight.w600 : FontWeight.normal,
                    ),
                  ),
                ),
              ),
            const Spacer(),
            InkWell(
              onTap: () async {
                await ref.read(authSessionProvider.notifier).logout();
                if (context.mounted) appGoLoginClearingStack(context);
              },
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 14.h, horizontal: 20.w),
                child: Text('安全退出', style: TextStyle(fontSize: 15.sp, color: Colors.white)),
              ),
            ),
            SizedBox(height: 16.h),
            const _PublishedVersion(),
            SizedBox(height: 20.h),
          ],
        ),
      ),
    );
  }
}

class _PublishedVersion extends StatefulWidget {
  const _PublishedVersion();

  @override
  State<_PublishedVersion> createState() => _PublishedVersionState();
}

class _PublishedVersionState extends State<_PublishedVersion> {
  @override
  void initState() {
    super.initState();
    AppRelease.localVersion();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: AppRelease.builtinVersion,
      builder: (context, _) => Text(
        AppRelease.displayVersion(AppRelease.builtinVersion.value),
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 12.sp, color: Colors.white70),
      ),
    );
  }
}

/// Agent top bar — hamburger / refresh / ID / balances from API
class AgentTopBar extends StatelessWidget {
  const AgentTopBar({
    super.key,
    this.onRefresh,
    this.refreshGameList = true,
    this.holdHeader = false,
    this.sequenceHeader = false,
  });

  final VoidCallback? onRefresh;

  /// 个人信息自己会先拉赔率，刷新时不再额外打一路游戏列表。
  final bool refreshGameList;

  /// 为 true 时顶栏先不订阅额度，等赔率回来再挂上。
  final bool holdHeader;

  /// 页面自己在赔率之后再刷新额度，顶栏按钮不要立刻打额度。
  final bool sequenceHeader;

  @override
  Widget build(BuildContext context) {
    if (holdHeader) {
      return _HeldAgentTopBar(onRefresh: onRefresh, refreshGameList: refreshGameList);
    }
    return _LiveAgentTopBar(
      onRefresh: onRefresh,
      refreshGameList: refreshGameList,
      sequenceHeader: sequenceHeader,
    );
  }
}

class _HeldAgentTopBar extends ConsumerWidget {
  const _HeldAgentTopBar({this.onRefresh, this.refreshGameList = true});

  final VoidCallback? onRefresh;
  final bool refreshGameList;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = ref.watch(authSessionProvider.select((s) => s.user?.id)) ?? '--';
    return _agentTopBarView(
      shownId: id,
      loading: true,
      sub: '--',
      balance: '--',
      onRefresh: () {
        onRefresh?.call();
        if (refreshGameList) ref.invalidate(agentGamesProvider);
      },
    );
  }
}

class _LiveAgentTopBar extends ConsumerWidget {
  const _LiveAgentTopBar({
    this.onRefresh,
    this.refreshGameList = true,
    this.sequenceHeader = false,
  });

  final VoidCallback? onRefresh;
  final bool refreshGameList;
  final bool sequenceHeader;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = ref.watch(authSessionProvider.select((s) => s.user?.id)) ?? '--';
    final headerAsync = ref.watch(agentHeaderProvider);
    final header = headerAsync.valueOrNull ?? {};
    final headerDisplayId = header['displayId']?.toString().trim() ?? '';
    return _agentTopBarView(
      shownId: headerDisplayId.isNotEmpty ? headerDisplayId : id,
      loading: headerAsync.isLoading,
      sub: _fmtHeader(header['subordinateBalance']),
      balance: _fmtHeader(header['balance']),
      onRefresh: () {
        onRefresh?.call();
        if (!sequenceHeader) ref.invalidate(agentHeaderProvider);
        if (refreshGameList) ref.invalidate(agentGamesProvider);
      },
    );
  }
}

String _fmtHeader(dynamic v) {
  if (v == null) return '--';
  final s = '$v'.trim();
  if (s.isEmpty) return '--';
  if (v is! num && num.tryParse(s) == null) return s;
  return displayNumber(v);
}

Widget _agentTopBarView({
  required String shownId,
  required bool loading,
  required String sub,
  required String balance,
  required VoidCallback onRefresh,
}) {
  return Container(
    decoration: const BoxDecoration(
      color: Colors.white,
      border: Border(bottom: BorderSide(color: Color(0xFFE0E0E0))),
    ),
    padding: EdgeInsets.fromLTRB(4.w, 4.h, 12.w, 8.h),
    child: Column(
      children: [
        Row(
          children: [
            Builder(
              builder: (ctx) => IconButton(
                icon: Icon(Icons.menu, size: 22.sp, color: AppColors.textPrimary),
                onPressed: () => Scaffold.of(ctx).openDrawer(),
              ),
            ),
            IconButton(
              icon: Icon(Icons.refresh, size: 22.sp, color: AppColors.navBlue),
              onPressed: onRefresh,
            ),
            Expanded(
              child: Text(
                'ID: $shownId',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 14.sp, color: Colors.red, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        Padding(
          padding: EdgeInsets.only(left: 12.w, right: 4.w),
          child: loading
              ? Align(
                  alignment: Alignment.centerLeft,
                  child: SizedBox(
                    width: 16.w,
                    height: 16.w,
                    child: const CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : Row(
                  children: [
                    Expanded(child: _headerBalanceCell('下级余额', sub)),
                    SizedBox(width: 12.w),
                    Expanded(child: _headerBalanceCell('余额', balance)),
                  ],
                ),
        ),
      ],
    ),
  );
}

Widget _headerBalanceCell(String label, String value) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: TextStyle(fontSize: 11.sp, color: Colors.red, height: 1.2)),
      FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text(
          value,
          maxLines: 1,
          softWrap: false,
          style: TextStyle(fontSize: 13.sp, color: Colors.red, fontWeight: FontWeight.w700, height: 1.2),
        ),
      ),
    ],
  );
}

/// 代理页通用外框
class AgentPageFrame extends ConsumerWidget {
  const AgentPageFrame({
    super.key,
    required this.title,
    required this.child,
    this.onRefresh,
    this.titleOnBar = false,
    this.refreshGameList = true,
    this.holdHeader = false,
    this.sequenceHeader = false,
  });

  final String title;
  final Widget child;
  final VoidCallback? onRefresh;

  /// 报表查询等：标题在浅灰条上
  final bool titleOnBar;

  /// 传给顶栏。个人信息刷新时不要连带拉游戏列表。
  final bool refreshGameList;

  /// 赔率还没回来时顶栏先不打额度。
  final bool holdHeader;

  /// 刷新时由页面在赔率之后再拉额度。
  final bool sequenceHeader;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AgentTopBar(
            onRefresh: onRefresh,
            refreshGameList: refreshGameList,
            holdHeader: holdHeader,
            sequenceHeader: sequenceHeader,
          ),
          Expanded(
            child: ColoredBox(
              color: AgentChrome.pageBg,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (title.isNotEmpty)
                    Padding(
                      padding: EdgeInsets.fromLTRB(12.w, 10.h, 12.w, titleOnBar ? 0 : 4.h),
                      child: Text(title, style: TextStyle(fontSize: 15.sp, color: AppColors.textSecondary)),
                    ),
                  Expanded(child: child),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 子页标题行：返回 + 标题，顶栏仍用 AgentPageFrame。
class AgentBackTitle extends StatelessWidget {
  const AgentBackTitle({super.key, required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(4.w, 4.h, 12.w, 4.h),
      child: Row(
        children: [
          IconButton(
            icon: Icon(Icons.arrow_back_ios_new, size: 16.sp, color: AppColors.textPrimary),
            onPressed: () => appHandleBack(context),
          ),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 15.sp, color: AppColors.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}

/// 游戏 Tab：横滑，字号不缩小。
class AgentGameTabs extends StatelessWidget {
  const AgentGameTabs({
    super.key,
    required this.games,
    required this.current,
    required this.onChanged,
  });

  final List<String> games;
  final int current;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: EdgeInsets.symmetric(horizontal: 12.w),
      child: Row(
        children: [
          for (var i = 0; i < games.length; i++)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => onChanged(i),
              child: Container(
                margin: EdgeInsets.only(right: i == games.length - 1 ? 0 : 14.w),
                padding: EdgeInsets.only(top: 8.h, bottom: 8.h),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: current == i ? AgentChrome.accent : Colors.transparent,
                      width: 2,
                    ),
                  ),
                ),
                child: Text(
                  games[i],
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 13.sp,
                    color: current == i ? AgentChrome.accent : AppColors.textSecondary,
                    fontWeight: current == i ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 分页栏（可内嵌在边框容器内）
class AgentPaginationBar extends StatelessWidget {
  const AgentPaginationBar({
    super.key,
    required this.page,
    required this.totalPages,
    required this.total,
    required this.onPrev,
    required this.onNext,
    this.compact = false,
  });

  final int page;
  final int totalPages;
  final int total;
  final VoidCallback onPrev;
  final VoidCallback onNext;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: compact ? EdgeInsets.only(top: 8.h) : EdgeInsets.fromLTRB(12.w, 8.h, 12.w, 12.h),
      child: Row(
        children: [
          Text('页码 $page / $totalPages 共 $total 条', style: TextStyle(fontSize: 13.sp)),
          const Spacer(),
          _pageBtn('上一页', onPrev),
          SizedBox(width: 8.w),
          _pageBtn('下一页', onNext),
        ],
      ),
    );
  }

  Widget _pageBtn(String label, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 16.w, vertical: 6.h),
        decoration: BoxDecoration(
          color: const Color(0xFF92C5F9),
          borderRadius: BorderRadius.circular(16.r),
        ),
        child: Text(label, style: TextStyle(fontSize: 13.sp, color: Colors.white)),
      ),
    );
  }
}

/// 青绿操作按钮
class AgentTealButton extends StatelessWidget {
  const AgentTealButton({
    super.key,
    required this.label,
    required this.onTap,
    this.outlined = false,
    this.block = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool outlined;
  final bool block;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: block ? double.infinity : null,
        alignment: block ? Alignment.center : null,
        padding: EdgeInsets.symmetric(horizontal: 12.w, vertical: block ? 12.h : 8.h),
        decoration: BoxDecoration(
          color: outlined ? Colors.white : AgentChrome.accent,
          borderRadius: BorderRadius.circular(8.r),
          border: Border.all(color: outlined ? AgentChrome.cardBorder : AgentChrome.accent),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13.sp,
            color: outlined ? AppColors.textPrimary : Colors.white,
          ),
        ),
      ),
    );
  }
}

/// 报表快捷日期：选中蓝，未选中绿（对齐竞品报表）
class AgentReportQuickBtn extends StatelessWidget {
  const AgentReportQuickBtn({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 10.w, vertical: 6.h),
        decoration: BoxDecoration(
          color: active ? const Color(0xFF4A90D9) : const Color(0xFF66A15B),
          borderRadius: BorderRadius.circular(8.r),
        ),
        child: Text(label, style: TextStyle(fontSize: 12.sp, color: Colors.white)),
      ),
    );
  }
}

/// 游戏下拉 overlay
class AgentGamePickerOverlay extends StatelessWidget {
  const AgentGamePickerOverlay({
    super.key,
    required this.games,
    required this.selectedIndex,
    required this.onSelect,
    required this.onDismiss,
  });

  final List<String> games;
  final int selectedIndex;
  final ValueChanged<int> onSelect;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onDismiss,
      child: Container(
        color: Colors.black26,
        alignment: Alignment.topCenter,
        padding: EdgeInsets.fromLTRB(24.w, 200.h, 24.w, 0),
        child: Material(
          elevation: 6,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < games.length; i++) _item(games[i], i),
            ],
          ),
        ),
      ),
    );
  }

  Widget _item(String label, int index) {
    final active = selectedIndex == index;
    return InkWell(
      onTap: () => onSelect(index),
      child: Container(
        color: active ? const Color(0xFFE8EAF6) : Colors.white,
        padding: EdgeInsets.symmetric(horizontal: 16.w, vertical: 14.h),
        child: Text(label, style: TextStyle(fontSize: 14.sp)),
      ),
    );
  }
}
