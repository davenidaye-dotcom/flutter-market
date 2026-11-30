import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:go_router/go_router.dart';
import '../../../config/router/route_paths.dart';
import '../../../config/theme/app_colors.dart';
import '../../../data/repositories/providers.dart';
import '../../../shared/widgets/app_back.dart';
import '../../../shared/widgets/emulator_safe_text_field.dart';
import '../../../shared/widgets/gradient_background.dart';
import '../../../shared/widgets/page_app_bar.dart';
import '../../../shared/widgets/red_count_badge.dart';
import '../../auth/providers/auth_session_provider.dart';
import '../../lottery/providers/lottery_live_provider.dart';
import '../../profile/app_release.dart';
import '../../profile/pages/profile_page.dart';
import '../data/host_mock.dart';
import '../providers/host_pending_audit_provider.dart';
import '../widgets/host_ui.dart';
import 'fly/fly_hub_page.dart';
import 'reports/rebate_report_page.dart';
import 'reports/room_report_page.dart';
import 'reports/score_flow_page.dart';

/// \u4e2a\u4eba\u4e2d\u5fc3 / \u7ba1\u7406\u4e2d\u5fc3
class HostManageCenterPage extends ConsumerStatefulWidget {
  const HostManageCenterPage({super.key, required this.roomId});

  final String roomId;

  @override
  ConsumerState<HostManageCenterPage> createState() => _HostManageCenterPageState();
}

