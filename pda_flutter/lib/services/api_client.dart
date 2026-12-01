import 'dart:convert';
import 'package:flutter/foundation.dart' show compute;
import 'package:http/http.dart' as http;
import 'pda_state_codec.dart';

/// Thrown for any non-2xx API response, carrying the backend's Thai message
/// (the Express error middleware returns `{ error, code }`).
class ApiException implements Exception {
  final int status;
  final String message;
  final String? code;
  ApiException(this.status, this.message, [this.code]);
  @override
  String toString() => 'ApiException($status, $message)';
}

/// Result of [ApiClient.suggestLocation] — see that method's doc for what
/// [reason] distinguishes when [suggestion] is null.
class SuggestLocationResult {
  final Map<String, String>? suggestion;
  final String? reason;
  SuggestLocationResult({required this.suggestion, this.reason});
}

/// Thin REST wrapper around the SmartTrace Express backend.
///
/// All endpoints except `/auth` and `/health` require `Authorization: Bearer`.
///
/// Tokens are short-lived (12h by default, see `backend/src/env.ts`), which is
/// shorter than a device stays powered on at a gate. Rather than surfacing a
/// mid-shift expiry as "บันทึกไม่สำเร็จ", every authenticated request runs
/// through [_send], which re-authenticates once via [reauthenticate] on a 401
/// and replays the request with the fresh token.
class ApiClient {
  String baseUrl;
  String? token;

  /// Re-authenticates with the device's own service credentials and stores the
  /// new token on this client. Returns true when a usable token was obtained.
  /// Wired up by AppController; left null in tests that don't need it.
  Future<bool> Function()? reauthenticate;

  ApiClient({required this.baseUrl, this.token});

  Future<void> observeRadar(List<Map<String, dynamic>> observations) async {
    await _send(() => http.post(_u('/api/rfid/radar/observe'),
        headers: _headers, body: jsonEncode({'observations': observations})));
  }

  Future<Map<String, dynamic>> radarProfile(String epc, String model, int power,
      {String readerProfile = 'radar'}) async {
    final uri = _u('/api/rfid/radar/profile').replace(queryParameters: {
      'epc': epc,
      'model': model,
      'powerPercent': '$power',
      'readerProfile': readerProfile
    });
    return Map<String, dynamic>.from(
        await _send(() => http.get(uri, headers: _headers)) as Map);
  }

