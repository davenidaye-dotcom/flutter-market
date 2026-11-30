import '../../core/network/api_client.dart';

/// Agent portal APIs under `/agent/**`
class AgentRepository {
  AgentRepository({ApiClient? client}) : _client = client ?? ApiClient.instance;

  final ApiClient _client;

  Future<Map<String, dynamic>> getLotteryInfo({
    required String scene,
    String? type,
    String? issueNo,
    String? issueFrom,
    String? issueTo,
  }) async {
    final data = await _client.get('/agent/lottery/info', query: {
      'scene': scene,
      if (type != null && type.isNotEmpty) 'type': type,
      if (issueNo != null && issueNo.isNotEmpty) 'issueNo': issueNo,
      if (issueFrom != null && issueFrom.isNotEmpty) 'issueFrom': issueFrom,
      if (issueTo != null && issueTo.isNotEmpty) 'issueTo': issueTo,
    });
    return _asMap(data);
  }

  /// 该彩种已开奖期号，最新在前。和有没有注单无关。
  Future<List<String>> recentDrawIssues(String gameType) async {
    final data = await _client.get('/public/lottery/history', query: {
      'gameType': gameType,
      'pageNum': 1,
      'pageSize': 40,
    });
    final rows = _asMap(data)['rows'];
    if (rows is! List) return const [];
    return [
      for (final row in rows)
        if (row is Map && '${row['issueNo'] ?? ''}'.trim().isNotEmpty)
          '${row['issueNo']}'.trim(),
    ];
  }

  Future<Map<String, dynamic>> getAccounts({
    String? keyword,
    int pageNum = 1,
    int pageSize = 20,
    int? parentAgentId,
    String? childType,
  }) async {
    final data = await _client.get('/agent/accounts', query: {
      if (keyword != null && keyword.isNotEmpty) 'keyword': keyword,
      'pageNum': pageNum,
      'pageSize': pageSize,
      if (parentAgentId != null) 'parentAgentId': parentAgentId,
      if (childType != null && childType.isNotEmpty) 'childType': childType,
    });
    return _asMap(data);
  }

  Future<void> updateChildAccount({
    required int accountId,
    String? displayName,
    String? status,
    String? password,
    String? confirmPassword,
  }) async {
    await _client.put('/agent/accounts/$accountId', data: {
      if (displayName != null) 'displayName': displayName,
      if (status != null && status.isNotEmpty) 'status': status,
      if (password != null && password.isNotEmpty) 'password': password,
      if (confirmPassword != null && confirmPassword.isNotEmpty)
        'confirmPassword': confirmPassword,
    });
  }

  Future<Map<String, dynamic>> createAccount({
    required String username,
    required String password,
    required String confirmPassword,
    required String type,
    String? displayName,
    int? parentAgentId,
  }) async {
    final data = await _client.post('/agent/accounts', data: {
      'type': type,
      'username': username,
      'password': password,
      'confirmPassword': confirmPassword,
      if (displayName != null && displayName.isNotEmpty) 'displayName': displayName,
      if (parentAgentId != null) 'parentAgentId': parentAgentId,
    });
    return _asMap(data);
  }

  Future<Map<String, dynamic>> getReports({
    String? startDate,
    String? endDate,
    String? type,
    String? source,
    int? parentAccountId,
    String status = 'SETTLED',
    String? username,
    String? issueNo,
    int pageNum = 1,
    int pageSize = 20,
  }) async {
    final data = await _client.get('/agent/reports', query: {
      if (startDate != null) 'startDate': startDate,
      if (endDate != null) 'endDate': endDate,
      if (type != null && type.isNotEmpty) 'type': type,
      if (source != null && source.isNotEmpty) 'source': source,
      if (parentAccountId != null) 'parentAccountId': parentAccountId,
      'status': status,
      if (username != null && username.isNotEmpty) 'username': username,
      if (issueNo != null && issueNo.isNotEmpty) 'issueNo': issueNo,
      'pageNum': pageNum,
      'pageSize': pageSize,
    });
    return _asMap(data);
  }

