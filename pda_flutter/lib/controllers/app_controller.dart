import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;

import '../models/box.dart';
import '../models/employee.dart';
import '../services/epc_codec.dart';
import '../models/outbox_tx.dart';
import '../models/state_snapshot.dart';
import '../services/api_client.dart';
import '../services/device_address.dart';
import '../services/handheld_profile.dart';
import '../services/prefs.dart';
import '../services/realtime_service.dart';
import '../services/rfid_service.dart';
import '../services/radar_telemetry.dart';
import '../services/scan_payload.dart';

enum Screen {
  boot,
  deviceSetup,
  login,
  home,
  scan,
  track,
  settings,
  rfidInput,
  rfidLocate,
  boxRegister,
  transfer,
  cycleCount,
  moreHub,
  holdRelease,
  locationInquiry,
  tagReadWrite,
  putaway,
  receive,
  summary,
}

/// Which physical input a trigger pull means right now on screens that
/// support barcode, RFID, or both. Centralized (not per-screen local state)
/// because the trigger
/// itself is wired centrally too (AppController._onReaderTrigger is the
/// only place a hardware trigger event turns into rfid.startInventory()) —
/// a screen-local toggle that this dispatcher never saw was exactly how a
/// "barcode mode" selection still silently started RFID reads and beeped.
enum ScanInputMode { barcode, rfid }

/// The four choices at Gate In for where a received batch ends up — see
/// AppController.receiveLocationMode.
///
/// [empty] — "just know it's in the warehouse" — is the default (see
/// AppController.receiveLocationMode) and takes no input at all: nothing is
/// picked, nothing is asked, and committing puts up no putaway task —
/// functionally identical to [defer] today, kept as its own value only so a
/// distinct chip/label survives if the two are ever asked to diverge again.
/// The other three modes are opt-in, tucked behind ScanScreen's "ตัวเลือกอื่น"
/// toggle so a terminal that never touches them keeps behaving exactly like
/// this one.
enum ReceiveLocationMode { auto, manual, empty, defer }

/// A batch that has been received (Gate In already committed) and now has to
/// be physically carried to a shelf — the Directed Putaway task ScanScreen
/// puts up straight after the commit.
///
/// The location is deliberately NOT written at Gate In time any more. A box
/// isn't on a shelf because someone picked that shelf on a form; it's on a
/// shelf once someone actually walked it there. So Gate In lands the batch as
/// warehouse-with-no-location ("รอจัดเก็บ", the same state the defer choice
/// produces), and the shelf is written only by [AppController.completePutaway]
/// once the operator has scanned the shelf's own barcode standing in front of
/// it. That also means an interrupted putaway degrades into exactly the
/// pending-putaway state the warehouse already knows how to work through,
/// rather than into a box the system believes is shelved and isn't.
class PutawayTask {
  final List<String> tags;

  /// Where the system says this batch goes (auto mode). Null in manual mode:
  /// the operator finds a free spot themselves and whatever they scan on
  /// arrival becomes the answer.
  final Map<String, String>? assigned;
  final String whName;
  PutawayTask(
      {required this.tags, required this.assigned, required this.whName});

  bool get isDirected => assigned != null;
}

enum ResultKind { ok, err, warn, info }

class ScanResult {
  final ResultKind kind;
  final String tag;
  final String msg;
  const ScanResult(this.kind, this.tag, this.msg);
}

class Toast {
  final String title;
  final String sub;
  final ResultKind kind;
  const Toast(this.title, this.sub, this.kind);
}

/// The single orchestrator for the whole PDA app — a Dart port of the mockup's
/// `Component`, backed by the real SmartTrace REST API and the Zebra reader.
///
/// Identity is split in two on purpose:
///
///  * The **device** authenticates, once, with a service account stored in
///    [Prefs] and stays signed in for good. Its provisioned warehouse/gate
///    ([Prefs.deviceWh]/[Prefs.deviceGate]) is only ever a starting suggestion
///    for the report screen's picker below — the same handheld may work
///    different gates across a shift.
///  * The **operator** is a row of the WMS employee master ([Employee]) chosen
///    by scanning their badge. There is no account and no password behind it,
///    so people are managed entirely from the web app's "พนักงาน" page.
///
/// Every badge-in lands on the report screen, which asks the operator to
/// confirm a warehouse then a gate. If there is only one warehouse, the
/// picker jumps straight to that warehouse's gate list; if there is only one
/// gate, it confirms the post outright. See [postConfirmed],
/// [selectPendingWh], [confirmPost].
class AppController extends ChangeNotifier with WidgetsBindingObserver {
  final ApiClient api;
  final Prefs prefs;
  final RfidService rfid;

  /// This terminal's own LAN address. Tests pass a fixed value; the device
  /// reads its Wi-Fi interface.
  final Future<String?> Function() readLanIp;

  AppController({
    required this.api,
    required this.prefs,
    required this.rfid,
    Future<String?> Function()? readLanIp,
  }) : readLanIp = readLanIp ?? readDeviceLanIpv4 {
    WidgetsBinding.instance.addObserver(this);
  }

  bool _closed = false;

  @override
  void notifyListeners() {
    if (!_closed) super.notifyListeners();
  }

