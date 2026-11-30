import 'package:flutter_test/flutter_test.dart';
import 'package:letou_app/features/lottery/services/chat_push_cache.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/chat_test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const roomId = 'room-remember';
  const gameId = 'JS_SC';
  final cache = ChatPushCache.instance;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await cache.clearRoom(roomId);
  });

  tearDown(() async {
    await cache.clearRoom(roomId);
  });

  test('记下时间线之后，队尾下注不再整表失效', () {
    final first = userBet(gameId, '1', '1/20');
    expect(
      cache.pushOnce(
        roomId: roomId,
        dedupeKey: first.id,
        gameId: gameId,
        message: first,
      ),
      isTrue,
    );
    final cold = cache.structureVersion(roomId, gameId);
    expect(cold, greaterThan(0));

    cache.rememberTimeline(roomId, gameId, [first]);

    final second = userBet(gameId, '2', '2/20');
    expect(
      cache.pushOnce(
        roomId: roomId,
        dedupeKey: second.id,
        gameId: gameId,
        message: second,
      ),
      isTrue,
    );
    expect(cache.structureVersion(roomId, gameId), cold);

    final seal = sealWarn(gameId, '4731');
    expect(
      cache.pushOnce(
        roomId: roomId,
        dedupeKey: seal.id,
        gameId: gameId,
        message: seal,
      ),
      isTrue,
    );
    expect(cache.structureVersion(roomId, gameId), cold);
    final afterSeal = cache.peekTimeline(roomId, gameId);
    expect(afterSeal, isNotNull);
    expect(afterSeal!.map((m) => m.id), contains(seal.id));
  });

  test('已有时间线时，上一页历史不再整表失效', () {
    final latest = userBet(gameId, '9', '9/20');
    cache.rememberTimeline(roomId, gameId, [latest]);
    final before = cache.structureVersion(roomId, gameId);
    final older = [
      userBet(gameId, '1', '1/20'),
      userBet(gameId, '2', '2/20'),
    ];
    expect(
      cache.prependHistory(roomId: roomId, gameId: gameId, older: older),
      2,
    );
    expect(cache.structureVersion(roomId, gameId), before);
    final peeked = cache.peekTimeline(roomId, gameId);
    expect(peeked, isNotNull);
    expect(peeked!.map((m) => m.id), containsAll(older.map((m) => m.id)));
  });
}