class _HostManageCenterPageState extends ConsumerState<HostManageCenterPage>
    with AutomaticKeepAliveClientMixin {
  Map<String, dynamic> _dash = {};
  bool _loading = true;
  int _dashV = -1;
  String _dashDay = '';
  StreamSubscription<Map<String, dynamic>>? _dashSub;
  bool _dashBound = false;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    Future.microtask(_boot);
  }

  @override
  void dispose() {
    _dashSub?.cancel();
    _dashSub = null;
    try {
      ref
          .read(roomLotteryLiveProvider(widget.roomId).notifier)
          .setDashSubscribed(false);
    } catch (_) {}
    super.dispose();
  }

  Future<void> _boot() async {
    await _loadDash();
    if (!mounted) return;
    _bindDashWs();
  }

  void _bindDashWs() {
    if (_dashBound) return;
    _dashBound = true;
    final live = ref.read(roomLotteryLiveProvider(widget.roomId).notifier);
    _dashSub = live.dashSnapshots.listen(_onDashSnap);
    live.setDashSubscribed(true);
  }

  void _onDashSnap(Map<String, dynamic> snap) {
    if (!mounted) return;
    _applyDash(snap, force: false);
  }

  void _applyDash(Map<String, dynamic> data, {required bool force}) {
    if (!mounted) return;
    if (data.isEmpty) {
      if (force) setState(() => _loading = false);
      return;
    }
    final v = int.tryParse('${data['v'] ?? ''}') ?? 0;
    final day = '${data['businessDate'] ?? ''}'.trim();
    if (!force) {
      final sameDay = day.isEmpty || _dashDay.isEmpty || day == _dashDay;
      if (sameDay && v <= _dashV) return;
    }
    setState(() {
      _dash = Map<String, dynamic>.from(data);
      _loading = false;
      _dashV = v;
      if (day.isNotEmpty) _dashDay = day;
    });
  }

  Future<void> _loadDash() async {
    try {
      final repo = ref.read(ownerRepositoryProvider);
      final data = Map<String, dynamic>.from(await repo.getDashboard());
      if (!mounted) return;
      _applyDash(data, force: true);
      unawaited(ref.read(hostPendingAuditProvider.notifier).refresh());
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      AppToast.error(e.toString());
    }
  }

  Future<void> _openFlyHub() async {
    await pushHostPage(context, FlyHubPage(roomId: widget.roomId));
    if (mounted) await _loadDash();
  }

  String _n(String key, {int fraction = 2}) {
    return hostNumStr(_dash[key], fraction: fraction);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final roomId = widget.roomId;
    final pending = ref.watch(hostPendingAuditProvider);
    return AppPageScaffold(
      body: GradientBackground(
        child: SafeArea(
          child: Column(
            children: [
              PageAppBar(
                title: '\u7ba1\u7406\u4e2d\u5fc3',
                onBack: () => appHandleBack(context),
              ),
              Expanded(
                child: _loading
                    ? const AppPageLoading()
                    : ListView(
                  padding: EdgeInsets.fromLTRB(16.w, 8.h, 16.w, 16.h),
                  children: [
                    Container(
                      padding: EdgeInsets.fromLTRB(16.w, 14.h, 16.w, 16.h),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.88),
                        borderRadius: BorderRadius.circular(16.r),
                      ),
                      child: Column(
                        children: [
                          Builder(
                            builder: (_) {
                              final signed = HostSignedPnl.of(_dash['todayProfitLoss'], fraction: 0);
                              return Row(
                                children: [
                                  Text('\u4eca\u65e5\u76c8\u4e8f', style: TextStyle(fontSize: 14.sp, color: AppColors.textPrimary)),
                                  SizedBox(width: 8.w),
                                  Text(
                                    signed.text,
                                    style: TextStyle(
                                      fontSize: 22.sp,
                                      fontWeight: FontWeight.w700,
                                      color: signed.color,
                                    ),
                                  ),
                                  const Spacer(),
                                  GestureDetector(
                                    onTap: _loadDash,
                                    child: Container(
                                      padding: EdgeInsets.symmetric(horizontal: 10.w, vertical: 4.h),
                                      decoration: BoxDecoration(
                                        color: AppColors.navBlue.withValues(alpha: 0.15),
                                        borderRadius: BorderRadius.circular(12.r),
                                      ),
                                      child: Text('\u4eca\u65e5\u7edf\u8ba1', style: TextStyle(fontSize: 12.sp, color: AppColors.navBlue)),
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                          SizedBox(height: 14.h),
                          Row(
                            children: [
                              _stat('上分', _n('upAmount')),
                              _stat('下分', _n('downAmount'), valueColor: AppColors.success),
                              _stat('流水', _n('turnover'), valueColor: AppColors.danger),
                            ],
                          ),
                          SizedBox(height: 14.h),
                          Row(
                            children: [
                              _stat('余额', _n('balance')),
                              _stat('飞单余额', _n('flyOrderBalance')),
                              _stat('飞单流水', _n('flyOrderTurnover')),
                            ],
                          ),
                          SizedBox(height: 16.h),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceAround,
                            children: [
                              _circleAction(
                                Icons.arrow_upward,
                                '申请上分',
                                () {
                                  final shell =
                                      StatefulNavigationShell.maybeOf(context);
                                  if (shell != null) {
                                    shell.goBranch(4);
                                    return;
                                  }
                                  context.go(RoutePaths.hostAudit(roomId));
                                },
                                badge: pending.up,
                              ),
                              _circleAction(
                                Icons.arrow_downward,
                                '申请下分',
                                () {
                                  final shell =
                                      StatefulNavigationShell.maybeOf(context);
                                  if (shell != null) {
                                    shell.goBranch(4);
                                    return;
                                  }
                                  context.go(RoutePaths.hostAudit(roomId));
                                },
                                badge: pending.down,
                              ),
                              _circleAction(
                                Icons.person_add_alt_1,
                                '进房审核',
                                () {
                                  final shell =
                                      StatefulNavigationShell.maybeOf(context);
                                  if (shell != null) {
                                    shell.goBranch(4);
                                    return;
                                  }
                                  context.go(RoutePaths.hostAudit(roomId));
                                },
                                badge: pending.enter,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    SizedBox(height: 12.h),
                    Container(
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16.r),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        children: [
                          _menu(
                            '背景音乐',
                            () => pushHostPage(
                              context,
                              BgmHubPage(roomId: roomId, host: true),
                            ),
                          ),
                          _div(),
                          _menu('飞盘助手', _openFlyHub),
                          _div(),
                          _menu('房间报表', () => pushHostPage(context, RoomReportPage(roomId: roomId))),
                          _div(),
                          _menu('\u798f\u5229\u62a5\u8868', () => pushHostPage(context, RebateReportPage(roomId: roomId))),
                          _div(),
                          _menu('\u4e0a\u4e0b\u5206\u62a5\u8868', () => pushHostPage(context, ScoreFlowPage(roomId: roomId))),
                          _div(),
                          _menu('APP分享', () => AppRelease.share(context)),
                        ],
                      ),
                    ),
                    SizedBox(height: 28.h),
                    GestureDetector(
                      onTap: () async {
                        ref.invalidate(roomLotteryLiveProvider(roomId));
                        await ref.read(authSessionProvider.notifier).logout();
                        if (context.mounted) appGoLoginClearingStack(context);
                      },
                      child: Container(
                        height: 44.h,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: AppColors.navBlue,
                          borderRadius: BorderRadius.circular(22.r),
                        ),
                        child: Text('\u9000\u51fa', style: TextStyle(fontSize: 16.sp, color: Colors.white, fontWeight: FontWeight.w600)),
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

  Widget _stat(
    String label,
    String value, {
    Color? valueColor,
  }) {
    final labelStyle = TextStyle(fontSize: 12.sp, color: AppColors.textSecondary, height: 1.2);
    final valueStyle = TextStyle(
      fontSize: 18.sp,
      fontWeight: FontWeight.w600,
      color: valueColor ?? AppColors.textPrimary,
      height: 1.2,
    );
    return Expanded(
      child: Column(
        children: [
          SizedBox(
            height: 18.h,
            child: Text(label, style: labelStyle, textAlign: TextAlign.center),
          ),
          SizedBox(height: 4.h),
          SizedBox(
            height: 24.h,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(value, style: valueStyle, maxLines: 1, textAlign: TextAlign.center),
            ),
          ),
        ],
      ),
    );
  }

  Widget _circleAction(
    IconData icon,
    String label,
    VoidCallback onTap, {
    int badge = 0,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        children: [
          BadgedIcon(
            count: badge,
            right: -2,
            top: -2,
            child: Container(
              width: 48.w,
              height: 48.w,
              decoration: const BoxDecoration(
                color: AppColors.navBlue,
                shape: BoxShape.circle,
              ),
              child: Icon(icon, color: Colors.white, size: 24.sp),
            ),
          ),
          SizedBox(height: 6.h),
          Text(
            label,
            style: TextStyle(fontSize: 12.sp, color: AppColors.textPrimary),
          ),
        ],
      ),
    );
  }

  Widget _menu(String label, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 16.w, vertical: 14.h),
        child: Row(
          children: [
            Expanded(child: Text(label, style: TextStyle(fontSize: 15.sp))),
            Icon(Icons.chevron_right, color: AppColors.textHint, size: 18.sp),
          ],
        ),
      ),
    );
  }

  Widget _div() => const Divider(height: 1, indent: 16, endIndent: 16, color: AppColors.divider);
}
