import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:permission_handler/permission_handler.dart'
    as permission_handler;
import 'package:timezone/data/latest.dart' as timezone_data;
import 'package:timezone/timezone.dart' as tz;

/// Central service for notification setup, permissions and reminders.
class NotificationService {
  NotificationService._()
    : this._withDependencies(
        FlutterLocalNotificationsPlugin(),
        _deviceTimezone,
      );

  NotificationService._withDependencies(this._plugin, this._loadTimezone);

  /// Tests use an isolated instance instead of the application's singleton.
  @visibleForTesting
  NotificationService.forTesting({
    required FlutterLocalNotificationsPlugin plugin,
    required Future<String> Function() loadTimezone,
  }) : this._withDependencies(plugin, loadTimezone);

  static final NotificationService instance = NotificationService._();

  final FlutterLocalNotificationsPlugin _plugin;
  final Future<String> Function() _loadTimezone;

  static const String _scheduleChannelId = 'trailblazer_schedule_reminders';
  static const String _scheduleChannelName = 'Schedule reminders';
  static const String _scheduleChannelDescription =
      'Reminders for events and activities in your Trailblazer schedule.';

  static const String _motivationChannelId = 'trailblazer_motivation';
  static const String _motivationChannelName = 'Motivation';
  static const String _motivationChannelDescription =
      'Optional encouragement and motivation from Trailblazer.';

  bool _isInitialized = false;

  bool get isInitialized => _isInitialized;

  static Future<String> _deviceTimezone() async {
    final deviceTimezone = await FlutterTimezone.getLocalTimezone();
    return deviceTimezone.identifier;
  }

  /// Loads the device timezone and configures the notification plugin.
  /// Permission prompts remain tied to user actions in settings.
  Future<void> initialize({
    DidReceiveNotificationResponseCallback? onNotificationTap,
  }) async {
    if (_isInitialized) return;

    timezone_data.initializeTimeZones();

    try {
      final identifier = await _loadTimezone();
      tz.setLocalLocation(tz.getLocation(identifier));
    } catch (error) {
      throw StateError(
        'Trailblazer could not determine the device time zone. '
        'Notification scheduling was not initialized. Details: $error',
      );
    }

    const androidSettings = AndroidInitializationSettings('launcher_icon');

    const darwinSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );

    const initializationSettings = InitializationSettings(
      android: androidSettings,
      iOS: darwinSettings,
    );

    await _plugin.initialize(
      settings: initializationSettings,
      onDidReceiveNotificationResponse: onNotificationTap,
    );

    _isInitialized = true;
  }

  /// Reads the current operating-system permission rather than relying
  /// on the notification preference saved by the app.
  Future<bool> areNotificationsEnabled() async {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return permission_handler.Permission.notification.isGranted;
    }

    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final iosPlugin = _plugin
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >();

      final settings = await iosPlugin?.checkPermissions();
      return settings?.isEnabled ?? false;
    }

    return true;
  }

  /// Android permission checks do not require notification initialization.
  /// iOS requests use the initialized notification plugin.
  Future<bool> requestPermissions() async {
    if (defaultTargetPlatform == TargetPlatform.android) {
      var status = await permission_handler.Permission.notification.status;

      if (!status.isGranted) {
        status = await permission_handler.Permission.notification.request();
      }

      return status.isGranted;
    }

    if (defaultTargetPlatform == TargetPlatform.iOS) {
      _ensureInitialized();

      final iosPlugin = _plugin
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >();

      final granted = await iosPlugin?.requestPermissions(
        alert: true,
        badge: false,
        sound: true,
      );

      return granted ?? false;
    }

    return true;
  }

  /// Opens the application's operating-system settings page.
  Future<bool> openSystemNotificationSettings() async {
    return permission_handler.openAppSettings();
  }

  Future<void> showNotification({
    required int id,
    required String title,
    required String body,
    String? payload,
    bool isMotivation = false,
  }) async {
    _ensureInitialized();

    await _plugin.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: _notificationDetails(isMotivation: isMotivation),
      payload: payload,
    );
  }

  /// Returns false when the reminder time has already passed.
  Future<bool> scheduleEventReminder({
    required int notificationId,
    required String title,
    required DateTime eventStart,
    int minutesBefore = 15,
    String? location,
    String? payload,
  }) async {
    _ensureInitialized();

    final reminderTime = eventStart.subtract(Duration(minutes: minutesBefore));

    if (!reminderTime.isAfter(DateTime.now())) return false;

    final body = location == null || location.trim().isEmpty
        ? 'Your scheduled event is coming up.'
        : 'Coming up at ${location.trim()}.';

    await _plugin.zonedSchedule(
      id: notificationId,
      title: title,
      body: body,
      scheduledDate: tz.TZDateTime.from(reminderTime, tz.local),
      notificationDetails: _notificationDetails(),
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      payload: payload,
    );

    return true;
  }

  /// Replaces the reserved reminder range for up to sixty occurrences.
  Future<int> scheduleEventReminderOccurrences({
    required int firstNotificationId,
    required String title,
    required List<DateTime> eventStartTimes,
    int minutesBefore = 15,
    String? location,
    String? payloadPrefix,
  }) async {
    _ensureInitialized();

    final occurrenceCount = eventStartTimes.length > 60
        ? 60
        : eventStartTimes.length;

    // Clear stale reminders before scheduling the replacement occurrences.
    for (var index = 0; index < 60; index++) {
      await _plugin.cancel(id: firstNotificationId + index);
    }

    var scheduledCount = 0;

    for (var index = 0; index < occurrenceCount; index++) {
      final scheduled = await scheduleEventReminder(
        notificationId: firstNotificationId + index,
        title: title,
        eventStart: eventStartTimes[index],
        minutesBefore: minutesBefore,
        location: location,
        payload: payloadPrefix == null ? null : '$payloadPrefix:$index',
      );

      if (scheduled) scheduledCount++;
    }

    return scheduledCount;
  }

  Future<void> cancelNotification(int notificationId) async {
    _ensureInitialized();
    await _plugin.cancel(id: notificationId);
  }

  Future<void> cancelEventReminderOccurrences(int firstNotificationId) async {
    _ensureInitialized();

    for (var index = 0; index < 60; index++) {
      await _plugin.cancel(id: firstNotificationId + index);
    }
  }

  Future<void> cancelAllNotifications() async {
    _ensureInitialized();
    await _plugin.cancelAll();
  }

  Future<List<PendingNotificationRequest>> getPendingNotifications() async {
    _ensureInitialized();
    return _plugin.pendingNotificationRequests();
  }

  NotificationDetails _notificationDetails({bool isMotivation = false}) {
    if (isMotivation) {
      return const NotificationDetails(
        android: AndroidNotificationDetails(
          _motivationChannelId,
          _motivationChannelName,
          channelDescription: _motivationChannelDescription,
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          playSound: true,
        ),
        iOS: DarwinNotificationDetails(presentAlert: true, presentSound: true),
      );
    }

    return const NotificationDetails(
      android: AndroidNotificationDetails(
        _scheduleChannelId,
        _scheduleChannelName,
        channelDescription: _scheduleChannelDescription,
        importance: Importance.high,
        priority: Priority.high,
        playSound: true,
      ),
      iOS: DarwinNotificationDetails(presentAlert: true, presentSound: true),
    );
  }

  void _ensureInitialized() {
    if (!_isInitialized) {
      throw StateError(
        'NotificationService has not been initialized. '
        'Call NotificationService.instance.initialize() first.',
      );
    }
  }
}