  /// A backgrounded PDA has no business still sweeping RFID — a screen
  /// backgrounded mid-inventory (trigger held through the recents/home
  /// button, or just left running) kept the antenna going, and with nothing
  /// on screen to drain it the native side's tag-read events piled up
  /// against the main thread's message queue for as long as backgrounding
  /// lasted. Coming back to the app then meant working through that entire
  /// backlog before it could respond to anything — which is exactly what
  /// "freezes after being used for a while, especially after the recents
  /// button" looks like from the outside. MainActivity.onPause/onStop does
  /// the same stopInventory() call natively, as a second line of defense in
  /// case the engine is too busy to run this Dart-side listener promptly.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        rfid.stopInventory();
        if (state == AppLifecycleState.paused) {
          // Screen off or locked: say so now, instead of letting the dashboard
          // wait for the heartbeat to time out.
          _screenAsleep = true;
          unawaited(_reportDevicePresence(sleeping: true));
        }
        break;
      case AppLifecycleState.resumed:
        _screenAsleep = false;
        // DataWedge re-asserts its own default (enabled) scanner state on
        // some devices whenever the foreground app regains focus, silently
        // undoing setScanInputMode's earlier disable — reapply it every
        // time this app comes back, not just when the toggle itself moves.
        if (_usesZebraSdk) {
          _syncBarcodeScannerForScreen();
        }
        // A backgrounded isolate stops the heartbeat timer. Without a ping on
        // the way back, the dashboard keeps the handheld offline until the
        // next tick, which may be long after the operator is already working.
        // If the chip is still offline, retry auth+state immediately —
        // waiting for the next periodic tick is what made "open the app"
        // look like a long hang before it went green.
        // Always report the screen is on again, so the dashboard leaves
        // "พักจอ" at once; a retry of the connection is on top of that.
        unawaited(_reportDevicePresence());
        if (!_liveConnected) {
          unawaited(retryConnection());
        }
        break;
      case AppLifecycleState.detached:
        break;
    }
  }

  // ── screen + shift ──────────────────────────────────────────────────────
  Screen screen = Screen.boot;
  StateSnapshot? S;

  /// True once this session has proved the backend is reachable — a
  /// successful heartbeat, `GET /api/state`, or an open SSE stream. `S`
  /// alone can't answer this: it's also populated eagerly at boot from
  /// [Prefs.stateCache] so a terminal with no network yet still has
  /// employee/box data to show, and a fresh warehouse with zero boxes
  /// registered is a perfectly valid live connection too, so nothing about
  /// the snapshot's *contents* can stand in for this.
  bool _liveConnected = false;

  /// The operator currently holding the device — null whenever it is locked.
  Employee? emp;

  /// Display name of [emp]; kept as a plain string because it is what gets
  /// written to `recorder` and shown in every header.
  String get user => emp?.name ?? '';

  String wh = '';
  String gate = '';

  /// Badged in but hasn't picked a warehouse/gate for this visit to the
  /// report screen yet — the "งานหลัก" action buttons stay hidden behind a
  /// เลือกคลัง/เลือกประตู list until this flips true. Reset on every fresh
  /// badge-in by [_resetPost]; auto-true when there is truly nothing to pick
  /// (a single warehouse with a single gate) or the operator is a viewer who
  /// only searches and never needs a post at all.
  bool postConfirmed = false;

  /// The warehouse picked mid-flow, before a gate has been chosen for it —
  /// separate from [wh] (the *confirmed* post) so the report screen's list
  /// doesn't clobber [isVisiting]/employee ranking while a pick is still in
  /// progress.
  String? pendingWh;

  // ── scanning ────────────────────────────────────────────────────────────
  String mode = 'in'; // 'in' | 'out'
  final List<String> queue = [];

  /// Per-tag condition flagged on the Gate In queue — 'hold' or 'damage'
  /// instead of the default 'warehouse' landing spot. Gate Out never reads
  /// this (a damaged box can't ship — the server already refuses that), it
  /// only ever applies to [doCommit]'s 'in' branch.
  final Map<String, String> queueConditions = {};

  void setQueueCondition(String tag, String? condition) {
    if (condition == null) {
      queueConditions.remove(tag);
    } else {
      queueConditions[tag] = condition;
    }
    notifyListeners();
  }

  String scanVal = '';
  ScanResult? lastResult;

  /// Set right after a successful Gate In commit in auto/manual mode — see
  /// [PutawayTask]. ScanScreen switches to the putaway step while it's
  /// non-null; null the rest of the time.
  PutawayTask? putawayTask;

  /// Abandons the putaway task without shelving anything. The batch stays
  /// exactly where the commit left it — received, no location, i.e. "รอ
  /// จัดเก็บ" — which is a real, workable warehouse state someone can pick up
  /// later, not a loss. Deliberately not called "cancel": the receiving part
  /// already happened and is not being undone.
  void dropPutawayTask() {
    putawayTask = null;
    notifyListeners();
  }

  /// Puts one box on a shelf in this warehouse, under the signed-in
  /// operator's name. Every screen that shelves a box goes through here.
  Future<void> putawayBox(String tag, Map<String, String> location) =>
      api.putawayBox(tag,
          wh: wh,
          zone: location['zone'] ?? '',
          rack: location['rack'] ?? '',
          shelf: location['shelf'] ?? '',
          slot: location['slot'] ?? '',
          employeeId: emp?.id,
          recorder: emp?.name);

  /// Writes the shelf onto every box in the task — the point at which the
  /// system is finally allowed to believe these boxes are on that shelf,
  /// because the operator has just scanned the shelf's own barcode while
  /// standing at it. Returns the tags that failed, empty on full success.
  Future<List<String>> completePutaway(Map<String, String> location) async {
    final task = putawayTask;
    if (task == null) return const [];
    busy = true;
    notifyListeners();
    final failed = <String>[];
    for (final tag in task.tags) {
      try {
        await putawayBox(tag, location);
      } catch (_) {
        failed.add(tag);
      }
    }
    if (failed.isEmpty) putawayTask = null;
    busy = false;
    notifyListeners();
    if (failed.isEmpty) await refresh();
    return failed;
  }

  // out form
  String outCustomer = '';

  /// The customer set for this gate on the web; offered first when shipping.
  String gateCustomer = '';
  String outPlate = '';
  String outDriver = '';
  String outVehicleType = '';
  String outVehicleTypeOther = '';
  String inNote = '';

  // in form (vehicle info)
  String inPlate = '';
  String inDriver = '';
  String inVehicleType = '';
  String inVehicleTypeOther = '';

  // ── รับเข้า: where the batch lands ──────────────────────────────────────
  /// Which of the four choices the operator picked for this Gate In batch.
  /// [empty] — received into the warehouse, no shelf decided — is the
  /// default: it's what a batch is the moment it clears the gate, before
  /// anyone has walked it anywhere. The other three (ตามระบบแนะนำ, เลือกเอง,
  /// รอ Putaway) are opt-in, behind ScanScreen's "ตัวเลือกอื่น" toggle.
  ReceiveLocationMode receiveLocationMode = ReceiveLocationMode.empty;
  Map<String, String>? _suggestedLocation;
  Map<String, String>? get suggestedLocation => _suggestedLocation;
  bool suggestingLocation = false;

  /// True when the last [_fetchSuggestedLocation] call itself failed (network
  /// error, endpoint not deployed yet, auth, …) — kept separate from
  /// [suggestedLocation] being null, which means the request *succeeded* and
  /// the server genuinely had no empty shelf to offer. Conflating the two
  /// showed "ไม่พบชั้นวางว่าง" even when the real problem was the call never
  /// reaching the server, which reads as a data problem when it's actually a
  /// connectivity/deployment one.
  bool suggestLocationFailed = false;

  /// The actual reason [suggestLocationFailed] is true — an ApiException's own
  /// Thai message (a real HTTP status the server sent back: 404 means this
  /// endpoint isn't live on whatever the app is talking to, 400/500 means
  /// something else) when there is one, otherwise a generic "can't reach the
  /// server" for a plain network/timeout failure. `online` being true only
  /// means the last lightweight health poll succeeded — it says nothing about
  /// whether this specific route exists or answers on the server actually
  /// serving it, so showing the real error here (instead of just "offline?")
  /// is what makes an "I'm online but this still fails" report diagnosable.
  String? suggestLocationFailedDetail;

  /// 'no_master_locations' | 'all_occupied' | null — set on a successful
  /// call whenever [suggestedLocation] comes back null, so the UI can say
  /// something more specific than a flat "not found" (see
  /// ApiClient.suggestLocation).
  String? suggestLocationEmptyReason;

  void setReceiveLocationMode(ReceiveLocationMode m) {
    receiveLocationMode = m;
    notifyListeners();
    if (m == ReceiveLocationMode.auto) _fetchSuggestedLocation();
  }

  /// Re-asks the server for an empty shelf — called whenever "ตามที่ระบบ
  /// แนะนำ" is picked, and again after a commit so the next batch doesn't
  /// see a shelf that was just filled by the one before it.
  Future<void> _fetchSuggestedLocation() async {
    suggestingLocation = true;
    suggestLocationFailed = false;
    notifyListeners();
    try {
      final result = await api.suggestLocation(wh);
      _suggestedLocation = result.suggestion;
      suggestLocationEmptyReason = result.reason;
    } on ApiException catch (e) {
      _suggestedLocation = null;
      suggestLocationEmptyReason = null;
      suggestLocationFailed = true;
      suggestLocationFailedDetail = 'HTTP ${e.status}: ${e.message}';
    } catch (_) {
      _suggestedLocation = null;
      suggestLocationEmptyReason = null;
      suggestLocationFailed = true;
      suggestLocationFailedDetail = null;
    } finally {
      suggestingLocation = false;
      notifyListeners();
    }
  }

  /// Re-runs the last suggest-location request — the retry the auto-mode
  /// error message promises but, until this existed, had no button behind it.
  void retrySuggestedLocation() => _fetchSuggestedLocation();

  /// Where a "รอ Putaway" batch actually sits in the meantime — just the
  /// warehouse it's being received into, pulled from the same DB-backed `S`
  /// every other location field on this screen reads from. There's no
  /// separate "holding zone" concept in the data model (a box with no
  /// location is literally just "somewhere in this warehouse, not yet
  /// shelved" — see TrackScreen's "รอจัดเก็บ"), so this is the most specific
  /// truthful answer to "where is it" without inventing one.
  String get pendingPutawayLocationLabel => S?.whName(wh) ?? wh;

  void _clearReceiveLocation() {
    receiveLocationMode = ReceiveLocationMode.empty;
    _suggestedLocation = null;
    suggestLocationFailed = false;
    suggestLocationFailedDetail = null;
    suggestLocationEmptyReason = null;
  }

  // ── connectivity / offline ──────────────────────────────────────────────
  bool online = true;
  final List<OutboxTx> outbox = [];

  // ── track ───────────────────────────────────────────────────────────────
  String trackVal = '';
  String trackTag = '';
  bool trackTried = false;

  /// Distinct tags found while sweeping in RFID mode on TrackScreen, in the
  /// order first seen. A held trigger reads the same tag dozens of times a
  /// second — only the first read of each tag lands here (see
  /// _onReaderTag's Screen.track case), which is what makes "5 tags in the
  /// pile" resolve to exactly 5 rows instead of a beep/flash storm.
  final List<String> trackRfidHits = [];

  /// Same idea as [trackRfidHits], for CycleCountScreen's RFID sweep — a
  /// stock take used to be barcode-only even though the physical trigger was
  /// already allowlisted to arm the antenna on this screen (_onReaderTrigger)
  /// and the server's /scan endpoint already resolves EPC/TID on its own
  /// (see that screen's _submitScan comment); the one missing piece was a
  /// Screen.cycleCount case here to actually do something with a found tag.
  /// CycleCountScreen watches this, POSTs any new entry the same way a
  /// barcode read would, then clears it — this list is just the hand-off,
  /// not the count itself (that's server state, S._session).
  final List<String> cycleCountRfidHits = [];

  /// A closed count round takes its finds with it: the next round has to hear
  /// the same tags again.
  void resetCycleCountHits() {
    cycleCountRfidHits.clear();
    _unresolvedRfidWarned.clear();
  }

  /// Same idea as [trackRfidHits] but for barcode mode: every distinct box a
  /// scan (or a completed typed code) has resolved to, in the order found.
  /// Without this, a keyboard-wedge scanner that doesn't clear the field
  /// between reads left each new scan's characters landing after the
  /// previous one's leftover text — two genuinely different barcodes
  /// concatenating into one garbled search string instead of becoming two
  /// results.
  final List<String> trackBarcodeHits = [];

  /// Raw EPCs that have already surfaced the "tag doesn't match any box"
  /// toast this screen visit, on Track/Cycle Count's RFID sweep — without
  /// this, a foreign/unbound tag sitting in the pile re-warns on every one
  /// of the dozens of reads a second a held trigger produces, drowning out
  /// everything else. Cleared alongside the hit lists in goTrack()/
  /// goCycleCount() so a fresh visit re-warns instead of staying silent
  /// forever because of what a previous visit already saw.
  final Set<String> _unresolvedRfidWarned = {};

  /// Called from _onReaderTag's Screen.track/Screen.cycleCount cases when a
  /// read resolves to nothing on file — previously a silent no-op
  /// indistinguishable from "the reader isn't picking anything up at all".
  /// [decoded] is resolveTag's best-effort text so the toast shows something
  /// readable when the tag *did* carry an ASCII payload, falling back to the
  /// raw hex only when even that failed.
  void _warnUnresolvedRfid(String rawEpc, String decoded) {
    if (!_unresolvedRfidWarned.add(rawEpc)) return;
    toastMsg('ไม่พบกล่องที่ตรงกับแท็กนี้',
        decoded.isNotEmpty ? decoded : rawEpc, ResultKind.warn);
  }

  /// Clears whichever of [trackRfidHits]/[trackBarcodeHits] matches the
  /// current scan mode — the "ล้าง" button TrackScreen shows once there's
  /// something to clear. A sweep that picked up the wrong pile, or a search
  /// left over from the last box looked up, previously had no way back to
  /// empty short of leaving the screen and coming back (which also nukes
  /// trackVal/trackBox — more than the operator actually wanted gone).
  void clearTrackHits() {
    if (scanInputMode == ScanInputMode.rfid) {
      trackRfidHits.clear();
    } else {
      trackBarcodeHits.clear();
    }
    notifyListeners();
  }

  // ── settings ────────────────────────────────────────────────────────────
  RfidStatus rfidStatus = const RfidStatus(RfidState.idle, '');
  String? connError;
  bool busy = false;

  Toast? toast;
  Timer? _toastTimer;
  final _rnd = Random();
  StreamSubscription? _tagSub, _trigSub, _statusSub, _barcodeSub, _rawTagSub;
  final _realtime = RealtimeService();
  Timer? _realtimeDebounce;
  Future<void>? _refreshInFlight;
  bool _refreshAgain = false;
  Timer? _offlineDialogDebounce;
  Timer? _deviceHeartbeatTimer;
  String? _cachedLanIp;
  // MC3390R and TC501 own the UHF RFID SDK. TC52 and other Zebra terminals use
  // the native DataWedge SDK for their physical barcode imager, while a
  // normal Android device stays on the app's barcode/manual input path.
  bool _hasIntegratedRfid = false;
  bool _handheldInfoResolved = false;
  bool _usesZebraSdk = false;
  bool get hasIntegratedRfid =>
      _hasIntegratedRfid ||
      (!_handheldInfoResolved &&
          const {'mc3390r', 'tc501'}.contains(prefs.deviceModel));
  bool get usesZebraSdk => _usesZebraSdk;

  // ═══════════════════════ lifecycle ═══════════════════════════════════════
  Future<void> init() async {
    scanInputMode = prefs.scanInputMode == 'rfid'
        ? ScanInputMode.rfid
        : ScanInputMode.barcode;
    api.baseUrl = prefs.baseUrl;
    api.token = prefs.token;
    api.reauthenticate = _deviceLogin;

    // Never hold the first visible screen behind decoding an older, possibly
    // multi-megabyte cache. The badge page updates as soon as it is restored.
    screen = Screen.login;
    notifyListeners();

    // Decode the old cache off-thread in parallel with the network probe.
    // Waiting for a multi-megabyte legacy cache here used to delay the online
    // heartbeat and the first usable screen.
    final cachedState = prefs.loadStateCache();

    outbox
      ..clear()
      ..addAll(prefs.outbox
          .map((e) => OutboxTx.fromJson(Map<String, dynamic>.from(e))));

    wh = prefs.deviceWh;
    gate = prefs.deviceGate;

    // LAN lookup used to sit on the critical path of the first heartbeat
    // (NetworkInterface.list can stall on Android). Start it now so a later
    // presence ping can attach the address without delaying "online".
    unawaited(_prefetchLanIp());

    // Barcode/RFID listeners do not need the model string. Hardware detect
    // used to run first and hold the backend connect — the chip stayed
    // offline for no server-related reason.
    _tagSub = registeredRfidBatches.listen(_onReaderBatch);
    _rawTagSub = rfid.tagBatches.listen(_onReceiveBatch);
    _trigSub = rfid.triggers.listen(_onReaderTrigger);
    rfid.ensureListening();
    _barcodeSub = rfid.barcodes.listen(deliverBarcode);
    _statusSub = rfid.status.listen((s) {
      rfidStatus = s;
      if (s.state == RfidState.connected) {
        rfid.setPowerPercent(prefs.rfidPowerPercent);
        rfid.setRfidSoundId(prefs.rfidSoundId);
        rfid.setSoundVolume(prefs.rfidSoundVolume);
      }
      notifyListeners();
    });

    final hardware = _detectHandheldHardware();
    _connectRealtime();
    final loading = _ensureAuthAndState();

    final cached = await cachedState;
    if (!_closed && cached != null && S == null) {
      S = StateSnapshot.fromJson(cached);
      notifyListeners();
    }

    // Leave the splash immediately. The 420ms hold only delayed the login
    // chip; auth is already in flight.
    // Device setup is an explicit operator action, never the landing screen.
    // A fresh terminal still opens the badge page; its setup button is the
    // deliberate entry point into provisioning.
    await hardware;
    if (deviceConfigured) {
      _connectReader();
    }
    notifyListeners();

    await loading; // never throws — errors land in connError
    if (!_handheldInfoResolved) {
      await _restoreHandheldProfileFromServer();
    }
    _startDeviceHeartbeat();
    if (screen == Screen.deviceSetup) _autoSelectSinglePost();
    notifyListeners();
  }

  void _connectRealtime() {
    _realtime.connect(
      baseUrl: () => api.baseUrl,
      token: () => api.token,
      onStateChanged: _onRealtimeStateChanged,
      onConnectivity: _onRealtimeConnectivity,
    );
  }

  Future<void> _prefetchLanIp() async {
    final ip = await readLanIp();
    if (ip != null) _cachedLanIp = ip;
  }

  /// Signs in with the terminal's own service credentials. Also used as
  /// [ApiClient.reauthenticate], so an expired token mid-shift is renewed
  /// transparently instead of failing an operator's commit.
  Future<bool> _deviceLogin({Duration? timeout}) async {
    final request = api.login(prefs.username, prefs.password);
    final r = timeout == null ? await request : await request.timeout(timeout);
    final token = r['token'] as String?;
    prefs.token = token;
    api.token = token;
    if (token != null && token.isNotEmpty) {
      // SSE started at boot with no token and would otherwise sit on its
      // retry timer. Kick it now so "online" does not wait another 2s.
      _connectRealtime();
    }
    return token != null && token.isNotEmpty;
  }

  /// Ensures the device is authenticated and the state snapshot is current.
  Future<void> _ensureAuthAndState() async {
    try {
      if (api.token == null || api.token!.isEmpty) await _deviceLogin();
      // Presence + chip go green from a cheap authenticated ping. GET
      // /api/state can be a large snapshot and used to be the only thing
      // that flipped connected — that's why the first open felt slow.
      _startDeviceHeartbeat();
      await refresh();
      connError = null;
    } on ApiException catch (e) {
      // A stale token normally self-heals inside ApiClient; this covers the
      // case where the *stored* token was rejected before any retry could run.
      if (e.status == 401) {
        try {
          await _deviceLogin();
          _startDeviceHeartbeat();
          await refresh();
          connError = null;
          return;
        } catch (e2) {
          connError = _msg(e2);
        }
      } else {
        connError = e.message;
      }
    } catch (e) {
      connError = _msg(e);
    }
  }

  String get _devicePresenceName => prefs.deviceName.isNotEmpty
      ? prefs.deviceName
      : HandheldProfile.capabilityFor(prefs.deviceModel)?.presenceName ??
          'PDA Scanner';

  static const _heartbeatSeconds = 5;

  /// A presence heartbeat is intentionally independent from a scan: an idle
  /// TC52 is still connected and must remain visible to the dashboard.
  void _startDeviceHeartbeat() {
    _deviceHeartbeatTimer?.cancel();
    _reportDevicePresence();
    _deviceHeartbeatTimer = Timer.periodic(
      const Duration(seconds: _heartbeatSeconds),
      (_) => _reportDevicePresence(),
    );
  }

  /// True from the moment the screen goes dark until it comes back. Periodic
  /// ticks stay quiet meanwhile, so they cannot overwrite the sleeping report.
  bool _screenAsleep = false;

  /// What the last presence report did, shown on the settings screen so a
  /// handheld that does not appear on the dashboard can be diagnosed on site.
  String presenceNote = '';

  void _setPresenceNote(String note) {
    if (presenceNote == note) return;
    presenceNote = note;
    notifyListeners();
  }

  Future<void> _reportDevicePresence({bool sleeping = false}) async {
    if (_screenAsleep && !sleeping) return;
    if (!deviceConfigured) {
      _setPresenceNote('ยังไม่ได้ตั้งค่าเครื่อง');
      return;
    }
    if (api.baseUrl.trim().isEmpty) {
      _setPresenceNote('ไม่มีที่อยู่เซิร์ฟเวอร์');
      return;
    }
    if (api.token == null || api.token!.isEmpty) {
      _setPresenceNote('ยังไม่มี token ของเครื่อง');
      return;
    }
    // Do not wait on the live-state flag. That flag follows the SSE stream,
    // and a stream that has not connected yet (or just dropped) is exactly
    // when the dashboard most needs a REST heartbeat to tell an idle but
    // reachable TC52 apart from one that is actually offline.
    if (!deviceConfigured || api.baseUrl.trim().isEmpty) return;
    if (api.token == null || api.token!.isEmpty) return;
    try {
      await api.heartbeatDevice(
        name: _devicePresenceName,
        model: prefs.deviceModel,
        ipAddress: _cachedLanIp,
        warehouseId: wh.isEmpty ? null : wh,
        gateNo: int.tryParse(gate),
        hasIntegratedRfid: hasIntegratedRfid,
        usesZebraSdk: usesZebraSdk,
        employeeId: emp?.id,
        employeeName: emp?.name,
        heartbeatSeconds: _heartbeatSeconds,
        sleeping: sleeping,
      );
      if (!sleeping) _markLiveFromPresence();
      _setPresenceNote('ส่งสถานะสำเร็จ ${DateTime.now().toIso8601String().substring(11, 19)}');
      final ip = _cachedLanIp ?? await readLanIp();
      if (ip != null && ip != _cachedLanIp) {
        _cachedLanIp = ip;
        await api.heartbeatDevice(
          name: _devicePresenceName,
          model: prefs.deviceModel,
          ipAddress: ip,
          warehouseId: wh.isEmpty ? null : wh,
          gateNo: int.tryParse(gate),
          hasIntegratedRfid: hasIntegratedRfid,
          usesZebraSdk: usesZebraSdk,
          employeeId: emp?.id,
          employeeName: emp?.name,
          heartbeatSeconds: _heartbeatSeconds,
          sleeping: sleeping,
        );
      }
    } catch (e) {
      // Presence must never interrupt a scan workflow; the next interval
      // tries again when Wi-Fi or authentication recovers.
      _setPresenceNote('ส่งไม่สำเร็จ: ${e.toString().split('\n').first}');
    }
  }

  /// Heartbeat succeeding is enough to show online — do not wait for the
  /// full warehouse snapshot or the SSE socket.
  void _markLiveFromPresence() {
    if (_liveConnected && connError == null) return;
    _liveConnected = true;
    connError = null;
    notifyListeners();
  }

  /// Explicit reconnect for the badge screen's small online/offline
  /// indicator — tap it and it actually tries, instead of only ever
  /// discovering connectivity changed on the next unrelated network call.
  /// [_liveConnected] otherwise only ever goes true (see [refresh]); this is
  /// the one place it's allowed back to false, so the indicator doesn't keep
  /// showing "online" from an earlier session after a live probe just
  /// failed. Returns the resulting [connected] state so the caller can
  /// decide whether to say anything more (see login_screen's connectivity
  /// icon, which surfaces a "ตั้งค่าระบบ" prompt only when this is false).
  Future<bool> retryConnection() async {
    await _ensureAuthAndState();
    if (connError != null) _liveConnected = false;
    notifyListeners();
    return connected;
  }

  /// The server's active system. Inventory shows the item fields on receive.
  String activeSystemId = '';
  List<Map<String, dynamic>> inventoryItems = const [];
  bool get inventoryMode => activeSystemId == 'inventory';

  /// Asks the server which system runs and, in Inventory, loads the items.
  /// A failure leaves the terminal in its usual (non-Inventory) mode.
  Future<void> loadInventoryItems() async {
    try {
      activeSystemId = await api.activeSystemId();
      if (inventoryMode) inventoryItems = await api.listItems();
    } catch (_) {}
    notifyListeners();
  }

  /// Inventory: a new purchase order for one receive, with one line for
  /// [itemName] and [qty] boxes. Returns its id (PO-yyyymmdd-hhmmss).
  Future<String> openReceivePo({
    required String supplier,
    required String itemName,
    required int qty,
  }) async {
    final itemId = await itemIdFor(itemName);
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final date = '${now.year}-${two(now.month)}-${two(now.day)}';
    final id =
        'PO-${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}${two(now.second)}';
    await api.createPurchaseOrder({
      'id': id,
      'supplier': supplier,
      'poDate': date,
      'poTime': '${two(now.hour)}:${two(now.minute)}',
      'requestedBy': user,
      'lines': [
        {'itemId': itemId, 'qty': qty},
      ],
    });
    return id;
  }

  /// The item id for [name]; a name not on file is created with [category].
  Future<String> itemIdFor(String name, {String category = ''}) async {
    final key = name.trim().toLowerCase();
    for (final it in inventoryItems) {
      if ((it['name'] ?? '').toString().trim().toLowerCase() == key) {
        return it['id'].toString();
      }
    }
    final created = await api.createItem(name: name.trim(), category: category);
    inventoryItems = [...inventoryItems, created];
    notifyListeners();
    return created['id'].toString();
  }

  Future<void> refresh() {
    final active = _refreshInFlight;
    if (active != null) return active;
    final request = _refreshLoop();
    _refreshInFlight = request;
    unawaited(request.then((_) {
      if (identical(_refreshInFlight, request)) _refreshInFlight = null;
    }, onError: (Object _, StackTrace __) {
      if (identical(_refreshInFlight, request)) _refreshInFlight = null;
    }));
    return request;
  }

  Future<void> _refreshLoop() async {
    do {
      _refreshAgain = false;
      final json = await api.getState();
      if (_closed) return;
      S = StateSnapshot.fromJson(json);
      _liveConnected = true;
      notifyListeners();
      await prefs.saveStateCache(json);
    } while (_refreshAgain);
  }

  /// Debounced so a burst of several 'state' pings close together (e.g. a
  /// bulk edit on the web app) triggers one refetch, not one per ping.
  void _onRealtimeStateChanged() {
    _realtimeDebounce?.cancel();
    _realtimeDebounce = Timer(const Duration(milliseconds: 300), () {
      if (_refreshInFlight != null) {
        // The first request may have started before this event. Run exactly
        // one trailing fetch after it, instead of piling up overlapping
        // decode/cache writes on the UI isolate.
        _refreshAgain = true;
        return;
      }
      // A dropped refresh here just waits for the next ping (or the next
      // local action's own refresh()) — nothing else depends on it landing.
      refresh().catchError((_) {});
    });
  }

  /// Bumped exactly when live connectivity transitions from up to down —
  /// never on a routine retry attempt, never on any other notifyListeners()
  /// call. root_screen.dart's _OfflineAlertListener watches this via
  /// context.select to show a one-shot offline AlertDialog regardless of
  /// which screen is on top, so a Wi-Fi blip surfaces once, not on every
  /// heartbeat the SSE stream misses while it reconnects.
  int offlineEventId = 0;

  /// Realtime up/down signal from the SSE stream (see RealtimeService) —
  /// the connection to the backend dying is usually known within moments,
  /// not only whenever the next unrelated REST call happens to fail. This is
  /// the one place [_liveConnected] is allowed back to false; [refresh]
  /// itself only ever sets it true.
  void _onRealtimeConnectivity(bool up) {
    final wasConnected = _liveConnected;
    _liveConnected = up;
    if (up) {
      // A blip that recovers inside the debounce window below must not
      // still pop the dialog a moment later — the connection is back
      // before the operator would even see it.
      _offlineDialogDebounce?.cancel();
      connError = null;
      // Walked back into signal after queuing scans in a dead zone: sync
      // straight to the server in the background, no operator action
      // needed. Only worth trying if there's actually something queued and
      // this isn't the very first connect of the session (nothing to flush
      // yet either way, and it would race the boot-time refresh()).
      if (!wasConnected && outbox.isNotEmpty) flushOutbox();
      _reportDevicePresence();
    } else {
      // Deliberately left null when nothing more specific is known — the
      // dialog and the reconnect sheet both have their own wording for
      // "just offline", and echoing a generic string here only made the
      // alert repeat its own title back as the body.
      //
      // The SSE stream's own retry loop (RealtimeService's exponential
      // backoff, starting at 2s) can reconnect well inside a few seconds
      // of a routine blip — an idle-timeout proxy killing the long-lived
      // connection, a brief Wi-Fi drop — so firing the modal the instant
      // `up` goes false meant it was still on screen (it doesn't
      // auto-dismiss) well after the chip already read "online" again.
      // Only count it as a real outage, worth interrupting the operator
      // for, if it's still down after this debounce window.
      if (wasConnected) {
        _offlineDialogDebounce?.cancel();
        _offlineDialogDebounce = Timer(const Duration(seconds: 4), () {
          if (!_liveConnected) {
            offlineEventId++;
            notifyListeners();
          }
        });
      }
    }
    notifyListeners();
  }

  /// Human-readable message for an arbitrary error. Strips the leading
  /// `SomethingException: ` that Dart prepends — matching only at the start so
  /// `ClientException: Failed to fetch` doesn't get mangled into `ClientFailed`.
  String _msg(Object e) {
    if (e is ApiException) return e.message;
    final s = e.toString();
    // A dead/unreachable Base URL surfaces as some flavor of SocketException
    // wrapped inside http's ClientException — verbatim, that's e.g.
    // "ClientException with SocketException: No route to host (OS Error: No
    // route to host, errno = 113), address = 192.168.1.149", which the regex
    // below can't clean up (the wrapper reads "...Exception with Socket...:",
    // not "...Exception: ", so it never matches) and which means nothing to
    // an operator anyway. Same underlying cause — this terminal's network
    // can't currently reach the address in Settings — whatever the exact OS
    // errno, so one Thai message covers all of them.
    if (s.contains('SocketException') ||
        s.contains('No route to host') ||
        s.contains('Network is unreachable') ||
        s.contains('Connection refused') ||
        s.contains('Failed host lookup')) {
      return 'เชื่อมต่อเซิร์ฟเวอร์ไม่ได้ — ตรวจสอบว่าเครื่องนี้อยู่ในเครือข่าย/Wi-Fi เดียวกับเซิร์ฟเวอร์ และ Base URL ในหน้าตั้งค่าถูกต้อง';
    }
    if (e is TimeoutException) {
      return 'เชื่อมต่อเซิร์ฟเวอร์ไม่สำเร็จ (หมดเวลา) — ลองใหม่อีกครั้ง';
    }
    final m = RegExp(r'^[A-Za-z_]*(Exception|Error): ').firstMatch(s);
    return m == null ? s : s.substring(m.end);
  }

  /// Public entry point for [_msg] — screens whose own try/catch around an
  /// `api.*` call has nowhere else to turn a raw error into the same
  /// operator-facing Thai text `applyConnection`/`_ensureAuthAndState` use
  /// (see login_screen.dart's PIN flows).
  String errorMessage(Object e) => _msg(e);

  @override
  void dispose() {
    _closed = true;
    WidgetsBinding.instance.removeObserver(this);
    _toastTimer?.cancel();
    _tagSub?.cancel();
    _rawTagSub?.cancel();
    _trigSub?.cancel();
    _statusSub?.cancel();
    _barcodeSub?.cancel();
    _realtimeDebounce?.cancel();
    _offlineDialogDebounce?.cancel();
    _deviceHeartbeatTimer?.cancel();
    _realtime.dispose();
    super.dispose();
  }

  // ═══════════════════════ helpers (mirror desktop) ════════════════════════
  String pad(int n, [int w = 4]) => n.toString().padLeft(w, '0');
  String _dstr(DateTime d) => '${d.year}-${pad(d.month, 2)}-${pad(d.day, 2)}';
  String _hms(DateTime d) =>
      '${pad(d.hour, 2)}${pad(d.minute, 2)}${pad(d.second, 2)}';
  String genDocNo(String p) =>
      '$p-${_dstr(DateTime.now())}-${_hms(DateTime.now())}';

  String fmtTs(String? s) {
    if (s == null || s.isEmpty) return '-';
    final d = DateTime.tryParse(s);
    if (d == null) return '-';
    final l = d.toLocal();
    return '${pad(l.day, 2)}/${pad(l.month, 2)}/${l.year} ${pad(l.hour, 2)}:${pad(l.minute, 2)}';
  }

  static const _thaiMonths = [
    'ม.ค.',
    'ก.พ.',
    'มี.ค.',
    'เม.ย.',
    'พ.ค.',
    'มิ.ย.',
    'ก.ค.',
    'ส.ค.',
    'ก.ย.',
    'ต.ค.',
    'พ.ย.',
    'ธ.ค.',
  ];

  /// Track-screen history timestamps: `23 ก.ย. 2569 10:45:55`.
  String fmtTsThai(String? s) {
    if (s == null || s.isEmpty) return '-';
    final d = DateTime.tryParse(s);
    if (d == null) return '-';
    final l = d.toLocal();
    return '${l.day} ${_thaiMonths[l.month - 1]} ${l.year + 543} '
        '${pad(l.hour, 2)}:${pad(l.minute, 2)}:${pad(l.second, 2)}';
  }

  bool _looksThaiGarbled(String t) => RegExp(r'[฀-๿]').hasMatch(t);

  // Thai-keyboard → Latin fallback (physical scanners sometimes emit Thai)
  static const _thaiMap = {
    'ๅ': '1',
    '/': '2',
    'ภ': '4',
    'ถ': '5',
    'ุ': '6',
    'ึ': '7',
    'ค': '8',
    'ต': '9',
    'จ': '0',
    'ๆ': 'q',
    'ไ': 'w',
    'ำ': 'e',
    'พ': 'r',
    'ะ': 't',
    'ั': 'y',
    'ี': 'u',
    'ร': 'i',
    'น': 'o',
    'ย': 'p',
    'ฟ': 'a',
    'ห': 's',
    'ก': 'd',
    'ด': 'f',
    'เ': 'g',
    '้': 'h',
    '่': 'j',
    'า': 'k',
    'ส': 'l',
    'ผ': 'z',
    'ป': 'x',
    'แ': 'c',
    'อ': 'v',
    'ิ': 'b',
    'ื': 'n',
    'ท': 'm',
  };
  String _dethaify(String t) {
    final sb = StringBuffer();
    for (final ch in t.split('')) {
      sb.write(_thaiMap[ch] ?? ch);
    }
    return sb.toString().toUpperCase();
  }

  String resolveTag(String raw) {
    final s = S;
    if (raw.isEmpty || s == null) return raw;
    if (s.boxesRaw.containsKey(raw)) return raw;
    final up = raw.toUpperCase();
    if (s.boxesRaw.containsKey(up)) return up;
    final lo = raw.toLowerCase();
    final f = s.boxesRaw.keys.where((k) => k.toLowerCase() == lo);
    if (f.isNotEmpty) return f.first;
    // RFID EPC/TID reads never match a tag key directly — look them up by
    // value (case-insensitive, since readers vary on hex casing).
    final byRfid = s.tagForCode(raw);
    if (byRfid != null) return byRfid;
    // A tag commissioned by this system carries the box's own barcode written
    // into the EPC bank as zero-padded ASCII (GET /api/rfid/encode/:tag), so a
    // read of BOX-010 arrives as 00000000000000424F582D303130. That resolves
    // through tagForCode only while `boxes.rfid` also holds it — a tag encoded
    // and stuck on a box but never bound through the API, or bound under a
    // different identifier, would otherwise read as "ไม่พบกล่องนี้ในระบบ" even
    // though the barcode it is carrying is sitting right there in the box
    // list. Decode and match that as a tag; anything that isn't a plausible
    // barcode comes back null and falls through untouched.
    // Padding is not always the byte 0x00 either — some writers pad with the
    // ASCII character '0', which decodes as part of the text ('00000BOX-010').
    // So each candidate from epcTagCandidates (whole text, the fixed 7-char
    // right-hand slice, then every shorter suffix) is checked against the box
    // list and the first one that names a real box wins. A suffix that matches
    // nothing is never adopted, so this can only ever find a box that exists.
    for (final cand in epcTagCandidates(raw)) {
      if (s.boxesRaw.containsKey(cand)) return cand;
      final cu = cand.toUpperCase();
      if (s.boxesRaw.containsKey(cu)) return cu;
      final cl = cand.toLowerCase();
      final hit = s.boxesRaw.keys.where((k) => k.toLowerCase() == cl);
      if (hit.isNotEmpty) return hit.first;
    }
    if (_looksThaiGarbled(raw)) {
      final fx = _dethaify(raw);
      if (s.boxesRaw.containsKey(fx)) return fx;
      final fl = fx.toLowerCase();
      final f2 = s.boxesRaw.keys.where((k) => k.toLowerCase() == fl);
      if (f2.isNotEmpty) return f2.first;
      return fx;
    }
    return raw;
  }

  // ═══════════════════════ toast ═══════════════════════════════════════════
  void toastMsg(String title,
      [String sub = '', ResultKind kind = ResultKind.ok]) {
    _toastTimer?.cancel();
    toast = Toast(title, sub, kind);
    notifyListeners();
    _toastTimer = Timer(const Duration(milliseconds: 2600), () {
      toast = null;
      notifyListeners();
    });
  }

  // ═══════════════════════ nav ═════════════════════════════════════════════
  bool get receiveShipOnly => prefs.receiveShipOnly;

  void setReceiveShipOnly(bool value) {
    prefs.receiveShipOnly = value;
    notifyListeners();
  }

  /// Screens the receive-and-ship system does not offer.
  static const _extraScreens = {
    Screen.moreHub,
    Screen.track,
    Screen.cycleCount,
    Screen.holdRelease,
    Screen.locationInquiry,
    Screen.transfer,
    Screen.rfidLocate,
    Screen.rfidInput,
    Screen.boxRegister,
    Screen.tagReadWrite,
    Screen.putaway,
  };

  void go(Screen s) {
    if (receiveShipOnly && _extraScreens.contains(s)) return;
    if (!hasIntegratedRfid &&
        (s == Screen.rfidLocate ||
            s == Screen.rfidInput ||
            s == Screen.boxRegister ||
            s == Screen.tagReadWrite)) {
      return;
    }
    screen = s;
    if (s != Screen.rfidLocate) rfidLocateSweepStep = false;
    if (s != Screen.boxRegister) boxRegisterRfidStep = false;
    _syncBarcodeScannerForScreen();
    notifyListeners();
  }

  /// One policy is used for the visible mode, physical trigger dispatcher,
  /// DataWedge scanner and RFID SDK. Returning a nullable mode means that the
  /// screen is not accepting input; it also prevents an old screen's mode from
  /// leaking into a new screen.
  ScanInputMode? get _effectiveInputMode {
    switch (screen) {
      case Screen.deviceSetup:
      case Screen.login:
      case Screen.holdRelease:
      case Screen.locationInquiry:
        return ScanInputMode.barcode;
      case Screen.scan:
        if (gateFormStep || putawayTask != null) return null;
        return scanInputMode;
      case Screen.track:
      case Screen.transfer:
      case Screen.putaway:
        return shelfStep ? ScanInputMode.barcode : scanInputMode;
      case Screen.cycleCount:
        return scanInputMode;
      case Screen.summary:
        return null;
      case Screen.receive:
        return receivePairEpc != null ? ScanInputMode.barcode : scanInputMode;
      case Screen.rfidInput:
      case Screen.settings:
      case Screen.tagReadWrite:
        return hasIntegratedRfid ? ScanInputMode.rfid : null;
      case Screen.rfidLocate:
        return rfidLocateSweepStep ? ScanInputMode.rfid : ScanInputMode.barcode;
      case Screen.boxRegister:
        return boxRegisterRfidStep ? ScanInputMode.rfid : ScanInputMode.barcode;
      case Screen.boot:
      case Screen.home:
      case Screen.moreHub:
        return null;
    }
  }

  /// Keep the imager and antenna mutually exclusive on integrated Zebra
  /// readers. The RFID SDK alone switches the shared hardware trigger there;
  /// DataWedge only delivers the decoded value and never toggles its plugin.
  /// On barcode-only Zebra devices, DataWedge follows the same screen policy.
  void _syncBarcodeScannerForScreen() {
    if (!_usesZebraSdk) return;
    final inputMode = _effectiveInputMode;
    // A navigation/sub-step/mode transition cancels any sweep started on the
    // previous state before handing the trigger to the next owner.
    rfid.stopInventory();
    rfid.setBarcodeTrigger(false);
    if (hasIntegratedRfid) {
      // Configure SDK trigger mode first/only. DataWedge's scanner plugin is
      // controlled by the SDK call, so never issue a parallel enable/disable.
      rfid.prepareBarcodeDataWedge();
      // BARCODE_MODE is the only state that should expose the imager. Treat
      // screens with no input target as RFID-owned but idle: the Dart trigger
      // dispatcher will refuse to start inventory, while the scanner plugin
      // remains disabled by RFIDAPI3.
      rfid.setRfidTriggerMode(inputMode != ScanInputMode.barcode);
    } else {
      rfid.setBarcodeScannerEnabled(inputMode == ScanInputMode.barcode);
    }
  }

  /// True once an operator has badged in on a provisioned device.
  bool get hasShift => emp != null && wh.isNotEmpty && gate.isNotEmpty;

  /// Where "back" lands: Home during a session, otherwise the badge screen.
  void backToHome() {
    screen = emp != null ? Screen.home : Screen.login;
    _syncBarcodeScannerForScreen();
    lastResult = null;
    notifyListeners();
  }

  /// Non-default "what does the system back control do right now" override.
  /// Every screen's back is exactly backToHome() — what handleSystemBack()
  /// falls through to below when this is null — except
  /// RfidLocateScreen's .locate step, whose back has to return to .pick,
  /// not exit to Home; that's local widget state AppController otherwise
  /// has no way to see. Set fresh every build by whichever screen needs it
  /// (see RfidLocateScreen.build), so it's never stale after a navigation.
  VoidCallback? systemBackOverride;

  /// What the Android system back control (3-button nav / edge-swipe gesture)
  /// does — always in-app navigation, never "exit the app". root_screen.dart
  /// blocks the framework's own pop entirely (PopScope(canPop: false)) and
  /// routes here instead, the same as every screen's own StickyHeader back
  /// arrow already does, so a hardware press and an on-screen tap behave
  /// identically. It is a no-op on the screens that are already at the top
  /// of the in-app flow — there's nowhere further back to go without exiting.
  void handleSystemBack() {
    if (systemBackOverride != null) {
      systemBackOverride!();
      return;
    }
    if (screen == Screen.home ||
        screen == Screen.login ||
        screen == Screen.boot) {
      return;
    }
    backToHome();
  }

  // ═══════════════════════ operator identity ═══════════════════════════════
  /// Everyone on the employee master who is fit to work, with the crew
  /// stationed at this device's warehouse listed first. People assigned
  /// elsewhere are still shown — staff get moved between warehouses for a day
  /// and refusing them would just generate a phone call.
  List<Employee> get employees {
    final raw = S?.employees.values ?? const [];
    final list = raw
        .whereType<Map>()
        .map((m) => Employee.fromJson(Map<String, dynamic>.from(m)))
        .where((e) => e.active && e.name.isNotEmpty)
        .toList();
    final last = prefs.lastEmpId;
    list.sort((a, b) {
      // Whoever used this terminal last goes first — on a device worked by
      // the same one or two people all week, that's almost always the person
      // holding it now, and it saves them scrolling for their own name.
      if (last.isNotEmpty) {
        final lastRank = (a.id == last ? 0 : 1) - (b.id == last ? 0 : 1);
        if (lastRank != 0) return lastRank;
      }
      final rank = _homeRank(a) - _homeRank(b);
      return rank != 0 ? rank : a.name.compareTo(b.name);
    });
    return list;
  }

  /// Employee id of the last person to start a shift on this device, or ''.
  /// The badge screen tags this row "ล่าสุด"; it changes ordering and nothing
  /// else — the PIN gate is identical either way.
  String get lastEmpId => prefs.lastEmpId;

  int _homeRank(Employee e) => (e.wh.isEmpty || e.wh == wh) ? 0 : 1;

  /// True when this employee belongs to a different warehouse than the one
  /// this terminal serves — surfaced as a note on screen, never a block.
  bool isVisiting(Employee e) => e.wh.isNotEmpty && wh.isNotEmpty && e.wh != wh;

  /// Patches the cached snapshot's `hasPin` flag for [employeeId] right after
  /// a successful `setEmployeePin` call. Without this, `S` (built from the
  /// last `/api/state` fetch, which can be minutes old) still says
  /// `hasPin: false` for the rest of this session — so a lock/re-badge before
  /// the next fetch would ask the operator to set a PIN they just set.
  void markPinSet(String employeeId) {
    final raw = S?.employees[employeeId];
    if (raw is! Map) return;
    S!.employees[employeeId] = {...raw, 'hasPin': true};
    notifyListeners();
  }

  /// Starts a session for [e]. Returns an error message to show, or null.
  String? identifyAs(Employee e) {
    if (!e.active) {
      return '${e.name} ไม่อยู่ในสถานะปฏิบัติงาน — ติดต่อหัวหน้างาน';
    }
    emp = e;
    prefs.lastEmpId = e.id;
    _resetPost();
    screen = Screen.home;
    notifyListeners();
    unawaited(_reportDevicePresence());
    _connectReader();
    return null;
  }

  /// Resolves a badge value — a QR/barcode from the imager or an EPC from an
  /// RFID card, both arrive here — to an employee. Anything that matches
  /// nobody is ignored rather than explained, so a stray box tag read on the
  /// badge screen is a no-op instead of an error the operator has to dismiss.
  String? identifyByScanCode(String raw) {
    final code = raw.trim();
    if (code.isEmpty) return null;
    final matches = employees.where((e) => e.matchesCode(code)).toList();
    if (matches.isEmpty) return 'ไม่พบบัตรนี้ในระบบ';
    if (matches.length > 1) {
      return 'บัตรนี้ผูกกับพนักงานมากกว่า 1 คน — แตะเลือกชื่อแทน';
    }
    return identifyAs(matches.first);
  }

  /// Badge read from the UI or the reader: identifies, or explains why not.
  void badgeScanned(String code) {
    final err = identifyByScanCode(code);
    if (err != null) {
      toastMsg(err, 'ลองใหม่ หรือแตะชื่อของคุณด้านล่าง', ResultKind.err);
    }
  }

  /// Ends the current operator's session and returns to the badge screen. The
  /// device stays signed in and stationed where it is — this is a handover
  /// between people, not a sign-out of the terminal.
  void lock() {
    emp = null;
    queue.clear();
    queueConditions.clear();
    lastResult = null;
    _clearForms();
    screen = Screen.login;
    _syncBarcodeScannerForScreen();
    notifyListeners();
    unawaited(_reportDevicePresence());
  }

  // ═══════════════════════ device provisioning ═════════════════════════════
  /// A terminal is provisioned once someone has completed device_setup_screen
  /// at least once (see finishDeviceSetup) — not tied to a fixed gate, since
  /// warehouse/gate are picked per-visit instead.
  bool get deviceConfigured => prefs.deviceConfigured;

  /// Who may re-point the device or edit its connection: a supervisor, or
  /// anyone standing at a locked terminal. The threat this guards against is
  /// an operator changing the gate mid-shift and mis-filing their own scans —
  /// not physical access, which already beats any in-app check, and locking
  /// the badge screen out of Settings would strand a device that can't reach
  /// the server with no way to fix the address.
  bool get canConfigureDevice => emp == null || emp!.isSupervisor;

  /// Viewers can look boxes up but never record a movement.
  bool get canScan => emp?.canScan ?? false;

  void pickWh(String id) {
    wh = id;
    if (S?.gateWh(gate) != id) gate = '';
    // Picking a warehouse with only one gate leaves nothing left to choose.
    final gates = currentGates;
    if (gate.isEmpty && gates.length == 1) gate = '${gates.first}';
    notifyListeners();
  }

  void pickGate(int g) {
    gate = '$g';
    notifyListeners();
  }

  // ═══════════════════════ report-screen post picker ════════════════════════
  /// Called on every fresh badge-in. Clears any pick left over from a
  /// previous operator and decides whether there's really a choice to make.
  void _resetPost() {
    pendingWh = null;
    if (!canScan) {
      // A viewer only ever searches — that's warehouse-agnostic, so don't
      // make them pick a post before they're allowed to do anything at all.
      postConfirmed = true;
      return;
    }
    final whs = warehouseList;
    if (whs.length == 1) {
      final id = (whs.first['id'] ?? '').toString();
      final gates = S?.gatesOf(id) ?? const [];
      pendingWh = id;
      if (gates.length == 1) {
        confirmPost(id, gates.first);
        return;
      }
      postConfirmed = false;
      return;
    }
    postConfirmed = false;
  }

  /// Step 1 of the report-screen picker — choose a warehouse. Skips straight
  /// to confirming when that warehouse has only one gate.
  void selectPendingWh(String id) {
    pendingWh = id;
    final gates = S?.gatesOf(id) ?? const [];
    if (gates.length == 1) {
      confirmPost(id, gates.first);
    } else {
      notifyListeners();
    }
  }

  /// Step 2 — choose the gate within [pendingWh], locking in this visit's
  /// post and revealing the action buttons.
  void confirmPost(String whId, int g) {
    wh = whId;
    gate = '$g';
    pendingWh = null;
    postConfirmed = true;
    _rememberLastPost();
    notifyListeners();
  }

  /// Back out of the gate list to pick a different warehouse.
  void clearPendingWh() {
    pendingWh = null;
    notifyListeners();
  }

  /// Lets the operator pick a different warehouse/gate mid-shift without a
  /// full handover — e.g. moving from one gate to another. Re-runs the same
  /// logic a fresh badge-in gets.
  void reselectPost() {
    _resetPost();
    notifyListeners();
  }

  /// The last step of device_setup_screen.dart's bottom button, enabled once
  /// [connected] is true. Warehouse/gate are no longer fixed at setup time —
  /// they're picked per-visit instead (see pickWh/pickGate/confirmPost) — so
  /// "configured" now just means this terminal has a working connection and
  /// has been through setup once.
  void finishDeviceSetup() {
    prefs.deviceConfigured = true;
    screen = emp != null ? Screen.home : Screen.login;
    notifyListeners();
    toastMsg('ตั้งค่าเครื่องแล้ว', '', ResultKind.ok);
    _connectReader();
    _startDeviceHeartbeat();
  }

  /// device_setup_screen.dart's bottom button falls back to this when the
  /// operator hasn't scanned a connect barcode — skips the network call
  /// [completeDeviceSetup] would attempt against an empty base URL, and
  /// finishes setup straight away. The runtime already tolerates a
  /// terminal with no working connection (offline PIN login, outbox queue),
  /// so there's nothing else this needs to set up.
  void useOffline() {
    finishDeviceSetup();
  }

  void setDeviceModel(String id) {
    final wasRfid = hasIntegratedRfid;
    prefs.deviceModel = id;
    final cap = HandheldProfile.capabilityFor(id);
    if (cap != null) {
      // A profile write takes effect in this session. Waiting for the next
      // cold start left RFID menus and the trigger owner on the old model.
      _hasIntegratedRfid = cap.hasIntegratedRfid;
      _usesZebraSdk = cap.usesZebraSdk;
      _handheldInfoResolved = true;
    }
    _commitHandheldCapability(wasRfid: wasRfid);
  }

  void goDeviceSetup() {
    _autoSelectSinglePost();
    go(Screen.deviceSetup);
  }

  /// What a tap on the navbar's offline chip or Settings' connection panel
  /// does: try reconnecting with whatever's already saved first (a terminal
  /// that reads "online" (Wi-Fi/LAN up) but can't reach the server needs more
  /// than another silent retry to ever recover), and if that still fails,
  /// walk straight into the ที่อยู่เซิร์ฟเวอร์ form (device setup)
  /// so a wrong IP or an expired service account can be fixed on the spot.
  /// A non-supervisor can't get to that form (see [canConfigureDevice]) —
  /// they get told to ask one instead, rather than the tap silently doing
  /// nothing.
  Future<void> reconnectOrConfigure() async {
    final ok = await retryConnection();
    if (ok) return;
    if (canConfigureDevice) {
      goDeviceSetup();
    } else {
      toastMsg(
          'เชื่อมต่อเซิร์ฟเวอร์ไม่ได้',
          connError ?? 'แจ้งหัวหน้างานเพื่อตรวจสอบการตั้งค่าเครื่อง',
          ResultKind.err);
    }
  }

  /// The navbar chip is the explicit online/offline queue-mode switch. An
  /// operator can deliberately keep scanning while the server is reachable
  /// but temporarily pause uploads; if the network is actually down, commits
  /// are also queued automatically by [doCommit]. Reconnection remains
  /// available from Settings without forcing device setup from this chip.
  void onlineChipTap() => toggleOnline();

  /// A site with one warehouse — or a warehouse with one gate — offers no real
  /// choice, so fill it in rather than making whoever provisions the device tap
  /// the only option there is. [pickWh] handles the single-gate half.
  void _autoSelectSinglePost() {
    if (wh.isNotEmpty) return;
    final whs = warehouseList;
    if (whs.length == 1) pickWh((whs.first['id'] ?? '').toString());
  }

  // ═══════════════════════ scanning ════════════════════════════════════════
  void setMode(String m) {
    if (!canScan) {
      toastMsg('ไม่มีสิทธิ์บันทึก', 'บัญชีนี้ดูข้อมูลได้อย่างเดียว',
          ResultKind.warn);
      return;
    }
    mode = m;
    screen = Screen.scan;
    queue.clear();
    queueConditions.clear();
    scanVal = '';
    lastResult = null;
    _clearForms();
    notifyListeners();
    _connectReader();
    gateCustomer = '';
    if (m == 'out') unawaited(_suggestGateCustomer());
  }

  /// Preselects the gate's customer. Only a suggestion: a choice already made
  /// stays, and a failed lookup leaves the form as it was.
  Future<void> _suggestGateCustomer() async {
    final asked = gate;
    try {
      final id = await api.getGateCustomer(asked);
      if (id == null || gate != asked || mode != 'out') return;
      if (!customerList.any((c) => c['id']?.toString() == id)) return;
      gateCustomer = id;
      if (outCustomer.isEmpty) outCustomer = id;
      notifyListeners();
    } catch (_) {
      // Offline or an older server: the operator picks as before.
    }
  }

  void goScanIn() => setMode('in');
  void goScanOut() => setMode('out');

  // ═══════════════════════ "ล่าสุด" shortcut ═══════════════════════════════
  /// คนละแนวคิดกับ deviceWh/deviceGate (ค่าประจำเครื่อง ตั้งครั้งเดียวตอน
  /// provisioning) — นี่คือคลัง/ประตูที่ *คนที่กำลังใช้เครื่องอยู่ตอนนี้* เพิ่งยืนยันจาก
  /// หน้ารายงานจริงๆ ไม่ว่าจะผ่านการเลือกเองหรือข้ามมาเพราะมีตัวเลือกเดียว จึงบันทึก
  /// จากจุดเดียวใน [confirmPost] ให้ครอบคลุมทุกเส้นทาง
  void _rememberLastPost() {
    prefs.lastWh = wh;
    prefs.lastGate = gate;
    // Update the device-presence row immediately so the admin dashboard's
    // TC52 location follows the gate the operator just selected, instead of
    // waiting for the next periodic heartbeat.
    unawaited(_reportDevicePresence());
    // Best-effort — the device-local prefs above are already the fallback
    // if this never lands (offline, server hiccup), and a shift is already
    // underway by the time this fires, so nothing here should block or
    // retry; the next confirmPost() on any terminal tries again anyway.
    final e = emp;
    if (e != null) {
      api.setEmployeeLastPost(e.id, wh: wh, gate: gate).catchError((_) {});
    }
  }

  /// The server-side value (this employee's last post on *any* terminal)
  /// wins when it's known; device-local prefs are the fallback for a badge
  /// screen that hasn't fetched fresh employee data yet, or an employee who
  /// has only ever worked this one PDA.
  bool get hasLastSelection => lastWh.isNotEmpty && lastGate.isNotEmpty;
  String get lastWh =>
      emp?.lastWh.isNotEmpty == true ? emp!.lastWh : prefs.lastWh;
  String get lastWhName => S?.whName(lastWh) ?? lastWh;
  String get lastGate =>
      emp?.lastGate.isNotEmpty == true ? emp!.lastGate : prefs.lastGate;

  /// ยืนยันคลัง/ประตูล่าสุดในคลิกเดียว ข้ามหน้าเลือกคลัง/ประตูทั้งหมด — ใช้ได้ก็ต่อเมื่อ
  /// คลังและประตูนั้นยังมีอยู่จริงตอนนี้ (กันกรณีถูกลบ/ย้ายไปหลังจากบันทึกไว้)
  void useLastPost() {
    final w = lastWh, g = lastGate;
    if (w.isEmpty || g.isEmpty) return;
    if (!warehouseList.any((x) => (x['id'] ?? '').toString() == w)) {
      toastMsg(
          'ไม่พบคลังเดิม', 'คลังนี้อาจถูกลบหรือย้ายไปแล้ว', ResultKind.warn);
      return;
    }
    final gi = int.tryParse(g);
    if (gi == null || !(S?.gatesOf(w) ?? const []).contains(gi)) {
      toastMsg(
          'ไม่พบประตูเดิม', 'ประตูนี้อาจถูกลบหรือย้ายไปแล้ว', ResultKind.warn);
      return;
    }
    confirmPost(w, gi);
  }

  void goTrack() {
    screen = Screen.track;
    trackVal = '';
    trackTag = '';
    trackTried = false;
    trackRfidHits.clear();
    trackBarcodeHits.clear();
    _unresolvedRfidWarned.clear();
    notifyListeners();
    _syncBarcodeScannerForScreen();
    _connectReader();
  }

  /// "Find this box" — Geiger-style RFID search (see RfidLocateScreen). Its
  /// own screen state (which box, current RSSI) lives on the widget, not
  /// here — this just gets the reader connected and the trigger unlocked for
  /// it, same as every other RFID-reading screen. A barcode-only handheld
  /// (TC52) has no antenna, so the tile is hidden and this is a no-op.
  void goLocate() {
    if (!hasIntegratedRfid) return;
    screen = Screen.rfidLocate;
    rfidLocateSweepStep = false;
    _syncBarcodeScannerForScreen();
    notifyListeners();
    _connectReader();
  }

  /// Tests drive capability without Android [Build] fields.
  @visibleForTesting
  set debugHasIntegratedRfid(bool v) => _hasIntegratedRfid = v;

  /// One read, as the reader would report it.
  @visibleForTesting
  void debugReaderTag(String epc) => _onReaderTag(epc);

  /// A raw inventory batch on the receive screen, known tags or not.
  @visibleForTesting
  void debugReceiveBatch(List<RfidTagRead> batch) => _onReceiveBatch(batch);

  /// Receiving flow: create -> label -> tag -> putaway (see
  /// BoxRegisterScreen), copied from legacy.html's own box-registration +
  /// putaway handlers.
  void goBoxRegister() {
    if (!hasIntegratedRfid) return;
    screen = Screen.boxRegister;
    boxRegisterRfidStep = false;
    _syncBarcodeScannerForScreen();
    notifyListeners();
    _connectReader();
  }

  /// Relocate an already-warehoused box — TransferScreen. Reuses the exact
  /// same PUT/POST putawayBox endpoint BoxRegisterScreen's putaway step
  /// calls; the backend already logs a 'relocate' history entry instead of
  /// 'putaway' whenever the box's status is already 'warehouse' (see
  /// track_screen.dart's history rendering for the 'relocate' dir it
  /// expects), so no new API was needed for this screen.
  void goTransfer() => _goShelve(Screen.transfer);

  /// "จัดเก็บเข้าชั้น" — TransferScreen limited to boxes that were received but
  /// are not on a shelf yet.
  void goPutaway() => _goShelve(Screen.putaway);

  // ═══════════════════════ receive (new goods) ═════════════════════════════
  /// Codes waiting to be received, in scan order.
  final List<String> receiveCodes = [];

  void goSummary() {
    screen = Screen.summary;
    _syncBarcodeScannerForScreen();
    notifyListeners();
  }

  void goReceive() {
    if (!canScan) return;
    screen = Screen.receive;
    _resetReceive();
    _syncBarcodeScannerForScreen();
    notifyListeners();
    if (hasIntegratedRfid) _connectReader();
  }

  /// A scanned barcode or read tag. A box already on file keeps its own tag;
  /// anything else is a new barcode, kept exactly as scanned.
  void addReceiveCode(String raw) {
    final known = resolveTag(raw);
    final code = S?.box(known) != null ? known : (epcToAscii(raw) ?? raw).trim();
    // Kept as scanned; letter case alone never makes a second entry.
    final upper = code.toUpperCase();
    if (code.isEmpty || receiveCodes.any((c) => c.toUpperCase() == upper)) {
      return;
    }
    receiveCodes.add(code);
    rfid.playSound(prefs.rfidSoundId);
    notifyListeners();
  }

  void removeReceiveCode(String code) {
    receiveCodes.remove(code);
    notifyListeners();
  }

  void clearReceiveCodes() {
    _resetReceive();
    notifyListeners();
  }

  /// Tags in range that name no box yet: EPC -> strongest signal heard.
  final Map<String, int> receiveTags = {};

  /// Barcode names the operator paired to a tag; the rest are numbered by the
  /// server when the batch is received.
  final Map<String, String> receiveTagNames = {};

  /// Taken off the list by hand — a neighbour's tag must not come back.
  final Set<String> _receiveIgnored = {};

  /// The tag waiting for its barcode. While set the trigger reads barcodes.
  String? receivePairEpc;

  /// New tags, nearest first.
  List<String> get receiveTagsByStrength => receiveTags.keys.toList()
    ..sort((a, b) => receiveTags[b]!.compareTo(receiveTags[a]!));

  void _resetReceive() {
    receiveCodes.clear();
    receiveTags.clear();
    receiveTagNames.clear();
    _receiveIgnored.clear();
    receivePairEpc = null;
  }

  /// Raw reads, including tags no box owns (those never reach _onReaderBatch).
  void _onReceiveBatch(List<RfidTagRead> batch) {
    if (screen != Screen.receive ||
        !hasIntegratedRfid ||
        _effectiveInputMode != ScanInputMode.rfid) {
      return;
    }
    final minRssi = prefs.rfidMinRssi;
    var added = false;
    for (final r in batch) {
      if (minRssi != null && r.rssi != null && r.rssi! < minRssi) continue;
      if (registeredBoxForRfidRead(r) != null) continue;
      final epc = r.epc.trim().toUpperCase();
      if (epc.isEmpty || _receiveIgnored.contains(epc)) continue;
      // A tag carrying a printed code is simply that new box.
      if (epcToAscii(epc) != null) {
        addReceiveCode(epc);
        continue;
      }
      final rssi = r.rssi ?? -99;
      final before = receiveTags[epc];
      if (before == null) added = true;
      if (before == null || rssi > before) receiveTags[epc] = rssi;
    }
    if (added) {
      rfid.playSound(prefs.rfidSoundId);
      notifyListeners();
    }
  }

  void removeReceiveTag(String epc) {
    receiveTags.remove(epc);
    receiveTagNames.remove(epc);
    _receiveIgnored.add(epc);
    notifyListeners();
  }

  void startPairing(String? epc) {
    receivePairEpc = epc;
    if (epc != null) rfid.stopInventory();
    _syncBarcodeScannerForScreen();
    notifyListeners();
  }

  /// The barcode scanned for [receivePairEpc].
  void pairReceiveTag(String raw) {
    final epc = receivePairEpc;
    final code = raw.trim();
    if (epc == null || code.isEmpty) return;
    final upper = code.toUpperCase();
    final used = receiveTagNames.entries
            .any((e) => e.key != epc && e.value.toUpperCase() == upper) ||
        receiveCodes.any((c) => c.toUpperCase() == upper);
    final box = S?.box(resolveTag(code));
    if (used || (box != null && box.status != 'pending')) {
      toastMsg('ใช้ชื่อนี้ไม่ได้',
          used ? '$code อยู่ในรายการแล้ว' : '$code มีกล่องอยู่แล้ว',
          ResultKind.warn);
      return;
    }
    receiveTagNames[epc] = code;
    startPairing(null);
  }

  /// Putaway / move, after an RFID sweep: the boxes are chosen and the trigger
  /// now has to read the shelf barcode, without dropping what was found.
  bool shelfStep = false;

  void setShelfStep(bool value) {
    if (shelfStep == value) return;
    shelfStep = value;
    if (value) rfid.stopInventory();
    _syncBarcodeScannerForScreen();
    notifyListeners();
  }

  void _goShelve(Screen s) {
    if (receiveShipOnly) return;
    screen = s;
    shelfStep = false;
    transferRfidHits.clear();
    _syncBarcodeScannerForScreen();
    notifyListeners();
    if (hasIntegratedRfid) _connectReader();
  }

  /// Reconciliation sweep over one location — CycleCountScreen. Purely
  /// client-side: there's no cycle-count endpoint on the backend, so this
  /// works entirely off the already-cached box list (S.boxes), comparing
  /// "expected here" against what actually got scanned this session.
  /// "อ่าน/เขียนแท็ก" — reads every memory bank of any tag in range and
  /// writes EPC, User and the Reserved passwords (never TID). Integrated
  /// RFID handhelds only (MC3390R).
  void goTagReadWrite() {
    if (!hasIntegratedRfid || receiveShipOnly) return;
    screen = Screen.tagReadWrite;
    _syncBarcodeScannerForScreen();
    notifyListeners();
    _connectReader();
  }

  void goCycleCount() {
    screen = Screen.cycleCount;
    _syncBarcodeScannerForScreen();
    cycleCountRfidHits.clear();
    _unresolvedRfidWarned.clear();
    notifyListeners();
    _connectReader();
  }

  /// "พัก / แจ้งชำรุด" — HoldReleaseScreen. The only way to hold, flag
  /// damaged, or release a box outside the moment it's received at Gate In
  /// (see scan_screen.dart's own _ConditionPicker for that path).
  void goHoldRelease() {
    screen = Screen.holdRelease;
    _syncBarcodeScannerForScreen();
    notifyListeners();
  }

  /// "เช็คช่อง" — LocationInquiryScreen, the reverse of "หากล่อง": scan a
  /// shelf and see what the system believes is on it.
  void goLocationInquiry() {
    screen = Screen.locationInquiry;
    _syncBarcodeScannerForScreen();
    notifyListeners();
  }

  /// Hub for the less-frequent floor actions that don't each need their own
  /// slot on Home's primary 6-button menu — RFID tag binding, brand-new box
  /// intake, and the text-search box lookup (Track).
  void goMoreHub() {
    if (receiveShipOnly) return;
    screen = Screen.moreHub;
    _syncBarcodeScannerForScreen();
    notifyListeners();
  }

  void onScanChanged(String v) {
    scanVal = v;
    notifyListeners();
  }

  void submitScan() {
    addScan(scanVal);
  }

  /// [viaRfid] says which of the two independently-configured "a box
  /// landed" sounds to play (see prefs.rfidSoundId/barcodeSoundId) — true
  /// when this call came from a trigger-pulled RFID read (AppController's
  /// own _onReaderBatch/_onReaderTag), false for a typed/scanned barcode
  /// (ScanScreen's own _submit). It changes nothing else about how the scan
  /// is processed.
  void addScan(String raw, {bool viaRfid = false}) {
    raw = normalizeScanPayload(raw);
    if (raw.isEmpty) return;
    final s = S;
    if (s == null || s.boxesRaw.isEmpty) {
      scanVal = '';
      lastResult = const ScanResult(
          ResultKind.err, '', 'ยังไม่ได้เชื่อมข้อมูล SmartTrace');
      notifyListeners();
      return;
    }
    final garbled = _looksThaiGarbled(raw);
    final tag = resolveTag(raw);
    final b = s.box(tag);
    if (b == null) {
      scanVal = '';
      lastResult = ScanResult(ResultKind.err, raw,
          'ไม่พบกล่องนี้ในระบบ${garbled ? ' — คีย์บอร์ดอาจอยู่โหมดไทย เปลี่ยนเป็น EN' : ''}');
      notifyListeners();
      return;
    }
    if (mode == 'in') {
      if (b.status == 'warehouse') {
        _reject(tag, ResultKind.warn, 'อยู่ในคลังอยู่แล้ว');
        return;
      }
      // A box can be received back at any gate/warehouse, not only the one
      // it originally shipped from — receiving no longer requires an
      // inter-warehouse transfer flow to explain the mismatch, so outWh is
      // just historical, not a gate.
    } else {
      // Only a box actually sitting in *this* warehouse's inventory can ship
      // from here — same reasoning as the gate-in check above, mirrored for
      // the outbound side. currentWh empty means "never actually
      // established which warehouse this is" (shouldn't happen for a
      // 'warehouse'-status box, but fail open rather than block on a data
      // gap) — only reject when it's known and it disagrees.
      if (b.status == 'warehouse' &&
          b.currentWh.isNotEmpty &&
          b.currentWh != wh) {
        _reject(tag, ResultKind.err,
            'กล่องนี้ไม่ใช่ของคลังนี้ (${S?.whName(b.currentWh) ?? b.currentWh})');
        return;
      }
      switch (b.status) {
        case 'out':
          _reject(tag, ResultKind.warn, 'ออกไปแล้ว (ยังไม่คืน)');
          return;
        case 'lost':
          _reject(tag, ResultKind.err, 'ถูกตีเป็นสูญหาย');
          return;
        case 'pending':
          _reject(tag, ResultKind.warn, 'ยังไม่เคยผ่าน Gate เข้าคลัง');
          return;
        case 'hold':
          _reject(tag, ResultKind.warn, 'ถูกพักการใช้งาน (Hold)');
          return;
        case 'damage':
          _reject(tag, ResultKind.err, 'สถานะชำรุด — จ่ายออกไม่ได้');
          return;
        default:
          if (b.status != 'warehouse') {
            _reject(tag, ResultKind.err, 'สถานะไม่พร้อมจ่ายออก');
            return;
          }
      }
    }
    if (queue.contains(tag)) {
      _reject(tag, ResultKind.info, 'อยู่ในคิวแล้ว');
      return;
    }
    final isRet = b.everShipped;
    final msg = mode == 'in'
        ? '${s.typeName(b.type)}${isRet ? ' · รับคืน' : ' · กล่องใหม่'}'
        : s.typeName(b.type);
    queue.add(tag);
    scanVal = '';
    lastResult = ScanResult(ResultKind.ok, tag, msg);
    // The one sound a Gate scan makes per box: a tag read for the first
    // time this session. A held trigger can re-read the same tag dozens of
    // times a second — those land in _reject's ResultKind.info branch
    // below, silently, which is what keeps a 5-tag pallet at exactly 5
    // ticks instead of however many times the reader happened to see it.
    //
    // Barcode detections always get the same fixed tone — only the RFID
    // channel is user-configurable (see prefs.rfidSoundId / setRfidSoundId).
    // A trigger-pulled RFID read landing here still gets the operator's
    // chosen RFID sound rather than this fixed one, so an RFID detection
    // sounds the same everywhere it happens.
    if (viaRfid) {
      rfid.playSound(prefs.rfidSoundId);
    } else {
      rfid.playTone('ok');
    }
    notifyListeners();
  }

  void _reject(String tag, ResultKind kind, String msg) {
    scanVal = '';
    lastResult = ScanResult(kind, tag, msg);
    // A duplicate read of a tag already in the queue (ResultKind.info) is
    // silent by design — a held trigger re-reads the same box constantly,
    // and a beep for every one of those is exactly the noise this was
    // asked to stop making. A genuine rejection (wrong status, unknown
    // tag) is the "this isn't right" case: an error tone plus a vibration,
    // so it's felt as well as heard on a warehouse floor.
    if (kind != ResultKind.info) {
      rfid.playTone('error');
      HapticFeedback.vibrate();
    }
    notifyListeners();
  }

  void removeFromQueue(String tag) {
    queue.remove(tag);
    queueConditions.remove(tag);
    notifyListeners();
  }

  void clearQueue() {
    queue.clear();
    queueConditions.clear();
    lastResult = null;
    notifyListeners();
  }

  List<Box> _eligible(String m) {
    final s = S;
    if (s == null) return [];
    final want = m == 'in' ? 'out' : 'warehouse';
    return s.boxes
        .where((b) => b.status == want && !queue.contains(b.tag))
        .toList();
  }

  /// Dev/testing helpers (kept from the mockup): simulate reads without hardware.
  void simOne() {
    final e = _eligible(mode);
    if (e.isEmpty) {
      toastMsg(
          'ไม่มีกล่องให้จำลอง',
          mode == 'in' ? 'ไม่มีกล่องที่ออกอยู่' : 'ไม่มีกล่องพร้อมจ่าย',
          ResultKind.warn);
      return;
    }
    addScan(e[_rnd.nextInt(e.length)].tag);
  }

  void simBurst([int n = 5]) {
    final e = _eligible(mode);
    if (e.isEmpty) {
      toastMsg('ไม่มีกล่องให้จำลอง', '', ResultKind.warn);
      return;
    }
    e.shuffle(_rnd);
    final pick = e.take(min(n, e.length)).toList();
    queue.addAll(pick.map((b) => b.tag));
    lastResult = ScanResult(ResultKind.ok, 'RFID', 'อ่านรวด ${pick.length} ใบ');
    notifyListeners();
  }

  /// Always on now — trims animations/gradients/shadows and widens
  /// background-polling intervals everywhere that checks this, on every
  /// device, all the time, for a consistently smooth app rather than
  /// something an operator had to know to switch on. No longer reads
  /// Prefs.lowPowerMode (the toggle that used to drive this is gone from
  /// Settings) or exposes a setter.
  bool get lowPowerMode => true;

  /// The operator's selected mode, restored from device preferences at init.
  ScanInputMode scanInputMode = ScanInputMode.barcode;
  void setScanInputMode(ScanInputMode m, {bool remember = true}) {
    if (m == ScanInputMode.rfid && !hasIntegratedRfid) {
      m = ScanInputMode.barcode;
    }
    if (scanInputMode == m) return;
    scanInputMode = m;
    if (remember) prefs.scanInputMode = m.name;
    // Switching to barcode while the trigger is still physically held (or
    // an inventory is running from before the switch) must not leave the
    // reader sweeping in the background on a mode that just said "don't".
    if (m == ScanInputMode.barcode ||
        _effectiveInputMode != ScanInputMode.rfid) {
      rfid.stopInventory();
    }
    // DataWedge owns the same physical trigger as the RFID SDK, so the
    // mode picked here must also arm/disarm the barcode imager itself
    // (laser/LED/beep) — otherwise RFID mode silences our antenna but
    // DataWedge still decodes (and beeps for) a barcode on the same pull,
    // and barcode mode leaves the imager off from the last RFID session.
    _syncBarcodeScannerForScreen();
    notifyListeners();
  }

  // ═══════════════════════ detection sounds ════════════════════════════════
  /// Sets which sound plays when the reader detects an RFID tag, both the
  /// dense per-read tick on RFID-native screens and Gate's discrete
  /// trigger-pulled "new box" tick. Persists, pushes the id down to native
  /// immediately (see rfid_service.dart's setRfidSoundId for why native has
  /// to be told rather than asked each time), and previews it — the
  /// settings picker's whole point is "pick it, hear it, done" in one tap.
  void setRfidSoundId(String id) {
    prefs.rfidSoundId = id;
    rfid.setRfidSoundId(id);
    rfid.playSound(id);
    notifyListeners();
  }

  /// Sets the RFID detection sound's playback level (0.0-1.0). Persists,
  /// pushes it to native the same way [setRfidSoundId] does, and previews at
  /// the new level with whatever sound is currently selected.
  void setRfidSoundVolume(double volume) {
    prefs.rfidSoundVolume = volume;
    rfid.setSoundVolume(volume);
    rfid.playSound(prefs.rfidSoundId);
    notifyListeners();
  }

  // ═══════════════════════ connectivity / commit ═══════════════════════════
  void toggleOnline() {
    online = !online;
    notifyListeners();
    if (online) {
      flushOutbox();
    } else {
      toastMsg('โหมดออฟไลน์', 'การยืนยันจะถูกพักคิวไว้', ResultKind.info);
    }
  }

  /// Queues new goods while offline; flushed like any other gate transaction.
  void queueReceive({
    required List<String> tags,
    required List<Map<String, String>> items,
    required int gate,
    String? boxType,
    String? supplier,
    String? poId,
  }) {
    outbox.add(OutboxTx(
      type: 'receive',
      tags: tags,
      items: items,
      gate: gate,
      wh: wh,
      recorder: user.isEmpty ? 'PDA' : user,
      employeeId: emp?.id ?? '',
      ts: DateTime.now().toUtc().toIso8601String(),
      boxType: boxType,
      supplier: supplier,
      poId: poId,
    ));
    _saveOutbox();
    notifyListeners();
  }

  void _saveOutbox() => prefs.outbox = outbox.map((e) => e.toJson()).toList();

  Future<void> flushOutbox() async {
    if (outbox.isEmpty) return;
    final pending = List<OutboxTx>.from(outbox);
    busy = true;
    notifyListeners();
    int done = 0;
    final failed = <OutboxTx>[];
    // A rejection the server actually processed and refused (ApiException —
    // e.g. the box was put on Hold, marked Damaged/Lost, or already shipped
    // by someone else since this scan was queued) will refuse the exact same
    // way every time. Retrying it forever just re-fails silently on every
    // sync and leaves the operator staring at a "ค้าง" count with no way to
    // clear it short of wiping the outbox — so it's dropped here instead,
    // same as the live (non-outbox) path in doCommit() already does. Anything
    // else (timeout, no connection) genuinely might succeed next time, so
    // that one still goes back in the queue.
    String? rejectedReason;
    int rejectedCount = 0;
    for (final tx in pending) {
      try {
        await _postTx(tx);
        done++;
      } on ApiException catch (e) {
        rejectedCount++;
        rejectedReason ??= e.message;
      } catch (_) {
        failed.add(tx);
      }
    }
    outbox
      ..clear()
      ..addAll(failed);
    _saveOutbox();
    busy = false;
    try {
      await refresh();
    } catch (_) {}
    if (done > 0) {
      toastMsg('ซิงก์สำเร็จ', '$done รายการเข้าสู่ระบบแล้ว', ResultKind.ok);
    }
    if (rejectedCount > 0) {
      toastMsg('ตัดรายการที่ระบบปฏิเสธ',
          '$rejectedCount รายการ · ${rejectedReason ?? ''}', ResultKind.err);
    }
    if (failed.isNotEmpty) {
      toastMsg(
          'ซิงก์ไม่ครบ', '${failed.length} รายการยังค้าง', ResultKind.warn);
    }
    notifyListeners();
  }

  Future<Map<String, dynamic>> _postTx(OutboxTx tx) {
    if (tx.type == 'receive') {
      return api.gateReceive(
        tags: tx.tags,
        items: tx.items ?? const [],
        gate: tx.gate,
        boxType: tx.boxType,
        supplier: tx.supplier,
        employeeId: tx.employeeId,
        recorder: tx.recorder,
        poId: tx.poId,
      );
    }
    if (tx.type == 'in') {
      return api.gateIn(
        tags: tx.tags,
        gate: tx.gate,
        employeeId: tx.employeeId,
        recorder: tx.recorder,
        plate: tx.plate,
        driver: tx.driver,
        vehicleType: tx.vehicleType,
        conditions: tx.conditions,
        location: tx.location,
      );
    }
    return api.gateOut(
      tags: tx.tags,
      customer: tx.customer ?? '',
      gate: tx.gate,
      employeeId: tx.employeeId,
      recorder: tx.recorder,
      plate: tx.plate,
      driver: tx.driver,
      vehicleType: tx.vehicleType,
    );
  }

  Future<void> doCommit() async {
    // UI disabling alone cannot serialize two callbacks in the same turn.
    if (busy) return;
    radarTelemetry.flush();
    if (queue.isEmpty) {
      toastMsg('ยังไม่ได้ยิงกล่อง', '', ResultKind.warn);
      return;
    }
    final s = S;
    final g = int.tryParse(gate) ?? 0;
    final whId = (s?.gateWh(gate).isNotEmpty ?? false) ? s!.gateWh(gate) : wh;
    final recorder = user.isEmpty ? 'PDA' : user;
    final employeeId = emp?.id ?? '';
    final ts = DateTime.now().toUtc().toIso8601String();

    if (mode == 'out' && outCustomer.isEmpty) {
      toastMsg('เลือกลูกค้าปลายทางก่อน', '', ResultKind.warn);
      return;
    }
    // ทะเบียนรถ is optional on both directions — the server's own schemas
    // already treat it that way (see backend/src/validators/schemas.ts), and
    // ScanScreen's "ถัดไป" no longer blocks on it either; this used to be
    // the one place that still silently disagreed with both.
    final vtypeOther = mode == 'in' ? inVehicleTypeOther : outVehicleTypeOther;
    if ((mode == 'in' ? inVehicleType : outVehicleType) == 'อื่นๆ' &&
        vtypeOther.trim().isEmpty) {
      toastMsg(
          'ระบุประเภทรถ', 'กรอกว่า "อื่นๆ" คือรถประเภทใด', ResultKind.warn);
      return;
    }
    final effInVType =
        inVehicleType == 'อื่นๆ' && inVehicleTypeOther.trim().isNotEmpty
            ? 'อื่นๆ: ${inVehicleTypeOther.trim()}'
            : inVehicleType;
    final effOutVType =
        outVehicleType == 'อื่นๆ' && outVehicleTypeOther.trim().isNotEmpty
            ? 'อื่นๆ: ${outVehicleTypeOther.trim()}'
            : outVehicleType;

    // No `location` on the way in, in any of the three modes: receiving and
    // shelving are separate physical acts, and the shelf is written only once
    // the operator has confirmed it at the shelf (see [completePutaway]).
    final tx = mode == 'in'
        ? OutboxTx(
            type: 'in',
            tags: List.of(queue),
            gate: g,
            wh: whId,
            recorder: recorder,
            employeeId: employeeId,
            ts: ts,
            note: inNote,
            plate: inPlate,
            driver: inDriver,
            vehicleType: effInVType,
            conditions: Map.of(queueConditions),
          )
        : OutboxTx(
            type: 'out',
            tags: List.of(queue),
            gate: g,
            wh: whId,
            recorder: recorder,
            employeeId: employeeId,
            ts: ts,
            customer: outCustomer,
            plate: outPlate,
            driver: outDriver,
            vehicleType: effOutVType,
          );

    // count new-vs-return locally before we mutate the server (for the toast)
    int nw = 0, rt = 0;
    if (mode == 'in' && s != null) {
      for (final t in queue) {
        final b = s.box(t);
        if (b == null) continue;
        b.everShipped ? rt++ : nw++;
      }
    }

    if (!online) {
      outbox.add(tx);
      _saveOutbox();
      _resetAfterCommit();
      toastMsg(
          'บันทึกออฟไลน์', '${tx.tags.length} ใบ · รอ sync', ResultKind.info);
      return;
    }

    busy = true;
    notifyListeners();
    try {
      if (mode == 'in') {
        await api.gateIn(
          tags: tx.tags,
          gate: g,
          employeeId: employeeId,
          recorder: recorder,
          plate: inPlate,
          driver: inDriver,
          vehicleType: effInVType,
          conditions: queueConditions,
        );
      } else {
        await api.gateOut(
          tags: tx.tags,
          customer: outCustomer,
          gate: g,
          employeeId: employeeId,
          recorder: recorder,
          plate: outPlate,
          driver: outDriver,
          vehicleType: effOutVType,
        );
      }
      final custName = s?.custName(outCustomer) ?? outCustomer;
      final whNm = s?.whName(whId) ?? whId;
      // A tag flagged hold/damage is set aside for inspection, not shelved —
      // it has no business in a "go put these on a shelf" task.
      final shelvedTags =
          tx.tags.where((t) => !queueConditions.containsKey(t)).toList();
      // Only the two modes an operator opted into through "ตัวเลือกอื่น"
      // (auto/manual) put up a putaway task at all. [defer] always skipped
      // it by design; [empty] — the hidden default nobody actively chose —
      // used to still show an undirected "find a free spot yourself" task,
      // which meant every batch that never touched "ตัวเลือกอื่น" hit a
      // putaway screen it never asked for. Now it lands the batch straight
      // into the warehouse with nothing further to do, same as [defer].
      final wantsPutaway = mode == 'in' &&
          (receiveLocationMode == ReceiveLocationMode.auto ||
              receiveLocationMode == ReceiveLocationMode.manual);
      if (wantsPutaway && shelvedTags.isNotEmpty) {
        Map<String, String>? assigned;
        if (receiveLocationMode == ReceiveLocationMode.auto) {
          // Asked *now*, after the commit — not when the chip was tapped.
          // A shelf picked before these boxes were even scanned could have
          // been filled by another terminal in the meantime. If the ask
          // fails, `assigned` stays null and the task degrades to "find a
          // free spot yourself", which is what a warehouse does anyway when
          // the system can't direct it.
          await _fetchSuggestedLocation();
          assigned = _suggestedLocation;
        }
        putawayTask =
            PutawayTask(tags: shelvedTags, assigned: assigned, whName: whNm);
      }
      _applyCommitLocally(tx);
      _resetAfterCommit();
      if (mode == 'in') {
        toastMsg('รับเข้าสำเร็จ', '$nw ใหม่ · $rt คืน → $whNm', ResultKind.ok);
      } else {
        toastMsg(
            'ส่งออกสำเร็จ', '${tx.tags.length} ใบ → $custName', ResultKind.ok);
      }
      // GET /api/state + cache encode used to run before the toast, so the
      // handheld sat frozen 2–3s after Submit with nothing on screen.
      unawaited(refresh().catchError((_) {}));
    } on ApiException catch (e) {
      toastMsg('บันทึกไม่สำเร็จ', e.message, ResultKind.err);
    } catch (e) {
      toastMsg('เชื่อมต่อไม่สำเร็จ', 'บันทึกออฟไลน์ไว้แทน', ResultKind.warn);
      outbox.add(tx);
      _saveOutbox();
      _resetAfterCommit();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  void _clearForms() {
    outCustomer = '';
    outPlate = '';
    outDriver = '';
    outVehicleType = '';
    outVehicleTypeOther = '';
    inNote = '';
    inPlate = '';
    inDriver = '';
    inVehicleType = '';
    inVehicleTypeOther = '';
    _clearReceiveLocation();
  }

  void _resetAfterCommit() {
    queue.clear();
    queueConditions.clear();
    lastResult = null;
    _clearForms();
    notifyListeners();
  }

  /// Stamp the just-committed tags on the in-memory snapshot so the next
  /// scan does not treat them as still out/in-warehouse while [refresh]
  /// catches up in the background.
  void _applyCommitLocally(OutboxTx tx) {
    final boxes = S?.boxesRaw;
    if (boxes == null) return;
    final now = DateTime.now().toUtc().toIso8601String();
    for (final tag in tx.tags) {
      final raw = boxes[tag];
      if (raw is! Map) continue;
      raw['status'] = tx.type == 'in' ? 'warehouse' : 'out';
      raw['lastSeenAt'] = now;
      if (tx.type == 'out') {
        raw['customer'] = tx.customer;
        raw['everShipped'] = true;
      }
    }
  }

  void setOutCustomer(String v) {
    outCustomer = v;
    notifyListeners();
  }

  void setOutPlate(String v) => outPlate = v;
  void setOutDriver(String v) => outDriver = v;
  void setOutVehicleType(String v) {
    outVehicleType = v;
    if (v != 'อื่นๆ') outVehicleTypeOther = '';
    notifyListeners();
  }

  void setOutVehicleTypeOther(String v) => outVehicleTypeOther = v;
  void setInPlate(String v) => inPlate = v;
  void setInDriver(String v) => inDriver = v;
  void setInVehicleType(String v) {
    inVehicleType = v;
    if (v != 'อื่นๆ') inVehicleTypeOther = '';
    notifyListeners();
  }

  void setInVehicleTypeOther(String v) => inVehicleTypeOther = v;

  // ═══════════════════════ track ═══════════════════════════════════════════
  void onTrackChanged(String v) {
    trackVal = v;
    // Live suggestions (see trackSuggestions) are a getter evaluated at
    // build time — nothing rebuilds TrackScreen to re-read it without this.
    // Was missing entirely, which meant the "as soon as the first character
    // lands" typeahead this method exists for had never actually fired.
    notifyListeners();
  }

  void doTrack() {
    final raw = trackVal.trim();
    if (raw.isEmpty) {
      trackTag = '';
      trackTried = false;
      notifyListeners();
      return;
    }
    trackTag = resolveTag(raw);
    trackTried = true;
    // A resolved, real box means this search string was a completed code —
    // typed in full or scanned — not a still-in-progress partial. Log it as
    // a hit (same list-of-results shape RFID mode already uses) and clear
    // the field so the next scan starts clean instead of the wedge's next
    // characters landing after this one's leftover text.
    if (S?.box(trackTag) != null) {
      if (!trackBarcodeHits.contains(trackTag)) trackBarcodeHits.add(trackTag);
      trackVal = '';
    }
    notifyListeners();
  }

  Box? get trackBox => (trackTried && S != null) ? S!.box(trackTag) : null;

  /// Live typeahead for the track search box — every tag containing what's
  /// typed so far, updated on every keystroke rather than waiting for Enter.
  /// Capped at 20: a match list longer than a PDA screen can show at once
  /// isn't narrowing anything down yet, just more to scroll past.
  List<String> get trackSuggestions {
    final s = S;
    final q = trackVal.trim().toLowerCase();
    if (s == null || q.isEmpty) return const [];
    // No cap — a search for a short/common substring can genuinely match a
    // hundred boxes, and TrackScreen's result list is built to show all of
    // them rather than silently truncating to 20.
    return s.boxesRaw.keys.where((k) => k.toLowerCase().contains(q)).toList()
      ..sort();
  }

  /// Boxes the warehouse has actually seen, newest first — the "ประวัติการ
  /// สแกนล่าสุด" list on TrackScreen. Boxes with no lastSeenAt stay out.
  List<Box> get recentScanHistory {
    final list = (S?.boxes ?? const Iterable<Box>.empty())
        .where((b) => (b.lastSeenAt ?? '').isNotEmpty)
        .toList();
    list.sort((a, b) => (b.lastSeenAt ?? '').compareTo(a.lastSeenAt ?? ''));
    return list;
  }

  void selectTrackSuggestion(String tag) {
    trackVal = tag;
    doTrack();
  }

  /// Opens the full detail card for one tag out of [trackRfidHits] — tapping
  /// a row in the RFID results list. Deliberately doesn't touch trackVal (or
  /// clear trackRfidHits): the barcode field and the RFID sweep results stay
  /// independent, same reasoning as _onReaderTag's Screen.track case.
  void viewTrackHit(String tag) {
    trackTag = tag;
    trackTried = true;
    notifyListeners();
  }

  // ═══════════════════════ settings ════════════════════════════════════════
  /// Applies the terminal's connection details and re-authenticates. The
  /// service credentials are the device's own — an operator never sees them,
  /// which is the whole point of badging in instead of signing in.
  Future<void> applyConnection({
    required String baseUrl,
    String? username,
    String? password,
  }) async {
    prefs.baseUrl = baseUrl.trim();
    if (username != null && username.trim().isNotEmpty) {
      prefs.username = username.trim();
    }
    if (password != null && password.isNotEmpty) prefs.password = password;
    prefs.token = null;
    api
      ..baseUrl = prefs.baseUrl
      ..token = null;
    busy = true;
    connError = null;
    notifyListeners();
    try {
      // Setup only needs a successful authenticated response to confirm the
      // URL and service account. Don't hold the operator on this page while
      // the much larger warehouse snapshot is downloading; load it in the
      // background and keep the cached snapshot usable in the meantime.
      final authenticated = await _deviceLogin(
        timeout: const Duration(seconds: 8),
      );
      if (!authenticated) {
        throw StateError('เซิร์ฟเวอร์ไม่ยืนยันบัญชีประจำเครื่อง');
      }
      _markLiveFromPresence();
      _startDeviceHeartbeat();
      unawaited(refresh().catchError((Object error) {
        // Preserve the last cached snapshot if this follow-up request fails.
        if (S == null) {
          connError = _msg(error);
          notifyListeners();
        }
      }));
      toastMsg('เชื่อมต่อสำเร็จ', '', ResultKind.ok);
    } catch (error) {
      _liveConnected = false;
      connError = _msg(error);
      toastMsg('เชื่อมต่อไม่สำเร็จ', connError!, ResultKind.err);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// The device-setup screen's single bottom button: connects with whatever
  /// is currently in the form, then finishes setup automatically once that
  /// succeeds — an operator no longer has to tap "บันทึก & เชื่อมต่อ" above and
  /// then this button separately, which read as the button being broken when
  /// really it was just gated on a connection nobody had triggered yet. Does
  /// nothing further on failure — [applyConnection] already toasted why.
  Future<void> completeDeviceSetup({
    required String baseUrl,
    String? username,
    String? password,
  }) async {
    await applyConnection(
        baseUrl: baseUrl, username: username, password: password);
    if (connected) finishDeviceSetup();
  }

  // ═══════════════════════ Zebra reader wiring ═════════════════════════════
  Future<void> _detectHandheldHardware() async {
    try {
      final info = await rfid.deviceInfo();
      applyDetectedHandheld(HandheldProfile.classify(
        model: (info['model'] ?? '').toString(),
        manufacturer: (info['manufacturer'] ?? '').toString(),
        brand: (info['brand'] ?? '').toString(),
        androidRelease: (info['androidRelease'] ?? '').toString(),
        integratedRfidDetected: info['hasIntegratedRfid'] == true,
      ));
    } catch (_) {
      _hasIntegratedRfid = false;
    }
  }

  /// Applies a profile produced by [HandheldProfile.classify]. An empty
  /// Android report does not erase a profile already stored on the terminal.
  void applyDetectedHandheld(HandheldProfile profile) {
    final wasRfid = hasIntegratedRfid;
    if (!profile.modelKnown) {
      if (!_handheldInfoResolved) {
        _usesZebraSdk = profile.usesZebraSdk;
        _hasIntegratedRfid = false;
      }
      _commitHandheldCapability(wasRfid: wasRfid, persist: false);
      return;
    }
    _handheldInfoResolved = true;
    _usesZebraSdk = profile.usesZebraSdk;
    _hasIntegratedRfid = profile.hasIntegratedRfid;
    prefs.deviceModel = profile.id;
    if (profile.presenceName.isNotEmpty) prefs.deviceName = profile.presenceName;
    _commitHandheldCapability(wasRfid: wasRfid);
  }

  void _commitHandheldCapability({required bool wasRfid, bool persist = true}) {
    if (!wasRfid && hasIntegratedRfid) {
      scanInputMode = prefs.scanInputMode == 'rfid'
          ? ScanInputMode.rfid
          : ScanInputMode.barcode;
    }
    if (wasRfid && !hasIntegratedRfid) {
      rfid.stopInventory();
      if (screen == Screen.rfidLocate ||
          screen == Screen.rfidInput ||
          screen == Screen.boxRegister ||
          screen == Screen.tagReadWrite) {
        screen = emp != null ? Screen.home : Screen.login;
      }
      if (scanInputMode == ScanInputMode.rfid) {
        scanInputMode = ScanInputMode.barcode;
      }
    }
    if (deviceConfigured) {
      _connectReader();
      if (persist && prefs.deviceModel.isNotEmpty) {
        unawaited(_reportDevicePresence());
      }
    }
    notifyListeners();
  }

  /// Android is the live source. When it has not answered yet, the last
  /// profile this service account stored on the server is the next source.
  Future<void> _restoreHandheldProfileFromServer() async {
    if (_handheldInfoResolved) return;
    if (api.token == null || api.token!.isEmpty) return;
    try {
      final saved = await api.getMyDevice();
      final model = (saved?['model'] ?? '').toString().trim();
      if (model.isEmpty) return;
      final cap = HandheldProfile.capabilityFor(model);
      if (cap == null) return;
      applyDetectedHandheld(cap);
    } catch (_) {}
  }

  bool _readerHooked = false;
  void _connectReader() {
    // DataWedge remains responsible for barcode input on all Zebra models.
    if (_usesZebraSdk) {
      _syncBarcodeScannerForScreen();
    }
    if (!hasIntegratedRfid || !rfid.supported) return;
    if (_readerHooked && rfid.state == RfidState.connected) return;
    _readerHooked = true;
    rfid.connect();
    // Match the imager to whatever scan mode is already selected — a fresh
    // connect shouldn't leave DataWedge on its own default if the operator
    // starts (or comes back) in RFID mode.
    _syncBarcodeScannerForScreen();
  }

  /// Pushes the reader's transmit power to its own maximum — for any screen
  /// whose whole point is finding/detecting tags as reliably as possible
  /// (RfidLocateScreen's sweep, TrackScreen's RFID mode). More power is the
  /// one lever that actually helps a weak-signal tag get decoded at all,
  /// not just read louder — a stray "ใกล้/ปานกลาง" pick left over from
  /// Settings would otherwise silently cap range on a screen that needs
  /// every bit of it. Safe to call repeatedly; each call re-reads the
  /// reader's own max index rather than assuming a cached one still applies.
  Future<void> forceMaxRfidPower() async {
    if (!rfid.supported) return;
    final d = await rfid.diagnostics();
    final maxIdx = d['powerMaxIndex'];
    if (maxIdx is int) {
      prefs.rfidPowerPercent = 100;
      await rfid.setPowerIndex(maxIdx);
    }
  }

  /// Stray-read filter: RFID reads through cardboard and thin stock easily
  /// enough that a sweep aimed at one pallet picks up tags on the pallet
  /// next to it. When Prefs.rfidMinRssi is set, a read weaker than that
  /// threshold never reaches addScan/doTrack/badge matching at all — the
  /// same knob a Settings-screen slider drives (see settings_screen.dart).
  /// Known box codes also qualify as plain or zero-padded ASCII EPC payloads.
  StateSnapshot? _rfidBindingSnapshot;
  final Map<String, String> _rfidBindings = {};
  final Map<String, String> _rfidBoxCodes = {};

  String? registeredBoxForRfidRead(RfidTagRead read) {
    final codes = [read.epc, read.tid ?? '']
        .map((v) => v.trim().toLowerCase())
        .where((v) => v.isNotEmpty)
        .toSet();
    if (codes.isEmpty || S == null) return null;
    if (!identical(_rfidBindingSnapshot, S)) {
      _rfidBindingSnapshot = S;
      _rfidBindings.clear();
      _rfidBoxCodes.clear();
      for (final entry in S!.boxesRaw.entries) {
        final box = entry.value;
        if (box is! Map) continue;
        _rfidBoxCodes[entry.key.toLowerCase()] = entry.key;
        for (final key in ['rfid', 'rfidEpc', 'rfidTid']) {
          final value = box[key];
          if (value is String && value.trim().isNotEmpty) {
            _rfidBindings[value.trim().toLowerCase()] = entry.key;
          }
        }
      }
    }
    for (final code in codes) {
      final decoded = epcToAscii(code);
      for (final candidate in [
        code,
        if (decoded != null) decoded.toLowerCase()
      ]) {
        final direct = _rfidBoxCodes[candidate];
        if (direct != null) return direct;
        final match = _rfidBoxCodes[candidate.replaceFirst(RegExp(r'^0+'), '')];
        if (match != null) return match;
      }
      final tag = _rfidBindings[code];
      if (tag != null) return tag;
    }
    return null;
  }

  Stream<List<RfidTagRead>> get registeredRfidBatches => rfid.tagBatches
      .map((batch) => batch
          .where((read) => registeredBoxForRfidRead(read) != null)
          .toList())
      .where((batch) => batch.isNotEmpty);

  Stream<RfidTagRead> get registeredRfidReads =>
      registeredRfidBatches.expand((batch) => batch);

  void _onReaderBatch(List<RfidTagRead> batch) {
    if (!hasIntegratedRfid || _effectiveInputMode != ScanInputMode.rfid) return;
    final minRssi = prefs.rfidMinRssi;
    final delivered = <String>{};
    var ticked = false;
    for (final r in batch) {
      if (minRssi != null && r.rssi != null && r.rssi! < minRssi) continue;
      final tag = registeredBoxForRfidRead(r);
      if (tag != null) {
        // Rattle with the reader while it keeps hitting boxes, repeats
        // included; the locate and read/write screens sound their own way.
        if (!ticked &&
            screen != Screen.rfidLocate &&
            screen != Screen.tagReadWrite &&
            !(screen == Screen.scan && putawayTask != null) &&
            prefs.rfidSoundId != 'none') {
          ticked = true;
          rfid.tick();
        }
        if (screen == Screen.scan && putawayTask == null)
          radarTelemetry.observe(tag, r);
        if (delivered.add(tag) &&
            !(screen == Screen.scan && queue.contains(tag))) _onReaderTag(tag);
      }
    }
  }

  void _onReaderTag(String epc) {
    switch (screen) {
      case Screen.scan:
        // Waiting for a rack barcode: RFID is deliberately deaf here. A sweep
        // aimed at the shelf in front of the operator reads the bay next to it
        // just as happily, so a location must come from the imager's narrow
        // beam and nothing else. Silent rather than a per-tag error tone — the
        // trigger pull itself already got one answer, from _onReaderTrigger.
        if (putawayTask != null) break;
        addScan(epc, viaRfid: true);
        break;
      case Screen.track:
        // Accumulate distinct tags rather than resolving straight to a
        // single box (the old behavior) — a sweep over a pile of boxes
        // should list every tag found, not keep overwriting one result with
        // whichever tag the reader last happened to see. trackVal is
        // deliberately left untouched: it's the barcode field's own state,
        // and populating it from an RFID read is what used to leak the last
        // tag number into the barcode box after switching modes.
        // Only a tag that actually resolves to a box on file counts as a
        // "find" — a sweep picking up a stray/foreign tag with no matching
        // record must not surface it at all, same reasoning as the
        // Screen.transfer case just below.
        final tag = resolveTag(epc);
        if (S?.box(tag) != null) {
          if (!trackRfidHits.contains(tag)) {
            trackRfidHits.add(tag);
            rfid.playSound(prefs.rfidSoundId);
            notifyListeners();
          }
        } else {
          _warnUnresolvedRfid(epc, tag);
        }
        break;
      case Screen.transfer:
      case Screen.putaway:
        if (shelfStep) break; // the list is settled while shelving it
        // Same accumulate-distinct-tags shape as Screen.track above — a
        // bulk transfer sweep should list every box the trigger has swept
        // over, not resolve to just one. Only accepted while status is
        // actually 'warehouse': a tag belonging to a box that's out with a
        // customer or still pending intake has no business in a "move this
        // shelf's boxes" batch, and letting it in would just fail (or
        // silently relocate the wrong thing) once TransferScreen tries to
        // submit it.
        final t = resolveTag(epc);
        final b = S?.box(t);
        if (b != null &&
            b.status == 'warehouse' &&
            (screen != Screen.putaway || b.awaitingPutaway) &&
            !transferRfidHits.contains(t)) {
          transferRfidHits.add(t);
          rfid.playSound(prefs.rfidSoundId);
          notifyListeners();
        }
        break;
      case Screen.receive:
        // Boxes already on file; unknown tags come through _onReceiveBatch.
        addReceiveCode(epc);
        break;
      case Screen.cycleCount:
        // resolveTag(epc), not the raw hex EPC, is what gets queued — a tag
        // commissioned by this system carries the box's own barcode written
        // into the EPC bank as zero-padded ASCII (see resolveTag's own
        // comment), and that decoded box code is what must reach the
        // server, not the raw hex the reader returns. resolveTag also
        // doubles as the existence check: a stray/foreign tag with no
        // matching box record resolves to nothing recognisable, so
        // S.box(tag) comes back null and it never queues at all — same
        // reasoning as Screen.track/Screen.transfer above. Deduping only
        // stops the same tag re-queuing dozens of times a second while the
        // trigger's held; the screen dedupes against the session's own
        // 'counted' list separately, since a tag legitimately re-appears
        // across multiple trigger pulls in one count.
        final ccTag = resolveTag(epc);
        if (S?.box(ccTag) != null) {
          if (!cycleCountRfidHits.contains(ccTag)) {
            cycleCountRfidHits.add(ccTag);
            rfid.playSound(prefs.rfidSoundId);
            notifyListeners();
          }
        } else {
          _warnUnresolvedRfid(epc, ccTag);
        }
        break;
      default:
        break;
    }
  }

  /// Screens that want the next DataWedge barcode. The last claim wins, so a
  /// shelf field opened on top of a box scan takes the label, and releasing
  /// it hands the next one back. Empty means "nobody is asking" — on the
  /// gate form that is a toast, on the scan step it is still a box.
  final List<void Function(String code)> _barcodeTargets = [];
  String? _lastDeliveredBarcode;
  DateTime? _lastDeliveredAt;

  void claimBarcodeTarget(void Function(String code) target) {
    _barcodeTargets.remove(target);
    _barcodeTargets.add(target);
  }

  void releaseBarcodeTarget(void Function(String code) target) {
    _barcodeTargets.remove(target);
  }

  /// One decoded barcode from the DataWedge intent, already the whole label.
  void deliverBarcode(String raw) {
    final code = normalizeScanPayload(raw);
    if (code.length < 2) return;
    if (_effectiveInputMode != ScanInputMode.barcode) {
      // Text-entry/customer/vehicle steps deliberately have no active scanner
      // mode, but keep the defensive explanation if a barcode was already in
      // flight when the step changed.
      if (screen == Screen.scan && gateFormStep) {
        toastMsg(
            'กรอกข้อมูลลูกค้า/รถให้ครบก่อน',
            'ยังยิงไม่ได้ — ต้องกด "ถัดไป" ก่อนถึงจะสแกนกล่องได้',
            ResultKind.info);
      }
      return;
    }
    final now = DateTime.now();
    if (_lastDeliveredBarcode == code &&
        _lastDeliveredAt != null &&
        now.difference(_lastDeliveredAt!) < const Duration(milliseconds: 450)) {
      return;
    }
    _lastDeliveredBarcode = code;
    _lastDeliveredAt = now;
    if (_barcodeTargets.isNotEmpty) {
      _barcodeTargets.last(code);
      return;
    }
    if (screen == Screen.track && scanInputMode == ScanInputMode.barcode) {
      onTrackChanged(code);
      doTrack();
      return;
    }
    if (screen == Screen.scan && putawayTask == null && !gateFormStep) {
      addScan(code);
      return;
    }
    if (screen == Screen.scan && gateFormStep) {
      toastMsg(
          'กรอกข้อมูลลูกค้า/รถให้ครบก่อน',
          'ยังยิงไม่ได้ — ต้องกด "ถัดไป" ก่อนถึงจะสแกนกล่องได้',
          ResultKind.info);
    }
  }

  /// Distinct box tags TransferScreen's RFID bulk-select sweep has found
  /// this session — see the Screen.transfer case in [_onReaderTag] above.
  /// Cleared by the screen itself whenever it resets (mode switch, screen
  /// leave, batch submitted).
  final List<String> transferRfidHits = [];
  late final RadarTelemetry radarTelemetry = RadarTelemetry(
      api: api,
      rfid: rfid,
      model: () => prefs.deviceModel,
      power: () => prefs.rfidPowerPercent);

  void _onReaderTrigger(bool pressed) {
    if (!pressed) {
      rfid.setBarcodeTrigger(false);
      // Always safe, and necessary: if the screen changed while the trigger
      // was still physically held (navigating away mid-press), the reader
      // must not keep scanning in the background on a screen that has no
      // business reading tags. Stopping is never gated on which screen this
      // is — only starting is.
      if (hasIntegratedRfid) rfid.stopInventory();
      radarTelemetry.flush(allowTid: _effectiveInputMode == ScanInputMode.rfid);
      return;
    }
    // TC52 and other barcode-only handhelds have no antenna. The physical
    // trigger belongs to DataWedge. Running the RFID dispatcher here used
    // to toast "สลับเป็นโหมด RFID" and steal focus, so the decoded label
    // never reached the outbound queue.
    if (!hasIntegratedRfid) return;
    if (_effectiveInputMode == ScanInputMode.barcode) {
      rfid.setBarcodeTrigger(true);
      return;
    }
    if (_effectiveInputMode != ScanInputMode.rfid) {
      // Barcode mode is handled exclusively by the imager/DataWedge; idle
      // screens must not start an inventory just because the reader emitted
      // a trigger event while navigating between pages.
      if (screen == Screen.scan && gateFormStep) {
        toastMsg(
            'กรอกข้อมูลลูกค้า/รถให้ครบก่อน',
            'ยังยิงไม่ได้ — ต้องกด "ถัดไป" ก่อนถึงจะสแกนกล่องได้',
            ResultKind.info);
      } else if (screen == Screen.scan && putawayTask != null) {
        toastMsg('ยิงบาร์โค้ดชั้นวางเท่านั้น', 'ขั้นตอนเก็บเข้าชั้นไม่รับ RFID',
            ResultKind.info);
      }
      return;
    }
    // Reaching this point means the centralized screen/step policy explicitly
    // gave RFID the trigger. No independent page allowlist can drift from the
    // mode toggle and accidentally energize both scanners.
    // Gate scanning, the box-locate sweep, Track's own multi-tag list,
    // Transfer's bulk-select list, and box registration's tag-candidate
    // sweep all drive their own feedback instead of the reader's dense
    // per-read tick: Gate's is discrete ok/error tones from addScan() (see
    // playTone calls below); locate's is haptic-only, gated to genuine
    // target matches (see RfidLocateScreen._onBatch); Track's, Transfer's,
    // and box registration's are one sound per newly-found tag (see
    // _onReaderTag's Screen.track/Screen.transfer cases and
    // BoxRegisterScreen._onTagRead). Leaving the native tick on for any of
    // these means a re-read of a tag already handled still beeps — the SDK
    // fires it from its own read callback with no idea a tag is a repeat,
    // only Dart does. Every other RFID screen still wants the raw per-read
    // feedback.
    // Raw SDK feedback would beep for foreign tags before DB filtering.
    rfid.setAutoBeep(false);
    rfid.startInventory();
  }

  /// True only while ScanScreen is on its customer/vehicle form step —
  /// ลูกค้าปลายทาง, ทะเบียนรถ, คนขับ, ประเภทรถ — see the Screen.scan block in
  /// [_onReaderTrigger] above. A trigger pull there must never fire the
  /// antenna or start listening for a barcode: those fields are plain text
  /// entry, and a stray RFID sweep or an in-flight ScanCapture read landing
  /// on one of them while the operator is mid-type is exactly the kind of
  /// "why did the customer field just get overwritten" report this exists to
  /// prevent. ScanScreen flips this false the moment it moves to the scan
  /// step and true again on the way back — see _setOnScanStep, the one place
  /// that transition happens.
  bool gateFormStep = false;

  /// True only while BoxRegisterScreen's own rfid step (_Step.rfid) is on
  /// top — see the Screen.boxRegister branch in [_onReaderTrigger] above.
  /// Defaults false so the create/label steps' barcode entry never
  /// accidentally arms the antenna; the screen flips this on entering its
  /// rfid step and back off leaving it (skip, bind, dispose, …).
  bool _boxRegisterRfidStep = false;
  bool get boxRegisterRfidStep => _boxRegisterRfidStep;
  set boxRegisterRfidStep(bool value) {
    if (_boxRegisterRfidStep == value) return;
    _boxRegisterRfidStep = value;
    if (screen == Screen.boxRegister) _syncBarcodeScannerForScreen();
  }

  /// True only while RfidLocateScreen is on its sweep step (a target box has
  /// been picked). That step is RFID-only by definition, so the trigger must
  /// work there regardless of what [scanInputMode] happens to be set to
  /// app-wide — see the rfidLocate branch in [_onReaderTrigger].
  bool _rfidLocateSweepStep = false;
  bool get rfidLocateSweepStep => _rfidLocateSweepStep;
  set rfidLocateSweepStep(bool value) {
    if (_rfidLocateSweepStep == value) return;
    _rfidLocateSweepStep = value;
    if (screen == Screen.rfidLocate) _syncBarcodeScannerForScreen();
  }

  // ═══════════════════════ derived getters for the UI ══════════════════════
  bool get connected => _liveConnected;

  /// What the navbar's online/offline chip should actually show — [online]
  /// alone used to drive it, which meant a genuinely dead connection still
  /// displayed "online" until someone happened to tap the chip (it starts
  /// true and nothing else ever turned it false). Real connectivity now
  /// overrides the manual toggle in one direction only: truly offline always
  /// shows offline, but the operator can still use the toggle to go into
  /// offline/queue mode on purpose while [connected] is otherwise true.
  bool get onlineDisplay => online && connected;
  int get boxCount => S?.boxCount ?? 0;
  String get selWhName => S?.whName(wh) ?? wh;

  int get warehouseCount => S?.warehouseCount ?? 0;
  int get outCount => S?.outCount ?? 0;

  bool _sameDay(String? ts) {
    if (ts == null) return false;
    final d = DateTime.tryParse(ts)?.toLocal();
    if (d == null) return false;
    final n = DateTime.now();
    return d.year == n.year && d.month == n.month && d.day == n.day;
  }

  int get todayIn => (S?.events ?? [])
      .where((e) =>
          e is Map &&
          (e['dir'] == 'in' || e['dir'] == 'in-new') &&
          _sameDay(e['ts']?.toString()))
      .length;
  int get todayOut => (S?.events ?? [])
      .where(
          (e) => e is Map && e['dir'] == 'out' && _sameDay(e['ts']?.toString()))
      .length;

  List<Map<String, dynamic>> get warehouseList {
    final w = S?.warehouses.values ?? const [];
    return w.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
  }

  List<int> get currentGates => S?.gatesOf(wh) ?? const [];

  /// 'in' | 'out' | 'both' for a gate in the currently selected warehouse —
  /// a gate the warehouse doesn't classify defaults to 'both' here.
  String gateTypeOf(int gate) => S?.gateTypesOf(wh)['$gate'] ?? 'both';

  /// 'in' | 'out' | 'both' for the gate the operator is currently working —
  /// used to hide the Gate In/Out action that doesn't apply to this gate.
  String get currentGateType => gateTypeOf(int.tryParse(gate) ?? 0);

  List<Map<String, dynamic>> get customerList {
    final c = S?.customers.values ?? const [];
    return c.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
  }
}
