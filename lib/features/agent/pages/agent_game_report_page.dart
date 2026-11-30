import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../../../config/theme/app_colors.dart';
import '../../../data/repositories/providers.dart';
import '../../../shared/format/display_number.dart';
import '../../../shared/widgets/app_page_loading.dart';
import '../../../shared/widgets/app_pull_refresh.dart';
import '../../../shared/widgets/page_app_bar.dart';
import '../../wallet/widgets/date_range_filter.dart';
import '../widgets/agent_ui.dart';

/// 游戏报表：读 vg_report_day 下钻树，没有退水/赚水。
class AgentGameReportPage extends ConsumerStatefulWidget {
  const AgentGameReportPage({super.key, required this.roomId});
  final String roomId;

  @override
  ConsumerState<AgentGameReportPage> createState() => _AgentGameReportPageState();
}

class _AgentGameReportPageState extends ConsumerState<AgentGameReportPage> {
  int _quick = 0;
  int _kind = 0;
  bool _loading = false;
  String? _error;
  late DateTime _start;
  late DateTime _end;
  List<DateRangeQuickItem> _quickItems = DateRangeFilter.buildQuickItems();
  Map<String, dynamic> _summary = {};
  List<Map<String, dynamic>> _rows = [];
  final List<Map<String, dynamic>> _drill = [];

  static const _kinds = ['', 'FISH', 'SLOT', 'CARD'];
  static const _kindNames = ['全部', '捕鱼', '街机', '棋牌'];

  String _fmt(DateTime d) => DateRangeFilter.format(d);

  int? get _parent {
    if (_drill.isEmpty) return null;
    final id = _drill.last['accountId'];
    if (id is int) return id;
    return int.tryParse('$id');
  }

  @override
  void initState() {
    super.initState();
    _quickItems = DateRangeFilter.buildQuickItems();
    _start = _quickItems[0].start;
    _end = _quickItems[0].end;
    Future.microtask(_load);
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final data = await ref.read(agentRepositoryProvider).gameReports(
            startDate: _fmt(_start),
            endDate: _fmt(_end),
            kind: _kinds[_kind],
            parentAccountId: _parent,
          );
      if (!mounted) return;
      final summary = data['summary'];
      final rows = data['rows'];
      setState(() {
        _summary = summary is Map ? Map<String, dynamic>.from(summary) : {};
        _rows = rows is List
            ? rows.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList()
            : [];
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
      AppToast.error(e.toString());
    }
  }

  Future<void> _pick({required bool start}) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: start ? _start : _end,
      firstDate: DateTime(2020),
      lastDate: DateTime(2030),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _quick = -1;
      if (start) {
        _start = picked;
        if (_end.isBefore(_start)) _end = _start;
      } else {
        _end = picked;
        if (_start.isAfter(_end)) _start = _end;
      }
    });
  }

  void _open(Map<String, dynamic> row) {
    if (row['canDrill'] == false) return;
    final id = row['accountId'] is int ? row['accountId'] as int : int.tryParse('${row['accountId'] ?? ''}');
    if (id == null) return;
    final name = '${row['username'] ?? row['accountId'] ?? id}';
    setState(() => _drill.add({'accountId': id, 'username': name}));
    _load();
  }

  void _pop() {
    if (_drill.isEmpty) return;
    setState(() => _drill.removeLast());
    _load();
  }

  @override
  Widget build(BuildContext context) {
    return AgentPageFrame(
      title: '',
      onRefresh: _loading ? null : _load,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AgentBackTitle(
            title: _drill.isEmpty
                ? '游戏报表'
                : '游戏报表 / ${_drill.map((e) => e['username']).join(' / ')}',
          ),
          if (_drill.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(onPressed: _pop, child: const Text('返回上级')),
            ),
          Padding(
            padding: EdgeInsets.fromLTRB(12.w, 4.h, 12.w, 8.h),
            child: Column(
              children: [
                DateRangeFilter(
                  quickIndex: _quick,
                  start: _start,
                  end: _end,
                  quickItems: _quickItems,
                  onQuickTap: (i) {
                    setState(() {
                      _quick = i;
                      _start = _quickItems[i].start;
                      _end = _quickItems[i].end;
                    });
                  },
                  onPickStart: () => _pick(start: true),
                  onPickEnd: () => _pick(start: false),
                  onQuery: _load,
                ),
                SizedBox(height: 8.h),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0; i < _kindNames.length; i++)
                        Padding(
                          padding: EdgeInsets.only(right: 8.w),
                          child: ChoiceChip(
                            label: Text(_kindNames[i], style: TextStyle(fontSize: 12.sp)),
                            selected: _kind == i,
                            onSelected: (_) {
                              setState(() => _kind = i);
                              _load();
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: AppPullRefresh(
              onRefresh: _load,
              child: _loading && _rows.isEmpty
                  ? const AppPageLoading()
                  : ListView(
                      padding: EdgeInsets.fromLTRB(12.w, 0, 12.w, 16.h),
                      children: [
                        if (_error != null)
                          Padding(
                            padding: EdgeInsets.only(bottom: 8.h),
                            child: Text(_error!, style: TextStyle(color: AppColors.danger, fontSize: 13.sp)),
                          ),
                        _summaryCard(),
                        SizedBox(height: 10.h),
                        _table(),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _summaryCard() {
    return Container(
      padding: EdgeInsets.all(12.w),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: AgentChrome.cardBorder),
        borderRadius: BorderRadius.circular(4.r),
      ),
      child: Column(
        children: [
          _line('流水', _summary['volume']),
          _line('输赢', _summary['playerWin']),
          _line('注单数', _summary['orders']),
        ],
      ),
    );
  }

  Widget _line(String k, dynamic v) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 4.h),
      child: Row(
        children: [
          Text(k, style: TextStyle(fontSize: 13.sp, color: AppColors.textSecondary)),
          const Spacer(),
          Text(displayNumber(v), style: TextStyle(fontSize: 14.sp, fontWeight: FontWeight.w700)),
        ],
      ),
    );
  }

  Widget _table() {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: AgentChrome.cardBorder),
        borderRadius: BorderRadius.circular(4.r),
      ),
      child: Column(
        children: [
          _row(['账号', '流水', '输赢', '注单数'], header: true),
          if (_rows.isEmpty)
            Padding(
              padding: EdgeInsets.all(16.w),
              child: Text('暂无数据', style: TextStyle(fontSize: 13.sp, color: AppColors.textSecondary)),
            )
          else
            for (final r in _rows) ...[
              Divider(height: 1, color: AgentChrome.cardBorder),
              InkWell(
                onTap: () => _open(r),
                child: _row([
                  '${r['username'] ?? r['accountId'] ?? ''}',
                  displayNumber(r['volume']),
                  displayNumber(r['playerWin']),
                  displayNumber(r['orders']),
                ]),
              ),
            ],
        ],
      ),
    );
  }

  Widget _row(List<String> cells, {bool header = false}) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 10.h, horizontal: 6.w),
      child: Row(
        children: [
          for (var i = 0; i < cells.length; i++)
            Expanded(
              flex: i == 0 ? 3 : 2,
              child: Text(
                cells[i],
                textAlign: i == 0 ? TextAlign.left : TextAlign.right,
                style: TextStyle(
                  fontSize: header ? 12.sp : 13.sp,
                  fontWeight: header ? FontWeight.w600 : FontWeight.w500,
                  color: AgentChrome.ink,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
