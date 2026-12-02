import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math' show min;

import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models_new/video/video_detail/data.dart';
import 'package:PiliPlus/pages/watch_together/banner.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_status.dart';
import 'package:PiliPlus/services/watch_together/models.dart';
import 'package:PiliPlus/utils/duration_utils.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter/services.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/io.dart';

typedef _LocalVideo = ({String bvid, int cid});

/// 一起看：房主权威的播放同步。
///
/// - 房主在视频中时，每 2 秒上报一次播放状态，播放/暂停/拖动/倍速/换视频时立即上报；
///   换视频时自动邀请成员。
/// - 成员的播放器正在放房主的视频（bvid+cid 相同）即为跟随状态：按时间戳补偿推算房主进度，
///   播放中偏差超过 1 秒、暂停时超过 0.1 秒直接跳转；否则为暂离，不做任何干预。
/// - 断线自动重连；App 打开或回到前台时检测剪贴板中的邀请链接并直接加入。
class WatchTogetherService extends GetxService with WidgetsBindingObserver {
  static WatchTogetherService get to => Get.find<WatchTogetherService>();

  static const _bannerTagPrefix = 'watch_together_banner_';
  static const _followCountdown = 3;
  static const _hostReportTicks = 2;
  static const _pingTicks = 15;
  static const _playingThreshold = 1000;
  static const _pausedThreshold = 100;
  static const _minCorrectionInterval = 1000;

  final connState = WtConnState.idle.obs;
  final roomId = Rxn<String>();
  final role = Rxn<WtRole>();
  final members = <WtMember>[].obs;
  final hostAway = false.obs;
  final hostState = Rxn<WtVideoState>();
  final selfId = ''.obs;
  final joining = false.obs;

  /// 房主自己是否正在视频中（决定「发起同步」是否可用）
  final hostInVideo = false.obs;

  /// 成员正在看与房主不同的视频且房间有房主（决定「请求房主观看」是否可用）
  final canRequest = false.obs;

  /// 房间共享的待看播放列表
  final playlist = <WtPlaylistItem>[].obs;

  /// 自己播放器当前的视频（bvid:cid），不在普通视频中时为 null
  final currentVideo = Rxn<String>();

  bool get inRoom => roomId.value != null;
  bool get isHost => role.value == WtRole.host;

  String? _server;
  String _room = '';
  String _password = '';

  IOWebSocketChannel? _channel;
  StreamSubscription? _subscription;
  bool _active = false;
  bool _connecting = false;
  bool _joined = false;
  int _retry = 0;
  Timer? _reconnectTimer;
  Completer<String?>? _joinCompleter;
  bool _showInviteAfterJoin = false;

  Timer? _ticker;
  int _tick = 0;
  Timer? _eventDebounce;

  int _clockOffset = 0;
  int _bestRtt = 1 << 30;

  int _lastCorrection = 0;
  WtMemberStatus? _reportedStatus;

  /// 成员最近一次跟随的房主视频（bvid:cid）。房主换视频时，若成员还停在这个视频上，
  /// 说明他刚才是跟随者，应倒计时自动跟过去
  String? _followedVideoKey;

  String? _bannerTag;
  int _bannerSeq = 0;
  String? _reportedVideoKey;
  bool _reportedOnce = false;

  final Map<String, VideoDetailData> _detailCache = {};
  bool _checkingClipboard = false;

  late final String clientId = _loadClientId();

  static String _loadClientId() {
    final box = GStorage.setting;
    String? id = box.get(SettingBoxKey.watchTogetherClientId);
    if (id == null || id.isEmpty) {
      id = const Uuid().v4();
      box.put(SettingBoxKey.watchTogetherClientId, id);
    }
    return id;
  }

  int get _now => DateTime.now().millisecondsSinceEpoch;
  int get _serverNow => _now + _clockOffset;

  WtInviteLink? get inviteLink => inRoom && _server != null
      ? WtInviteLink(server: _server!, room: roomId.value!, password: _password)
      : null;

