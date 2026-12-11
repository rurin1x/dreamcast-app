import 'dart:async';

import 'package:dream_cast/app/bootstrap/dream_cast_app.dart';
import 'package:dream_cast/features/cast/application/cast_session_controller.dart';
import 'package:dream_cast/features/cast/data/cast_client.dart';
import 'package:dream_cast/features/cast/data/cast_discovery.dart';
import 'package:dream_cast/features/cast/data/cast_transcoder.dart';
import 'package:dream_cast/features/cast/domain/cast_target.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

Future<void> showCastSheet(
  BuildContext context, {
  required CastSessionController controller,
  required Uri source,
  required Map<String, String> headers,
  required String title,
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
      headers: headers,
      title: title,
    ),
  );
}

class CastSheet extends ConsumerStatefulWidget {
  const CastSheet({
    required this.controller,
    required this.source,
    required this.headers,
    required this.title,
    super.key,
  });

  final CastSessionController controller;
  final Uri source;
  final Map<String, String> headers;
  final String title;

  @override
  ConsumerState<CastSheet> createState() => _CastSheetState();
}

class _CastSheetState extends ConsumerState<CastSheet> {
  static const _discovery = CastDiscovery();
  static const _modeKey = 'cast.video_mode';

  List<CastTarget> _targets = const [];
  CastTarget? _selected;
  CastVideoMode _mode = CastVideoMode.hevc;
  bool _discovering = true;
  String? _discoveryError;

  @override
  void initState() {
    super.initState();
    _mode = _savedMode();
    widget.controller.addListener(_onSessionChanged);
    unawaited(_discover());
  }

  CastVideoMode _savedMode() {
    final saved = ref.read(sharedPreferencesProvider).getString(_modeKey);
    return switch (saved) {
      'av1' => CastVideoMode.passthroughAv1,
      'h264' => CastVideoMode.h264,
      _ => CastVideoMode.hevc,
    };
  }

  void _selectMode(CastVideoMode mode) {
    setState(() => _mode = mode);
    unawaited(
      ref
          .read(sharedPreferencesProvider)
          .setString(_modeKey, switch (mode) {
            CastVideoMode.passthroughAv1 => 'av1',
            CastVideoMode.hevc => 'hevc',
            CastVideoMode.h264 => 'h264',
          }),
    );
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
    if (target == null) return;
    await widget.controller.start(
      target: target,
      source: widget.source,
      headers: widget.headers,
      mode: _mode,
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
    final busy = controller.isBusy;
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
              'Телефон отправит видео по Wi-Fi. Приложение на телевизоре не нужно.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 18),
            if (casting || busy)
              _SessionStatus(controller: controller)
            else ...[
              _buildDevices(theme),
              const SizedBox(height: 20),
              Text(
                'Формат передачи',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 8),
              _ModeTile(
                selected: _mode == CastVideoMode.hevc,
                icon: Icons.hd_outlined,
                title: 'HEVC — перекодировать на телефоне',
                subtitle:
                    'Телефон декодирует AV1 и отправляет HEVC 1080p. '
                    'Работает на телевизорах без AV1, но расходует батарею.',
                onTap: busy ? null : () => _selectMode(CastVideoMode.hevc),
              ),
              const SizedBox(height: 8),
              _ModeTile(
                selected: _mode == CastVideoMode.h264,
                icon: Icons.memory_outlined,
                title: 'H.264 — совместимый режим',
                subtitle:
                    'Перекодирование в H.264. Больше трафика и нагрузки, '
                    'зато воспроизведёт любой телевизор.',
                onTap: busy ? null : () => _selectMode(CastVideoMode.h264),
              ),
              const SizedBox(height: 8),
              _ModeTile(
                selected: _mode == CastVideoMode.passthroughAv1,
                icon: Icons.bolt_outlined,
                title: 'AV1 — как есть',
                subtitle:
                    'Без перекодирования, телефон почти не нагружается. '
                    'Нужен телевизор с поддержкой AV1.',
                onTap: busy
                    ? null
                    : () => _selectMode(CastVideoMode.passthroughAv1),
              ),
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: _selected == null || busy ? null : _start,
                icon: const Icon(Icons.play_arrow),
                label: const Text('Транслировать'),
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

class _ModeTile extends StatelessWidget {
  const _ModeTile({
    required this.selected,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final bool selected;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: selected
          ? colors.primaryContainer.withValues(alpha: 0.55)
          : colors.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                selected ? Icons.check_circle : Icons.radio_button_unchecked,
                color: selected ? colors.primary : colors.onSurfaceVariant,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(icon, size: 18, color: colors.onSurfaceVariant),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            title,
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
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
      CastPhase.preparing =>
        controller.effectiveCodec == null
            ? 'Готовим поток…'
            : 'Перекодируем в ${controller.effectiveCodec}…',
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
        controller.phase == CastPhase.preparing ||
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
              'Кодек: ${controller.effectiveCodec ?? '…'} · '
              'ТВ: ${_playerStateLabel(controller.playerState)} · '
              'запросов: ${controller.receiverRequests} · '
              'перекодировано: ${controller.transcodedSeconds} с'
              '${controller.transcodeSpeed > 0 ? ' (${controller.transcodeSpeed.toStringAsFixed(1)}×)' : ''}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            if (controller.lastLog != null) ...[
              const SizedBox(height: 4),
              Text(
                'ffmpeg: ${controller.lastLog}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                  fontSize: 11,
                ),
              ),
            ],
          ],
          if (controller.phase == CastPhase.preparing) ...[
            const SizedBox(height: 10),
            Text(
              'Первые секунды уходят на запуск перекодирования — '
              'на телевизоре видео появится через 5–15 секунд.',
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
