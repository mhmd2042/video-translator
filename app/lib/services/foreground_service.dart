// Thin Dart wrapper over the native foreground service (see
// MainActivity + TranslationService on Android). All calls are
// best-effort: on any platform error the app keeps working without the
// service, and processing continues in the foreground as before.
import 'package:flutter/services.dart';

class ForegroundService {
  static const _channel = MethodChannel(
    'com.videotrans.video_translator/foreground',
  );

  /// True once [start] succeeded, until [stop] is called.
  static bool _running = false;

  /// Starts the foreground service (idempotent: calling it again while
  /// it runs just updates the notification) and shows the persistent
  /// progress notification.
  static Future<void> start({
    required String title,
    required String text,
    int progress = 0,
  }) async {
    try {
      await _channel.invokeMethod('start', {
        'title': title,
        'text': text,
        'progress': progress,
      });
      _running = true;
    } catch (_) {}
  }

  /// Updates the notification text / progress bar. No-op when the
  /// service is not running.
  static Future<void> update({
    required String title,
    required String text,
    required int progress,
  }) async {
    if (!_running) return;
    try {
      await _channel.invokeMethod('update', {
        'title': title,
        'text': text,
        'progress': progress,
      });
    } catch (_) {}
  }

  /// Stops the service and removes the notification. No-op when it is
  /// not running.
  static Future<void> stop() async {
    if (!_running) return;
    _running = false;
    try {
      await _channel.invokeMethod('stop');
    } catch (_) {}
  }

  /// Whether the system already lets the app ignore battery
  /// optimizations (Doze / App Standby).
  static Future<bool> get isIgnoringBatteryOptimizations async {
    try {
      return await _channel.invokeMethod<bool>(
            'isIgnoringBatteryOptimizations',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Opens the system dialog that asks the user to let the app ignore
  /// battery optimizations.
  static Future<void> requestIgnoreBatteryOptimizations() async {
    try {
      await _channel.invokeMethod('requestIgnoreBatteryOptimizations');
    } catch (_) {}
  }
}