  /// 会员注单 · 按期汇总（对齐飞单报表，只扫订单不展开明细）。
  Future<Map<String, dynamic>> getReportTicketIssues({
    required String startDate,
    required String endDate,
    int? memberAccountId,
    String? type,
    String status = 'SETTLED',
    String? source,
    int? bindingId,
    String? issueNo,
    int pageNum = 1,
    int pageSize = 20,
  }) async {
    final data = await _client.get('/agent/reports/tickets/issues', query: {
      'startDate': startDate,
      'endDate': endDate,
      if (memberAccountId != null) 'memberAccountId': memberAccountId,
      if (type != null && type.isNotEmpty) 'type': type,
      'status': status,
      if (source != null && source.isNotEmpty) 'source': source,
      if (bindingId != null) 'bindingId': bindingId,
      if (issueNo != null && issueNo.isNotEmpty) 'issueNo': issueNo,
      'pageNum': pageNum,
      'pageSize': pageSize,
    });
    return _asMap(data);
  }

  /// 会员注单明细（单期玩法行，分页）。须带 issueNo。
  Future<Map<String, dynamic>> getReportTickets({
    required String startDate,
    required String endDate,
    required String issueNo,
    int? memberAccountId,
    String? gameType,
    String? type,
    String status = 'SETTLED',
    String? source,
    int? bindingId,
    int pageNum = 1,
    int pageSize = 20,
  }) async {
    final data = await _client.get('/agent/reports/tickets', query: {
      'startDate': startDate,
      'endDate': endDate,
      'issueNo': issueNo,
      if (memberAccountId != null) 'memberAccountId': memberAccountId,
      if (gameType != null && gameType.isNotEmpty) 'gameType': gameType,
      if (type != null && type.isNotEmpty) 'type': type,
      'status': status,
      if (source != null && source.isNotEmpty) 'source': source,
      if (bindingId != null) 'bindingId': bindingId,
      'pageNum': pageNum,
      'pageSize': pageSize,
    });
    return _asMap(data);
  }

  /// 飞单按房主汇总（仅 AGENT_MEMBER）
  Future<Map<String, dynamic>> getFlightOwners({
    required String startDate,
    required String endDate,
  }) async {
    final data = await _client.get('/agent/reports/flight-owners', query: {
      'startDate': startDate,
      'endDate': endDate,
    });
    return _asMap(data);
  }

  Future<Map<String, dynamic>> getShareDetail(int orderId) async {
    final data = await _client.get('/agent/bets/$orderId/share-detail');
    return _asMap(data);
  }

  Future<Map<String, dynamic>> getCreditAccount() async {
    final data = await _client.get('/agent/credits/account');
    return _asMap(data);
  }

  Future<void> transferCredit({
    required int targetAccountId,
    required String direction,
    required num amount,
    String? remark,
  }) async {
    await _client.post('/agent/credits/transfer', data: {
      'targetAccountId': targetAccountId,
      'direction': direction,
      'amount': amount,
      if (remark != null && remark.isNotEmpty) 'remark': remark,
    });
  }

  Future<Map<String, dynamic>> getCreditChanges({
    String? startDate,
    String? endDate,
    String? changeType,
    int pageNum = 1,
    int pageSize = 20,
    int? accountId,
  }) async {
    final data = await _client.get('/agent/credits/changes', query: {
      if (startDate != null) 'startDate': startDate,
      if (endDate != null) 'endDate': endDate,
      if (changeType != null) 'changeType': changeType,
      'pageNum': pageNum,
      'pageSize': pageSize,
      if (accountId != null) 'accountId': accountId,
    });
    return _asMap(data);
  }

  Future<Map<String, dynamic>> getLoginLogs({
    int pageNum = 1,
    int pageSize = 20,
    int? accountId,
  }) async {
    final data = await _client.get('/agent/logs/login', query: {
      'pageNum': pageNum,
      'pageSize': pageSize,
      if (accountId != null) 'accountId': accountId,
    });
    return _asMap(data);
  }

  Future<Map<String, dynamic>> getChangeLogs({
    String type = 'ALL',
    int pageNum = 1,
    int pageSize = 20,
    int? accountId,
  }) async {
    final data = await _client.get('/agent/logs/changes', query: {
      'type': type,
      'pageNum': pageNum,
      'pageSize': pageSize,
      if (accountId != null) 'accountId': accountId,
    });
    return _asMap(data);
  }

