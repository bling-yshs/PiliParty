enum WtRole { host, member }

enum WtConnState { idle, connecting, connected, reconnecting }

/// 成员相对房主视频的状态，与服务端约定的字符串一一对应
enum WtMemberStatus {
  following('跟随中'),
  away('暂离'),
  buffering('缓冲中');

  const WtMemberStatus(this.label);

  final String label;

  static WtMemberStatus parse(String? value) => switch (value) {
    'following' => following,
    'buffering' => buffering,
    _ => away,
  };
}

/// 房主上报的播放状态。[at] 是服务端收到该状态时的服务器时间（毫秒）
class WtVideoState {
  const WtVideoState({
    required this.bvid,
    required this.cid,
    required this.title,
    required this.position,
    required this.duration,
    required this.speed,
    required this.paused,
    required this.at,
  });

  final String bvid;
  final int cid;
  final String title;
  final int position;
  final int duration;
  final double speed;
  final bool paused;
  final int at;

  String get displayTitle => title.isEmpty ? bvid : title;

  bool isSameVideo(String? bvid, int? cid) =>
      this.bvid == bvid && this.cid == cid;

  /// 按服务器时间推算房主此刻的播放进度（毫秒），已做时间戳补偿
  int targetPosition(int serverNow) {
    var elapsed = serverNow - at;
    if (elapsed < 0) elapsed = 0;
    var target = paused ? position : position + (elapsed * speed).round();
    if (duration > 0 && target > duration) target = duration;
    return target < 0 ? 0 : target;
  }

  static WtVideoState? fromJson(Object? json) {
    if (json is! Map) return null;
    final bvid = json['bvid'];
    final cid = json['cid'];
    if (bvid is! String || cid is! num) return null;
    return WtVideoState(
      bvid: bvid,
      cid: cid.toInt(),
      title: json['title'] as String? ?? '',
      position: (json['position'] as num?)?.toInt() ?? 0,
      duration: (json['duration'] as num?)?.toInt() ?? 0,
      speed: (json['speed'] as num?)?.toDouble() ?? 1.0,
      paused: json['paused'] as bool? ?? true,
      at: (json['at'] as num?)?.toInt() ?? 0,
    );
  }
}

class WtMember {
  const WtMember({
    required this.id,
    required this.name,
    required this.face,
    required this.isHost,
    required this.status,
  });

  final String id;
  final String name;
  final String face;
  final bool isHost;
  final WtMemberStatus status;

  static WtMember fromJson(Map json) => WtMember(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    face: json['face'] as String? ?? '',
    isHost: json['role'] == 'host',
    status: WtMemberStatus.parse(json['status'] as String?),
  );
}

/// 房间共享播放列表（待看队列）中的一项。[mine] 表示是否由自己添加
class WtPlaylistItem {
  const WtPlaylistItem({
    required this.id,
    required this.bvid,
    required this.cid,
    required this.title,
    required this.duration,
    required this.addedBy,
    required this.mine,
  });

  final String id;
  final String bvid;
  final int cid;
  final String title;
  final int duration;
  final String addedBy;
  final bool mine;

  String get displayTitle => title.isEmpty ? bvid : title;

  bool isSameVideo(String? bvid, int? cid) =>
      this.bvid == bvid && this.cid == cid;

  static WtPlaylistItem? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final bvid = json['bvid'];
    final cid = json['cid'];
    if (id is! String || bvid is! String || cid is! num) return null;
    return WtPlaylistItem(
      id: id,
      bvid: bvid,
      cid: cid.toInt(),
      title: json['title'] as String? ?? '',
      duration: (json['duration'] as num?)?.toInt() ?? 0,
      addedBy: json['addedBy'] as String? ?? '',
      mine: json['mine'] == true,
    );
  }
}

/// 邀请链接：piliparty://room?server=wss://...&id=ABC&pwd=...
class WtInviteLink {
  const WtInviteLink({
    required this.server,
    required this.room,
    this.password = '',
  });

  final String server;
  final String room;
  final String password;

  static final roomPattern = RegExp(r'^[A-Za-z0-9]{1,6}$');
  static final _linkPattern = RegExp(r'piliparty://room\?[^\s]+');

  String toUri() => Uri(
    scheme: 'piliparty',
    host: 'room',
    queryParameters: {
      'server': server,
      'id': room,
      if (password.isNotEmpty) 'pwd': password,
    },
  ).toString();

  String toShareText() =>
      '【PiliParty 一起看】房间 $room\n复制本条消息后打开 PiliParty 即可加入\n${toUri()}';

  /// 从任意文本中提取邀请链接
  static WtInviteLink? tryParse(String? text) {
    if (text == null) return null;
    final match = _linkPattern.firstMatch(text);
    if (match == null) return null;
    final uri = Uri.tryParse(match.group(0)!);
    if (uri == null) return null;
    final server = normalizeServer(uri.queryParameters['server']);
    final room = uri.queryParameters['id'];
    if (server == null || room == null || !roomPattern.hasMatch(room)) {
      return null;
    }
    return WtInviteLink(
      server: server,
      room: room,
      password: uri.queryParameters['pwd'] ?? '',
    );
  }
}

/// 规范化服务器地址：省略协议时补 wss://，http(s) 转为 ws(s)，去掉末尾的 / 和 /ws。
/// 返回 null 表示地址无效
String? normalizeServer(String? input) {
  var s = input?.trim() ?? '';
  if (s.isEmpty) return null;
  if (!s.contains('://')) {
    s = 'wss://$s';
  } else if (s.startsWith('https://')) {
    s = 'wss://${s.substring('https://'.length)}';
  } else if (s.startsWith('http://')) {
    s = 'ws://${s.substring('http://'.length)}';
  }
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  if (s.endsWith('/ws')) {
    s = s.substring(0, s.length - 3);
  }
  final uri = Uri.tryParse(s);
  if (uri == null ||
      (uri.scheme != 'ws' && uri.scheme != 'wss') ||
      uri.host.isEmpty) {
    return null;
  }
  return s;
}

Uri wsEndpoint(String server) => Uri.parse('$server/ws');
