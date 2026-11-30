import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:extendedscreen/shared/connection/base_connection_manager.dart';
import 'package:extendedscreen/shared/connection/connection_state.dart';
import 'package:extendedscreen/shared/connection/host_connection_manager.dart';
import 'package:extendedscreen/shared/models/client_panel.dart';
import 'package:extendedscreen/shared/models/display_config_model.dart';
import 'package:extendedscreen/shared/models/link_type.dart';
import 'package:extendedscreen/shared/platform/dock_restart.dart';
import 'package:extendedscreen/shared/platform/windows_app.dart';
import 'package:extendedscreen/shared/platform/permissions_channel.dart';
import 'package:extendedscreen/shared/services/settings_service.dart';

class PermissionItem {
  final String key;
  final String label;
  final String description;
  final bool isGranted;

  const PermissionItem({
    required this.key,
    required this.label,
    required this.description,
    required this.isGranted,
  });
}

class SettingsController extends GetxController {
  final _settings = Get.find<SettingsService>();
  final _cm = Get.find<BaseConnectionManager>();
  final _perms = PermissionsChannel();

  late final mode = _settings.displayMode.obs;
  late final encodePreset = _settings.encodePreset.obs;
  late final codec = _settings.codec.obs;

  // Custom preset values (physical resolution px, Mbps, Hz).
  late final customWidth = _settings.customWidth.obs;
  late final customHeight = _settings.customHeight.obs;
  late final customBitrateMbps = _settings.customBitrateMbps.obs;
  late final customRefreshRate = _settings.customRefreshRate.obs;

  String get customResolutionLabel => '${customWidth.value}×${customHeight.value}';
  String get customBitrateLabel => '${customBitrateMbps.value} Mbps';

  /// The panel the preset labels and the custom resolutions are worked out
  /// for: the focused tablet's on the host, else the last one a HELLO
  /// reported. Presets stay app-wide, and each tablet gets them at its own
  /// panel; the labels show what the tablet Home has focused gets.
  ClientPanel get panelForLabels {
    // Read first so an Obx also follows the global panel, which every HELLO
    // updates: the focused tablet's own panel is not observable.
    final last = _settings.lastClientPanel;
    final cm = _cm;
    if (cm is! HostConnectionManager) return last;
    final key = cm.focusedKey.value;
    return (key == null ? null : cm.sessions[key])?.panel ?? last;
  }

  /// What [preset] encodes at, for [panelForLabels] (custom: its own values).
  String resolutionLabelFor(EncodePreset preset) =>
      preset == EncodePreset.custom
          ? customResolutionLabel
          : preset.resolutionLabelFor(panelForLabels);

  String bitrateLabelFor(EncodePreset preset) => preset == EncodePreset.custom
      ? customBitrateLabel
      : preset.bitrateLabelFor(panelForLabels);

  int refreshRateFor(EncodePreset preset) => preset == EncodePreset.custom
      ? customRefreshRate.value
      : preset.refreshRateFor(panelForLabels);

  /// Resolution options offered for the custom preset, derived from
  /// [panelForLabels] (native, 80%, common sizes, half).
  List<({int w, int h})> get customResolutions {
    final panel = panelForLabels;
    final pw = panel.width;
    final ph = panel.height;
    ({int w, int h}) even(double w, double h) =>
        (w: (w / 2).round() * 2, h: (h / 2).round() * 2);
    final options = [
      even(pw.toDouble(), ph.toDouble()),
      even(pw * 0.8, ph * 0.8),
      (w: 1920, h: 1200),
      even(pw / 2, ph / 2),
      (w: 1280, h: 800),
    ];
    // De-dupe while preserving order (common sizes may equal a derived one).
    final seen = <String>{};
    return options.where((r) => seen.add('${r.w}x${r.h}')).toList();
  }
  final customBitrateOptions = const [4, 6, 8, 12, 16, 20, 30, 40];
  final customRefreshOptions = const [30, 60, 90, 120];
  RxBool get showPerformanceOverlay => _settings.showPerformanceOverlay;
  RxBool get showHudOverlay => _settings.showHudOverlay;
  RxBool get keepMacCursor => _settings.keepMacCursor;
  RxBool get iphoneLiveDrag => _settings.iphoneLiveDrag;
  RxBool get restartDockAfterDisplay => _settings.restartDockAfterDisplay;

