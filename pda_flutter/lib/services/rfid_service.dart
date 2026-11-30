import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

/// Connection state reported by the native Zebra RFID plugin.
enum RfidState { idle, connecting, connected, disconnected, error }

class RfidStatus {
  final RfidState state;
  final String message;
  const RfidStatus(this.state, this.message);
}

/// One raw tag read exactly as the Zebra SDK reported it — every field beyond
/// EPC is nullable because not all of them are populated on every read
/// (depends on tag type, reader session state, `setAttachTagDataWithReadEvent`).
/// This is the "what does the SDK actually give us" view used by the RFID
/// test-read screen in Settings and the RFID register/input screens; normal
/// scan flows still use the plain [RfidService.tags] stream.
class RfidTagRead {
  final String epc;
  final int? rssi;
  final int? proximity;
  final String? tid;
  final int? pc;
  final String? crc;
  final int? antenna;
  final String? channel;
  final int? phase;
  final int? seenCount;
  final DateTime readAt;

  RfidTagRead({
    required this.epc,
    this.rssi,
    this.proximity,
    this.tid,
    this.pc,
    this.crc,
    this.antenna,
    this.channel,
    this.phase,
    this.seenCount,
    required this.readAt,
  });

  factory RfidTagRead.fromEvent(Map event, DateTime readAt) {
    return RfidTagRead(
      epc: event['epc']?.toString() ?? '',
      rssi: event['rssi'] as int?,
      proximity: event['proximity'] is int && event['proximity'] >= 0 && event['proximity'] <= 100
          ? event['proximity'] as int : null,
      tid: (event['tid'] as String?)?.isNotEmpty == true
          ? event['tid'] as String
          : null,
      pc: event['pc'] as int?,
      crc: (event['crc'] as String?)?.isNotEmpty == true
          ? event['crc'] as String
          : null,
      antenna: event['antenna'] as int?,
      channel: (event['channel'] as String?)?.isNotEmpty == true
          ? event['channel'] as String
          : null,
      phase: event['phase'] as int?,
      seenCount: event['seenCount'] as int?,
      readAt: readAt,
    );
  }
}

/// Dart facade over the native Zebra RFIDAPI3 reader (see
/// `android/app/src/main/kotlin/.../RfidPlugin.kt`).
///
/// - [tags] streams EPC hex strings as the reader inventories.
/// - [triggers] streams the physical gun-trigger press/release.
/// - [status] streams connection state changes.
///
/// On non-Android platforms (or when no reader is present) the methods degrade
/// gracefully to no-ops so the rest of the app — manual entry + the simulator —
/// keeps working for development.
/// Outcome of one tag memory read or write.
class TagAccessResult {
  final bool ok;
  final String? data;
  final String? error;
  final bool verified;
  final String? readBack;
  final int? ms;
  const TagAccessResult(
      {required this.ok,
      this.data,
      this.error,
      this.verified = false,
      this.readBack,
      this.ms});

  factory TagAccessResult.fromMap(Map<String, dynamic>? m) {
    if (m == null) return const TagAccessResult(ok: false, error: 'ไม่มีคำตอบจากเครื่องอ่าน');
    return TagAccessResult(
      ok: m['ok'] == true,
      data: m['data'] as String?,
      error: m['error'] as String?,
      verified: m['verified'] == true,
      readBack: m['readBack'] as String?,
      ms: (m['ms'] as num?)?.toInt(),
    );
  }
}

class RfidService {
  static const _method = MethodChannel('smarttrace/rfid');
  static const _events = EventChannel('smarttrace/rfid/events');
  Future<void> setRadarProfile(bool enabled) async {
    if (!supported || _disposed) return;
    try { await _method.invokeMethod('setRadarProfile', {'enabled': enabled}); } catch (_) {}
  }

  Future<String?> readTid(String epc) async {
    if (!supported || _disposed) return null;
    try { return await _method.invokeMethod<String>('readTid', {'epc': epc}); }
    catch (_) { return null; }
  }

  /// Reads [count] words (0 = whole bank) from [bank] of the tag [epc].
  /// Never throws: a failed read comes back with [TagAccessResult.error].
  Future<TagAccessResult> readBank(String epc, String bank,
      {int offset = 0, int count = 0, String password = '00000000'}) async {
    if (!supported || _disposed) {
      return const TagAccessResult(ok: false, error: 'เครื่องนี้ไม่มีเครื่องอ่าน RFID');
    }
    try {
      final m = await _method.invokeMapMethod<String, dynamic>('readBank', {
        'epc': epc, 'bank': bank, 'offset': offset, 'count': count,
        'password': password,
      });
      return TagAccessResult.fromMap(m);
    } catch (e) {
      return TagAccessResult(ok: false, error: '$e');
    }
  }

