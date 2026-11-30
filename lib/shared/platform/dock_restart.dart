import 'dart:async';
import 'dart:io';

import 'package:get/get.dart';

import 'package:extendedscreen/shared/services/logger_service.dart';

/// Runs a program and answers how it ended (tests pass their own).
typedef DockProcessRunner = Future<ProcessResult> Function(
    String executable, List<String> arguments);

/// What a [DockRestart.restart] call did.
enum DockRestartResult {
  /// `killall Dock` ended the Dock; launchd starts it again at once.
  restarted,

  /// killall failed (no Dock running, no binary, or it threw).
  failed,

  /// Another restart was still running: this press did nothing.
  busy,
}

/// Host: restarts the Dock (`/usr/bin/killall Dock`, the absolute path,
/// never `$PATH`). After a virtual display is added, macOS can keep
/// reserving the Dock's height at the bottom of the main display although
/// the Dock auto-hides, so a window's Fill stops short; `NSScreen.visibleFrame`
/// reports the full area meanwhile, so the app cannot tell. Restarting the
/// Dock clears it. Settings' button and the hub's opt-in restart after a
/// display was added ([SettingsService.restartDockAfterDisplay]) call it.
/// One run at a time: a call while one runs answers [DockRestartResult.busy].
class DockRestart extends GetxService {
  DockRestart({DockProcessRunner? run}) : _run = run ?? Process.run;

  static const killall = '/usr/bin/killall';

  final DockProcessRunner _run;

  /// True while a restart runs.
  final busy = false.obs;

  Future<DockRestartResult> restart() async {
    if (busy.value) return DockRestartResult.busy;
    busy.value = true;
    try {
      final r = await _run(killall, const ['Dock']);
      if (r.exitCode == 0) {
        _log('Dock restarted');
        return DockRestartResult.restarted;
      }
      _log('killall Dock exited ${r.exitCode}: ${r.stderr}');
      return DockRestartResult.failed;
    } catch (e) {
      _log('killall Dock failed: $e');
      return DockRestartResult.failed;
    } finally {
      busy.value = false;
    }
  }

  void _log(String msg) {
    if (Get.isRegistered<LoggerService>()) Get.find<LoggerService>().i(msg);
  }
}
