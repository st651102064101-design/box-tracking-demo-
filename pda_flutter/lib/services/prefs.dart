import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute, kIsWeb;
import 'package:shared_preferences/shared_preferences.dart';
import 'pda_state_codec.dart';

/// Persistent settings & session storage.
///
/// Everything here belongs to the *device*, not to a person: the service
/// account it authenticates with, the gate it is stationed at, and a cached
/// copy of the last known warehouse state. Operators identify themselves by
/// badge at the start of every session and are deliberately never persisted —
/// re-badging takes a second, whereas a stale "who is logged in" survives a
/// crash and silently mis-attributes the next person's scans.
class Prefs {
  final SharedPreferences _p;
  Prefs(this._p);

  static Future<Prefs> load() async =>
      Prefs(await SharedPreferences.getInstance());

  // connection / device account
  static const _kBaseUrl = 'smarttrace_base_url';
  static const _kUsername = 'smarttrace_username';
  static const _kPassword = 'smarttrace_password';
  static const _kToken = 'smarttrace_token';

  // this device's fixed post (warehouse + gate) and behaviour
  static const _kDeviceWh = 'smarttrace_device_wh';
  static const _kDeviceGate = 'smarttrace_device_gate';
  static const _kDeviceConfigured = 'smarttrace_device_configured';
  static const _kDeviceModel = 'smarttrace_device_model';
  static const _kDeviceName = 'smarttrace_device_name';

  static const _kStateCache = 'smarttrace_state_cache';
  static const _kOutbox = 'smarttrace_pda_outbox';
  static const _kLang = 'smarttrace_lang';
  static const _kDark = 'smarttrace_dark';
  static const _kRfidMinRssi = 'smarttrace_rfid_min_rssi';
  static const _kRfidPowerPercent = 'smarttrace_rfid_power_percent';
  static const _kRfidSoundId = 'smarttrace_rfid_sound_id';
  static const _kRfidSoundVolume = 'smarttrace_rfid_sound_volume';
  static const _kRfidRegCount = 'smarttrace_rfid_reg_count';
  static const _kRfidRegDate = 'smarttrace_rfid_reg_date';
  static const _kHideMaxRangeAlert = 'smarttrace_hide_max_range_alert';
  static const _kScanInputMode = 'smarttrace_scan_input_mode';

  /// Last input mode explicitly selected by the operator on the scan toggle.
  /// Device-local so it survives navigation and process restarts.
  String get scanInputMode => _p.getString(_kScanInputMode) ?? 'barcode';
  set scanInputMode(String v) =>
      _p.setString(_kScanInputMode, v == 'rfid' ? 'rfid' : 'barcode');

  // the last คลัง/ประตู actually confirmed on the report screen — a
  // per-*person* shortcut, unlike deviceWh/deviceGate above which are fixed
  // properties of the terminal itself. Persisted (not just in-memory) so the
  // "ล่าสุด" pick still remembers after the app restarts.
  static const _kLastWh = 'smarttrace_last_wh';
  static const _kLastGate = 'smarttrace_last_gate';

  // The employee who most recently started a shift on this terminal, so the
  // badge screen can float them to the top of "หรือแตะชื่อของคุณ" instead of
  // making the same person hunt for their own name in a long alphabetical
  // list every time. Per-device, same as the คลัง/ประตู shortcut above.
  static const _kLastEmp = 'smarttrace_last_emp';

  // per-device memory of "asked this employee to set a PIN, they skipped" —
  // the PIN itself is server-side, see [pinSkipped]/[skipPin]/[clearPinSkip].
  static const _kPinSkipped = 'smarttrace_pin_skipped';

  String get lang => _p.getString(_kLang) ?? 'th';
  set lang(String v) => _p.setString(_kLang, v);

  bool get darkMode => _p.getBool(_kDark) ?? false;
  set darkMode(bool v) => _p.setBool(_kDark, v);

  /// Minimum RSSI (dBm) a read has to clear to count at all — the "stray
  /// read" filter: RFID punches through cardboard and thin stock easily
  /// enough that a sweep aimed at pallet A can pick up pallet B sitting
  /// right next to it. Null means off (every read counts, the original
  /// behavior); set, it drops anything weaker before it ever reaches
  /// addScan/doTrack/badge matching. A raw dBm number, not a percent — this
  /// is what the reader itself reports per read, no conversion needed.
  int? get rfidMinRssi =>
      _p.containsKey(_kRfidMinRssi) ? _p.getInt(_kRfidMinRssi) : null;
  set rfidMinRssi(int? v) {
    if (v == null) {
      _p.remove(_kRfidMinRssi);
    } else {
      _p.setInt(_kRfidMinRssi, v);
    }
  }

