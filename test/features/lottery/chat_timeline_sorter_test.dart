import 'package:flutter_test/flutter_test.dart';
import 'package:letou_app/data/models/chat_message_model.dart';
import 'package:letou_app/data/models/check_card_model.dart';
import 'package:letou_app/features/lottery/services/chat_timeline_codec.dart';
import 'package:letou_app/features/lottery/services/chat_timeline_sorter.dart';
import 'package:letou_app/features/lottery/utils/chat_timeline.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('后台往返保留核对卡和发送者', () {
    const card = CheckCardData(
      isWin: false,
      header: '竞猜列表核对',
      rows: [CheckRow({'rank': 1, 'nickname': '甲', 'amount': 10})],
      total: 1,
    );
    final original = ChatMessageModel(
      id: 'card-1',
      sender: '管理员',
      content: '3150期已封盘',
      time: '21:10',
      type: ChatMessageType.betListCheck,
      issueNo: '3150',
      seq: 4,
      pair: 1,
      checkCard: card,
    );
    final back = messageFromTimelineJson(timelineMessageToJson(original));
    expect(back, isNotNull);
    expect(back!.sender, '管理员');
    expect(back.seq, 4);
    expect(back.pair, 1);
    expect(back.checkCard?.toJson(), card.toJson());
  });

  test('超过 40 条时后台顺序与界面排序相同', () async {
    final messages = <ChatMessageModel>[
      for (var i = 0; i < 45; i++)
        ChatMessageModel(
          id: 'm$i',
          sender: i == 3 ? '管理员' : '会员',
          content: 'bet $i',
          time: '21:10',
          issueNo: '${3100 + (44 - i)}',
          seq: i + 1,
          checkCard: i == 3
              ? const CheckCardData(isWin: true, header: '中奖', total: 2)
              : null,
        ),
    ];
    final direct = buildChatTimeline(
      messages,
      gameId: 'pk10',
      syntheticSeals: true,
    );
    final remote = await ChatTimelineSorter.sort(messages, gameId: 'pk10');
    expect(remote.map((m) => m.id).toList(), direct.map((m) => m.id).toList());
    final admin = remote.firstWhere((m) => m.id == 'm3');
    expect(admin.sender, '管理员');
    expect(admin.checkCard?.isWin, isTrue);
    expect(admin.checkCard?.header, '中奖');
  });
}
