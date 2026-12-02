import 'package:PiliPlus/services/watch_together/models.dart';
import 'package:PiliPlus/services/watch_together/watch_together_service.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 「我的 → 一起看」：配置一起看服务器地址
Future<void> showWatchTogetherServerDialog(BuildContext context) => showDialog(
  context: context,
  builder: (_) => const _ServerDialog(),
);

class _ServerDialog extends StatefulWidget {
  const _ServerDialog();

  @override
  State<_ServerDialog> createState() => _ServerDialogState();
}

class _ServerDialogState extends State<_ServerDialog> {
  late final _controller = TextEditingController(
    text: Pref.watchTogetherServer,
  );
  bool _testing = false;
  String? _result;
  bool _success = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String? _normalized() {
    final server = normalizeServer(_controller.text);
    if (server == null) {
      setState(() {
        _result = '地址无效，示例：wss://watch.example.com';
        _success = false;
      });
    }
    return server;
  }

  Future<void> _test() async {
    final server = _normalized();
    if (server == null) return;
    _controller.text = server;
    setState(() {
      _testing = true;
      _result = null;
    });
    String result;
    bool success;
    try {
      result = await WatchTogetherService.testConnection(server);
      success = true;
    } catch (e) {
      var message = e.toString();
      if (message.length > 120) message = '${message.substring(0, 120)}…';
      result = '连接失败：$message';
      success = false;
    }
    if (!mounted) return;
    setState(() {
      _testing = false;
      _result = result;
      _success = success;
    });
  }

  void _save() {
    final box = GStorage.setting;
    if (_controller.text.trim().isEmpty) {
      box.delete(SettingBoxKey.watchTogetherServer);
      SmartDialog.showToast('已清除服务器地址');
      Navigator.pop(context);
      return;
    }
    final server = _normalized();
    if (server == null) return;
    box.put(SettingBoxKey.watchTogetherServer, server);
    SmartDialog.showToast('已保存');
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('一起看服务器'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: '服务器地址',
              hintText: 'wss://watch.example.com',
            ),
            onSubmitted: (_) => _save(),
          ),
          const SizedBox(height: 8),
          Text(
            '省略协议时默认使用 wss://。服务端可自行部署，见项目仓库 server 目录',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.outline,
            ),
          ),
          if (_result != null) ...[
            const SizedBox(height: 8),
            Text(
              _result!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: _success
                    ? theme.colorScheme.primary
                    : theme.colorScheme.error,
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _testing ? null : _test,
          child: Text(_testing ? '测试中…' : '测试连接'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(onPressed: _save, child: const Text('保存')),
      ],
    );
  }
}
