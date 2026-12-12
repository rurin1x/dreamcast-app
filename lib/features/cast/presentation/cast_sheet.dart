import 'dart:async';
import 'dart:io';

import 'package:dream_cast/features/cast/application/cast_session_controller.dart';
import 'package:dream_cast/features/cast/data/cast_client.dart';
import 'package:dream_cast/features/cast/data/cast_discovery.dart';
import 'package:dream_cast/features/cast/domain/cast_target.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

Future<void> showCastSheet(
  BuildContext context, {
  required CastSessionController controller,
  required Uri source,
  required String title,
  Future<File?> Function()? prepareLocalFile,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
    builder: (context) => CastSheet(
      controller: controller,
      source: source,
      title: title,
      prepareLocalFile: prepareLocalFile,
    ),
  );
}

class CastSheet extends ConsumerStatefulWidget {
  const CastSheet({
    required this.controller,
    required this.source,
    required this.title,
    this.prepareLocalFile,
    super.key,
  });

  final CastSessionController controller;
  final Uri source;
  final String title;

  /// Builds the single glued file on demand. When it is present, the sheet
  /// offers to cast the episode as one MP4 instead of the HLS playlist.
  final Future<File?> Function()? prepareLocalFile;

  @override
  ConsumerState<CastSheet> createState() => _CastSheetState();
}

class _CastSheetState extends ConsumerState<CastSheet> {
  static const _discovery = CastDiscovery();

  List<CastTarget> _targets = const [];
  CastTarget? _selected;
  bool _discovering = true;
  String? _discoveryError;
  bool _singleFile = true;
  bool _preparing = false;

  bool get _localSource => widget.source.isScheme('file');

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onSessionChanged);
    unawaited(_discover());
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onSessionChanged);
    super.dispose();
  }

  void _onSessionChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _discover() async {
    setState(() {
      _discovering = true;
      _discoveryError = null;
    });
    try {
      final targets = await _discovery.discover();
      if (!mounted) return;
      setState(() {
        _targets = targets;
        _discovering = false;
        if (_selected == null && targets.isNotEmpty) {
          _selected = targets.first;
        }
        if (_selected != null && !targets.contains(_selected)) {
          _selected = targets.isEmpty ? null : targets.first;
        }
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _discovering = false;
        _discoveryError = 'Не удалось найти устройства: $error';
      });
    }
  }

  Future<void> _start() async {
    final target = _selected;
    if (target == null || _preparing) return;

    if (_localSource) {
      await widget.controller.startLocal(
        target: target,
        file: File.fromUri(widget.source),
        title: widget.title,
      );
      return;
    }

    if (_singleFile) {
      final prepare = widget.prepareLocalFile;
      if (prepare == null) return;
      setState(() => _preparing = true);
      try {
        final file = await prepare();
        if (!mounted || file == null) return;
        await widget.controller.startLocal(
          target: target,
          file: file,
          title: widget.title,
        );
      } finally {
        if (mounted) setState(() => _preparing = false);
      }
      return;
    }

    await widget.controller.start(
      target: target,
      source: widget.source,
      title: widget.title,
    );
  }

  Future<void> _stop() async {
    await widget.controller.stop();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final controller = widget.controller;
    final busy = controller.isBusy || _preparing;
    final casting = controller.isCasting;

    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        bottom: MediaQuery.viewInsetsOf(context).bottom + 20,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.cast, color: colors.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Трансляция на телевизор',
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              _localSource
                  ? 'Скачанная серия уже на телефоне — передадим её телевизору по Wi-Fi.'
                  : 'Телефон отправит видео по Wi-Fi. Приложение на телевизоре не нужно.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 18),
            if (casting || controller.isBusy)
              _SessionStatus(controller: controller)
            else ...[
              _buildDevices(theme),
              const SizedBox(height: 20),
              _NativeModeNote(colors: colors),
              if (!_localSource && widget.prepareLocalFile != null) ...[
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _singleFile,
                  onChanged: (value) => setState(() => _singleFile = value),
                  title: const Text('Одним файлом'),
                  subtitle: const Text(
                    'Сначала серия склеится в один MP4 на телефоне, затем '
                    'телевизор получит готовый файл — перемотка без буферизации.',
                  ),
                ),
              ],
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: _selected == null || busy ? null : _start,
                icon: _preparing
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.play_arrow),
                label: Text(_preparing ? 'Готовим файл…' : 'Транслировать'),
              ),
            ],
            if (controller.error != null) ...[
              const SizedBox(height: 14),
              _ErrorText(controller.error!),
            ],
            if (casting) ...[
              const SizedBox(height: 18),
              OutlinedButton.icon(
                onPressed: busy ? null : _stop,
                icon: const Icon(Icons.stop_circle_outlined),
                label: const Text('Остановить трансляцию'),
              ),
            ],
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Widget _buildDevices(ThemeData theme) {
    final colors = theme.colorScheme;
    if (_discovering) {
      return Row(
        children: [
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              'Ищем телевизоры в сети…',
              style: theme.textTheme.bodyMedium,
            ),
          ),
          TextButton(onPressed: null, child: const Text('Обновить')),
        ],
      );
    }
    if (_targets.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: colors.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.tv_off_outlined, color: colors.onSurfaceVariant),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Телевизор не найден',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed: _discover,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('Ещё раз'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Включите телевизор и убедитесь, что телефон и телевизор '
              'подключены к одной сети Wi-Fi.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            if (_discoveryError != null) ...[
              const SizedBox(height: 8),
              _ErrorText(_discoveryError!),
            ],
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Устройства',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: _discover,
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('Обновить'),
            ),
          ],
        ),
        for (final target in _targets)
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4),
            leading: Icon(
              Icons.tv,
              color: target == _selected ? colors.primary : colors.onSurface,
            ),
            title: Text(
              target.name,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              [target.model, target.host].whereType<String>().join(' · '),
            ),
            trailing: Icon(
              target == _selected
                  ? Icons.radio_button_checked
                  : Icons.radio_button_off,
              color: target == _selected
                  ? colors.primary
                  : colors.onSurfaceVariant,
            ),
            onTap: () => setState(() => _selected = target),
          ),
      ],
    );
  }
}

