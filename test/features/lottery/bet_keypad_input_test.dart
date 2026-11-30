import 'package:flutter_test/flutter_test.dart';
import 'package:letou_app/features/lottery/widgets/bet_input_bar.dart';
import 'package:letou_app/features/lottery/widgets/bet_keypad_panel.dart';

void main() {
  test('输入栏只展示末尾一段，原文长度不受影响', () {
    expect(BetInputBar.visibleText('12345'), '12345');
    final long = List.filled(BetInputBar.visibleTail + 30, '8').join();
    final shown = BetInputBar.visibleText(long);
    expect(shown.startsWith('…'), isTrue);
    expect(shown.length, BetInputBar.visibleTail + 1);
    expect(shown.endsWith('8'), isTrue);
  });

  test('末段与整段切分的最后一段相同，数字连点不改变赛车键盘锁', () {
    const samples = ['', '总和', '总和 ', '  1/20', '12 34', '冠亚和/大'];
    for (final text in samples) {
      final parts = text.split(RegExp(r'\s+'));
      expect(BetKeypadPanel.pc28LastToken(text), parts.last, reason: text);
    }
    const base = '1/20 2/30';
    final first = BetKeypadPanel.lockOf(base, canada: false);
    expect(BetKeypadPanel.lockOf('${base}8', canada: false), first);
    expect(BetKeypadPanel.lockOf('$base大', canada: false), isNot(first));
  });
}