  /// Writes whole-word HEX [data] at word [offset] of [bank], then reads it
  /// back from [verifyEpc] (the tag's EPC after this write).
  Future<TagAccessResult> writeBank(String epc, String bank,
      {required int offset,
      required String data,
      String password = '00000000',
      String? verifyEpc}) async {
    if (!supported || _disposed) {
      return const TagAccessResult(ok: false, error: 'เครื่องนี้ไม่มีเครื่องอ่าน RFID');
    }
    try {
      final m = await _method.invokeMapMethod<String, dynamic>('writeBank', {
        'epc': epc, 'bank': bank, 'offset': offset, 'data': data,
        'password': password, 'verifyEpc': verifyEpc ?? epc,
      });
      return TagAccessResult.fromMap(m);
    } catch (e) {
      return TagAccessResult(ok: false, error: '$e');
    }
  }

  Future<void> setLocateTarget(String? epc) async {
    if (!supported || _disposed) return;
    _buffer.clear();
    _bufferedAt = null;
    try {
      await _method.invokeMethod('setLocateTarget', {'epc': epc});
    } on PlatformException catch (e) {
      if (!_disposed) _statusCtrl.add(RfidStatus(RfidState.error, e.message ?? 'Zebra Locate unavailable'));
    }
  }

  final _tagCtrl = StreamController<String>.broadcast();
  final _rawTagCtrl = StreamController<RfidTagRead>.broadcast();
  final _batchCtrl = StreamController<List<RfidTagRead>>.broadcast();
  final _triggerCtrl = StreamController<bool>.broadcast();
  final _statusCtrl = StreamController<RfidStatus>.broadcast();
  final _barcodeCtrl = StreamController<String>.broadcast();

  StreamSubscription? _sub;
  bool _disposed = false;
  RfidState _state = RfidState.idle;
  RfidState get state => _state;

  // ── Read buffer ────────────────────────────────────────────────────────
  // Reads land here as the raw maps the platform channel delivered, and
  // nothing else happens on that code path: no RfidTagRead built, no listener
  // run, no setState. Parsing and delivery wait for the next frame.
  //
  // The reason is that everything downstream of a read is per-read work that
  // the UI collapses anyway — a listener that inserts into a list and calls
  // setState rebuilds the whole list once per tag, and at reader speed that
  // rebuild is slower than the reads arriving. The buffer stops the read path
  // from being paced by whatever the slowest listener does with it.
  final List<Map> _buffer = [];
  DateTime? _bufferedAt;
  bool _flushScheduled = false;

  Stream<String> get tags => _tagCtrl.stream;

  /// Same tag reads as [tags], but with every raw SDK field attached — for the
  /// RFID test-read, register, and input screens, not for normal scan flows.
  Stream<RfidTagRead> get rawTags => _rawTagCtrl.stream;

  /// Alias of [rawTags] kept for screens written against the older name.
  Stream<RfidTagRead> get tagReads => _rawTagCtrl.stream;

  /// Every read buffered since the last frame, delivered as one list.
  ///
  /// Prefer this over [rawTags] on any screen that accumulates reads into a
  /// list: one event per frame means one `setState` per frame no matter how
  /// fast the reader is going, instead of one per tag.
  Stream<List<RfidTagRead>> get tagBatches => _batchCtrl.stream;
  Stream<bool> get triggers => _triggerCtrl.stream;
  Stream<RfidStatus> get status => _statusCtrl.stream;

  /// Full barcodes from DataWedge intent output — one string per trigger
  /// pull, not keystrokes. TC52 has no RFID reader, so this stream is the
  /// scan path that still has to be listened to (see [ensureListening]).
  Stream<String> get barcodes => _barcodeCtrl.stream;

  bool get supported => defaultTargetPlatform == TargetPlatform.android;

