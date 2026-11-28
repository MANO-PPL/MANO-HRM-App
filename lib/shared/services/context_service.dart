import 'dart:async';
import 'dart:math';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../constants/api_constants.dart';
import '../models/context_models.dart';
import '../widgets/update_gate.dart';
import 'auth_service.dart';
import 'context_storage.dart';
import 'context_transport_hooks.dart';
import 'update_policy.dart';

/// Callback signature when an app version gate status is reported via response headers or 426.
typedef UpdatePolicyCallback = void Function({
  required bool isBlocking,
  required String? minVersion,
  required String? clientVersion,
  required String? storeUrl,
  required String? message,
});

/// ContextService manages client-side ContextAPI protocol synchronization,
/// in-memory state hydration, single-flight drain loops, and monotonic slice validation (R1, R3, R5, R10, R14).
class ContextService extends ChangeNotifier implements ContextTransportHooks {
  final ContextStorage _storage;
  final Dio Function() _dioProvider;
  final Random _random = Random();

  int _epoch = 0;
  int _systemVersion = 0;
  int _orgVersion = 0;
  int _userVersion = 0;

  SystemContext? _system;
  OrgContext? _org;
  UserContext? _user;

  bool _isReady = false;
  int? _activeUserId;
  int? _activeOrgId;
  int _lastSyncStartedAtMs = 0;

  // Single-flight drain synchronization (R14)
  Future<void>? _inFlightSync;
  bool _hasPendingRerun = false;

  UpdatePolicyCallback? onUpdatePolicyTriggered;

  ContextService({
    required ContextStorage storage,
    required Dio Function() dioProvider,
  })  : _storage = storage,
        _dioProvider = dioProvider {
    _hydrateFromStorage();
  }

  // --- Getters ---

  int get epoch => _epoch;
  int get systemVersion => _systemVersion;
  int get orgVersion => _orgVersion;
  int get userVersion => _userVersion;

  SystemContext? get system => _system;
  OrgContext? get org => _org;
  UserContext? get user => _user;

  /// Returns effective shift only if not expired (R5).
  /// If expired, returns null and triggers background sync.
  EffectiveShift? get effectiveShift {
    final shift = _user?.effectiveShift;
    if (shift == null) return null;
    if (shift.isExpired) {
      // Trigger background sync to refresh today's shift roster
      triggerSync();
      return null;
    }
    return shift;
  }

  List<AssignedLocation> get assignedLocations => _user?.assignedLocations ?? const [];

  bool get isReady => _isReady;
  int get lastSyncStartedAtMs => _lastSyncStartedAtMs;

  /// Fail-safe captcha status: defaults to true if not loaded or uncertain (R13)
  bool get captchaEnabled => _system?.captchaEnabled ?? true;

  // --- Hydration ---

  void _hydrateFromStorage() {
    final g = _storage.loadGlobal();
    _epoch = g.epoch;
    _systemVersion = g.systemVersion;
    _system = g.system;

    if (_activeOrgId != null && _activeOrgId! > 0) {
      final o = _storage.loadOrg(_activeOrgId!);
      _orgVersion = o.orgVersion;
      _org = o.org;
    }

    if (_activeUserId != null && _activeUserId! > 0) {
      final u = _storage.loadUser(_activeUserId!);
      _userVersion = u.userVersion;
      _user = u.user;
    }

    _isReady = _system != null;
    notifyListeners();
    _evaluateAndApplyUpdatePolicy();
  }

  /// Called on user login / logout / tenant switch (R3).
  Future<void> onIdentityChanged(int? userId, int? orgId) async {
    final userChanged = userId != _activeUserId;
    final orgChanged = orgId != _activeOrgId;

    if (!userChanged && !orgChanged && _isReady && (userId == null || (_user != null && _userVersion > 0))) {
      return;
    }

    _activeUserId = userId;
    _activeOrgId = orgId;

    if (userChanged) {
      _user = null;
      _userVersion = 0;
      if (userId != null && userId > 0) {
        final u = _storage.loadUser(userId);
        _userVersion = u.userVersion;
        _user = u.user;
      }
    }

    if (orgChanged) {
      _org = null;
      _orgVersion = 0;
      if (orgId != null && orgId > 0) {
        final o = _storage.loadOrg(orgId);
        _orgVersion = o.orgVersion;
        _org = o.org;
      }
    }

    scheduleMicrotask(notifyListeners);

    if (userId != null && userId > 0) {
      await fetchBaseline();
    }
  }