class _NativeModeNote extends StatelessWidget {
  const _NativeModeNote({required this.colors});

  final ColorScheme colors;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.bolt_outlined, color: colors.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'AV1 — без перекодирования',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(
                  'Поток передаётся как есть, телефон не перекодирует видео и '
                  'почти не расходует батарею. Нужен телевизор с поддержкой AV1.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SessionStatus extends StatelessWidget {
  const _SessionStatus({required this.controller});

  final CastSessionController controller;

  String _playerStateLabel(CastPlayerState state) => switch (state) {
    CastPlayerState.playing => 'играет',
    CastPlayerState.buffering => 'буферизация',
    CastPlayerState.paused => 'пауза',
    CastPlayerState.idle => 'ожидание',
    CastPlayerState.unknown => 'нет данных',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final name = controller.target?.name ?? 'телевизор';
    final status = switch (controller.phase) {
      CastPhase.connecting => 'Подключаемся к «$name»…',
      CastPhase.casting => switch (controller.playerState) {
        CastPlayerState.playing => 'Идёт трансляция на «$name»',
        CastPlayerState.buffering => 'Буферизация на «$name»…',
        CastPlayerState.paused => 'Пауза на «$name»',
        _ => 'Ждём, пока «$name» начнёт воспроизведение…',
      },
      CastPhase.failed => 'Не удалось начать трансляцию',
      CastPhase.idle => 'Трансляция остановлена',
    };
    final active =
        controller.phase == CastPhase.connecting ||
        controller.phase == CastPhase.casting;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 20,
                height: 20,
                child: active
                    ? const CircularProgressIndicator(strokeWidth: 2)
                    : Icon(Icons.error_outline, color: colors.error, size: 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  status,
                  style: theme.textTheme.bodyLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (controller.phase == CastPhase.casting) ...[
            const SizedBox(height: 10),
            Text(
              'Кодек: AV1 · ТВ: ${_playerStateLabel(controller.playerState)}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ErrorText extends StatelessWidget {
  const _ErrorText(this.message);

  final String message;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.error_outline, size: 18, color: colors.error),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            message,
            style: TextStyle(color: colors.error, fontSize: 13),
          ),
        ),
      ],
    );
  }
}