  void _listen() {
    if (_disposed) return;
    _sub ??= _events.receiveBroadcastStream().listen((event) {
      if (_disposed) return;
      if (event is! Map) return;
      final type = event['type']?.toString();
      switch (type) {
        // One message carries a whole SDK read event. The native side stopped
        // sending a message per tag because each one cost an event-loop turn
        // on this isolate, which is what capped the read rate on a held
        // trigger — see RfidReaderController.eventReadNotify.
        case 'tags':
          final list = event['tags'];
          if (list is! List) break;
          // Buffer the raw maps and stop. Converting them to RfidTagRead and
          // waking listeners is deferred to _flush — see [_buffer].
          _buffer.addAll(list.whereType<Map>());
          _bufferedAt ??= DateTime.now();
          _scheduleFlush();
          break;
        case 'trigger':
          _triggerCtrl.add(event['pressed'] == true);
          break;
        case 'status':
          _state = _parseState(event['state']?.toString());
          _statusCtrl
              .add(RfidStatus(_state, event['message']?.toString() ?? ''));
          break;
        case 'barcode':
          final data = event['data']?.toString() ?? '';
          if (data.isNotEmpty) _barcodeCtrl.add(data);
          break;
      }
    }, onError: (e) {
      if (_disposed) return;
      _state = RfidState.error;
      _statusCtrl.add(RfidStatus(RfidState.error, '$e'));
    });
  }

  /// Ask for one flush on the next frame, however many reads arrive before it.
  ///
  /// A post-frame callback (plus an explicit [SchedulerBinding.scheduleFrame],
  /// since an idle app schedules no frames of its own and the buffer would
  /// otherwise sit there until something else repainted) is the Flutter
  /// equivalent of `requestAnimationFrame`, and gives the same guarantee the
  /// HTML test page relies on: rendering happens at most once per frame no
  /// matter how fast reads land.
  void _scheduleFlush() {
    if (_flushScheduled) return;
    _flushScheduled = true;
    final binding = SchedulerBinding.instance;
    binding.addPostFrameCallback((_) {
      _flushScheduled = false;
      _flush();
    });
    binding.scheduleFrame();
  }

  /// Convert everything buffered since the last frame and deliver it once.
  void _flush() {
    if (_buffer.isEmpty) return;
    // Take the buffer out from under any read that lands mid-flush, so a tag
    // arriving while listeners run is kept for the next frame rather than
    // dropped or delivered twice.
    final pending = List<Map>.from(_buffer);
    final at = _bufferedAt ?? DateTime.now();
    _buffer.clear();
    _bufferedAt = null;

    final reads = <RfidTagRead>[];
    for (final raw in pending) {
      // The native bridge emits hexadecimal EPC strings, not byte arrays.
      // A malformed callback must not drop the other tags in this frame.
      final epc = raw['epc'];
      if (epc is! String || epc.trim().isEmpty) continue;
      try {
        reads.add(RfidTagRead.fromEvent(raw, at));
      } on TypeError {
        continue;
      }
    }
    if (reads.isEmpty) return;

    // The batch first, so a screen listening to it has the whole frame's worth
    // in hand before the per-tag streams start firing for the same reads.
    if (_batchCtrl.hasListener) _batchCtrl.add(reads);
    for (final r in reads) {
      _tagCtrl.add(r.epc);
      _rawTagCtrl.add(r);
    }
  }

  RfidState _parseState(String? s) {
    switch (s) {
      case 'connecting':
        return RfidState.connecting;
      case 'connected':
        return RfidState.connected;
      case 'disconnected':
        return RfidState.disconnected;
      case 'error':
        return RfidState.error;
      default:
        return RfidState.idle;
    }
  }

  /// Subscribe to native scan/reader events even when there is no UHF
  /// reader to [connect]. TC52 never calls [connect], and without this the
  /// DataWedge barcode broadcast has nowhere to land.
  void ensureListening() {
    if (_disposed || !supported) return;
    _listen();
  }

  /// Enumerate + connect to the integrated reader (MC3390R via SERVICE_SERIAL).
  Future<void> connect() async {
    if (_disposed) return;
    if (!supported) {
      _statusCtrl.add(const RfidStatus(
          RfidState.idle, 'RFID ใช้ได้เฉพาะบนเครื่อง Android'));
      return;
    }
    _listen();
    _state = RfidState.connecting;
    _statusCtrl.add(
        const RfidStatus(RfidState.connecting, 'กำลังเชื่อมต่อเครื่องอ่าน…'));
    try {
      await _method.invokeMethod('connect');
    } catch (e) {
      if (_disposed) return;
      // Not just PlatformException: an Android build without the Zebra
      // libraries — or any host running the app off-device — answers with
      // MissingPluginException, and an unhandled async throw there would take
      // down a screen that works perfectly well with manual entry.
      _state = RfidState.error;
      final msg = e is PlatformException ? (e.message ?? '') : '';
      _statusCtrl.add(RfidStatus(
          RfidState.error, msg.isEmpty ? 'ไม่พบเครื่องอ่านบนอุปกรณ์นี้' : msg));
    }
  }

