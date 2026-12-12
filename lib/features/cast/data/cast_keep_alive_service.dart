import 'dart:io';

import 'package:dream_cast/core/logging/app_logger.dart';
import 'package:dream_cast/features/downloads/data/download_service.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// Notification id of the casting foreground service.
const castForegroundServiceId = 3102;

const _channelId = 'dream_cast_casting';
const _channelName = 'Трансляция на телевизор';
const _channelDescription =
    'Держит трансляцию на телевизор живой, пока телефон заблокирован.';

@pragma('vm:entry-point')
void castForegroundCallback() {
  FlutterForegroundTask.setTaskHandler(_CastForegroundHandler());
}

final class _CastForegroundHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}

/// Keeps the casting process alive while the phone is locked.
///
/// A cast of a file that lives on the phone is served by the app itself, so
/// Android must not suspend it when the screen turns off. A foreground service
/// with a wake and a Wi-Fi lock keeps both the local HTTP server and the
/// connection to the receiver running; the stream itself is still sent without
/// any transcoding.
final class CastKeepAliveService {
  CastKeepAliveService._();

  static final _logger = appLogger('cast.keepAlive');
  static bool _startedByUs = false;

  static Future<void> start({required String title}) async {
    if (!Platform.isAndroid) return;
    try {
      FlutterForegroundTask.init(
        androidNotificationOptions: AndroidNotificationOptions(
          channelId: _channelId,
          channelName: _channelName,
          channelDescription: _channelDescription,
          onlyAlertOnce: true,
        ),
        iosNotificationOptions: const IOSNotificationOptions(
          showNotification: false,
          playSound: false,
        ),
        foregroundTaskOptions: ForegroundTaskOptions(
          eventAction: ForegroundTaskEventAction.nothing(),
          autoRunOnBoot: false,
          autoRunOnMyPackageReplaced: false,
          allowWakeLock: true,
          allowWifiLock: true,
        ),
      );

      final permission =
          await FlutterForegroundTask.checkNotificationPermission();
      if (permission != NotificationPermission.granted) {
        await FlutterForegroundTask.requestNotificationPermission();
      }

      // An offline download already holds the wake and Wi-Fi locks. Stealing
      // its service would cancel the download.
      if (await FlutterForegroundTask.isRunningService) {
        _logger.info('Сервис уже запущен, трансляция под защитой.');
        return;
      }

      final result = await FlutterForegroundTask.startService(
        serviceId: castForegroundServiceId,
        serviceTypes: [ForegroundServiceTypes.dataSync],
        notificationTitle: 'Трансляция на телевизор',
        notificationText: title,
        callback: castForegroundCallback,
      );
      if (result is ServiceRequestFailure) {
        _logger.warning('Не удалось запустить сервис трансляции: $result');
        return;
      }
      _startedByUs = true;
      _logger.info('Сервис трансляции запущен: $title');
    } catch (error, stackTrace) {
      _logger.warning(
        'Не удалось удержать трансляцию при блокировке: $error',
        stackTrace,
      );
    }
  }

  /// Stops the service only if this session started it: a download that took
  /// the service over owns it and stops it when its queue is empty.
  static Future<void> stop() async {
    if (!_startedByUs) return;
    _startedByUs = false;
    try {
      if (!await FlutterForegroundTask.isRunningService) return;
      final download = await FlutterForegroundTask.getData<String>(
        key: downloadForegroundPayloadKey,
      );
      if (download != null && download.isNotEmpty) {
        _logger.info(
          'Сервис занят загрузкой, трансляция его не останавливает.',
        );
        return;
      }
      await FlutterForegroundTask.stopService();
    } catch (error, stackTrace) {
      _logger.warning(
        'Не удалось остановить сервис трансляции: $error',
        stackTrace,
      );
    }
  }
}
