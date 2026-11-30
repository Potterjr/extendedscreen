import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:extendedscreen/shared/connection/adb_service.dart';
import 'package:extendedscreen/shared/connection/base_connection_manager.dart';
import 'package:extendedscreen/shared/connection/connection_state.dart';
import 'package:extendedscreen/shared/connection/host_connection_manager.dart';
import 'package:extendedscreen/shared/connection/host_session.dart';
import 'package:extendedscreen/shared/connection/socket_service.dart';
import 'package:extendedscreen/shared/features/settings/controllers/settings_controller.dart';
import 'package:extendedscreen/shared/features/settings/views/settings_view.dart';
import 'package:extendedscreen/shared/models/device_model.dart';
import 'package:extendedscreen/shared/models/link_type.dart';
import 'package:extendedscreen/shared/models/session_choice.dart';
import 'package:extendedscreen/shared/platform/dock_restart.dart';
import 'package:extendedscreen/shared/services/logger_service.dart';
import 'package:extendedscreen/shared/services/settings_service.dart';

/// `killall`, stood in for: records each run, answers [exitCode] (or
/// throws with [throws]) once [gate] (if set) completes.
class _Runner {
  final runs = <String>[];
  int exitCode = 0;
  bool throws = false;
  Future<void>? gate;

  Future<ProcessResult> call(String exe, List<String> args) async {
    runs.add([exe, ...args].join(' '));
    if (gate != null) await gate;
    if (throws) throw const ProcessException('killall', ['Dock']);
    return ProcessResult(1, exitCode, '', exitCode == 0 ? '' : 'No matching');
  }
}

class _QuietLogger extends LoggerService {
  @override
  void d(String msg) {}
  @override
  void i(String msg) {}
  @override
  void w(String msg) {}
  @override
  void e(String msg, [Object? error, StackTrace? st]) {}
}

class _Adb extends AdbService {
  @override
  Future<List<DeviceModel>?> listDevicesOrNull() async => const [];
}

/// The Mac's hub with Settings' reconnects counted; nothing connects.
class _Hub extends HostConnectionManager {
  _Hub(AdbService adb, {super.dockRestart})
      : super(socket: SocketService(), adb: adb, devicePollInterval: null);

  int reconnects = 0;

  @override
  Future<void> reconnect() async => reconnects++;

  @override
  Future<void> reconnectExtendedOnly() async => reconnects++;

  @override
  Future<void> connectWith(String? serial, {SessionChoice? choice}) async {}

  @override
  Future<void> autoConnect() async {}
}

class _Client extends BaseConnectionManager {
  @override
  bool get isHost => false;

  @override
  Future<void> connect({String? serial}) async {}

  @override
  Future<void> autoConnect() async {}
}

const _permissions = MethodChannel('extended_screen/permissions');

