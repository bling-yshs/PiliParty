import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// 一起看顶部横幅：非模态，不遮挡下方操作。
///
/// - 普通模式：按钮为「前往」，[autoCloseSeconds] 秒后自动关闭（视为忽略）。
/// - 倒计时模式（[countdown] 非空）：按钮为「取消」，倒计时结束自动执行 [onConfirm]。
///
/// 点击横幅正文等同于立即确认。
class WatchTogetherBanner extends StatefulWidget {
  const WatchTogetherBanner({
    super.key,
    required this.message,
    required this.onConfirm,
    required this.onClose,
    this.countdown,
    this.autoCloseSeconds = 8,
  });

  final String message;
  final VoidCallback onConfirm;
  final VoidCallback onClose;
  final int? countdown;
  final int autoCloseSeconds;

  @override
  State<WatchTogetherBanner> createState() => _WatchTogetherBannerState();
}

class _WatchTogetherBannerState extends State<WatchTogetherBanner> {
  Timer? _timer;
  late int _remaining = widget.countdown ?? 0;
  bool _done = false;

  bool get _isCountdown => widget.countdown != null;

  @override
  void initState() {
    super.initState();
    if (_isCountdown) {
      _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (_remaining <= 1) {
          timer.cancel();
          _confirm();
        } else {
          setState(() => _remaining--);
        }
      });
    } else {
      _timer = Timer(Duration(seconds: widget.autoCloseSeconds), _close);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _confirm() {
    if (_done) return;
    _done = true;
    _timer?.cancel();
    widget.onConfirm();
  }

  void _close() {
    if (_done) return;
    _done = true;
    _timer?.cancel();
    widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Material(
            color: colorScheme.surfaceContainerHigh,
            elevation: 3,
            shadowColor: colorScheme.shadow,
            clipBehavior: Clip.antiAlias,
            borderRadius: const BorderRadius.all(Radius.circular(16)),
            child: InkWell(
              onTap: _confirm,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 4, 6),
                child: Row(
                  children: [
                    Icon(Icons.groups_outlined, color: colorScheme.primary),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        _isCountdown
                            ? '${widget.message} · $_remaining 秒后跟随'
                            : widget.message,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                    TextButton(
                      onPressed: _isCountdown ? _close : _confirm,
                      child: Text(_isCountdown ? '取消' : '前往'),
                    ),
                    if (!_isCountdown)
                      IconButton(
                        tooltip: '关闭',
                        iconSize: 20,
                        onPressed: _close,
                        icon: const Icon(Icons.close),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