  Future<void> disconnect() async {
    if (!supported) return;
    try {
      await _method.invokeMethod('disconnect');
    } catch (_) {}
  }

  /// Start an inventory sweep (equivalent to holding the trigger).
  Future<void> startInventory() async {
    if (!supported) return;
    try {
      // Never beep on unfiltered native reads, including on-screen starts.
      await setAutoBeep(false);
      await _method.invokeMethod('startInventory');
    } catch (_) {}
  }

  Future<void> stopInventory() async {
    // Invalidate reads received under the previous input owner before the
    // scheduled frame flush, including a rapid RFID -> barcode -> RFID swap.
    _buffer.clear();
    _bufferedAt = null;
    if (!supported) return;
    try {
      await _method.invokeMethod('stopInventory');
    } catch (_) {}
  }

  /// Route shared reader-trigger events to the barcode imager, not inventory.
  Future<void> setBarcodeTrigger(bool pressed) async {
    if (_disposed || !supported) return;
    try {
      await _method.invokeMethod('setBarcodeTrigger', {'pressed': pressed});
    } catch (_) {}
  }

  /// Switch the reader between its two read profiles.
  ///
  /// Fast (`false`, the default and what every screen but one runs): EPC and
  /// RSSI only, no TagData attached to the read event, DPO off — the same
  /// configuration rfid_html_app uses, which is the one measured at full reader
  /// speed on this hardware.
  ///
  /// Detail (`true`): full field reporting plus an explicit TID access-read.
  /// That read stops and restarts inventory around every call — a box's RFID
  /// commissioning step (BoxRegisterScreen) needs a TID and on this reader
  /// the inventory round never carries one, so binding cannot work without
  /// paying for it.
  Future<void> setDetailMode(bool enabled) async {
    if (!supported) return;
    try {
      await _method.invokeMethod('setDetailMode', {'enabled': enabled});
    } catch (_) {}
  }

  /// Arms/disarms the handheld's physical barcode imager (laser/LED/beep) via
  /// DataWedge, independent of the RFID antenna — see
  /// RfidReaderController.setBarcodeScannerEnabled on the native side for
  /// why this exists: without it, DataWedge and the RFID SDK both own the
  /// same trigger button, so RFID mode alone never stopped a barcode decode
  /// from also firing on the same pull.
  Future<void> setBarcodeScannerEnabled(bool enabled) async {
    if (!supported) return;
    try {
      await _method.invokeMethod('setBarcodeScannerEnabled', {'enabled': enabled});
    } catch (_) {}
  }

  /// Install the app-scoped DataWedge profile and scan intent output without
  /// changing the imager state. Integrated RFID devices let RFIDAPI3 own the
  /// shared hardware trigger; this only ensures barcode reads reach Dart when
  /// the app selects barcode mode.
  Future<void> prepareBarcodeDataWedge() async {
    if (!supported) return;
    try {
      await _method.invokeMethod('prepareBarcodeDataWedge');
    } catch (_) {}
  }

  /// Select the physical side trigger's input on integrated Zebra readers.
  /// DataWedge is controlled separately by [setBarcodeScannerEnabled]; the
  /// native SDK call manages the shared trigger and scanner plugin in one
  /// place, avoiding competing DataWedge/SDK commands.
  Future<void> setRfidTriggerMode(bool enabled) async {
    if (!supported) return;
    try {
      await _method.invokeMethod('setRfidTriggerMode', {'enabled': enabled});
    } catch (_) {}
  }

  /// Set the antenna transmit power as a percentage (0–100) of the reader max.
  /// Used only to restore the saved setting on connect — a percent can only
  /// ever land on ~101 of the reader's real power steps, so live dragging
  /// uses [setPowerIndex] instead (see settings_screen.dart's range slider).
  Future<void> setPowerPercent(int percent) async {
    if (!supported) return;
    try {
      await _method.invokeMethod('setPower', {'percent': percent});
    } catch (_) {}
  }

