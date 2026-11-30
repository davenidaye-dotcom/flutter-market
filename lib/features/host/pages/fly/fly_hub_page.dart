import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import '../../../../config/theme/app_colors.dart';
import '../../../../data/repositories/providers.dart';
import '../../../../shared/widgets/page_app_bar.dart';
import '../../../profile/pages/change_password_page.dart';
import '../../data/host_mock.dart';
import '../../widgets/host_ui.dart';
import 'fly_balance_page.dart';
import 'fly_bind_page.dart';
import 'fly_logs_page.dart';
import 'fly_odds_page.dart';
import 'fly_report_page.dart';

/// 飞单管理：账号、操作、按彩种开关和赔率。
class FlyHubPage extends ConsumerStatefulWidget {
  const FlyHubPage({super.key, required this.roomId});

  final String roomId;

  @override
  ConsumerState<FlyHubPage> createState() => _FlyHubPageState();
}

class _FlyHubPageState extends ConsumerState<FlyHubPage> {
  Map<String, dynamic> _status = {};
  Map<String, dynamic> _credit = {};
  List<Map<String, dynamic>> _games = [];
  int _gameSharePct = 0;
  bool _loading = true;
  bool _busy = false;

  bool get _bound => _status['bound'] == true;

  bool get _flightOn => _status['flightEnabled'] == true;