  /// Host: whether a Dock restart runs (the button shows it); false
  /// without the helper.
  RxBool get dockRestarting => Get.isRegistered<DockRestart>()
      ? Get.find<DockRestart>().busy
      : _noDockRestart;
  final _noDockRestart = false.obs;

  /// Active UI language code ('en' / 'th') and its setter for the picker.
  RxString get localeCode => _settings.localeCode;
  void setLocale(String code) => _settings.setLocale(code);

  /// Settings are adjustable only on the host (macOS); the client is read-only.
  bool get isHost => _cm.isHost;

  /// The link this device is set to use (picked on Home), for the Info rows.
  bool get isWifi => _settings.linkTypeRx.value == LinkType.wifi;

  /// Host: how many tablets may be connected at once (over USB, in any
  /// mode; the encoder estimate can allow fewer).
  RxInt get maxTablets => _settings.maxTabletsRx;

  /// Saved only: the hub reads it at the next pick or admission, and a
  /// lower cap ends no tablet already connected, so nothing reconnects.
  void setMaxTablets(int n) {
    if (maxTablets.value == n) return;
    _settings.setMaxTablets(n);
  }

  /// Host: the Encoder line, the chip the budget estimates from, the codec
  /// and what the encoder is taken to manage with it (all engines), marked
  /// as an estimate, or as measured once this Mac's encoder was seen to
  /// manage more ([EncodeBudget.isLearned]). A dash without a hub.
  String get encoderSummary {
    final cm = _cm;
    if (cm is! HostConnectionManager) return '—';
    cm.capacityChanges.value;
    final chip = cm.hostInfo.value?.chip ?? '';
    final c = codec.value;
    return [
      if (chip.isNotEmpty) chip,
      c == CodecType.h265 ? 'H.265' : 'H.264',
      (cm.budget.isLearned(c)
              ? 'settings_encoder_measured'
              : 'settings_encoder_estimated')
          .trParams({'mpx': '${cm.budget.capacity(c).round()}'}),
    ].join(' · ');
  }

  /// Names of the target (client) devices: the models of the live tablets,
  /// else the connected device's model, else the last connected one, else a
  /// generic fallback.
  String get targetDeviceNames {
    final cm = _cm;
    if (cm is HostConnectionManager) {
      final models = [
        for (final s in cm.sessions.values)
          if (s.phase.value.isActive) s.activeDevice.value?.model ?? '',
      ].where((m) => m.isNotEmpty);
      if (models.isNotEmpty) return models.join(', ');
    }
    final connected = _cm.activeDevice.value?.model;
    if (connected != null && connected.isNotEmpty) return connected;
    final last = _settings.lastDeviceName;
    if (last != null && last.isNotEmpty) return last;
    return 'device_default_name'.tr;
  }

  /// Host: the Wi-Fi identity was reset while this screen was open, so the
  /// row can say what to do next instead of looking as if nothing happened.
  final wifiPairingReset = false.obs;

  /// Host: discard this Mac's Wi-Fi identity (the view asked first). Every
  /// paired tablet has to connect over USB once to pair again.
  Future<void> resetWifiPairing() async {
    await _cm.resetWifiIdentity();
    wifiPairingReset.value = true;
  }

  final isApplying = false.obs;
  final permissions = <PermissionItem>[].obs;
  final isLoadingPerms = false.obs;

  // Scrolls the settings list and marks the Permissions section so the host can
  // jump straight there when a connect attempt is blocked by missing access.
  final scrollController = ScrollController();
  final permissionsKey = GlobalKey();

