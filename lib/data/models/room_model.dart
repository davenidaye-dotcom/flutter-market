class RoomModel {
  const RoomModel({
    required this.id,
    required this.name,
    this.ownerNickname,
    this.thumbnailUrl,
    this.numericId,
    this.enterMode,
    this.hasEnterPassword = false,
    this.enterApproved = false,
    this.status,
    this.betConfirm = false,
    this.showQuick = true,
    this.playMode = 'REAL',
    this.gameBound = false,
    this.hallUrl,
    this.hallCookie,
    this.hallCookieDomain,
  });

  /// Room code used in routes (e.g. 679010)
  final String id;
  final String name;
  /// 房主昵称。大厅顶栏用房间名，这里只在房间名为空时兜底。
  final String? ownerNickname;
  final String? thumbnailUrl;

  /// Backend numeric roomId for X-Room-Id / query
  final String? numericId;

  /// DIRECT | AUDIT（校验接口返回时可用）
  final String? enterMode;

  final bool hasEnterPassword;

  /// 当前玩家已通过进房审核（或已是成员），可直接进
  final bool enterApproved;
  final String? status;

  /// 房主开启「下注确认」后，玩家下注前需二次确认
  final bool betConfirm;

  /// 房主「显示快捷」。关则聊天页不显示盘口入口。
  final bool showQuick;

  /// 当前账号在该房的玩法：REAL / TRIAL / ATMOSPHERE
  final String playMode;

  /// 已绑定代理会员时大厅才展示游戏入口
  final bool gameBound;

  /// 服务端下发的 OSS 大厅地址。不要写进编译参数。
  final String? hallUrl;
  final String? hallCookie;
  final String? hallCookieDomain;

  bool get isTrial => playMode.toUpperCase() == 'TRIAL';

  bool get requiresEnterAudit {
    final m = (enterMode ?? '').toUpperCase();
    return m == 'AUDIT' || m == 'APPLY' || m == 'NEED_AUDIT';
  }

  String get roomCode => id;

  factory RoomModel.fromJson(Map<String, dynamic> json) => RoomModel(
        id: json['roomCode']?.toString() ?? json['id']?.toString() ?? '',
        name: json['roomName'] as String? ?? json['name'] as String? ?? '',
        ownerNickname: json['ownerNickname']?.toString() ??
            json['owner_nickname']?.toString(),
        thumbnailUrl: json['coverUrl'] as String? ?? json['thumbnailUrl'] as String?,
        numericId: json['roomId']?.toString(),
        enterMode: json['enterMode']?.toString() ?? json['enter_mode']?.toString(),
        hasEnterPassword: json['hasEnterPassword'] == true ||
            json['needEnterPassword'] == true ||
            (json['enterPasswordHash'] != null &&
                '${json['enterPasswordHash']}'.isNotEmpty),
        enterApproved: json['enterApproved'] == true || json['enterApproved'] == 1,
        status: json['status']?.toString(),
        betConfirm: json['betConfirm'] == true || json['betConfirm'] == 1,
        showQuick: json['showQuick'] != false && json['showQuick'] != 0,
        playMode: json['playMode']?.toString() ?? 'REAL',
        gameBound: json['gameBound'] == true || json['gameBound'] == 1,
        hallUrl: json['hallUrl']?.toString(),
        hallCookie: json['hallCookie']?.toString(),
        hallCookieDomain: json['hallCookieDomain']?.toString(),
      );

  /// 大厅顶栏用房间名，没有房间名时才用房主昵称。
  String get hallTitle {
    final n = name.trim();
    if (n.isNotEmpty) return n;
    return ownerNickname?.trim() ?? '';
  }
}

class RoomHistoryModel extends RoomModel {
  const RoomHistoryModel({
    required super.id,
    required super.name,
    super.thumbnailUrl,
  });
}

class AnnouncementModel {
  const AnnouncementModel({
    required this.id,
    required this.title,
    required this.content,
    required this.createdAt,
  });

  final String id;
  final String title;
  final String content;
  final DateTime createdAt;
}