  /// Clears in-memory and persistent state for the active user on logout (R3).
  Future<void> onLogout() async {
    if (_activeUserId == null && _activeOrgId == null && _user == null && _org == null) {
      return;
    }
    final uid = _activeUserId;
    _activeUserId = null;
    _activeOrgId = null;
    _user = null;
    _userVersion = 0;
    _org = null;
    _orgVersion = 0;

    if (uid != null && uid > 0) {
      await _storage.clearUser(uid);
    }
    scheduleMicrotask(notifyListeners);
  }

  // --- ContextTransportHooks Implementation (R10) ---

  @override
  Map<String, String> outgoingHeaders() {
    if (_epoch <= 0 && _systemVersion <= 0 && _userVersion <= 0) {
      return const {};
    }
    final vector = ContextVector(
      epoch: _epoch > 0 ? _epoch : 1,
      system: _systemVersion,
      org: _orgVersion,
      user: _userVersion,
    );
    return {
      'X-Context-Known': vector.toHeaderValue(),
    };
  }

  /// Processes incoming silent push bump notifications (CONTEXT_BUMP).
  void noteRemoteBump(String? scope, int? version) {
    if (scope == null || version == null) return;
    if (scope == 'e' && version != _epoch) {
      fetchBaseline();
      return;
    }
    final vector = ContextVector(
      epoch: scope == 'e' ? version : _epoch,
      system: scope == 's' ? version : _systemVersion,
      org: scope == 'o' ? version : _orgVersion,
      user: scope == 'u' ? version : _userVersion,
    );
    noteRemoteVersions(vector);
  }