  @override
  void onReady() {
    super.onReady();
    refreshPermissions();
    // Arrived here from the permission gate — bring Permissions into view.
    final args = Get.arguments;
    if (args is Map && args['scrollTo'] == 'permissions') {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToPermissions());
    }
  }

  void _scrollToPermissions() {
    final ctx = permissionsKey.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 400),
      curve: Curves.easeInOut,
      alignment: 0.05, // near the top of the viewport
    );
  }

  @override
  void onClose() {
    // A change still waiting out its debounce is applied now: leaving
    // Settings must not leave a saved value that no tablet runs with.
    if (_reconnectDebounce?.isActive ?? false) {
      _reconnectDebounce!.cancel();
      unawaited(_doReconnect());
    }
    scrollController.dispose();
    super.onClose();
  }

  Future<void> refreshPermissions() async {
    isLoadingPerms.value = true;
    final status = await _perms.checkPermissions();
    permissions.value = _buildPermissionList(status);
    isLoadingPerms.value = false;
  }

  List<PermissionItem> _buildPermissionList(Map<String, bool> status) {
    // The Android rows (battery, overlay) mean nothing on iOS, which has no
    // permissions plugin, nor on Windows. TODO(P2): one Local Network row
    // on iOS.
    if (wifiOnlyClient) return const [];
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      return [
        PermissionItem(
          key: 'screen_recording',
          label: 'perm_screen_recording'.tr,
          description: 'perm_screen_recording_desc'.tr,
          isGranted: status['screen_recording'] ?? false,
        ),
        PermissionItem(
          key: 'accessibility',
          label: 'perm_accessibility'.tr,
          description: 'perm_accessibility_desc'.tr,
          isGranted: status['accessibility'] ?? false,
        ),
      ];
    } else {
      return [
        PermissionItem(
          key: 'battery_optimization',
          label: 'perm_battery_optimization'.tr,
          description: 'perm_battery_optimization_desc'.tr,
          isGranted: status['battery_optimization'] ?? false,
        ),
        PermissionItem(
          key: 'display_over_apps',
          label: 'perm_display_over_apps'.tr,
          description: 'perm_display_over_apps_desc'.tr,
          isGranted: status['display_over_apps'] ?? false,
        ),
      ];
    }
  }

  Future<void> openPermission(String key) async {
    await _perms.openPermission(key);
    // Re-check after a short delay to update the status.
    await Future.delayed(const Duration(seconds: 1));
    await refreshPermissions();
  }

  void setMode(DisplayMode m) {
    if (mode.value == m) return;
    mode.value = m;
    _settings.setDisplayMode(m);
    // A remote-control session mirrors whatever this says: only the
    // tablets the Mac extends onto restart.
    _reconnect(all: false);
  }

  void setEncodePreset(EncodePreset preset) {
    if (encodePreset.value == preset) return;
    encodePreset.value = preset;
    _settings.setEncodePreset(preset);
    // Choosing Max also switches to its default codec (H.265); the codec
    // toggle can still override it afterwards. One reconnect covers both.
    if (preset == EncodePreset.max) {
      final c = SettingsService.defaultCodecFor(preset);
      codec.value = c;
      _settings.setCodec(c);
    }
    _reconnect(all: true);
  }

  void setCodec(CodecType c) {
    if (codec.value == c) return;
    codec.value = c;
    _settings.setCodec(c);
    _reconnect(all: true);
  }

  void setCustomResolution(int w, int h) {
    if (customWidth.value == w && customHeight.value == h) return;
    customWidth.value = w;
    customHeight.value = h;
    _settings.setCustomResolution(w, h);
    _reconnect(all: true);
  }

  void setCustomBitrate(int mbps) {
    if (customBitrateMbps.value == mbps) return;
    customBitrateMbps.value = mbps;
    _settings.setCustomBitrateMbps(mbps);
    _reconnect(all: true);
  }

  void setCustomRefreshRate(int hz) {
    if (customRefreshRate.value == hz) return;
    customRefreshRate.value = hz;
    _settings.setCustomRefreshRate(hz);
    _reconnect(all: true);
  }

  Timer? _reconnectDebounce;
  bool _reconnecting = false;

  /// Whether a change waiting to be applied needs every session restarted
  /// (preset, codec, the custom values: a tablet the Mac controls gets its
  /// codec, rate and bitrate from them too). The display mode alone does
  /// not. Kept as the OR of every change since the last reconnect that
  /// started, and read and cleared only when one starts.
  bool _pendingAll = false;

  /// A change's debounce ran out while a reconnect was still running: run
  /// once more when it returns.
  bool _again = false;

  /// Every setting change persists the value, then restarts the connection so
  /// the host's capture + encode pipeline picks it up. Debounced so changing
  /// several fields in one sheet visit (e.g. preset + codec, or the three
  /// custom values) collapses into a single reconnect instead of one per
  /// field. [all]: every session restarts; otherwise only the tablets the
  /// Mac extends onto ([BaseConnectionManager.reconnectExtendedOnly]), and
  /// several changes in one debounce restart everything if any of them
  /// asks for it. No-op (just saves) when nothing is connected.
  void _reconnect({required bool all}) {
    if (all) _pendingAll = true;
    isApplying.value = true;
    _reconnectDebounce?.cancel();
    _reconnectDebounce =
        Timer(const Duration(milliseconds: 350), _doReconnect);
  }

  /// Runs the reconnect the pending changes need. One at a time: a change
  /// whose debounce ends while one runs is not dropped (it used to be, so
  /// its value reached no tablet until the next change), it makes the
  /// running one be followed by exactly one more, for everything changed
  /// meanwhile.
  Future<void> _doReconnect() async {
    if (_reconnecting) {
      _again = true;
      return;
    }
    _reconnecting = true;
    Object? failure;
    StackTrace? failureTrace;
    try {
      do {
        _again = false;
        // This round starts after every change so far was saved, so it
        // applies them all: one still waiting out its debounce (it can be,
        // when this is the round after another) needs none of its own.
        _reconnectDebounce?.cancel();
        // Taken before the first await: a change made from here on is the
        // next round's.
        final all = _pendingAll;
        _pendingAll = false;
        try {
          await (all ? _cm.reconnect() : _cm.reconnectExtendedOnly());
        } catch (e, st) {
          // The round a later change asked for still runs.
          failure ??= e;
          failureTrace ??= st;
        }
      } while (_again);
    } finally {
      _reconnecting = false;
      // A change made near the end is still waiting out its debounce:
      // its own reconnect follows, so the rows stay disabled until then.
      isApplying.value = _reconnectDebounce?.isActive ?? false;
    }
    if (failure != null) {
      Error.throwWithStackTrace(failure, failureTrace ?? StackTrace.current);
    }
  }

  void togglePerformanceOverlay() {
    _settings.setShowPerformanceOverlay(!showPerformanceOverlay.value);
    _cm.sendUiFlags(); // push to the client (overlays render there)
  }

  void toggleHudOverlay() {
    _settings.setShowHudOverlay(!showHudOverlay.value);
    _cm.sendUiFlags();
  }

  /// Applies at once with no reconnect: InputInjectChannel watches the setting
  /// and pushes it to the native injector.
  void toggleKeepMacCursor() =>
      _settings.setKeepMacCursor(!keepMacCursor.value);

  /// Applies from the next drag on the iPhone picture, no reconnect: the
  /// iPhone's window reads it at each pointer-down.
  void toggleIphoneLiveDrag() =>
      _settings.setIphoneLiveDrag(!iphoneLiveDrag.value);

  /// Saved only: the hub reads it each time a display is added.
  void toggleRestartDockAfterDisplay() => _settings
      .setRestartDockAfterDisplay(!restartDockAfterDisplay.value);

  /// Settings' "Fix window sizes": restarts the Dock and says how it went.
  /// A press while one runs does nothing.
  Future<void> restartDock() async {
    if (!Get.isRegistered<DockRestart>()) return;
    final result = await Get.find<DockRestart>().restart();
    if (result == DockRestartResult.busy) return;
    final ok = result == DockRestartResult.restarted;
    Get.snackbar(
      'settings_restart_dock'.tr,
      (ok ? 'settings_restart_dock_done' : 'settings_restart_dock_failed').tr,
      snackPosition: SnackPosition.BOTTOM,
      margin: const EdgeInsets.all(16),
    );
  }
}
