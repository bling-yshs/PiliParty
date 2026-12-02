import 'dart:math' show max;

import 'package:PiliPlus/common/widgets/image/network_img_layer.dart';
import 'package:PiliPlus/models/common/image_type.dart';
import 'package:PiliPlus/services/watch_together/models.dart';
import 'package:PiliPlus/services/watch_together/watch_together_service.dart';
import 'package:PiliPlus/utils/duration_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:flutter/services.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 视频页「一起看」底部面板：未进房时加入，进房后显示房间、成员与同步操作
class WatchTogetherPanel extends StatefulWidget {
  const WatchTogetherPanel({super.key});

  @override
  State<WatchTogetherPanel> createState() => _WatchTogetherPanelState();
}

class _WatchTogetherPanelState extends State<WatchTogetherPanel> {
  final _service = WatchTogetherService.to;
  final _roomCtr = TextEditingController();
  final _passwordCtr = TextEditingController();

  @override
  void dispose() {
    _roomCtr.dispose();
    _passwordCtr.dispose();
    super.dispose();
  }

  Future<void> _join() async {
    final server = Pref.watchTogetherServer;
    if (server.isEmpty) {
      SmartDialog.showToast('请先在「我的 → 一起看」中配置服务器');
      return;
    }
    final room = _roomCtr.text.trim();
    if (!WtInviteLink.roomPattern.hasMatch(room)) {
      SmartDialog.showToast('房间号为 1-6 位英文或数字');
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    await _service.join(
      server: server,
      room: room,
      password: _passwordCtr.text,
    );
  }

  void _copyInvite() {
    final link = _service.inviteLink;
    if (link == null) return;
    // 自己复制的链接不应在回到 App 时又被自动加入
    GStorage.setting.put(SettingBoxKey.watchTogetherHandledLink, link.toUri());
    Utils.copyText(link.toShareText(), toastText: '邀请链接已复制');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 面板紧贴屏幕底部，内容自行避开键盘和底部手势条
    final bottom = max(
      MediaQuery.viewInsetsOf(context).bottom,
      MediaQuery.viewPaddingOf(context).bottom,
    );
    return SingleChildScrollView(
      padding: EdgeInsets.only(bottom: bottom + 16),
      child: Obx(
        () => _service.inRoom ? _buildRoom(theme) : _buildJoin(theme),
      ),
    );
  }

  Widget _buildJoin(ThemeData theme) {
    final server = Pref.watchTogetherServer;
    final joining = _service.joining.value;
    final hintStyle = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.outline,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('一起看', style: theme.textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            server.isEmpty ? '未配置服务器，请先在「我的 → 一起看」中设置' : '服务器：$server',
            style: hintStyle,
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _roomCtr,
            maxLength: 6,
            enabled: !joining,
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9]')),
            ],
            decoration: const InputDecoration(
              labelText: '房间号',
              hintText: '1-6 位英文或数字，区分大小写',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _passwordCtr,
            maxLength: 32,
            enabled: !joining,
            decoration: const InputDecoration(
              labelText: '密码（可选）',
              hintText: '新建房间时设定，加入时需与房主一致',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (_) => _join(),
          ),
          Text(
            '房间不存在时会自动创建并成为房主；房间已有房主时以成员身份加入',
            style: hintStyle,
          ),
          const SizedBox(height: 16),
          Row(
            spacing: 12,
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: joining ? null : _service.joinFromClipboard,
                  icon: const Icon(Icons.content_paste, size: 18),
                  label: const Text('粘贴邀请链接'),
                ),
              ),
              Expanded(
                child: FilledButton(
                  onPressed: joining ? null : _join,
                  child: joining
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('加入房间'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRoom(ThemeData theme) {
    final colorScheme = theme.colorScheme;
    final isHost = _service.isHost;
    final members = _service.members;
    final selfId = _service.selfId.value;
    final hintStyle = theme.textTheme.bodyMedium?.copyWith(
      color: colorScheme.outline,
    );
    final connText = switch (_service.connState.value) {
      WtConnState.connecting => '连接中…',
      WtConnState.reconnecting => '连接断开，重连中…',
      _ => null,
    };

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            spacing: 8,
            children: [
              Text(
                '房间 ${_service.roomId.value}',
                style: theme.textTheme.titleMedium,
              ),
              _badge(theme, isHost ? '房主' : '成员', highlight: isHost),
              const Spacer(),
              if (connText != null)
                Text(
                  connText,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colorScheme.error,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: isHost
              ? _buildHostActions(theme, hintStyle)
              : _buildMemberActions(theme, hintStyle),
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            spacing: 12,
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _copyInvite,
                  icon: const Icon(Icons.link, size: 18),
                  label: const Text('复制邀请链接'),
                ),
              ),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: colorScheme.error,
                  ),
                  onPressed: _service.leave,
                  icon: const Icon(Icons.logout, size: 18),
                  label: const Text('退出房间'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        _buildPlaylist(theme, hintStyle),
        const SizedBox(height: 16),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            '成员（${members.length}）',
            style: theme.textTheme.titleSmall,
          ),
        ),
        const SizedBox(height: 4),
        for (final member in members)
          ListTile(
            dense: true,
            leading: NetworkImgLayer(
              src: member.face,
              width: 34,
              height: 34,
              type: ImageType.avatar,
            ),
            title: Text(
              member.id == selfId ? '${member.name}（我）' : member.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: member.isHost
                ? _badge(theme, '房主', highlight: true)
                : Text(
                    member.status.label,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: member.status == WtMemberStatus.following
                          ? colorScheme.primary
                          : colorScheme.outline,
                    ),
                  ),
          ),
      ],
    );
  }

