import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:go_router/go_router.dart';

import '../../../config/env/env_config.dart';
import '../../../config/router/route_paths.dart';
import '../../../config/theme/app_colors.dart';
import '../../../core/network/api_exception.dart';
import '../../../core/network/game_api_client.dart';
import '../../../shared/format/display_number.dart';
import '../../../shared/widgets/app_back.dart';
import '../../../shared/widgets/emulator_safe_text_field.dart';
import '../../../shared/widgets/page_app_bar.dart';

/// 大厅横幅进入：积分 <-> 游戏币，再开始游戏。
class GameTransferPage extends StatefulWidget {
  const GameTransferPage({super.key, required this.roomId});

  final String roomId;

  @override
  State<GameTransferPage> createState() => _GameTransferPageState();
}

class _GameTransferPageState extends State<GameTransferPage> {
  final _amount = TextEditingController();
  bool _loading = true;
  bool _busy = false;
  String? _error;
  int _points = 0;
  int _coins = 0;
  bool _bound = true;
  bool _agentKnown = false;
  int _agentAvailable = 0;

  static const _block = '请联系客服 未绑定会员或者会员余额不足';

  bool get _memberOk => _bound && (!_agentKnown || _agentAvailable > 0);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  int _n(dynamic v) {
    if (v is int) return v;
    if (v is num) return v.round();
    return int.tryParse('$v') ?? 0;
  }

  Future<bool> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final data = await GameApiClient.instance.get('/api/wallet', roomId: widget.roomId);
      final m = data is Map ? Map<String, dynamic>.from(data) : <String, dynamic>{};
      if (!mounted) return false;
      final bound = m['bound'] != false && m['bound'] != 0;
      final known = m.containsKey('agentAvailable');
      setState(() {
        _points = _n(m['ruifeng']);
        _coins = _n(m['available']);
        _bound = bound;
        _agentKnown = known;
        _agentAvailable = known ? _n(m['agentAvailable']) : 0;
        _loading = false;
        _error = null;
      });
      return true;
    } catch (e) {
      debugPrint('[vg-hall] wallet page fail silent=$silent $e');
      if (!mounted) return false;
      setState(() {
        _loading = false;
        _error = e is ApiException ? e.message : e.toString();
      });
      return false;
    }
  }

  Future<void> _move(bool intoGame) async {
    if (intoGame && !_memberOk) {
      AppToast.error(_block);
      return;
    }
    if (_busy) return;
    final amount = int.tryParse(_amount.text.trim()) ?? 0;
    if (amount <= 0) {
      AppToast.error('请输入划转金额');
      return;
    }
    if (!intoGame && amount < 10000) {
      AppToast.error('不足 10000 游戏币，零头留在游戏币');
      return;
    }
    setState(() => _busy = true);
    try {
      final id = DateTime.now().microsecondsSinceEpoch.toString();
      await GameApiClient.instance.post(
        intoGame ? '/api/wallet/in' : '/api/wallet/out',
        {'amount': amount, 'requestId': id},
        roomId: widget.roomId,
      );
      _amount.clear();
      final rest = amount % 10000;
      AppToast.success(intoGame
          ? '已划入游戏币'
          : (rest == 0 ? '已划回积分' : '已划回积分，零头留在游戏币'));
      await _load();
    } catch (e) {
      AppToast.error(e is ApiException ? e.message : e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _play() async {
    final ok = await _load(silent: true);
    if (!mounted) return;
    if (!ok) {
      AppToast.error(_error ?? '请重新进入');
      return;
    }
    if (!_memberOk) {
      AppToast.error(_block);
      return;
    }
    debugPrint('[vg-hall] play ${EnvConfig.hallAccessTrace()}');
    context.push(RoutePaths.videoGame(widget.roomId));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF4F6F8),
      appBar: AppBar(
        backgroundColor: AppColors.navBlue,
        foregroundColor: Colors.white,
        title: Text('娱乐游戏', style: TextStyle(fontSize: 16.sp)),
        leading: IconButton(
          icon: Icon(Icons.arrow_back_ios, size: 18.sp),
          onPressed: () => appHandleBack(context),
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: EdgeInsets.fromLTRB(16.w, 16.h, 16.w, 24.h),
              children: [
                if (_error != null) ...[
                  Text(_error!, style: TextStyle(color: AppColors.danger, fontSize: 13.sp)),
                  SizedBox(height: 4.h),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(onPressed: _load, child: const Text('重试')),
                  ),
                  SizedBox(height: 8.h),
                ],
                Row(
                  children: [
                    Expanded(child: _balance('积分', displayNumber(_points))),
                    SizedBox(width: 10.w),
                    Expanded(child: _balance('游戏币', displayNumber(_coins))),
                  ],
                ),
                SizedBox(height: 12.h),
                _card(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text('金额', style: TextStyle(fontSize: 13.sp, color: AppColors.textSecondary)),
                      SizedBox(height: 8.h),
                      Container(
                        height: 44.h,
                        padding: EdgeInsets.symmetric(horizontal: 14.w),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: const Color(0xFFF4F6F8),
                          borderRadius: BorderRadius.circular(22.r),
                        ),
                        child: EmulatorSafeTextField(
                          controller: _amount,
                          keyboardType: TextInputType.number,
                          keepKeyboardType: true,
                          textInputAction: TextInputAction.done,
                          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                          style: TextStyle(fontSize: 16.sp, color: AppColors.textPrimary, fontWeight: FontWeight.w600),
                          decoration: InputDecoration(
                            hintText: '请输入金额',
                            hintStyle: TextStyle(fontSize: 14.sp, color: AppColors.textHint, fontWeight: FontWeight.w400),
                            border: InputBorder.none,
                            isDense: true,
                            isCollapsed: true,
                          ),
                        ),
                      ),
                      SizedBox(height: 8.h),
                      Text(
                        '划入按积分，1 积分 = 10000 游戏币。划回按游戏币，不足 10000 的零头留在游戏币。',
                        style: TextStyle(fontSize: 12.sp, color: AppColors.textSecondary, height: 1.4),
                      ),
                      SizedBox(height: 12.h),
                      Row(
                        children: [
                          Expanded(
                            child: FilledButton(
                              onPressed: _busy ? null : () => _move(true),
                              child: const Text('划入游戏币'),
                            ),
                          ),
                          SizedBox(width: 10.w),
                          Expanded(
                            child: OutlinedButton(
                              onPressed: _busy ? null : () => _move(false),
                              child: const Text('划回积分'),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                SizedBox(height: 16.h),
                SizedBox(
                  width: double.infinity,
                  height: 44.h,
                  child: FilledButton(
                    onPressed: _play,
                    child: const Text('开始游戏'),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _balance(String label, String value) {
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(fontSize: 13.sp, color: AppColors.textSecondary)),
          SizedBox(height: 6.h),
          Text(value, style: TextStyle(fontSize: 22.sp, fontWeight: FontWeight.w700)),
        ],
      ),
    );
  }

  Widget _card({required Widget child}) {
    return Container(
      width: double.infinity,
      padding: EdgeInsets.all(14.w),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8.r),
      ),
      child: child,
    );
  }
}