  Future<Map<String, dynamic>> getOpLogs({
    String? scope,
    int pageNum = 1,
    int pageSize = 20,
    int? accountId,
  }) async {
    final data = await _client.get('/agent/logs/ops', query: {
      if (scope != null && scope.isNotEmpty) 'scope': scope,
      'pageNum': pageNum,
      'pageSize': pageSize,
      if (accountId != null) 'accountId': accountId,
    });
    return _asMap(data);
  }

  /// Web 直属下注（仅 AGENT_MEMBER）；成功返回 agentBusinessId 列表
  Future<List<dynamic>> placeBets({
    required String gameType,
    String? issueNo,
    required List<Map<String, dynamic>> items,
  }) async {
    final data = await _client.post('/agent/bets', data: {
      'gameType': gameType,
      if (issueNo != null && issueNo.isNotEmpty) 'issueNo': issueNo,
      'items': items,
    });
    if (data is List) return List<dynamic>.from(data);
    return const [];
  }

  /// 代理业务注单列表（可按 source）
  Future<Map<String, dynamic>> getBets({
    String? startDate,
    String? endDate,
    String? type,
    String? source,
    String status = 'ALL',
    String? issueNo,
    int pageNum = 1,
    int pageSize = 20,
  }) async {
    final data = await _client.get('/agent/bets', query: {
      if (startDate != null) 'startDate': startDate,
      if (endDate != null) 'endDate': endDate,
      if (type != null && type.isNotEmpty) 'type': type,
      if (source != null && source.isNotEmpty) 'source': source,
      'status': status,
      if (issueNo != null && issueNo.isNotEmpty) 'issueNo': issueNo,
      'pageNum': pageNum,
      'pageSize': pageSize,
    });
    return _asMap(data);
  }

  Future<List<Map<String, dynamic>>> getChildShare(int accountId) async {
    final data = await _client.get('/agent/accounts/$accountId/share');
    if (data is List) {
      return data.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    }
    return const [];
  }

  Future<void> saveChildShare(int accountId, List<Map<String, dynamic>> rows) async {
    await _client.put('/agent/accounts/$accountId/share', data: {'rows': rows});
  }

  Future<List<Map<String, dynamic>>> getChildGameShare(int accountId) async {
    final data = await _client.get('/agent/accounts/$accountId/game-share');
    if (data is List) {
      return data.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    }
    return const [];
  }

  Future<void> saveChildGameShare(int accountId, List<Map<String, dynamic>> rows) async {
    await _client.put('/agent/accounts/$accountId/game-share', data: {'rows': rows});
  }

  Future<Map<String, dynamic>> gameReports({
    required String startDate,
    required String endDate,
    String? kind,
    int? parentAccountId,
  }) async {
    final data = await _client.get('/agent/game/reports', query: {
      'startDate': startDate,
      'endDate': endDate,
      if (kind != null && kind.isNotEmpty) 'kind': kind,
      if (parentAccountId != null) 'parentAccountId': parentAccountId,
    });
    return _asMap(data);
  }

  Future<List<Map<String, dynamic>>> getChildOdds(int accountId, {String? gameType}) async {
    final data = await _client.get('/agent/accounts/$accountId/odds', query: {
      if (gameType != null && gameType.isNotEmpty) 'gameType': gameType,
    });
    if (data is List) {
      return data.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    }
    return const [];
  }

  Future<void> saveChildOdds(
    int accountId,
    List<Map<String, dynamic>> rows, {
    String? gameType,
    bool syncSameSeries = false,
  }) async {
    await _client.put('/agent/accounts/$accountId/odds', data: {
      if (gameType != null && gameType.isNotEmpty) 'gameType': gameType,
      'rows': rows,
      if (syncSameSeries) 'syncSameSeries': true,
    });
  }
}

Map<String, dynamic> _asMap(dynamic data) {
  if (data is Map<String, dynamic>) return data;
  if (data is Map) return Map<String, dynamic>.from(data);
  return {};
}