  Widget _buildPlaylist(ThemeData theme, TextStyle? hintStyle) {
    final items = _service.playlist;
    final current = _service.currentVideo.value;
    final isHost = _service.isHost;
    final inList =
        current != null && items.any((e) => '${e.bvid}:${e.cid}' == current);
    final String? hint;
    if (items.isEmpty) {
      hint = isHost ? '暂无视频，成员可以把正在看的视频加进来' : '暂无视频，把正在看的视频加进来，等房主播放';
    } else {
      hint = isHost ? '点击视频即可切换过去从头播放，并从列表移除' : null;
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 16, right: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '播放列表（${items.length}）',
                  style: theme.textTheme.titleSmall,
                ),
              ),
              TextButton.icon(
                onPressed: current == null || inList
                    ? null
                    : _service.addCurrentToPlaylist,
                icon: const Icon(Icons.playlist_add, size: 18),
                label: Text(inList ? '已在列表中' : '加入当前视频'),
              ),
            ],
          ),
        ),
        if (hint != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(hint, style: hintStyle),
          ),
        for (final item in items)
          ListTile(
            dense: true,
            onTap: isHost
                ? () {
                    Navigator.pop(context);
                    _service.playFromPlaylist(item);
                  }
                : null,
            leading: const Icon(Icons.play_circle_outline),
            title: Text(
              item.displayTitle,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              [
                '${item.addedBy} 添加',
                if (item.duration > 0)
                  DurationUtils.formatDuration(item.duration ~/ 1000),
              ].join(' · '),
            ),
            trailing: isHost || item.mine
                ? IconButton(
                    tooltip: '移除',
                    iconSize: 20,
                    onPressed: () => _service.removeFromPlaylist(item.id),
                    icon: const Icon(Icons.close),
                  )
                : null,
          ),
      ],
    );
  }

  Widget _buildHostActions(ThemeData theme, TextStyle? hintStyle) {
    final inVideo = _service.hostInVideo.value;
    final state = _service.hostState.value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Text(
          inVideo && state != null
              ? '正在看《${state.displayTitle}》，与你在同一视频的成员会跟随你的进度'
              : '你当前不在视频中，成员不会被校准',
          style: hintStyle,
        ),
        FilledButton.icon(
          onPressed: inVideo ? _service.inviteMembers : null,
          icon: const Icon(Icons.campaign_outlined, size: 18),
          label: const Text('发起同步'),
        ),
      ],
    );
  }

  Widget _buildMemberActions(ThemeData theme, TextStyle? hintStyle) {
    final state = _service.hostState.value;
    final hasHost = _service.members.any((e) => e.isHost);
    final String text;
    if (state != null) {
      text = '房主正在看《${state.displayTitle}》';
    } else if (_service.hostAway.value) {
      text = '房主暂时断线，等待重连…';
    } else if (!hasHost) {
      text = '房间暂无房主';
    } else {
      text = '房主不在视频中';
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Text(text, style: hintStyle),
        FilledButton.icon(
          onPressed: state == null
              ? null
              : () {
                  Navigator.pop(context);
                  _service.syncToHost();
                },
          icon: const Icon(Icons.sync, size: 18),
          label: const Text('返回同步'),
        ),
        OutlinedButton.icon(
          onPressed: _service.canRequest.value ? _service.requestHost : null,
          icon: const Icon(Icons.send_outlined, size: 18),
          label: const Text('请求房主观看当前视频'),
        ),
      ],
    );
  }

  Widget _badge(ThemeData theme, String text, {bool highlight = false}) {
    final colorScheme = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: highlight
            ? colorScheme.primaryContainer
            : colorScheme.surfaceContainerHighest,
        borderRadius: const BorderRadius.all(Radius.circular(6)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          text,
          style: theme.textTheme.labelSmall?.copyWith(
            color: highlight
                ? colorScheme.onPrimaryContainer
                : colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}
