import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import '../../../config/theme/app_colors.dart';
import '../services/chat_diag.dart';

/// 自定义下注键盘 — 固定行高，按键防抖，按下蓝色反馈
class BetKeypadPanel extends StatefulWidget {
  const BetKeypadPanel({
    super.key,
    required this.onInsert,
    required this.onBackspace,
    required this.onClearAll,
    required this.onAction,
    this.enabled = true,
    this.walletEnabled = true,
    this.disabledActions = const {},
    this.currentText = '',
    this.canada = false,
  });

  final ValueChanged<String> onInsert;
  final VoidCallback onBackspace;
  final VoidCallback onClearAll;
  final ValueChanged<String> onAction;
  final bool enabled;
  /// 上分 / 下分。试玩号为 false。
  final bool walletEnabled;
  /// 试玩号禁用：上分 / 下分
  final Set<String> disabledActions;
  /// 当前输入，用于玩法键互斥与禁连点
  final String currentText;
  /// 加拿大 PC28 专用键盘。赛车彩种保持 false。
  final bool canada;

  /// 大/小/单/双/龙/虎/冠亚和 整框互斥（只能出现其中一个）。
  /// 冠亚和的选项段里，大小单双可以混选、也可以连点。
  static const playMutexTokens = [
    '冠亚和', // 先匹配长词
    '大',
    '小',
    '单',
    '双',
    '龙',
    '虎',
  ];

  static const gyhSides = {'大', '小', '单', '双'};

  /// 正在写冠亚和选项：`冠亚和`、`冠亚和/`、`冠亚和/大大小`。金额斜杠之后不再算。
  static bool inGyhSideField(String text) {
    return RegExp(r'(?:^|\s)冠亚和(/[大小单双]*)?$').hasMatch(text);
  }

  /// 大/小/单/双/龙/虎/冠亚和、/ 禁止连续插入。冠亚和选项段里的大小单双除外。
  static const noRepeatTokens = {
    '大',
    '小',
    '单',
    '双',
    '龙',
    '虎',
    '冠亚和',
    '/',
  };

  static const _grid = [
    ['大', '1', '2', '3', '⌫'],
    ['小', '4', '5', '6', '龙'],
    ['单', '7', '8', '9', '虎'],
    ['双', '空格', '0', '/', '冠亚和'],
  ];

  static const double actionRowHeight = 44;
  static const double keyTileHeight = 40;
  static const double _gridPad = 8;
  static const double _gridGap = 6;

  static double get _gridHeight =>
      _gridPad * 2 + keyTileHeight * 4 + _gridGap * 3;

  static double get panelHeight => actionRowHeight + 1 + _gridHeight;

  static double heightFor({bool canada = false}) =>
      actionRowHeight + 1 + _gridHeight;

  static const pc28Grid = [
    ['大', '1', '2', '3', '⌫'],
    ['小', '4', '5', '6', '红波'],
    ['单', '7', '8', '9', '蓝波'],
    ['双', '总和', '0', '/', '绿波'],
  ];

  static const pc28SumSides = {
    '大',
    '小',
    '单',
    '双',
    '大单',
    '大双',
    '小单',
    '小双',
    '极大',
    '极小',
  };

  static const pc28BallSides = {'大', '小', '单', '双'};

  /// 长词在前，避免「大」吃掉「大单」。
  static const pc28Mutex = [
    '大单',
    '大双',
    '小单',
    '小双',
    '极大',
    '极小',
    '红波',
    '蓝波',
    '绿波',
    '豹子',
    '大',
    '小',
    '单',
    '双',
    '龙',
    '虎',
    '和',
  ];

  static String? activePc28Token(String text) {
    for (final t in pc28Mutex) {
      if (text.contains(t)) return t;
    }
    return null;
  }

  static String pc28LastToken(String text) {
    if (text.isEmpty) return '';
    // 与 split(空白) 的最后一段相同，只看末尾，不切整段输入。
    return RegExp(r'([^\s]*)$').firstMatch(text)?.group(1) ?? '';
  }

  /// 数字连点不改变按键可用状态时，用它跳过整块键盘重建。
  static String lockOf(String text, {required bool canada}) {
    if (canada) {
      return '${activePc28Token(text)}|${pc28LastToken(text)}';
    }
    var repeatEnd = '';
    for (final token in noRepeatTokens) {
      if (text.endsWith(token)) {
        repeatEnd = token;
        break;
      }
    }
    final spaceBlocked = text.isEmpty || text.endsWith(' ');
    return '${activePlayToken(text)}|${inGyhSideField(text)}|$spaceBlocked|$repeatEnd';
  }

  /// 总和贴在大/小/单/双前面或后面。已经写出斜杠，或这截里已经有总和，就不再插入。
  static bool canAppendSum(String text) {
    final last = pc28LastToken(text);
    if (last.contains('总和') || last.contains('/')) return false;
    if (last.isEmpty) return true;
    return pc28SumSides.contains(last);
  }