  /// Antenna transmit power as a percentage of the reader's max — the knob
  /// behind the "ใกล้ / ปานกลาง / ไกล" picker in settings. Defaults to full
  /// power (ไกล) since that's what the reader itself defaults to on connect.
  int get rfidPowerPercent => _p.getInt(_kRfidPowerPercent) ?? 100;
  set rfidPowerPercent(int v) => _p.setInt(_kRfidPowerPercent, v);

  /// Which sound (see sound_catalog.dart) plays when the reader detects an
  /// RFID tag — the dense per-read tick on RFID-native screens, and Gate's
  /// discrete "new box" tick when it arrived via a trigger pull rather than a
  /// typed barcode. Defaults to the RFID HTML test page's own tone: the one
  /// sound guaranteed to already be familiar, since it's what every reader
  /// speed measurement in this app was made against.
  String get rfidSoundId => _p.getString(_kRfidSoundId) ?? 'html_tick';
  set rfidSoundId(String v) => _p.setString(_kRfidSoundId, v);

  /// Playback level for the RFID detection sound, 0.0-1.0. Full volume by
  /// default — matches the reader's own out-of-the-box behavior.
  double get rfidSoundVolume => _p.getDouble(_kRfidSoundVolume) ?? 1.0;
  set rfidSoundVolume(double v) =>
      _p.setDouble(_kRfidSoundVolume, v.clamp(0.0, 1.0));

  /// "อย่าแสดงอีก" on RfidLocateScreen's max-range dialog — off by default,
  /// so a fresh device still gets told once. Per-device, not per-employee:
  /// the dialog is about what the terminal's antenna is doing, not who's
  /// holding it.
  bool get hideMaxRangeAlert => _p.getBool(_kHideMaxRangeAlert) ?? false;
  set hideMaxRangeAlert(bool v) => _p.setBool(_kHideMaxRangeAlert, v);

  /// How many boxes got an RFID tag registered today, on this device — resets
  /// itself the first time it's touched on a new calendar day rather than
  /// needing a midnight timer. `today` is injected (not `DateTime.now()`
  /// internally) so callers stamp it once per call and tests can control it.
  int rfidRegisteredToday(String today) {
    if (_p.getString(_kRfidRegDate) != today) return 0;
    return _p.getInt(_kRfidRegCount) ?? 0;
  }

  int bumpRfidRegisteredToday(String today) {
    final next = rfidRegisteredToday(today) + 1;
    _p.setString(_kRfidRegDate, today);
    _p.setInt(_kRfidRegCount, next);
    return next;
  }

  /// Baked in at build time so a device build ships pointing at the right host
  /// without an operator having to type a URL on a handheld keypad:
  ///   flutter build apk --dart-define=SMARTTRACE_API_BASE=http://192.168.3.128:4000
  /// Empty (the default) falls through to the per-platform guesses below.
  static const _compiledBaseUrl =
      String.fromEnvironment('SMARTTRACE_API_BASE', defaultValue: '');

  String get baseUrl {
    final saved = _p.getString(_kBaseUrl);
    if (saved != null) return saved;
    if (_compiledBaseUrl.isNotEmpty) return _compiledBaseUrl;
    // 10.0.2.2 is the Android-emulator-only alias for the host machine — a
    // real browser can never resolve it, so a fresh web visit with no saved
    // setting would otherwise fail to connect before the operator ever gets
    // a chance to open Settings. Android keeps the emulator-friendly default
    // since kIsWeb is false there.
    if (kIsWeb) {
      final b = Uri.base;
      // Served from the backend itself (same origin, default or API port) —
      // the origin already answers /api, so keep it. Anything else (notably
      // `flutter run`'s dev server on its own port) has to be pointed at the
      // backend's port explicitly or every request 404s on the dev server.
      if (b.port == 4000 || !b.hasPort || b.port == 80 || b.port == 443) {
        return b.origin;
      }
      return '${b.scheme}://${b.host}:4000';
    }
    return 'http://10.0.2.2:4000';
  }