  /// Set the antenna transmit power as a raw index into the reader's own
  /// power table (0..[RfidReaderController.maxPower]) — every step the
  /// hardware actually has, not just the ~101 a percentage can reach.
  Future<void> setPowerIndex(int index) async {
    if (!supported) return;
    try {
      await _method.invokeMethod('setPowerIndex', {'index': index});
    } catch (_) {}
  }

  /// Toggles the reader's own dense per-read tick — on for every screen
  /// that wants raw "how fast is this reading" feedback, off for Gate
  /// scanning, which drives its own discrete tones via [playTone] instead
  /// (see AppController._onReaderTrigger for where this gets flipped).
  Future<void> setAutoBeep(bool enabled) async {
    if (!supported) return;
    try {
      await _method.invokeMethod('setAutoBeep', {'enabled': enabled});
    } catch (_) {}
  }

  /// One explicit, app-driven tone: 'ok' for a genuinely new tag landing in
  /// the queue, 'error' for a rejected/invalid scan. Silence (call nothing)
  /// is the correct response to a duplicate read — see AppController.addScan.
  ///
  /// Fixed/unconfigurable — kind: 'ok' is legacy and no longer called from
  /// this app (see [playSound] for the user-configurable replacement); kind:
  /// 'error' is still exactly what it always was.
  /// One very short tick for a batch of reads; the native side rate-limits
  /// it, so call it for every batch.
  Future<void> tick() async {
    if (!supported || _disposed) return;
    try {
      await _method.invokeMethod('tick');
    } catch (_) {}
  }

  Future<void> playTone(String kind) async {
    if (!supported) return;
    try {
      await _method.invokeMethod('playTone', {'kind': kind});
    } catch (_) {}
  }

  /// Which sound id (see sound_catalog.dart) the reader's dense per-read tick
  /// ([setAutoBeep]) plays. Pushed down whenever the RFID sound setting
  /// changes and once the reader connects — the native side has to know this
  /// itself because that tick fires from the SDK's read callback with no
  /// per-tag round trip back into Dart.
  Future<void> setRfidSoundId(String soundId) async {
    if (!supported) return;
    try {
      await _method.invokeMethod('setRfidSoundId', {'soundId': soundId});
    } catch (_) {}
  }

  /// Plays one sound id immediately, once, regardless of any other setting —
  /// the settings picker's instant preview, and how Dart plays the
  /// currently-configured barcode/RFID "ok" tone for a detection it already
  /// knows the source of (see AppController.addScan's `viaRfid`).
  Future<void> playSound(String soundId) async {
    if (!supported) return;
    try {
      await _method.invokeMethod('playSound', {'soundId': soundId});
    } catch (_) {}
  }

  /// Playback level for the RFID detection sound (0.0-1.0), pushed down
  /// whenever the setting changes and once on connect — same pattern as
  /// [setRfidSoundId].
  Future<void> setSoundVolume(double volume) async {
    if (!supported) return;
    try {
      await _method.invokeMethod('setSoundVolume', {'volume': volume});
    } catch (_) {}
  }

  Future<bool> isConnected() async {
    if (!supported) return false;
    try {
      return (await _method.invokeMethod<bool>('isConnected')) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Everything the native side knows about the reader right now — model,
  /// firmware, region, transmit power, tags seen, last error. Empty when there
  /// is no reader to ask (desktop/web, or a phone with no Zebra hardware).
  ///
  /// This is what turns "I don't know whether RFID works on this device" into a
  /// screen of facts the first time a terminal is switched on.
  Future<Map<String, dynamic>> diagnostics() async {
    if (!supported) return const {};
    try {
      final r = await _method.invokeMapMethod<String, dynamic>('diagnostics');
      return r ?? const {};
    } catch (_) {
      return const {};
    }
  }

  /// What Android itself reports this handheld as — manufacturer/model/
  /// brand — independent of whether a Zebra reader ever answers. Unlike
  /// [diagnostics], works with no reader present at all, since it's asking
  /// the OS, not the RFID SDK. Empty on non-Android (desktop/web).
  Future<Map<String, dynamic>> deviceInfo() async {
    if (!supported) return const {};
    try {
      final r = await _method.invokeMapMethod<String, dynamic>('deviceInfo');
      return r ?? const {};
    } catch (_) {
      return const {};
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _sub?.cancel();
    _buffer.clear();
    _tagCtrl.close();
    _rawTagCtrl.close();
    _batchCtrl.close();
    _triggerCtrl.close();
    _statusCtrl.close();
    _barcodeCtrl.close();
  }
}