void main() {
  late SettingsService settings;
  late _Adb adb;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    Get.put<LoggerService>(_QuietLogger());
    Get.put(SocketService());
    settings = SettingsService();
    await settings.init();
    Get.put(settings);
    adb = _Adb();
    Get.put<AdbService>(adb);
  });

  tearDown(Get.reset);

  group('DockRestart', () {
    test('runs /usr/bin/killall Dock, by its absolute path', () async {
      final run = _Runner();
      final dock = DockRestart(run: run.call);
      expect(await dock.restart(), DockRestartResult.restarted);
      expect(run.runs, ['/usr/bin/killall Dock']);
      expect(dock.busy.value, isFalse);
    });

    test('a press while one runs does nothing', () async {
      final run = _Runner();
      final gate = Completer<void>();
      run.gate = gate.future;
      final dock = DockRestart(run: run.call);
      final first = dock.restart();
      expect(dock.busy.value, isTrue);
      expect(await dock.restart(), DockRestartResult.busy);
      expect(run.runs, hasLength(1));
      gate.complete();
      expect(await first, DockRestartResult.restarted);
      expect(dock.busy.value, isFalse);
      // Once it is over, the next press runs again.
      run.gate = null;
      expect(await dock.restart(), DockRestartResult.restarted);
      expect(run.runs, hasLength(2));
    });

    test('a failing or throwing killall is reported, and frees the helper',
        () async {
      final run = _Runner()..exitCode = 1;
      final dock = DockRestart(run: run.call);
      expect(await dock.restart(), DockRestartResult.failed);
      expect(dock.busy.value, isFalse);
      run.throws = true;
      expect(await dock.restart(), DockRestartResult.failed);
      expect(dock.busy.value, isFalse);
    });
  });

  group('SettingsService.restartDockAfterDisplay', () {
    test('is off when nothing is saved', () {
      expect(settings.restartDockAfterDisplay.value, isFalse);
    });

    test('a saved choice survives a relaunch', () async {
      await settings.setRestartDockAfterDisplay(true);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('restart_dock_after_display'), isTrue);
      final again = SettingsService();
      await again.init();
      expect(again.restartDockAfterDisplay.value, isTrue);
    });
  });

  group("the hub's restart after a display is added", () {
    late _Runner run;
    late _Hub hub;

    HostSession session(String serial) => HostSession(
          key: serial,
          link: LinkType.usb,
          serial: serial,
          pipeline: hub.pipeline,
          displays: hub.displays,
          adb: adb,
          socket: SocketService(),
        )..phase.value = ConnectionPhase.streaming;

    /// [s]'s capture started on the virtual display it made, as
    /// `_startAdmitted` says it (alone each time, so no round is asked).
    void displayAdded(HostSession s) {
      hub.displays.adding(s);
      hub.displays.started(s);
      hub.displays.removed(s);
    }

    void makeHub() {
      run = _Runner();
      hub = _Hub(adb, dockRestart: DockRestart(run: run.call));
    }

    testWidgets('off: a display added restarts nothing', (tester) async {
      makeHub();
      displayAdded(session('A'));
      await tester.pump(const Duration(seconds: 5));
      expect(run.runs, isEmpty);
      expect(hub.dockRestartPending, isFalse);
      hub.onClose();
    });

    testWidgets('on: several displays make one restart, 2 s after the last',
        (tester) async {
      await settings.setRestartDockAfterDisplay(true);
      makeHub();
      final a = session('A'), b = session('B'), c = session('C');
      displayAdded(a);
      await tester.pump(const Duration(milliseconds: 1500));
      displayAdded(b);
      await tester.pump(const Duration(milliseconds: 1500));
      displayAdded(c); // a round's display counts too
      await tester.pump(const Duration(milliseconds: 1900));
      expect(run.runs, isEmpty, reason: 'not yet 2 s after the last');
      await tester.pump(const Duration(milliseconds: 200));
      expect(run.runs, ['/usr/bin/killall Dock']);
      await tester.pump(const Duration(seconds: 5));
      expect(run.runs, hasLength(1), reason: 'once');
      hub.onClose();
    });

    testWidgets('a capture on no display of its own (Mirror, fell back) '
        'restarts nothing', (tester) async {
      await settings.setRestartDockAfterDisplay(true);
      makeHub();
      hub.displays.started(session('A'));
      await tester.pump(const Duration(seconds: 3));
      expect(run.runs, isEmpty);
      hub.onClose();
    });

    testWidgets('a rebuild round under way when the delay runs out puts the '
        'restart off; turned off meanwhile, nothing', (tester) async {
      await settings.setRestartDockAfterDisplay(true);
      makeHub();
      displayAdded(session('A'));
      hub.displays.rebuilding = true;
      await tester.pump(const Duration(milliseconds: 2100));
      expect(run.runs, isEmpty);
      expect(hub.dockRestartPending, isTrue);
      hub.displays.rebuilding = false;
      await tester.pump(const Duration(milliseconds: 2100));
      expect(run.runs, hasLength(1));

      displayAdded(session('B'));
      await settings.setRestartDockAfterDisplay(false);
      await tester.pump(const Duration(seconds: 3));
      expect(run.runs, hasLength(1));
      hub.onClose();
    });
    testWidgets('a display still being made holds the restart until its '
        'capture starts: one restart for the burst', (tester) async {
      await settings.setRestartDockAfterDisplay(true);
      makeHub();
      displayAdded(session('A'));
      await tester.pump(const Duration(milliseconds: 500));
      final b = session('B');
      hub.displays.adding(b);
      await tester.pump(const Duration(milliseconds: 1700));
      expect(run.runs, isEmpty,
          reason: "B's display is still being made when A's delay runs out");
      expect(hub.dockRestartPending, isTrue);
      await tester.pump(const Duration(milliseconds: 1300));
      hub.displays.started(b);
      await tester.pump(const Duration(milliseconds: 1900));
      expect(run.runs, isEmpty);
      await tester.pump(const Duration(milliseconds: 200));
      expect(run.runs, hasLength(1));
      await tester.pump(const Duration(seconds: 5));
      expect(run.runs, hasLength(1));
      hub.onClose();
    });

    testWidgets('a start that fails or a display removed while being made '
        'lets the restart go ahead', (tester) async {
      await settings.setRestartDockAfterDisplay(true);
      makeHub();
      displayAdded(session('A'));
      final b = session('B');
      hub.displays.adding(b);
      await tester.pump(const Duration(milliseconds: 2100));
      expect(run.runs, isEmpty);
      hub.displays.startFailed(b);
      await tester.pump(const Duration(milliseconds: 2100));
      expect(run.runs, hasLength(1));
      final c = session('C');
      displayAdded(session('D'));
      hub.displays.adding(c);
      hub.displays.removed(c);
      await tester.pump(const Duration(milliseconds: 2100));
      expect(run.runs, hasLength(2));
      hub.onClose();
    });
  });

  group('Settings', () {
    Future<void> open(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1000, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        _permissions,
        (_) async => {'screen_recording': true, 'accessibility': true},
      );
      addTearDown(() => messenger.setMockMethodCallHandler(_permissions, null));
      Get.put(SettingsController());
      await tester.pumpWidget(const GetMaterialApp(home: SettingsView()));
      await tester.pump();
      await tester.pump();
    }

    testWidgets('the tablet shows neither the button nor the setting',
        (tester) async {
      Get.put<BaseConnectionManager>(_Client());
      await open(tester);
      expect(find.text('settings_restart_dock'), findsNothing);
      expect(find.text('settings_restart_dock_auto'), findsNothing);
    });

    testWidgets('the Mac restarts the Dock from its button and says so',
        (tester) async {
      final run = _Runner();
      Get.put(DockRestart(run: run.call));
      Get.put<BaseConnectionManager>(_Hub(adb));
      await open(tester);

      expect(find.text('settings_restart_dock'), findsOneWidget);
      expect(find.text('settings_restart_dock_desc'), findsOneWidget);
      await tester.tap(find.text('settings_restart_dock'));
      await tester.pump();
      expect(run.runs, ['/usr/bin/killall Dock']);
      expect(find.text('settings_restart_dock_done'), findsOneWidget);
      Get.closeAllSnackbars();
      await tester.pumpAndSettle();
    });

    testWidgets('a press while a restart runs does nothing', (tester) async {
      final run = _Runner();
      final gate = Completer<void>();
      run.gate = gate.future;
      Get.put(DockRestart(run: run.call));
      Get.put<BaseConnectionManager>(_Hub(adb));
      await open(tester);

      await tester.tap(find.text('settings_restart_dock'));
      await tester.pump();
      expect(find.text('settings_restart_dock_running'), findsOneWidget);
      await tester.tap(find.text('settings_restart_dock'));
      await tester.pump();
      expect(run.runs, hasLength(1));
      gate.complete();
      await tester.pump();
      expect(find.text('settings_restart_dock_desc'), findsOneWidget);
      Get.closeAllSnackbars();
      await tester.pumpAndSettle();
    });

    testWidgets('turning the setting on saves it and reconnects nothing',
        (tester) async {
      final hub = Get.put<BaseConnectionManager>(_Hub(adb)) as _Hub;
      await open(tester);

      expect(find.text('settings_restart_dock_auto'), findsOneWidget);
      await tester.tap(find.descendant(
          of: find.byKey(const ValueKey('settings/restart-dock-after-display')),
          matching: find.byType(Switch)));
      await tester.pump();
      expect(settings.restartDockAfterDisplay.value, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('restart_dock_after_display'), isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(hub.reconnects, 0);
    });
  });
}