  set baseUrl(String v) => _p.setString(_kBaseUrl, v);

  /// The device's own service account. Typed once by whoever hands out the
  /// terminal — never by an operator, who signs in with a badge instead.
  String get username => _p.getString(_kUsername) ?? 'admin';
  set username(String v) => _p.setString(_kUsername, v);

  String get password => _p.getString(_kPassword) ?? 'admin123';
  set password(String v) => _p.setString(_kPassword, v);

  String? get token => _p.getString(_kToken);
  set token(String? v) =>
      v == null ? _p.remove(_kToken) : _p.setString(_kToken, v);

  /// Legacy fixed-post fields from before warehouse/gate moved to a per-visit
  /// pick (see lastWh/lastGate below) — kept only so an old install's saved
  /// values aren't silently discarded; nothing sets or reads them anymore.
  String get deviceWh => _p.getString(_kDeviceWh) ?? '';
  set deviceWh(String v) => _p.setString(_kDeviceWh, v);

  String get deviceGate => _p.getString(_kDeviceGate) ?? '';
  set deviceGate(String v) => _p.setString(_kDeviceGate, v);

  /// Set once device_setup_screen's bottom button is completed (see
  /// AppController.finishDeviceSetup). Marks the terminal as provisioned —
  /// independent of any particular warehouse/gate.
  bool get deviceConfigured => _p.getBool(_kDeviceConfigured) ?? false;
  set deviceConfigured(bool v) => _p.setBool(_kDeviceConfigured, v);

  /// Which handheld model this terminal is provisioned on (e.g. `'mc3390r'`),
  /// picked once during setup — see [DeviceSetupScreen]'s device-model step.
  /// Currently informational rather than switching behavior (every profile
  /// in the catalog maps to the same Zebra RFID bridge today), but recording
  /// it up front means a future model with different reader hardware doesn't
  /// need every already-deployed terminal re-provisioned to tell them apart.
  /// Empty means "not chosen yet."
  /// Which system this terminal runs: only receiving and shipping, or all.
  bool get receiveShipOnly => _p.getBool('smarttrace_receive_ship_only') ?? false;
  set receiveShipOnly(bool v) => _p.setBool('smarttrace_receive_ship_only', v);

  String get deviceModel => _p.getString(_kDeviceModel) ?? '';
  set deviceModel(String v) => _p.setString(_kDeviceModel, v);

  /// The name this terminal reports to the server, taken from the device's
  /// own model string (e.g. "Zebra TC52"). Empty until the device was read.
  String get deviceName => _p.getString(_kDeviceName) ?? '';
  set deviceName(String v) => _p.setString(_kDeviceName, v);

  /// Empty means "nothing picked yet" — the "ล่าสุด" shortcut stays hidden
  /// until a real คลัง/ประตู combination has been confirmed at least once.
  String get lastWh => _p.getString(_kLastWh) ?? '';
  set lastWh(String v) => _p.setString(_kLastWh, v);

  String get lastGate => _p.getString(_kLastGate) ?? '';
  set lastGate(String v) => _p.setString(_kLastGate, v);

  /// Employee id of the last person to start a shift here — empty until
  /// someone has. Only a display hint for the badge screen's ordering; it
  /// grants nothing and still goes through the same PIN gate as any other
  /// name on the list.
  String get lastEmpId => _p.getString(_kLastEmp) ?? '';
  set lastEmpId(String v) => _p.setString(_kLastEmp, v);

  /// Last known `S` snapshot. Restored before the network call on boot so the
  /// badge screen has employee names — and the scanner has box data — even
  /// when the backend is unreachable at start-up.
  Map<String, dynamic>? get stateCache {
    final s = _p.getString(_kStateCache);
    if (s == null) return null;
    try {
      return Map<String, dynamic>.from(jsonDecode(s));
    } catch (_) {
      return null;
    }
  }

  /// Existing terminals may have a many-megabyte legacy cache on disk. Decode
  /// and discard web-only history off the UI isolate during boot, otherwise
  /// even opening the badge screen can time out Android input dispatch.
  Future<Map<String, dynamic>?> loadStateCache() async {
    final raw = _p.getString(_kStateCache);
    if (raw == null) return null;
    try {
      final decoded = await compute(decodePdaState, raw);
      // Migrate old terminals' full web snapshot out of SharedPreferences as
      // soon as it has been trimmed. Otherwise every restart still has to
      // copy the multi-megabyte string out of the platform store before the
      // worker isolate can discard it.
      if (raw.length > 1024 * 1024) {
        try {
          final compact = await compute(jsonEncode, decoded);
          await _p.setString(_kStateCache, compact);
        } catch (_) {
          // A failed best-effort migration must not make a usable cache vanish.
        }
      }
      return decoded;
    } catch (_) {
      return null;
    }
  }