  static const _ratioSteps = <int>[50, 55, 60, 65, 70, 75, 80, 85, 90, 95, 100];

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
  }

  Future<void> _load() async {
    if (mounted) setState(() => _loading = true);
    try {
      final repo = ref.read(ownerRepositoryProvider);
      final status = await repo.getFeipanStatus();
      Map<String, dynamic> credit = {};
      if (status['bound'] == true) {
        try {
          credit = await repo.getFeipanCredit();
        } catch (e) {
          if (mounted) AppToast.error(e.toString());
        }
      }
      if (!mounted) return;
      setState(() {
        _status = status;
        _credit = credit;
        _games = _gamesOf(status['games']);
        _gameSharePct = _sharePctOf(status['gameSharePct']);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      AppToast.error(e.toString());
    }
  }

  List<Map<String, dynamic>> _gamesOf(dynamic raw) {
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((m) => Map<String, dynamic>.from(m))
        .toList(growable: false);
  }

  void _needBind() {
    AppToast.info('请先绑定代理会员');
  }

  Future<void> _saveGameConfig(
    String gameType, {
    bool? enabled,
    bool? flightEnabled,
    num? flightRatio,
    num? minAmount,
  }) async {
    if (!_bound) {
      _needBind();
      return;
    }
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await ref.read(ownerRepositoryProvider).updateFeipanFlightSwitch(
            flightEnabled: flightEnabled,
            gameType: gameType,
            gameEnabled: enabled,
            flightRatio: flightRatio,
            minAmount: minAmount,
          );
      if (!mounted) return;
      setState(() {
        if (flightEnabled != null) {
          _status = {..._status, 'flightEnabled': flightEnabled};
        }
        _games = [
          for (final g in _games)
            if ('${g['gameType']}' == gameType)
              {
                ...g,
                if (enabled != null) 'enabled': enabled,
                if (flightRatio != null) 'flightRatio': flightRatio,
                if (minAmount != null) 'minAmount': minAmount,
              }
            else
              g,
        ];
      });
      if (flightRatio != null || minAmount != null) {
        AppToast.success('已保存');
      }
    } catch (e) {
      AppToast.error(e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editRatio(String gameType, String gameName, dynamic current) async {
    if (!_bound) {
      _needBind();
      return;
    }
    final picked = await _pickRatio(gameName, current);
    if (picked == null || !mounted) return;
    await _saveGameConfig(gameType, flightRatio: picked);
  }

  Future<int?> _pickRatio(String gameName, dynamic current) {
    final currentInt = _stepRatio(current);
    final title = gameName.trim().isEmpty ? '飞单比例' : '$gameName飞单比例';
    return showModalBottomSheet<int>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) {
        final maxH = MediaQuery.sizeOf(ctx).height * 0.72;
        return Container(
          constraints: BoxConstraints(maxHeight: maxH),
          decoration: BoxDecoration(
            color: const Color(0xFFF4F7FB),
            borderRadius: BorderRadius.vertical(top: Radius.circular(16.r)),
          ),
          child: SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(height: 8.h),
                Container(
                  width: 36.w,
                  height: 4.h,
                  decoration: BoxDecoration(
                    color: const Color(0xFFD5DCE6),
                    borderRadius: BorderRadius.circular(2.r),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.symmetric(vertical: 14.h),
                  child: Text(
                    title,
                    style: TextStyle(fontSize: 16.sp, fontWeight: FontWeight.w700),
                  ),
                ),
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    padding: EdgeInsets.fromLTRB(16.w, 0, 16.w, 12.h),
                    itemCount: _ratioSteps.length,
                    separatorBuilder: (_, _) => SizedBox(height: 8.h),
                    itemBuilder: (_, i) {
                      final step = _ratioSteps[i];
                      final selected = currentInt == step;
                      return Material(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12.r),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(12.r),
                          onTap: () => Navigator.pop(ctx, step),
                          child: Padding(
                            padding: EdgeInsets.symmetric(horizontal: 14.w, vertical: 14.h),
                            child: Row(
                              children: [
                                Icon(Icons.percent, size: 16.sp, color: const Color(0xFF8A94A6)),
                                SizedBox(width: 8.w),
                                Expanded(
                                  child: Text(
                                    '$step%',
                                    style: TextStyle(
                                      fontSize: 15.sp,
                                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                                    ),
                                  ),
                                ),
                                Icon(Icons.chevron_right, size: 18.sp, color: AppColors.textHint),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  int? _stepRatio(dynamic value) {
    final n = value is num ? value : num.tryParse('$value');
    if (n == null) return null;
    final v = n.round();
    return _ratioSteps.contains(v) ? v : null;
  }

  Future<void> _editMinAmount(String gameType, dynamic current) async {
    if (!_bound) {
      _needBind();
      return;
    }
    final shown = _plainNum(current);
    final text = await hostInputSheet(
      context,
      title: '起飞金额',
      initial: shown.isEmpty ? '1' : shown,
      hint: '已不限制飞单金额，保存后不再生效',
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
    );
    if (text == null || !mounted) return;
    final v = num.tryParse(text.trim());
    if (v == null || v < 0) {
      AppToast.error('起飞金额不能为负');
      return;
    }
    await _saveGameConfig(gameType, minAmount: v);
  }

  String _plainNum(dynamic value) {
    final n = value is num ? value : num.tryParse('$value');
    if (n == null) return '';
    if (n == n.roundToDouble()) return '${n.toInt()}';
    return n.toString();
  }

  String _ratioText(dynamic value) {
    final raw = _plainNum(value ?? 100);
    return raw.isEmpty ? '100%' : '$raw%';
  }

  Future<void> _setGame(String gameType, bool enabled) async {
    final othersOn = _games.any(
      (g) => '${g['gameType']}' != gameType && g['enabled'] == true,
    );
    bool? master;
    if (enabled && !_flightOn) master = true;
    if (!enabled && !othersOn) master = false;
    await _saveGameConfig(gameType, enabled: enabled, flightEnabled: master);
  }

  Future<void> _unbind() async {
    final ok = await hostConfirm(
      context,
      title: '解除绑定',
      message: '确认解绑？解绑后房间下注将不再飞出。',
      danger: true,
    );
    if (!ok || !mounted) return;
    try {
      await ref.read(ownerRepositoryProvider).unbindFeipan();
      AppToast.success('已解绑');
      await _load();
    } catch (e) {
      AppToast.error(e.toString());
    }
  }

  Future<void> _openBind() async {
    await pushHostPage(context, FlyBindPage(roomId: widget.roomId));
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final name = '${_status['username'] ?? ''}'.trim();
    final balance = _bound
        ? hostNumStr(_credit['available'], fraction: 2)
        : '—';
    return HostSubPageScaffold(
      title: '飞单管理',
      body: _loading
          ? const AppPageLoading()
          : ListView(
              padding: EdgeInsets.fromLTRB(16.w, 8.h, 16.w, 24.h),
              children: [
                _accountBand(name.isEmpty ? '未绑定' : name, balance),
                SizedBox(height: 10.h),
                _actionGrid(),
                SizedBox(height: 16.h),
                _sectionTitle('游戏飞单配置'),
                SizedBox(height: 8.h),
                _gameShareCard(),
                SizedBox(height: 8.h),
                if (_games.isEmpty)
                  HostWhiteCard(
                    child: Text(
                      '暂无彩种',
                      style: TextStyle(fontSize: 13.sp, color: AppColors.textHint),
                    ),
                  )
                else
                  for (var i = 0; i < _games.length; i++) ...[
                    if (i > 0) SizedBox(height: 8.h),
                    _gameCard(_games[i]),
                  ],
              ],
            ),
    );
  }

  Widget _sectionTitle(String text) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 15.sp,
        fontWeight: FontWeight.w600,
        color: AppColors.navBlue,
      ),
    );
  }

  Widget _accountBand(String name, String balance) {
    final valueStyle = TextStyle(
      fontSize: 15.sp,
      fontWeight: FontWeight.w400,
      color: AppColors.textPrimary,
      height: 1.3,
    );
    return Container(
      width: double.infinity,
      padding: EdgeInsets.symmetric(horizontal: 14.w, vertical: 8.h),
      decoration: BoxDecoration(
        color: const Color(0xFFF3F7FB),
        borderRadius: BorderRadius.circular(12.r),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Expanded(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: valueStyle,
            ),
          ),
          SizedBox(width: 8.w),
          Text(
            '飞单余额',
            style: TextStyle(
              fontSize: 12.sp,
              color: AppColors.textSecondary,
              height: 1.2,
            ),
          ),
          SizedBox(width: 6.w),
          Text(balance, style: valueStyle),
        ],
      ),
    );
  }

  Widget _actionGrid() {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: _actionTile(
                icon: Icons.lock_outline,
                color: const Color(0xFF8B7CFF),
                label: '修改密码',
                onTap: () {
                  if (!_bound) {
                    _needBind();
                    return;
                  }
                  pushHostPage(
                    context,
                    ChangePasswordPage(
                      agentMode: true,
                      agentUsername: _status['username']?.toString(),
                    ),
                  );
                },
              ),
            ),
            SizedBox(width: 10.w),
            Expanded(
              child: _actionTile(
                icon: Icons.bar_chart,
                color: const Color(0xFFFF9F43),
                label: '飞单报表',
                onTap: () => pushHostPage(
                  context,
                  FlyReportPage(roomId: widget.roomId),
                ),
              ),
            ),
          ],
        ),
        SizedBox(height: 8.h),
        Row(
          children: [
            Expanded(
              child: _actionTile(
                icon: Icons.receipt_long_outlined,
                color: const Color(0xFF5B8DEF),
                label: '额度变更',
                onTap: () => pushHostPage(
                  context,
                  FlyBalancePage(roomId: widget.roomId),
                ),
              ),
            ),
            SizedBox(width: 10.w),
            Expanded(
              child: _actionTile(
                icon: Icons.history,
                color: const Color(0xFF7E8BA3),
                label: '操作日志',
                onTap: () => pushHostPage(
                  context,
                  FlyLogsPage(roomId: widget.roomId),
                ),
              ),
            ),
          ],
        ),
        SizedBox(height: 8.h),
        _actionTile(
          icon: _bound ? Icons.link_off : Icons.link,
          color: _bound ? const Color(0xFFFF6B6B) : const Color(0xFF5B8DEF),
          label: _bound ? '解除绑定' : '绑定代理会员',
          onTap: _bound ? _unbind : _openBind,
        ),
      ],
    );
  }

  Widget _actionTile({
    required IconData icon,
    required Color color,
    required String label,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(12.r),
      child: InkWell(
        borderRadius: BorderRadius.circular(12.r),
        onTap: _busy ? null : onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 12.w, vertical: 14.h),
          child: Row(
            children: [
              _iconBubble(icon, color),
              SizedBox(width: 8.w),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(fontSize: 14.sp, fontWeight: FontWeight.w500),
                ),
              ),
              Icon(Icons.chevron_right, size: 18.sp, color: AppColors.textHint),
            ],
          ),
        ),
      ),
    );
  }

  int _sharePctOf(dynamic v) {
    final n = v is int ? v : int.tryParse('$v') ?? 0;
    if (n < 0) return 0;
    if (n > 30) return 30;
    return n;
  }

  Future<void> _editGameShare() async {
    if (_busy) return;
    final picked = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) {
        return Container(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.7),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(16.r)),
          ),
          child: Column(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(16.w, 14.h, 16.w, 8.h),
                child: Text('游戏占成', style: TextStyle(fontSize: 16.sp, fontWeight: FontWeight.w700)),
              ),
              Text('房主留下 0%～30%，其余飞给绑定会员，必须飞',
                  style: TextStyle(fontSize: 12.sp, color: AppColors.textSecondary)),
              Expanded(
                child: ListView.builder(
                  itemCount: 31,
                  itemBuilder: (_, i) {
                    final selected = i == _gameSharePct;
                    return ListTile(
                      title: Text('$i%'),
                      selected: selected,
                      trailing: selected ? Icon(Icons.check, color: AppColors.navBlue, size: 18.sp) : null,
                      onTap: () => Navigator.pop(ctx, i),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
    if (picked == null || !mounted) return;
    setState(() => _busy = true);
    try {
      await ref.read(ownerRepositoryProvider).saveGameShare(picked);
      if (!mounted) return;
      setState(() => _gameSharePct = picked);
      AppToast.success('已保存');
    } catch (e) {
      AppToast.error(e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _gameShareCard() {
    return HostWhiteCard(
      padding: EdgeInsets.fromLTRB(12.w, 8.h, 8.w, 12.h),
      child: Row(
        children: [
          _iconBubble(Icons.videogame_asset_outlined, const Color(0xFF5B8DEF)),
          SizedBox(width: 10.w),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('游戏 / 电子游戏', style: TextStyle(fontSize: 15.sp, fontWeight: FontWeight.w600)),
                Text('必须飞 · 只设占成', style: TextStyle(fontSize: 11.sp, color: AppColors.textHint)),
              ],
            ),
          ),
          SizedBox(
            width: 120.w,
            child: _configChip(
              icon: Icons.percent,
              label: '占成',
              value: '$_gameSharePct%',
              onTap: _editGameShare,
            ),
          ),
        ],
      ),
    );
  }

  Widget _gameCard(Map<String, dynamic> game) {
    final type = '${game['gameType'] ?? ''}';
    final name = '${game['gameName'] ?? type}';
    final on = game['enabled'] == true;
    final ratio = game['flightRatio'] ?? 100;
    final minAmount = game['minAmount'] ?? 1;
    return HostWhiteCard(
      padding: EdgeInsets.fromLTRB(12.w, 8.h, 8.w, 12.h),
      child: Column(
        children: [
          Row(
            children: [
              _iconBubble(Icons.casino_outlined, const Color(0xFF5B8DEF)),
              SizedBox(width: 10.w),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name, style: TextStyle(fontSize: 15.sp, fontWeight: FontWeight.w600)),
                    Text(
                      type,
                      style: TextStyle(fontSize: 11.sp, color: AppColors.textHint),
                    ),
                  ],
                ),
              ),
              Switch(
                value: _bound && on,
                onChanged: !_bound || _busy ? null : (v) => _setGame(type, v),
              ),
            ],
          ),
          SizedBox(height: 4.h),
          Row(
            children: [
              Expanded(
                child: _configChip(
                  icon: Icons.percent,
                  label: '飞单比例',
                  value: _ratioText(ratio),
                  onTap: () => _editRatio(type, name, ratio),
                ),
              ),
              SizedBox(width: 8.w),
              Expanded(
                child: _configChip(
                  icon: Icons.payments_outlined,
                  label: '起飞金额',
                  value: _plainNum(minAmount).isEmpty ? '1' : _plainNum(minAmount),
                  onTap: () => _editMinAmount(type, minAmount),
                ),
              ),
              SizedBox(width: 8.w),
              Expanded(
                child: _configChip(
                  icon: Icons.tune,
                  label: '设置',
                  value: '赔率',
                  onTap: () {
                    if (!_bound) {
                      _needBind();
                      return;
                    }
                    pushHostPage(
                      context,
                      FlyOddsPage(
                        roomId: widget.roomId,
                        gameType: type,
                        gameName: name,
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _configChip({
    required IconData icon,
    required String label,
    required String value,
    required VoidCallback onTap,
  }) {
    return Material(
      color: const Color(0xFFF4F7FB),
      borderRadius: BorderRadius.circular(10.r),
      child: InkWell(
        borderRadius: BorderRadius.circular(10.r),
        onTap: _busy ? null : onTap,
        child: Padding(
          padding: EdgeInsets.fromLTRB(8.w, 8.h, 4.w, 8.h),
          child: Row(
            children: [
              Icon(icon, size: 14.sp, color: const Color(0xFF8A94A6)),
              SizedBox(width: 4.w),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.sp, color: AppColors.textSecondary),
                    ),
                    Text(
                      value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13.sp, fontWeight: FontWeight.w700),
                    ),
                  ],
                ),
              ),
              Icon(Icons.keyboard_arrow_down, size: 16.sp, color: AppColors.textHint),
            ],
          ),
        ),
      ),
    );
  }

  Widget _iconBubble(IconData icon, Color color) {
    return Container(
      width: 32.w,
      height: 32.w,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10.r),
      ),
      child: Icon(icon, color: color, size: 18.sp),
    );
  }
}