  @override
  void onInit() {
    super.onInit();
    WidgetsBinding.instance.addObserver(this);
    PlPlayerController.onWatchTogetherEvent = _onPlayerEvent;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future.delayed(const Duration(seconds: 1), checkClipboard);
    });
  }

  @override
  void onClose() {
    WidgetsBinding.instance.removeObserver(this);
    PlPlayerController.onWatchTogetherEvent = null;
    _active = false;
    _cleanup();
    super.onClose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Android 切回前台的瞬间窗口可能尚未获得焦点，读不到剪贴板
      Future.delayed(const Duration(milliseconds: 500), checkClipboard);
      if (_active && _channel == null && !_connecting) {
        _reconnectTimer?.cancel();
        _connect();
      }
    }
  }

  // ---------------------------------------------------------------- 房间

  Future<bool> join({
    required String server,
    required String room,
    String password = '',
  }) async {
    if (joining.value) return false;
    if (inRoom || _active) leave(silent: true);

    _server = server;
    _room = room;
    _password = password;
    _active = true;
    _retry = 0;
    _reportedVideoKey = null;
    _reportedOnce = false;
    _showInviteAfterJoin = true;
    joining.value = true;
    final completer = _joinCompleter = Completer<String?>();
    unawaited(_connect());

    String? error;
    try {
      error = await completer.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () => '连接超时',
      );
    } finally {
      joining.value = false;
    }
    if (error != null) {
      _active = false;
      _cleanup();
      SmartDialog.showToast('加入失败：$error');
      return false;
    }
    return true;
  }

  Future<bool> joinByLink(WtInviteLink link) async {
    final ok = await join(
      server: link.server,
      room: link.room,
      password: link.password,
    );
    if (ok) SmartDialog.showToast('已加入一起看房间 ${link.room}');
    return ok;
  }

  void leave({bool silent = false}) {
    if (_joined) _send({'type': 'leave'});
    _active = false;
    _cleanup();
    if (!silent) SmartDialog.showToast('已退出房间');
  }

  void _cleanup() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _ticker?.cancel();
    _ticker = null;
    _eventDebounce?.cancel();
    _eventDebounce = null;
    _subscription?.cancel();
    _subscription = null;
    _channel?.sink.close();
    _channel = null;
    _connecting = false;
    _joined = false;
    final completer = _joinCompleter;
    _joinCompleter = null;
    if (completer != null && !completer.isCompleted) completer.complete('已取消');

    roomId.value = null;
    role.value = null;
    members.clear();
    hostAway.value = false;
    hostState.value = null;
    hostInVideo.value = false;
    canRequest.value = false;
    playlist.clear();
    currentVideo.value = null;
    selfId.value = '';
    connState.value = WtConnState.idle;
    _reportedStatus = null;
    _reportedVideoKey = null;
    _reportedOnce = false;
    _bestRtt = 1 << 30;
    if (_detailCache.length > 50) _detailCache.clear();
    _followedVideoKey = null;
    _dismissBanner();
  }

  /// 房主：通知所有不在当前视频的成员
  void inviteMembers() {
    if (!isHost || !_joined) return;
    if (_localVideo(PlPlayerController.instance) == null) {
      SmartDialog.showToast('当前不在视频中');
      return;
    }
    _reportState();
    _send({'type': 'invite', 'auto': false});
    SmartDialog.showToast('已通知成员');
  }

  /// 成员：请求房主观看自己当前的视频（带上当前进度）
  Future<void> requestHost() async {
    if (isHost || !_joined) return;
    final local = _localVideo(PlPlayerController.instance);
    if (local == null) {
      SmartDialog.showToast('当前不在视频中');
      return;
    }
    // 带上标题，房主才知道请求的是什么视频
    await _ensureDetail(local.bvid).timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    final p = PlPlayerController.instance;
    final current = _localVideo(p);
    if (!_joined || current == null) return;
    _send({
      'type': 'request',
      'state': _stateJson(_buildState(p!, current)),
    });
  }

  /// 成员：回到房主的视频与进度；已在同一视频时强制校准
  void syncToHost() {
    final s = hostState.value;
    if (s == null) {
      SmartDialog.showToast(hostAway.value ? '房主暂时断线' : '房主不在视频中');
      return;
    }
    final local = _localVideo(PlPlayerController.instance);
    if (local != null && s.isSameVideo(local.bvid, local.cid)) {
      _calibrate(force: true);
      SmartDialog.showToast('已同步到房主进度');
      return;
    }
    unawaited(
      _openVideo(s.bvid, s.cid, s.title, s.targetPosition(_serverNow)),
    );
  }

  /// 把自己正在看的视频加入房间播放列表（房主和成员均可）
  Future<void> addCurrentToPlaylist() async {
    if (!_joined) return;
    final local = _localVideo(PlPlayerController.instance);
    if (local == null) {
      SmartDialog.showToast('当前不在视频中');
      return;
    }
    await _ensureDetail(local.bvid).timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    final p = PlPlayerController.instance;
    final current = _localVideo(p);
    if (!_joined || current == null) return;
    _send({
      'type': 'playlistAdd',
      'state': _stateJson(_buildState(p!, current)),
    });
  }

  void removeFromPlaylist(String id) {
    if (_joined) _send({'type': 'playlistRemove', 'id': id});
  }

  /// 房主：从播放列表跳到该视频（从头播放），并将其移出列表。
  /// 换视频后由常规逻辑自动邀请成员
  void playFromPlaylist(WtPlaylistItem item) {
    if (!isHost || !_joined) return;
    removeFromPlaylist(item.id);
    final local = _localVideo(PlPlayerController.instance);
    if (local != null && item.isSameVideo(local.bvid, local.cid)) {
      unawaited(PlPlayerController.instance!.seekTo(Duration.zero));
      return;
    }
    unawaited(_openVideo(item.bvid, item.cid, item.title, 0));
  }

  /// 打开另一个视频页。全屏是共享播放器上的状态，先退出再跳转，避免新页面继承异常的全屏状态。
  /// [progress] 为 0 时从头播放（不走历史进度）
  Future<void> _openVideo(
    String bvid,
    int cid,
    String title,
    int progress,
  ) async {
    final p = PlPlayerController.instance;
    if (p != null && p.isFullScreen.value) {
      await p.triggerFullScreen(status: false);
    }
    PageUtils.toVideoPage(
      bvid: bvid,
      cid: cid,
      title: title.isEmpty ? null : title,
      progress: progress,
    );
  }

  // ---------------------------------------------------------------- 连接

  Future<void> _connect() async {
    if (!_active || _connecting || _channel != null || _server == null) return;
    _connecting = true;
    connState.value = _joinCompleter != null
        ? WtConnState.connecting
        : WtConnState.reconnecting;
    IOWebSocketChannel? channel;
    try {
      channel = IOWebSocketChannel.connect(
        wsEndpoint(_server!),
        pingInterval: const Duration(seconds: 20),
        connectTimeout: const Duration(seconds: 10),
      );
      await channel.ready;
    } catch (_) {
      _connecting = false;
      unawaited(channel?.sink.close());
      _onDisconnected();
      return;
    }
    _connecting = false;
    if (!_active) {
      unawaited(channel.sink.close());
      return;
    }
    _channel = channel;
    _joined = false;
    _subscription = channel.stream.listen(
      _onMessage,
      onDone: _onDisconnected,
      onError: (_) => _onDisconnected(),
      cancelOnError: true,
    );
    _sendPing();
    final info = Pref.userInfoCache;
    final uname = info?.uname;
    _send({
      'type': 'join',
      'room': _room,
      'password': _password,
      'clientId': clientId,
      'name': uname != null && uname.isNotEmpty
          ? uname
          : '游客${clientId.substring(0, 4)}',
      'face': info?.face ?? '',
    });
  }

  void _onDisconnected() {
    _subscription?.cancel();
    _subscription = null;
    _channel = null;
    _joined = false;
    _ticker?.cancel();
    _ticker = null;
    if (!_active) return;

    // 首次加入就连不上，直接判定失败，不进入重连
    final completer = _joinCompleter;
    if (completer != null) {
      _joinCompleter = null;
      if (!completer.isCompleted) completer.complete('无法连接服务器');
      return;
    }

    connState.value = WtConnState.reconnecting;
    _reconnectTimer?.cancel();
    final delay = Duration(seconds: min(1 << min(_retry, 4), 10));
    _retry++;
    _reconnectTimer = Timer(delay, _connect);
  }

  void _send(Map<String, dynamic> msg) {
    try {
      _channel?.sink.add(jsonEncode(msg));
    } catch (_) {}
  }

  void _sendPing() => _send({'type': 'ping', 't': _now});

  void _onMessage(dynamic data) {
    final Map msg;
    try {
      final decoded = jsonDecode(data as String);
      if (decoded is! Map) return;
      msg = decoded;
    } catch (_) {
      return;
    }
    switch (msg['type']) {
      case 'pong':
        _onPong(msg);
      case 'joined':
        _onJoined(msg);
      case 'members':
        _onMembers(msg);
        _updateMemberStatus();
      case 'state':
        if (isHost) return;
        hostState.value = WtVideoState.fromJson(msg['state']);
        _calibrate();
        _updateMemberStatus();
      case 'invite':
        if (isHost) return;
        final s = WtVideoState.fromJson(msg['state']);
        if (s != null) {
          hostState.value = s;
          _maybeShowInvite(s, auto: msg['auto'] == true);
        }
      case 'request':
        if (isHost) _showRequest(msg);
      case 'playlist':
        _onPlaylist(msg);
      case 'playlistAdded':
        SmartDialog.showToast('已加入播放列表');
      case 'requestSent':
        SmartDialog.showToast('已向房主发送请求');
      case 'error':
        _onError(msg);
    }
  }

  void _onPong(Map msg) {
    final t = (msg['t'] as num?)?.toInt();
    final serverTime = (msg['serverTime'] as num?)?.toInt();
    if (t == null || serverTime == null) return;
    final now = _now;
    final rtt = now - t;
    if (rtt < 0) return;
    // 优先采用往返时间更短的样本；旧的最优值逐步放宽，以适应网络变化
    if (rtt <= _bestRtt + 50) {
      _bestRtt = rtt;
      _clockOffset = serverTime - (t + rtt ~/ 2);
    } else {
      _bestRtt += 20;
    }
  }

  void _onJoined(Map msg) {
    final isFirstJoin = _joinCompleter != null;
    _joined = true;
    _retry = 0;
    roomId.value = msg['room'] as String? ?? _room;
    role.value = msg['role'] == 'host' ? WtRole.host : WtRole.member;
    selfId.value = msg['selfId'] as String? ?? '';
    final serverTime = (msg['serverTime'] as num?)?.toInt();
    if (serverTime != null && _bestRtt == 1 << 30) {
      _clockOffset = serverTime - _now;
    }
    hostState.value = WtVideoState.fromJson(msg['state']);
    _onMembers(msg);
    _onPlaylist(msg);
    _updateCurrentVideo();
    connState.value = WtConnState.connected;
    _reportedStatus = null;
    _lastCorrection = 0;
    _startTicker();

    final completer = _joinCompleter;
    _joinCompleter = null;
    if (completer != null && !completer.isCompleted) completer.complete(null);

    if (isHost) {
      // 首次加入时视为「换到了当前视频」，房主在视频中就会自动邀请成员
      if (isFirstJoin) _reportedVideoKey = null;
      _reportedOnce = false;
      _reportState();
    } else {
      final s = hostState.value;
      if (isFirstJoin && _showInviteAfterJoin && s != null) {
        _maybeShowInvite(s);
      }
      _calibrate();
      _updateMemberStatus();
    }
  }

  void _onPlaylist(Map msg) {
    final list = msg['playlist'];
    if (list is! List) return;
    playlist.value = [
      for (final e in list) ?WtPlaylistItem.fromJson(e),
    ];
  }

  void _onMembers(Map msg) {
    final list = msg['members'];
    if (list is List) {
      members.value = [
        for (final e in list)
          if (e is Map) WtMember.fromJson(e),
      ];
    }
    hostAway.value = msg['hostAway'] == true;
  }

  void _onError(Map msg) {
    final message = msg['message'] as String? ?? '未知错误';
    final completer = _joinCompleter;
    if (completer != null && !completer.isCompleted) {
      _joinCompleter = null;
      completer.complete(message);
      return;
    }
    if (!_joined && _active) {
      // 重连后重新加入失败（例如房间已解散并被他人以其他密码重建）
      SmartDialog.showToast('一起看：$message，已退出房间');
      leave(silent: true);
      return;
    }
    SmartDialog.showToast('一起看：$message');
  }

  // ---------------------------------------------------------------- 定时任务

  void _startTicker() {
    _ticker?.cancel();
    _tick = 0;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
  }

  void _onTick() {
    if (!_joined) return;
    _tick++;
    if (_tick % _pingTicks == 0) _sendPing();
    _updateCurrentVideo();
    if (isHost) {
      if (_tick % _hostReportTicks == 0) _reportState();
    } else {
      _calibrate();
      _updateMemberStatus();
    }
  }

  void _onPlayerEvent() {
    if (!_joined) return;
    _eventDebounce?.cancel();
    _eventDebounce = Timer(const Duration(milliseconds: 200), () {
      _updateCurrentVideo();
      if (isHost) {
        _reportState();
      } else {
        _updateMemberStatus();
      }
    });
  }

  void _updateCurrentVideo() {
    final local = _localVideo(PlPlayerController.instance);
    currentVideo.value = local == null ? null : '${local.bvid}:${local.cid}';
  }

  _LocalVideo? _localVideo(PlPlayerController? p) {
    if (p == null ||
        p.isLive ||
        p.videoType != VideoType.ugc ||
        p.dataStatus.value != DataStatus.loaded) {
      return null;
    }
    final bvid = p.currentBvid;
    final cid = p.cid;
    if (bvid == null || cid == null) return null;
    return (bvid: bvid, cid: cid);
  }

  // ---------------------------------------------------------------- 房主

  void _reportState() {
    if (!isHost || !_joined) return;
    final p = PlPlayerController.instance;
    // 换清晰度、换 P 等会短暂进入加载状态，此时沿用上一次上报，
    // 避免被当成「离开视频→切换视频」而重复邀请成员
    if (p != null &&
        !p.isLive &&
        (p.dataStatus.value == DataStatus.loading ||
            p.dataStatus.value == DataStatus.none)) {
      return;
    }
    final local = _localVideo(p);
    hostInVideo.value = local != null;
    if (local == null) {
      if (_reportedVideoKey != null || !_reportedOnce) {
        _reportedVideoKey = null;
        _reportedOnce = true;
        hostState.value = null;
        _send({'type': 'state', 'state': null});
      }
      return;
    }
    final key = '${local.bvid}:${local.cid}';
    final switched = key != _reportedVideoKey;
    _reportedVideoKey = key;
    _reportedOnce = true;
    _sendState(p!, local);
    if (switched) unawaited(_inviteWhenTitleReady(key, local.bvid));
  }

  WtVideoState _buildState(PlPlayerController p, _LocalVideo local) =>
      WtVideoState(
        bvid: local.bvid,
        cid: local.cid,
        title: _titleOf(local.bvid, local.cid),
        position: p.positionInMilliseconds,
        duration: p.durationInMilliseconds,
        speed: p.playbackSpeed,
        paused: !p.playerStatus.isPlaying,
        at: _serverNow,
      );

  Map<String, dynamic> _stateJson(WtVideoState state) => {
    'bvid': state.bvid,
    'cid': state.cid,
    'title': state.title,
    'position': state.position,
    'duration': state.duration,
    'speed': state.speed,
    'paused': state.paused,
  };

  void _sendState(PlPlayerController p, _LocalVideo local) {
    final state = _buildState(p, local);
    hostState.value = state;
    _send({'type': 'state', 'state': _stateJson(state)});
  }

  /// 房主：收到成员的观看请求
  void _showRequest(Map msg) {
    final s = WtVideoState.fromJson(msg['state']);
    if (s == null) return;
    final from = msg['from'];
    final name = from is Map ? from['name'] as String? ?? '成员' : '成员';
    _showBanner(
      message:
          '$name 请求一起看《${s.displayTitle}》'
          ' · ${DurationUtils.formatDuration(s.position ~/ 1000)}',
      onConfirm: () => _acceptRequest(s),
    );
  }

  /// 房主接受请求：从对方此刻的进度开始看。房主换到该视频后会自动邀请成员，
  /// 已在该视频中的成员（包括请求者）按常规规则跟随房主
  void _acceptRequest(WtVideoState s) {
    final target = s.targetPosition(_serverNow);
    final p = PlPlayerController.instance;
    final local = _localVideo(p);
    if (local != null && s.isSameVideo(local.bvid, local.cid)) {
      unawaited(p!.seekTo(Duration(milliseconds: target)));
      return;
    }
    unawaited(_openVideo(s.bvid, s.cid, s.title, target));
  }

  /// 换视频后等标题加载出来（最多 2 秒）再邀请，让成员看到视频名
  Future<void> _inviteWhenTitleReady(String key, String bvid) async {
    await _ensureDetail(bvid).timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    if (!isHost || !_joined || _reportedVideoKey != key) return;
    final p = PlPlayerController.instance;
    final local = _localVideo(p);
    if (local == null) return;
    _sendState(p!, local);
    _send({'type': 'invite', 'auto': true});
  }

  Future<void> _ensureDetail(String bvid) async {
    if (_detailCache.containsKey(bvid)) return;
    try {
      final res = await VideoHttp.videoIntro(bvid: bvid);
      final data = res.dataOrNull;
      if (data != null) _detailCache[bvid] = data;
    } catch (_) {}
  }

  String _titleOf(String bvid, int cid) {
    final detail = _detailCache[bvid];
    if (detail == null) return '';
    final title = detail.title ?? '';
    final pages = detail.pages;
    if (pages != null && pages.length > 1) {
      for (final page in pages) {
        if (page.cid == cid) {
          return '$title P${page.page ?? ''} ${page.part ?? ''}'.trim();
        }
      }
    }
    return title;
  }

  // ---------------------------------------------------------------- 成员

  void _calibrate({bool force = false}) {
    if (isHost || !_joined) return;
    final s = hostState.value;
    if (s == null) return;
    final p = PlPlayerController.instance;
    final local = _localVideo(p);
    if (p == null || local == null || !s.isSameVideo(local.bvid, local.cid)) {
      return;
    }
    final now = _now;
    if (!force && now - _lastCorrection < _minCorrectionInterval) return;

    var acted = false;
    if ((p.playbackSpeed - s.speed).abs() > 0.01) {
      unawaited(p.setPlaybackSpeed(s.speed));
      acted = true;
    }
    final playing = p.playerStatus.isPlaying;
    if (s.paused && playing) {
      unawaited(p.pause());
      acted = true;
    } else if (!s.paused && !playing) {
      unawaited(p.play());
      acted = true;
    }
    final target = s.targetPosition(_serverNow);
    final diff = (p.positionInMilliseconds - target).abs();
    final threshold = s.paused ? _pausedThreshold : _playingThreshold;
    if (force || (diff > threshold && !p.isBuffering.value)) {
      unawaited(p.seekTo(Duration(milliseconds: target)));
      acted = true;
    }
    if (acted) _lastCorrection = now;
  }

  void _updateMemberStatus() {
    if (isHost || !_joined) return;
    final s = hostState.value;
    final p = PlPlayerController.instance;
    final local = _localVideo(p);
    canRequest.value =
        local != null &&
        (s == null || !s.isSameVideo(local.bvid, local.cid)) &&
        members.any((e) => e.isHost);
    final WtMemberStatus status;
    if (s != null && local != null && s.isSameVideo(local.bvid, local.cid)) {
      _followedVideoKey = '${local.bvid}:${local.cid}';
      status = p!.isBuffering.value
          ? WtMemberStatus.buffering
          : WtMemberStatus.following;
    } else {
      status = WtMemberStatus.away;
    }
    if (status != _reportedStatus) {
      _reportedStatus = status;
      _send({'type': 'status', 'status': status.name});
    }
  }

  /// [auto] 为 true 表示房主换视频触发的自动邀请：刚才在跟随的成员倒计时自动跟过去；
  /// 暂离的成员和「发起同步」的手动邀请只显示普通横幅
  void _maybeShowInvite(WtVideoState s, {bool auto = false}) {
    final local = _localVideo(PlPlayerController.instance);
    if (local != null && s.isSameVideo(local.bvid, local.cid)) return;
    final wasFollowing =
        auto &&
        local != null &&
        _followedVideoKey == '${local.bvid}:${local.cid}';
    // 只生效一次：取消跟随后留在原视频上的成员，房主再换视频时不应再倒计时
    _followedVideoKey = null;
    if (wasFollowing) {
      _showBanner(
        message: '房主切换到《${s.displayTitle}》',
        countdown: _followCountdown,
        onConfirm: syncToHost,
      );
    } else {
      _showBanner(
        message: '房主邀请你一起看《${s.displayTitle}》',
        onConfirm: syncToHost,
      );
    }
  }

  /// 顶部非模态横幅，同一时间只保留一条；每条用独立 tag，
  /// 避免旧横幅的定时器误关新横幅
  void _showBanner({
    required String message,
    required VoidCallback onConfirm,
    int? countdown,
  }) {
    _dismissBanner();
    final tag = _bannerTag = '$_bannerTagPrefix${_bannerSeq++}';
    void close() {
      if (_bannerTag == tag) _bannerTag = null;
      SmartDialog.dismiss(tag: tag);
    }

    SmartDialog.show(
      tag: tag,
      alignment: Alignment.topCenter,
      usePenetrate: true,
      clickMaskDismiss: false,
      maskColor: Colors.transparent,
      bindPage: false,
      backType: SmartBackType.ignore,
      animationType: SmartAnimationType.centerFade_otherSlide,
      builder: (_) => WatchTogetherBanner(
        message: message,
        countdown: countdown,
        onConfirm: () {
          close();
          onConfirm();
        },
        onClose: close,
      ),
    );
  }

  void _dismissBanner() {
    final tag = _bannerTag;
    _bannerTag = null;
    if (tag != null) SmartDialog.dismiss(tag: tag);
  }

  // ---------------------------------------------------------------- 剪贴板

  /// 检测剪贴板中的邀请链接并直接加入；同一链接只自动处理一次
  Future<void> checkClipboard() async {
    // iOS 16+ 每次读取剪贴板都会弹出「允许粘贴」确认，不做自动检测
    if (Platform.isIOS) return;
    if (_checkingClipboard || joining.value) return;
    _checkingClipboard = true;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final link = WtInviteLink.tryParse(data?.text);
      if (link == null) return;
      final uri = link.toUri();
      final box = GStorage.setting;
      if (box.get(SettingBoxKey.watchTogetherHandledLink) == uri) return;
      await box.put(SettingBoxKey.watchTogetherHandledLink, uri);
      if (inRoom && roomId.value == link.room && _server == link.server) {
        return;
      }
      await joinByLink(link);
    } catch (_) {
    } finally {
      _checkingClipboard = false;
    }
  }

  /// 面板「粘贴邀请链接」：手动触发，不受「只处理一次」限制
  Future<void> joinFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final link = WtInviteLink.tryParse(data?.text);
    if (link == null) {
      SmartDialog.showToast('剪贴板中没有邀请链接');
      return;
    }
    await GStorage.setting.put(
      SettingBoxKey.watchTogetherHandledLink,
      link.toUri(),
    );
    await joinByLink(link);
  }

  // ---------------------------------------------------------------- 测试连接

  /// 测试服务器连通性，成功返回耗时描述，失败抛出异常
  static Future<String> testConnection(String server) async {
    final stopwatch = Stopwatch()..start();
    IOWebSocketChannel? channel;
    try {
      channel = IOWebSocketChannel.connect(
        wsEndpoint(server),
        connectTimeout: const Duration(seconds: 8),
      );
      await channel.ready;
      channel.sink.add(jsonEncode({'type': 'ping', 't': 0}));
      await channel.stream
          .firstWhere((e) {
            try {
              final msg = jsonDecode(e as String);
              return msg is Map && msg['type'] == 'pong';
            } catch (_) {
              return false;
            }
          })
          .timeout(const Duration(seconds: 5));
      return '连接成功，耗时 ${stopwatch.elapsedMilliseconds}ms';
    } finally {
      unawaited(channel?.sink.close());
    }
  }
}