  /// Bounded fail-open pre-sync used before attendance actions.
  /// Never throws or blocks attendance even if Context endpoints/Redis fail or time out.
  Future<void> ensureSyncedBeforeAttendance({
    bool force = false,
    Duration timeout = const Duration(milliseconds: 1200),
  }) async {
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      if (_user == null || _userVersion == 0) {
        await fetchBaseline().timeout(timeout);
        return;
      }
      if (force || (now - _lastSyncStartedAtMs > 5000)) {
        await triggerSync().timeout(timeout);
      }
    } catch (e) {
      debugPrint('[ContextService] Pre-attendance sync failed open: $e');
    }
  }

  @override
  void onResponse(Map<String, List<String>> headers, Object? body) {
    // 1. Process soft/grace update header (R7)
    final updateHeaderList = headers['x-app-update'] ?? headers['X-App-Update'];
    if (updateHeaderList != null && updateHeaderList.isNotEmpty) {
      final raw = updateHeaderList.first;
      _handleAppUpdateHeader(raw);
    }

    // 2. Process version bumps from response header
    final verHeaderList = headers['x-context-version'] ?? headers['X-Context-Version'];
    if (verHeaderList != null && verHeaderList.isNotEmpty) {
      final remoteVector = ContextVector.fromHeader(verHeaderList.first);
      noteRemoteVersions(remoteVector);
    }

    // 3. Process inline delta if returned in body (R14)
    if (body is Map<String, dynamic>) {
      final delta = body['_contextDelta'] as Map<String, dynamic>?;
      if (delta != null) {
        applyDelta(delta);
      }
    }
  }

  void _handleAppUpdateHeader(String header) {
    final parts = header.split(';');
    final policy = parts[0].trim();
    if (policy == 'required') {
      onUpdatePolicyTriggered?.call(
        isBlocking: false, // In grace window
        minVersion: null,
        clientVersion: null,
        storeUrl: null,
        message: 'A mandatory app update is scheduled. Please update to avoid interruption.',
      );
    } else if (policy == 'recommended') {
      onUpdatePolicyTriggered?.call(
        isBlocking: false,
        minVersion: null,
        clientVersion: null,
        storeUrl: null,
        message: 'A recommended update is available for MANO Attendance.',
      );
    }
  }

  // --- Version Verification & Monotonic Application (R14) ---

  /// Compares remote vector against local state and triggers sync if outdated.
  void noteRemoteVersions(ContextVector remote) {
    // Disaster-recovery epoch check
    if (remote.epoch > 0 && remote.epoch != _epoch && _epoch > 0) {
      debugPrint('[ContextService] Disaster-recovery epoch change detected ($_epoch -> ${remote.epoch})');
      fetchBaseline();
      return;
    }

    bool isBehind = false;
    if (remote.epoch > _epoch) isBehind = true;
    if (remote.system > _systemVersion) isBehind = true;
    if (_activeOrgId != null && remote.org > _orgVersion) isBehind = true;
    if (_activeUserId != null && remote.user > _userVersion) isBehind = true;

    if (isBehind) {
      triggerSync();
    }
  }

  static int? _asInt(dynamic val) {
    if (val is int) return val;
    if (val is num) return val.toInt();
    if (val is String) return int.tryParse(val);
    return null;
  }

  static Map<String, dynamic>? _asMap(dynamic val) {
    if (val is Map<String, dynamic>) return val;
    if (val is Map) return Map<String, dynamic>.from(val);
    return null;
  }

  bool _applySliceByScope(String scope, int? ver, Map<String, dynamic>? sliceData) {
    if (ver == null || sliceData == null) return false;
    if (scope == 's' && ver > _systemVersion) {
      _systemVersion = ver;
      _system = SystemContext.fromJson(sliceData);
      _storage.saveGlobal(
        epoch: _epoch > 0 ? _epoch : 1,
        systemVersion: _systemVersion,
        system: _system!,
      );
      _evaluateAndApplyUpdatePolicy();
      return true;
    }
    if (scope == 'o' && ver > _orgVersion && _activeOrgId != null) {
      _orgVersion = ver;
      _org = OrgContext.fromJson(sliceData);
      _storage.saveOrg(
        orgId: _activeOrgId!,
        orgVersion: _orgVersion,
        org: _org!,
      );
      return true;
    }
    if (scope == 'u' && ver > _userVersion && _activeUserId != null) {
      _userVersion = ver;
      _user = UserContext.fromJson(sliceData);
      _storage.saveUser(
        userId: _activeUserId!,
        userVersion: _userVersion,
        user: _user!,
      );
      return true;
    }
    return false;
  }

  /// Monotonically applies a context delta received via HTTP (/sync, _contextDelta)
  /// or WebSocket ('context:inline' { scope, entityId, version, slice }).
  void applyDelta(Map<String, dynamic> delta) {
    // 1. Socket.IO 'context:inline' payload shape: { scope, entityId, version, slice }
    final inlineScope = delta['scope']?.toString();
    if (inlineScope != null && delta.containsKey('version')) {
      final ver = _asInt(delta['version']);
      if (inlineScope == 'e') {
        if (ver != null && ver != _epoch) {
          fetchBaseline();
        }
        return;
      }
      final changed = _applySliceByScope(inlineScope, ver, _asMap(delta['slice']));
      if (changed) {
        _isReady = true;
        notifyListeners();
      }
      return;
    }

    // 2. HTTP /sync & _contextDelta shape: { status?, epoch?, versions: {e,s,o,u}, slices: {s?,o?,u?} }
    final versionsMap = _asMap(delta['versions']) ?? const <String, dynamic>{};
    final slicesMap = _asMap(delta['slices']) ?? const <String, dynamic>{};

    final deltaEpoch = _asInt(delta['epoch'] ?? versionsMap['e'] ?? delta['e']);
    final isResyncRequired = delta['status'] == 'resync_required';

    if ((deltaEpoch != null && deltaEpoch != _epoch && _epoch > 0) || isResyncRequired) {
      if (slicesMap.isNotEmpty && versionsMap.isNotEmpty) {
        _applyFullPayload(delta);
      } else {
        fetchBaseline();
      }
      return;
    }

    bool changed = false;
    if (deltaEpoch != null && _epoch == 0) {
      _epoch = deltaEpoch;
    }
    if (_applySliceByScope('s', _asInt(versionsMap['s'] ?? delta['s']), _asMap(slicesMap['s'] ?? delta['system']))) {
      changed = true;
    }
    if (_applySliceByScope('o', _asInt(versionsMap['o'] ?? delta['o']), _asMap(slicesMap['o'] ?? delta['org']))) {
      changed = true;
    }
    if (_applySliceByScope('u', _asInt(versionsMap['u'] ?? delta['u']), _asMap(slicesMap['u'] ?? delta['user']))) {
      changed = true;
    }

    if (changed) {
      _isReady = true;
      notifyListeners();
    }
  }

  Future<void> _applyFullPayload(Map<String, dynamic> data) async {
    final versionsMap = _asMap(data['versions']) ?? const <String, dynamic>{};
    final slicesMap = _asMap(data['slices']) ?? const <String, dynamic>{};

    final e = _asInt(data['epoch'] ?? versionsMap['e'] ?? data['e']) ?? 1;
    final sVer = _asInt(versionsMap['s'] ?? data['s']) ?? 1;
    final oVer = _asInt(versionsMap['o'] ?? data['o']) ?? 1;
    final uVer = _asInt(versionsMap['u'] ?? data['u']) ?? 1;

    _epoch = e;

    final sMap = _asMap(slicesMap['s'] ?? data['system']);
    if (sMap != null) {
      _systemVersion = sVer;
      _system = SystemContext.fromJson(sMap);
      await _storage.saveGlobal(epoch: _epoch, systemVersion: _systemVersion, system: _system!);
      _evaluateAndApplyUpdatePolicy();
    }

    final oMap = _asMap(slicesMap['o'] ?? data['org']);
    if (oMap != null && _activeOrgId != null) {
      _orgVersion = oVer;
      _org = OrgContext.fromJson(oMap);
      await _storage.saveOrg(orgId: _activeOrgId!, orgVersion: _orgVersion, org: _org!);
    }

    final uMap = _asMap(slicesMap['u'] ?? data['user']);
    if (uMap != null && _activeUserId != null) {
      _userVersion = uVer;
      _user = UserContext.fromJson(uMap);
      await _storage.saveUser(userId: _activeUserId!, userVersion: _userVersion, user: _user!);
    }

    _isReady = true;
    notifyListeners();
  }

  // --- Single-Flight Drain Loop (R10, R14) ---

  /// Requests context synchronization. If a sync is already running, latches a rerun.
  Future<void> triggerSync() {
    if (_inFlightSync != null) {
      _hasPendingRerun = true;
      return _inFlightSync!;
    }

    _inFlightSync = _executeDrainLoop().whenComplete(() {
      _inFlightSync = null;
      if (_hasPendingRerun) {
        _hasPendingRerun = false;
        triggerSync();
      }
    });

    return _inFlightSync!;
  }

  Future<void> _executeDrainLoop() async {
    _lastSyncStartedAtMs = DateTime.now().millisecondsSinceEpoch;
    final dio = _dioProvider();

    int attempts = 0;
    const maxAttempts = 6;

    while (attempts < maxAttempts) {
      try {
        final known = outgoingHeaders()['X-Context-Known'];
        final response = await dio.get(
          ApiConstants.contextSync,
          queryParameters: known != null ? {'known': known} : null,
          options: Options(
            extra: {'ctx': 'sync'}, // Tagged to prevent interceptor recursion (R10)
            validateStatus: (status) => status == 200 || status == 304,
          ),
        );

        if (response.statusCode == 304) {
          return; // Up to date
        }

        if (response.statusCode == 200 && response.data is Map) {
          final raw = Map<String, dynamic>.from(response.data as Map);
          final data = _asMap(raw['data']) ?? raw;
          applyDelta(data);
        }
        return; // Success!
      } on DioException catch (e) {
        // Error classification (R10)
        final statusCode = e.response?.statusCode;

        // 1. 426 Force Update: Never retry, report to controller immediately
        if (statusCode == 426) {
          final body = e.response?.data is Map<String, dynamic> ? e.response?.data as Map<String, dynamic> : {};
          onUpdatePolicyTriggered?.call(
            isBlocking: true,
            minVersion: body['minVersion']?.toString(),
            clientVersion: body['clientVersion']?.toString(),
            storeUrl: body['storeUrl']?.toString(),
            message: body['message']?.toString(),
          );
          return;
        }

        // 2. 401 Unauthorized: Pause drain until user logs in
        if (statusCode == 401) {
          debugPrint('[ContextService] Sync paused due to 401 Unauthorized');
          return;
        }

        // 3. 400 / 404 on delta: Fall back to full baseline
        if (statusCode == 400 || statusCode == 404) {
          await fetchBaseline();
          return;
        }

        // 4. 429 / 5xx / Network error: Exponential backoff with jitter
        attempts++;
        if (attempts >= maxAttempts) {
          debugPrint('[ContextService] Sync drain exceeded max retry attempts');
          return;
        }

        final baseDelayMs = (500 * pow(2, attempts)).toInt().clamp(500, 30000);
        final jitter = (baseDelayMs * 0.2 * (_random.nextDouble() * 2 - 1)).toInt();
        final finalDelayMs = (baseDelayMs + jitter).clamp(200, 30000);

        await Future.delayed(Duration(milliseconds: finalDelayMs));
      } catch (e) {
        debugPrint('[ContextService] Unexpected error in sync drain: $e');
        return;
      }
    }
  }

  /// Fetches complete baseline context for cold-starts or disaster recovery.
  Future<void> fetchBaseline() async {
    final dio = _dioProvider();
    try {
      final response = await dio.get(
        ApiConstants.contextMe,
        options: Options(extra: {'ctx': 'sync'}),
      );

      if (response.statusCode == 200 && response.data is Map) {
        final raw = Map<String, dynamic>.from(response.data as Map);
        final data = _asMap(raw['data']) ?? raw;
        await _applyFullPayload(data);
      }
    } on DioException catch (e) {
      if (e.response?.statusCode == 426) {
        final body = e.response?.data is Map<String, dynamic> ? e.response?.data as Map<String, dynamic> : {};
        onUpdatePolicyTriggered?.call(
          isBlocking: true,
          minVersion: body['minVersion']?.toString(),
          clientVersion: body['clientVersion']?.toString(),
          storeUrl: body['storeUrl']?.toString(),
          message: body['message']?.toString(),
        );
      }
    } catch (_) {}
  }

  /// Synchronously fetches unauthenticated public system context slice (e.g. for login captcha).
  Future<void> syncSystemContext({Duration timeout = const Duration(seconds: 3)}) async {
    final dio = _dioProvider();
    try {
      final response = await dio.get(
        ApiConstants.contextSystem,
        options: Options(
          extra: {'ctx': 'sync'},
          receiveTimeout: timeout,
          sendTimeout: timeout,
        ),
      );

      if (response.statusCode == 200 && response.data is Map) {
        final raw = Map<String, dynamic>.from(response.data as Map);
        final data = _asMap(raw['data']) ?? raw;
        final sVer = _asInt(data['version'] ?? data['s']) ?? 0;
        final slice = _asMap(data['system'] ?? data['slice']) ?? data;

        if (sVer >= _systemVersion) {
          _systemVersion = sVer;
          _system = SystemContext.fromJson(slice);
          await _storage.saveGlobal(
            epoch: _epoch,
            systemVersion: _systemVersion,
            system: _system!,
          );
          _isReady = true;
          notifyListeners();
          _evaluateAndApplyUpdatePolicy();
        }
      }
    } catch (_) {}
  }

  /// Evaluates update policy against current client version and updates the gate.
  void _evaluateAndApplyUpdatePolicy() {
    if (_system == null) return;
    final policy = UpdatePolicy.evaluate(
      system: _system,
      clientVersion: AuthService.cachedAppVersion,
    );
    if (policy.isBlocking) {
      UpdateGateController.instance.require(policy);
    } else if (UpdateGateController.instance.isBlocked) {
      UpdateGateController.instance.clear();
    }
  }
}