  static bool _ballOpen(String last) => RegExp(r'^[123]+/$').hasMatch(last);

  static bool _ballSide(String last) => RegExp(r'^[123]+/[大小单双]+$').hasMatch(last);

  static bool _ballDigit(String last) => RegExp(r'^[123]+/[0-9]+$').hasMatch(last);

  static bool _digitKey(String token) =>
      token.length == 1 && token.codeUnitAt(0) >= 48 && token.codeUnitAt(0) <= 57;

  static bool isPc28MutexBlocked(String current, String token) {
    if (token == '⌫') return false;
    final last = pc28LastToken(current);
    if (token == '总和') return !canAppendSum(current);
    if (token == '/') return last == '总和';
    if (last == '总和') return !pc28BallSides.contains(token);
    if (_ballSide(last)) {
      if (_digitKey(token)) return true;
      if (pc28BallSides.contains(token)) return false;
      if (pc28Mutex.contains(token)) return true;
    }
    if (_ballDigit(last)) {
      if (pc28BallSides.contains(token) || token == '总和') return true;
      if (pc28Mutex.contains(token)) return true;
    }
    if (_ballOpen(last)) {
      if (token == '总和') return true;
      if (pc28Mutex.contains(token) && !pc28BallSides.contains(token)) return true;
      return false;
    }
    if (pc28BallSides.contains(token) && last.endsWith(token)) return true;
    if (!pc28Mutex.contains(token)) return false;
    final active = activePc28Token(current);
    return active != null && active != token;
  }

  /// 输入中已出现的玩法词；无则 null
  static String? activePlayToken(String text) {
    for (final t in playMutexTokens) {
      if (text.contains(t)) return t;
    }
    return null;
  }

  /// 再插入 [token] 是否被玩法互斥挡住
  static bool isPlayMutexBlocked(String current, String token) {
    if (!playMutexTokens.contains(token)) return false;
    if (gyhSides.contains(token) && inGyhSideField(current)) return false;
    final active = activePlayToken(current);
    return active != null && active != token;
  }

  @override
  State<BetKeypadPanel> createState() => _BetKeypadPanelState();
}

class _BetKeypadPanelState extends State<BetKeypadPanel> {
  DateTime? _lastKeyAt;

  bool _acceptTap({bool ignoreEnabled = false}) {
    if (!ignoreEnabled && !widget.enabled) return false;
    final now = DateTime.now();
    final last = _lastKeyAt;
    if (last != null && now.difference(last).inMilliseconds < 60) {
      return false;
    }
    _lastKeyAt = now;
    return true;
  }

  bool _isWalletAction(String action) => action == '上分' || action == '下分';

  void _onKey(String key) {
    if (!_acceptTap()) return;
    if (key == '⌫') {
      widget.onBackspace();
      return;
    }
    if (key == '空格') {
      ChatDiag.event('key', {
        'key': 'space',
        'len': widget.currentText.length,
      });
      return;
    }
    if (widget.canada) {
      if (BetKeypadPanel.isPc28MutexBlocked(widget.currentText, key)) {
        return;
      }
      widget.onInsert(key);
      return;
    }
    if (BetKeypadPanel.isPlayMutexBlocked(widget.currentText, key)) {
      return;
    }
    widget.onInsert(key);
  }

  void _onAction(String action) {
    if (_isWalletAction(action)) {
      if (!widget.walletEnabled || widget.disabledActions.contains(action)) {
        return;
      }
      if (!_acceptTap(ignoreEnabled: true)) return;
    } else if (!_acceptTap()) {
      return;
    }
    widget.onAction(action);
  }

