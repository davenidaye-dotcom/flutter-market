import '../../../data/models/chat_message_model.dart';
import '../../../data/models/check_card_model.dart';
import '../utils/chat_timeline.dart';

/// isolate 入口：从 JSON map 列表构建聊天时间线。
/// 结果直接给界面用，调用方不再排第二遍。
List<Map<String, dynamic>> buildTimelinePayload(Map<String, dynamic> raw) {
  final gameId = raw['gameId']?.toString() ?? '';
  final items = raw['messages'];
  final messages = <ChatMessageModel>[];
  if (items is List) {
    for (final json in items) {
      if (json is! Map) continue;
      final m = messageFromTimelineJson(Map<String, dynamic>.from(json));
      if (m != null) messages.add(m);
    }
  }
  final timeline = buildChatTimeline(
    messages,
    gameId: gameId,
    syntheticSeals: true,
  );
  return timeline.map(timelineMessageToJson).toList(growable: false);
}

Map<String, dynamic> timelineMessageToJson(ChatMessageModel message) => {
      'id': message.id,
      'sender': message.sender,
      'content': message.content,
      'time': message.time,
      'type': message.type.name,
      'isAdmin': message.isAdmin,
      'isSelf': message.isSelf,
      if (message.issueNo != null) 'issueNo': message.issueNo,
      if (message.drawRanks != null) 'drawRanks': message.drawRanks,
      if (message.avatarUrl != null) 'avatarUrl': message.avatarUrl,
      if (message.accountId != null) 'accountId': message.accountId,
      if (message.seq > 0) 'seq': message.seq,
      if (message.pair > 0) 'pair': message.pair,
      if (message.checkCard != null) 'chk': message.checkCard!.toJson(),
    };

ChatMessageModel? messageFromTimelineJson(Map<String, dynamic> json) {
  final id = json['id']?.toString();
  if (id == null || id.isEmpty) return null;
  final typeName = json['type']?.toString() ?? 'text';
  final type = ChatMessageType.values.firstWhere(
    (t) => t.name == typeName,
    orElse: () => ChatMessageType.text,
  );
  final ranksRaw = json['drawRanks'];
  final List<int>? drawRanks = ranksRaw is List
      ? ranksRaw
          .map((e) => int.tryParse('$e'))
          .whereType<int>()
          .where((e) => e >= 0)
          .toList()
      : null;
  final accountId = json['accountId']?.toString().trim();
  return ChatMessageModel(
    id: id,
    sender: json['sender']?.toString() ?? '',
    content: json['content']?.toString() ?? '',
    time: json['time']?.toString() ?? '',
    type: type,
    isAdmin: json['isAdmin'] == true,
    isSelf: json['isSelf'] == true,
    issueNo: json['issueNo']?.toString(),
    drawRanks: drawRanks == null || drawRanks.isEmpty ? null : drawRanks,
    avatarUrl: json['avatarUrl']?.toString(),
    accountId: (accountId == null || accountId.isEmpty) ? null : accountId,
    seq: int.tryParse('${json['seq']}') ?? 0,
    pair: int.tryParse('${json['pair']}') ?? 0,
    checkCard: CheckCardData.fromJson(json['chk']),
  );
}