  Uri _u(String path) {
    final b = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    return Uri.parse('$b$path');
  }

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        if (token != null && token!.isNotEmpty)
          'Authorization': 'Bearer $token',
      };

  Future<dynamic> _decode(http.Response r, {bool pdaState = false}) async {
    dynamic body;
    try {
      if (r.body.isEmpty) {
        body = null;
      } else if (pdaState && r.statusCode >= 200 && r.statusCode < 300) {
        body = await compute(decodePdaState, r.body);
      } else {
        body = jsonDecode(r.body);
      }
    } catch (_) {
      body = null;
    }
    if (r.statusCode >= 200 && r.statusCode < 300) return body;
    // The Express error middleware sends `{ error: <code>, message: <Thai text> }`
    // — `message` is what should be shown to the user, `error` is the machine code.
    final msg = (body is Map && body['message'] != null)
        ? body['message'].toString()
        : (body is Map && body['error'] != null)
            ? body['error'].toString()
            : 'HTTP ${r.statusCode}';
    final code = (body is Map) ? body['error']?.toString() : null;
    throw ApiException(r.statusCode, msg, code);
  }

  static const _timeout = Duration(seconds: 20);

  /// True while a [reauthenticate] round-trip is in flight, so the login call
  /// it makes can't recurse back into another refresh attempt.
  bool _refreshing = false;

  /// Runs [send] with the current headers; on a 401 refreshes the token once
  /// and runs it again. [send] is a closure rather than a prepared request so
  /// the retry picks up the *new* token instead of replaying the stale one.
  Future<dynamic> _send(Future<http.Response> Function() send,
      {bool pdaState = false}) async {
    final r = await send().timeout(_timeout);
    if (r.statusCode != 401 || _refreshing || reauthenticate == null) {
      return _decode(r, pdaState: pdaState);
    }

    _refreshing = true;
    bool refreshed;
    try {
      refreshed = await reauthenticate!();
    } catch (_) {
      refreshed = false;
    } finally {
      _refreshing = false;
    }
    if (!refreshed) return _decode(r); // throws the original 401
    return _decode(await send().timeout(_timeout), pdaState: pdaState);
  }

  Future<bool> health() async {
    try {
      final r = await http.get(_u('/api/health')).timeout(_timeout);
      return r.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// POST /api/devices/heartbeat — records that this authenticated handheld
  /// is reachable. The API derives identity from its bearer token, so this
  /// method deliberately has no caller-supplied device id.
  Future<void> heartbeatDevice({
    required String name,
    String? model,
    String? ipAddress,
    String? warehouseId,
    int? gateNo,
    bool? hasIntegratedRfid,
    bool? usesZebraSdk,
    String? employeeId,
    String? employeeName,
    int? heartbeatSeconds,
    bool sleeping = false,
  }) async {
    await _send(() => http.post(
          _u('/api/devices/heartbeat'),
          headers: _headers,
          body: jsonEncode({
            'name': name,
            if (model != null && model.isNotEmpty) 'model': model,
            if (ipAddress != null && ipAddress.isNotEmpty)
              'ipAddress': ipAddress,
            if (warehouseId != null && warehouseId.isNotEmpty)
              'warehouseId': warehouseId,
            if (gateNo != null && gateNo > 0) 'gateNo': gateNo,
            if (hasIntegratedRfid != null)
              'hasIntegratedRfid': hasIntegratedRfid,
            if (usesZebraSdk != null) 'usesZebraSdk': usesZebraSdk,
            // Left out when nobody is signed in, which clears the name.
            if (employeeId != null) 'employeeId': employeeId,
            if (employeeName != null) 'employeeName': employeeName,
            if (heartbeatSeconds != null) 'heartbeatSeconds': heartbeatSeconds,
            // true while the screen is off or locked: shown as "พักจอ", not offline.
            'sleeping': sleeping,
          }),
        ));
  }

  /// GET /api/devices/me — last profile this service account stored.
  Future<Map<String, dynamic>?> getMyDevice() async {
    final body = await _send(
      () => http.get(_u('/api/devices/me'), headers: _headers),
    );
    if (body is! Map) return null;
    final device = body['device'];
    if (device is Map<String, dynamic>) return device;
    if (device is Map) return Map<String, dynamic>.from(device);
    return null;
  }

  /// POST /api/auth/login -> { token, user }
  ///
  /// Deliberately outside [_send]: a 401 here means the credentials are wrong,
  /// and retrying them would just fail identically.
  Future<Map<String, dynamic>> login(String username, String password) async {
    final r = await http
        .post(_u('/api/auth/login'),
            headers: _headers,
            body: jsonEncode({'username': username, 'password': password}))
        .timeout(_timeout);
    final body = await _decode(r) as Map<String, dynamic>;
    token = body['token'] as String?;
    return body;
  }

  /// GET /api/state/pda -> bounded snapshot for the handheld.
  Future<Map<String, dynamic>> getState() async {
    return await _send(
      () => http.get(_u('/api/state/pda'), headers: _headers),
      pdaState: true,
    ) as Map<String, dynamic>;
  }

  /// GET /api/rfid/gates/:gate/auto-session -> the customer the web set for
  /// outbound loads at this gate, or null.
  Future<String?> getGateCustomer(String gate) async {
    final body = await _send(() => http
        .get(_u('/api/rfid/gates/${Uri.encodeComponent(gate)}/auto-session'),
            headers: _headers)
        .timeout(_timeout));
    final session = body is Map ? body['session'] : null;
    if (session is! Map || session['direction'] != 'out') return null;
    return session['customer']?.toString();
  }

  /// PUT /api/state -> replace whole state (used by the demo seed)
  Future<void> putState(Map<String, dynamic> state) async {
    await _send(() =>
        http.put(_u('/api/state'), headers: _headers, body: jsonEncode(state)));
  }

  /// POST /api/gate/in { tags, gate, employeeId, recorder, plate?, driver?,
  /// vehicleType?, conditions? } — [conditions] flags individual tags as
  /// 'hold' or 'damage' instead of landing on 'warehouse' (see the queue's
  /// per-box condition dropdown in ScanScreen).
  Future<Map<String, dynamic>> gateIn({
    required List<String> tags,
    required int gate,
    String? employeeId,
    String? recorder,
    String? plate,
    String? driver,
    String? vehicleType,
    Map<String, String>? conditions,

    /// One shelf position for the whole batch — the PDA's three-way choice
    /// at Gate In (system-suggested empty shelf, picked by hand, or omitted
    /// entirely to leave the batch in the pending-putaway holding pattern,
    /// exactly as before this existed). Never applied server-side to a tag
    /// that lands on hold/damage instead of warehouse.
    Map<String, String>? location,
  }) async {
    return await _send(() => http.post(_u('/api/gate/in'),
        headers: _headers,
        body: jsonEncode({
          'tags': tags,
          'gate': gate,
          if (employeeId != null && employeeId.isNotEmpty)
            'employeeId': employeeId,
          if (recorder != null) 'recorder': recorder,
          if (plate != null && plate.isNotEmpty) 'plate': plate,
          if (driver != null && driver.isNotEmpty) 'driver': driver,
          if (vehicleType != null && vehicleType.isNotEmpty)
            'vehicleType': vehicleType,
          if (conditions != null && conditions.isNotEmpty)
            'conditions': conditions,
          if (location != null) 'location': location,
          // The handheld's Gate In is Return only; new goods use gateReceive.
          'kind': 'return',
        }))) as Map<String, dynamic>;
  }

  /// POST /api/gate/receive — new goods. Unknown barcodes are registered as
  /// [boxType] and taken in, awaiting putaway.
  Future<Map<String, dynamic>> gateReceive({
    required List<String> tags,
    required int gate,
    List<Map<String, String>> items = const [],
    String? boxType,
    String? supplier,
    String? employeeId,
    String? recorder,
    String? poId,
  }) async {
    return await _send(() => http.post(_u('/api/gate/receive'),
        headers: _headers,
        body: jsonEncode({
          'tags': tags,
          if (items.isNotEmpty) 'items': items,
          'gate': gate,
          'platform': 'pda',
          if (boxType != null) 'boxType': boxType,
          if (supplier != null && supplier.isNotEmpty) 'supplier': supplier,
          if (employeeId != null && employeeId.isNotEmpty)
            'employeeId': employeeId,
          if (recorder != null) 'recorder': recorder,
          if (poId != null && poId.isNotEmpty) 'poId': poId,
        }))) as Map<String, dynamic>;
  }

  /// GET /api/purchase-orders?status=open — the open POs to pick from on the
  /// receive screen. Returns the `items` list as-is.
  Future<List<Map<String, dynamic>>> listOpenPurchaseOrders() async {
    final r = await _send(() => http.get(
        _u('/api/purchase-orders?status=open'),
        headers: _headers)) as Map<String, dynamic>;
    return ((r['items'] as List?) ?? const [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
  }

  /// GET /api/system/active — the system the server runs as.
  Future<String> activeSystemId() async {
    final r = await _send(() => http.get(
        _u('/api/system/active'),
        headers: _headers)) as Map<String, dynamic>;
    return (r['systemId'] ?? 'full').toString();
  }

  /// GET /api/items — Inventory items. Only meaningful in Inventory.
  Future<List<Map<String, dynamic>>> listItems() async {
    final r = await _send(() => http.get(
        _u('/api/items'),
        headers: _headers)) as Map<String, dynamic>;
    return ((r['items'] as List?) ?? const [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
  }

  /// POST /api/items — creates an item and returns it with its new id.
  Future<Map<String, dynamic>> createItem(
      {required String name, String category = ''}) async {
    return await _send(() => http.post(_u('/api/items'),
        headers: _headers,
        body: jsonEncode({'name': name, 'category': category}))) as Map<String, dynamic>;
  }

  /// PUT /api/items/boxes/:tag — replaces what the box holds.
  Future<void> putBoxItems(
      String tag, List<Map<String, dynamic>> items) async {
    await _send(() => http.put(_u('/api/items/boxes/${Uri.encodeComponent(tag)}'),
        headers: _headers, body: jsonEncode({'items': items})));
  }

  /// POST /api/purchase-orders — a new order; returns the saved order.
  Future<Map<String, dynamic>> createPurchaseOrder(
      Map<String, dynamic> body) async {
    return await _send(() => http.post(_u('/api/purchase-orders'),
        headers: _headers, body: jsonEncode(body))) as Map<String, dynamic>;
  }

  /// POST /api/purchase-orders/:id/close.
  Future<void> closePurchaseOrder(String id) async {
    await _send(() => http.post(
        _u('/api/purchase-orders/${Uri.encodeComponent(id)}/close'),
        headers: _headers));
  }

  /// Creates a box type under the next free BT- code and returns it.
  Future<Map<String, dynamic>> createBoxType(
      {required String name, String dim = ''}) async {
    final next = await _send(() => http.get(
        _u('/api/masters/next-id?kind=boxtype'),
        headers: _headers)) as Map<String, dynamic>;
    final type = <String, dynamic>{
      'id': next['id'],
      'name': name,
      'unit': 'ใบ',
      if (dim.isNotEmpty) 'dim': dim,
    };
    await _send(() => http.post(_u('/api/masters/box-types'),
        headers: _headers, body: jsonEncode(type)));
    return type;
  }

  /// GET /api/boxes/suggest-location?wh=X — the first location on [wh]'s own
  /// master locations list with no 'warehouse' box currently sitting on it.
  /// [SuggestLocationResult.suggestion] is null (not an error) when the
  /// warehouse has no master list defined, or every spot on it is taken;
  /// [SuggestLocationResult.reason] tells those two apart ('no_master_locations'
  /// vs 'all_occupied') for a more specific message than a flat "not found".
  Future<SuggestLocationResult> suggestLocation(String wh) async {
    final body = await _send(() => http.get(
        _u('/api/boxes/suggest-location?wh=${Uri.encodeQueryComponent(wh)}'),
        headers: _headers)) as Map<String, dynamic>;
    final s = body['suggestion'];
    return SuggestLocationResult(
      suggestion: s is Map
          ? s.map((k, v) => MapEntry(k.toString(), (v ?? '').toString()))
          : null,
      reason: body['reason']?.toString(),
    );
  }

  /// POST /api/gate/out { tags, customer, gate, doNo?, po?, employeeId, recorder, … }
  Future<Map<String, dynamic>> gateOut({
    required List<String> tags,
    required String customer,
    required int gate,
    String? doNo,
    String? po,
    String? employeeId,
    String? recorder,
    String? plate,
    String? driver,
    String? vehicleType,
  }) async {
    return await _send(() => http.post(_u('/api/gate/out'),
        headers: _headers,
        body: jsonEncode({
          'tags': tags,
          'customer': customer,
          'gate': gate,
          if (doNo != null) 'doNo': doNo,
          if (po != null) 'po': po,
          if (employeeId != null && employeeId.isNotEmpty)
            'employeeId': employeeId,
          if (recorder != null) 'recorder': recorder,
          if (plate != null && plate.isNotEmpty) 'plate': plate,
          if (driver != null && driver.isNotEmpty) 'driver': driver,
          if (vehicleType != null && vehicleType.isNotEmpty)
            'vehicleType': vehicleType,
        }))) as Map<String, dynamic>;
  }

  /// GET /api/boxes/:code — code may be a barcode or an RFID EPC/TID; the
  /// backend resolves whichever it turns out to be (see services/rfid.ts).
  Future<Map<String, dynamic>?> getBox(String code) async {
    final r = await http
        .get(_u('/api/boxes/$code'), headers: _headers)
        .timeout(_timeout);
    if (r.statusCode == 404) return null;
    return await _decode(r) as Map<String, dynamic>;
  }

  /// POST /api/boxes/:tag/rfid { rfidTid, rfidEpc, replace? } — attach (or,
  /// with replace:true, re-attach after a damaged tag swap) an RFID tag to
  /// an already-registered box. Throws [ApiException] with code
  /// 'rfid_tid_in_use' or 'already_tagged' for the two conflict cases the
  /// caller may want to handle specially (see services/rfid.ts).
  /// [rfidTid] is optional because the MC3390R's inventory rounds never carry
  /// a TID, and the access-read that could fetch one has to stop and restart
  /// inventory — which is what stopped registration reading tags at all. The
  /// EPC alone identifies the tag; the server treats whichever identifiers it
  /// is given as the tag's identity.
  Future<Map<String, dynamic>> associateRfid(
    String tag, {
    required String rfidEpc,
    String? rfidTid,
    bool replace = false,
  }) async {
    return await _send(() => http.post(_u('/api/boxes/$tag/rfid'),
        headers: _headers,
        body: jsonEncode({
          if (rfidTid != null) 'rfidTid': rfidTid,
          'rfidEpc': rfidEpc,
          'replace': replace,
        }))) as Map<String, dynamic>;
  }

  /// POST /api/boxes { tag, type } — registers a brand-new box straight off
  /// a supplier delivery (status 'pending', not yet labeled). Throws
  /// [ApiException] with code 'tag_taken' if the barcode is already in use,
  /// or 'unknown_box_type' if [type] isn't a box type on file.
  Future<Map<String, dynamic>> createBox(String tag,
      {required String type}) async {
    return await _send(() => http.post(_u('/api/boxes'),
        headers: _headers,
        body: jsonEncode({'tag': tag, 'type': type}))) as Map<String, dynamic>;
  }

  /// POST /api/boxes/:tag/label — confirms the physical barcode sticker is
  /// actually on the box. Throws with code 'already_labeled' if it's
  /// already been confirmed once.
  Future<Map<String, dynamic>> labelBox(String tag) async {
    return await _send(
            () => http.post(_u('/api/boxes/$tag/label'), headers: _headers))
        as Map<String, dynamic>;
  }

  /// POST /api/boxes/:tag/putaway { wh, zone?, rack?, shelf?, slot? } —
  /// places a labeled box on an actual shelf position, moving it to
  /// 'warehouse'. Throws with code 'not_labeled' if [labelBox] hasn't run
  /// yet, or 'box_out' if the box is currently out with a customer.
  Future<Map<String, dynamic>> putawayBox(
    String tag, {
    required String wh,
    String zone = '',
    String rack = '',
    String shelf = '',
    String slot = '',
    String? employeeId,
    String? recorder,
  }) async {
    return await _send(() => http.post(_u('/api/boxes/$tag/putaway'),
        headers: _headers,
        body: jsonEncode({
          'wh': wh,
          'zone': zone,
          'rack': rack,
          'shelf': shelf,
          'slot': slot,
          if (employeeId != null) 'employeeId': employeeId,
          if (recorder != null) 'recorder': recorder,
        }))) as Map<String, dynamic>;
  }

  /// POST /api/boxes/:tag/hold { status, reason } — sets or clears
  /// hold/damage on a box already in the warehouse. [status] is
  /// 'hold'/'damage'/'warehouse' (the last being release) — see
  /// HoldReleaseScreen, the PDA's only entry point outside Gate In's own
  /// per-box condition picker.
  Future<Map<String, dynamic>> setBoxHold(String tag,
      {required String status, String reason = ''}) async {
    return await _send(() => http.post(_u('/api/boxes/$tag/hold'),
            headers: _headers,
            body: jsonEncode({'status': status, 'reason': reason})))
        as Map<String, dynamic>;
  }

  /// POST /api/reports { kind, tag, note? } — flips a box's status/flags to
  /// record a floor exception ("missing" / "unreadable_tag" / "damaged"),
  /// not just logs a note — see the backend route's own doc comment.
  Future<Map<String, dynamic>> report({
    required String kind,
    required String tag,
    String note = '',
  }) async {
    return await _send(() => http.post(_u('/api/reports'),
        headers: _headers,
        body: jsonEncode({
          'kind': kind,
          'tag': tag,
          'note': note,
        }))) as Map<String, dynamic>;
  }

  /// POST /api/reports/resolve { kind, tag } — closes an open report from
  /// [report] above ("เจอของแล้ว" / "อ่านแท็กติดแล้ว / ป้ายไม่หายแล้ว" /
  /// "ซ่อมแล้ว"), putting the box's status/flags back to what they were
  /// before that report.
  Future<Map<String, dynamic>> resolveReport({
    required String kind,
    required String tag,
  }) async {
    return await _send(() => http.post(_u('/api/reports/resolve'),
        headers: _headers,
        body: jsonEncode({'kind': kind, 'tag': tag}))) as Map<String, dynamic>;
  }

  /// PUT /api/employees/:id/pin { pin } — set/replace an employee's PIN
  /// outright. Used right after a badge scan (first-time setup or a
  /// voluntary change), never as part of a forgot-PIN reset.
  Future<void> setEmployeePin(String employeeId, String pin) async {
    await _send(() => http.put(_u('/api/employees/$employeeId/pin'),
        headers: _headers, body: jsonEncode({'pin': pin})));
  }

  /// PUT /api/employees/:id/last-post { wh, gate } — the warehouse/gate this
  /// employee just confirmed, so their "ล่าสุด" shortcut follows them to
  /// whichever terminal they badge into next instead of staying pinned to
  /// this one device (see Employee.lastWh/lastGate).
  Future<void> setEmployeeLastPost(String employeeId,
      {required String wh, required String gate}) async {
    await _send(() => http.put(_u('/api/employees/$employeeId/last-post'),
        headers: _headers, body: jsonEncode({'wh': wh, 'gate': gate})));
  }

  /// POST /api/employees/:id/pin/verify { pin } -> { ok, noPinSet? }
  Future<bool> verifyEmployeePin(String employeeId, String pin) async {
    final body = await _send(() => http.post(
        _u('/api/employees/$employeeId/pin/verify'),
        headers: _headers,
        body: jsonEncode({'pin': pin}))) as Map<String, dynamic>;
    return body['ok'] == true;
  }



  /// POST /api/pda/pin-reset-approved — the employee's card and a supervisor's
  /// card, scanned on this handheld, plus the new PIN. No email involved.
  Future<void> resetPinApproved({
    required String employeeCard,
    required String supervisorCard,
    required String pin,
  }) async {
    await _send(() => http.post(
        _u('/api/pda/pin-reset-approved'),
        headers: _headers,
        body: jsonEncode({
          'employeeCard': employeeCard,
          'supervisorCard': supervisorCard,
          'pin': pin,
        })));
  }


  // ── ตรวจนับ (cycle count) ───────────────────────────────────────────────
  // Session-based on purpose: a count of a real aisle takes minutes and this
  // terminal drops off Wi-Fi constantly mid-shift, so scans are posted as
  // they're found rather than held until the end — a handheld that dies
  // halfway doesn't take the whole count with it.

  /// POST /api/cycle-counts { wh, zone } -> the session, with `expected`
  /// frozen server-side at open time. Opening a warehouse/zone that already
  /// has a live session returns that one instead (`resumed: true`), so two
  /// operators sent to the same aisle land in the same count.
  Future<Map<String, dynamic>> openCycleCount(
      {required String wh, String zone = ''}) async {
    return await _send(() => http.post(_u('/api/cycle-counts'),
        headers: _headers,
        body: jsonEncode({'wh': wh, 'zone': zone}))) as Map<String, dynamic>;
  }

  /// POST /api/cycle-counts/:id/scan { tags } — a batch, since an RFID sweep
  /// produces tags far faster than one round trip per read could keep up
  /// with. Codes may be barcodes, EPCs or TIDs; the server resolves all
  /// three. Returns the updated session plus `unknown` for codes that
  /// matched no box at all.
  Future<Map<String, dynamic>> cycleCountScan(
      String id, List<String> tags) async {
    return await _send(() => http.post(_u('/api/cycle-counts/$id/scan'),
        headers: _headers,
        body: jsonEncode({'tags': tags}))) as Map<String, dynamic>;
  }

  /// POST /api/cycle-counts/:id/close — finalizes and records the result to
  /// the activity feed and audit log. Deliberately does not change any box's
  /// status; see the route's own docstring for why that stays a separate,
  /// deliberate action.
  Future<Map<String, dynamic>> closeCycleCount(String id) async {
    return await _send(() =>
            http.post(_u('/api/cycle-counts/$id/close'), headers: _headers))
        as Map<String, dynamic>;
  }
}