  set stateCache(Map<String, dynamic>? v) => v == null
      ? _p.remove(_kStateCache)
      : _p.setString(_kStateCache, jsonEncode(v));

  Future<void> saveStateCache(Map<String, dynamic> value) async {
    final boxes = value['boxes'];
    final events = value['events'];
    final itemCount = (boxes is Map ? boxes.length : 0) +
        (events is List ? events.length : 0);
    // A tiny snapshot is quicker inline (and remains usable in Flutter's
    // fake-async widget tests). Only large payloads need the worker isolate.
    final encoded =
        itemCount < 200 ? jsonEncode(value) : await compute(jsonEncode, value);
    await _p.setString(_kStateCache, encoded);
  }

  List<dynamic> get outbox {
    final s = _p.getString(_kOutbox);
    if (s == null) return [];
    try {
      return List<dynamic>.from(jsonDecode(s));
    } catch (_) {
      return [];
    }
  }

  set outbox(List<dynamic> v) => _p.setString(_kOutbox, jsonEncode(v));

  /// The PIN itself lives on the backend now (bcrypt-hashed, see
  /// `Employee.hasPin` / `ApiClient.setEmployeePin`/`verifyEmployeePin`) —
  /// that's what makes it work the same on every PDA an employee badges into,
  /// not just this one. All this device remembers locally is "already asked
  /// this person once and they chose not to set one", so the setup prompt
  /// doesn't nag on every badge-in.
  List<String> get _skipped {
    final s = _p.getString(_kPinSkipped);
    if (s == null) return [];
    try {
      return List<String>.from(jsonDecode(s));
    } catch (_) {
      return [];
    }
  }

  bool pinSkipped(String id) => _skipped.contains(id);

  void skipPin(String id) {
    final sk = _skipped;
    if (!sk.contains(id)) sk.add(id);
    _p.setString(_kPinSkipped, jsonEncode(sk));
  }

  /// Called once [id] has a PIN on the backend, so a later "ข้าม" choice on
  /// this same device doesn't shadow it.
  void clearPinSkip(String id) {
    final sk = _skipped..remove(id);
    _p.setString(_kPinSkipped, jsonEncode(sk));
  }

  // ── offline PIN fallback ──────────────────────────────────────────────
  // The PIN itself is verified server-side (see `pinSkipped` above) — that's
  // the authority whenever the server is reachable. But a PDA gate has to
  // keep working when it isn't, and an employee with a PIN set couldn't badge
  // in at all if `verifyEmployeePin`'s network call was the only path in.
  // What's cached here is never the PIN itself, only a hash of it salted with
  // the employee id — enough to recognise "this is the same PIN the server
  // last confirmed for this person on this device", not enough to recover the
  // PIN from a lost or stolen terminal. Refreshed on every successful online
  // verify/set, so offline access is never more than one online sign-in stale.
  static const _kPinHashPrefix = 'smarttrace_pin_hash_';

  static String _pinHash(String employeeId, String pin) =>
      sha256.convert(utf8.encode('$employeeId:$pin')).toString();

  /// Record that the server just confirmed [pin] is correct for [employeeId]
  /// (or that it was just set to [pin]) — call right after any successful
  /// setEmployeePin/verifyEmployeePin/confirmPinReset.
  void cachePinHash(String employeeId, String pin) {
    _p.setString('$_kPinHashPrefix$employeeId', _pinHash(employeeId, pin));
  }

  /// True if [pin] matches the last PIN the server confirmed for
  /// [employeeId] on this device. The fallback [showPinPad]'s `validate`
  /// reaches for only when `verifyEmployeePin` itself couldn't be reached —
  /// a wrong PIN the server actually answered is never routed here.
  bool verifyPinOffline(String employeeId, String pin) {
    final cached = _p.getString('$_kPinHashPrefix$employeeId');
    return cached != null && cached == _pinHash(employeeId, pin);
  }
}