  @override
  Widget build(BuildContext context) {
    final activePlay = widget.canada
        ? BetKeypadPanel.activePc28Token(widget.currentText)
        : BetKeypadPanel.activePlayToken(widget.currentText);
    final grid = widget.canada ? BetKeypadPanel.pc28Grid : BetKeypadPanel._grid;
    return RepaintBoundary(
      child: ColoredBox(
        color: Colors.white,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: BetKeypadPanel.actionRowHeight,
              child: _ActionRow(
                onAction: _onAction,
                enabled: widget.enabled,
                walletEnabled: widget.walletEnabled,
                disabledActions: widget.disabledActions,
              ),
            ),
            const Divider(height: 1, thickness: 0.5, color: AppColors.divider),
            ColoredBox(
              color: const Color(0xFFEEF0F4),
              child: Padding(
                padding: const EdgeInsets.all(BetKeypadPanel._gridPad),
                child: Column(
                  children: [
                    for (var i = 0; i < grid.length; i++) ...[
                      if (i > 0)
                        const SizedBox(height: BetKeypadPanel._gridGap),
                      SizedBox(
                        height: BetKeypadPanel.keyTileHeight,
                        child: Row(
                          children: [
                            for (var j = 0; j < grid[i].length; j++) ...[
                              if (j > 0)
                                const SizedBox(width: BetKeypadPanel._gridGap),
                              Expanded(
                                child: _KeyCell(
                                  label: grid[i][j],
                                  enabled: widget.enabled &&
                                      !_isPlayKeyDisabled(
                                        grid[i][j],
                                        activePlay,
                                      ) &&
                                      !_isSpaceBlocked(grid[i][j]),
                                  onTap: () => _onKey(grid[i][j]),
                                  onLongPress: grid[i][j] == '⌫'
                                      ? widget.onClearAll
                                      : null,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  bool _isPlayKeyDisabled(String key, String? activePlay) {
    if (widget.canada) {
      if (key == '⌫') return false;
      return BetKeypadPanel.isPc28MutexBlocked(widget.currentText, key);
    }
    if (BetKeypadPanel.gyhSides.contains(key) &&
        BetKeypadPanel.inGyhSideField(widget.currentText)) {
      return false;
    }
    if (activePlay == null) return false;
    if (!BetKeypadPanel.playMutexTokens.contains(key)) return false;
    return key != activePlay;
  }

  bool _isSpaceBlocked(String key) {
    if (key != '空格') return false;
    final t = widget.currentText;
    return t.isEmpty || t.endsWith(' ');
  }
}

class _ActionRow extends StatelessWidget {
  const _ActionRow({
    required this.onAction,
    required this.enabled,
    required this.walletEnabled,
    this.disabledActions = const {},
  });

  final ValueChanged<String> onAction;
  final bool enabled;
  final bool walletEnabled;
  final Set<String> disabledActions;
  static const _actions = ['上分', '取消', '梭哈', '重复', '下分'];

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        for (var i = 0; i < _actions.length; i++) ...[
          if (i > 0) Container(width: 0.5, height: 16, color: AppColors.divider),
          Expanded(
            child: Builder(
              builder: (_) {
                final action = _actions[i];
                final wallet = action == '上分' || action == '下分';
                final actionEnabled = !disabledActions.contains(action) &&
                    (wallet ? walletEnabled : enabled);
                final color = !actionEnabled
                    ? AppColors.textHint
                    : (wallet && !enabled)
                        ? AppColors.textPrimary
                        : const Color(0xFF666666);
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: actionEnabled ? () => onAction(action) : null,
                  child: Center(
                    child: Text(
                      action,
                      style: TextStyle(
                        fontSize: 14.sp,
                        fontWeight: wallet && actionEnabled && !enabled
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: color,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ],
    );
  }
}

class _KeyCell extends StatefulWidget {
  const _KeyCell({
    required this.label,
    required this.onTap,
    required this.enabled,
    this.onLongPress,
  });

  final String label;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool enabled;

  @override
  State<_KeyCell> createState() => _KeyCellState();
}

class _KeyCellState extends State<_KeyCell> {
  bool _pressed = false;

  Color? get _fixedBg {
    return switch (widget.label) {
      '龙' => const Color(0xFFE53935),
      '虎' => const Color(0xFF1E88E5),
      '冠亚和' => const Color(0xFF43A047),
      '红波' => const Color(0xFFE53935),
      '蓝波' => const Color(0xFF1E88E5),
      '绿波' => const Color(0xFF43A047),
      '豹子' => const Color(0xFF6D4C41),
      _ => null,
    };
  }

  void _setPressed(bool value) {
    if (!widget.enabled || _pressed == value) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final fixedBg = _fixedBg;
    final isColorKey = fixedBg != null;
    final isDelete = widget.label == '⌫';
    final pressBlue = _pressed && widget.enabled && !isColorKey;
    final textColor = !widget.enabled
        ? AppColors.textHint
        : pressBlue
            ? Colors.white
            : const Color(0xFF555555);
    final Color tileBg;
    if (isColorKey) {
      tileBg = fixedBg!;
    } else if (pressBlue) {
      tileBg = AppColors.navBlue;
    } else if (isDelete) {
      tileBg = const Color(0xFFE4E7EC);
    } else {
      tileBg = Colors.white;
    }

    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: widget.enabled ? (_) => _setPressed(true) : null,
      onPointerUp: widget.enabled ? (_) => _setPressed(false) : null,
      onPointerCancel: widget.enabled ? (_) => _setPressed(false) : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.enabled ? widget.onTap : null,
        onLongPress: widget.enabled ? widget.onLongPress : null,
        child: Opacity(
          opacity: widget.enabled ? (isColorKey && _pressed ? 0.78 : 1) : 0.45,
          child: Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: tileBg,
              borderRadius: BorderRadius.circular(8),
            ),
            child: isDelete
                ? Icon(
                    Icons.backspace_outlined,
                    size: 20.sp,
                    color: pressBlue ? Colors.white : textColor,
                  )
                : Text(
                    widget.label,
                    style: TextStyle(
                      color: isColorKey ? Colors.white : textColor,
                      fontSize: widget.label.length > 2
                          ? 13.sp
                          : (widget.label.length > 1 ? 14.sp : 18.sp),
                      fontWeight: isColorKey ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
