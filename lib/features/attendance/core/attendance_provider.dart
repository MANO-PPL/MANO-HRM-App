import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_application/shared/services/local_notification_service.dart';
import 'package:flutter_application/shared/services/auth_service.dart';
import 'package:flutter_application/features/policy_engine/core/shift_model.dart';
import 'package:flutter_application/features/attendance/core/attendance_record.dart';
import 'package:flutter_application/features/attendance/core/attendance_service.dart';
import 'package:flutter_application/shared/services/context_service.dart';

class AttendanceProvider with ChangeNotifier {
  final AuthService _authService;
  final ContextService? _contextService;
  late final AttendanceService _attendanceService;
  // Cache: "userId_YYYY-MM-DD" -> List<AttendanceRecord>
  final Map<String, List<AttendanceRecord>> _recordsCache = {};

  // Range Cache: "userId_from_to" -> List<AttendanceRecord>
  final Map<String, List<AttendanceRecord>> _rangeCache = {};
  
  // Current State
  List<AttendanceRecord> _currentRecords = [];
  bool _isLoading = false;
  bool _isRangeLoading = false;
  String? _error;

  // In-flight fetch deduplication to prevent parallel duplicate API calls
  final Map<String, Future<void>> _inFlightFetches = {};

  // Timers for realtime sync
  Timer? _syncTimer1;
  Timer? _syncTimer2;

  // Shift Policy (cached)
  Shift? _shiftPolicy;
  Shift? get shiftPolicy => _shiftPolicy;

  // Guard: when true, _scheduleShift*Notification calls are no-ops.
  // Set during startRealtimeSync to prevent 3× redundant scheduling.
  bool _suppressShiftNotifications = false;

  // Missed Punch State
  // Non-null when the last check found a session with no time-out on a past day
  DateTime? _missedPunchDate;
  DateTime? get missedPunchDate => _missedPunchDate;

  // How many days the employee has left to submit a correction for the missed punch
  int get correctionDeadlineDays => _shiftPolicy?.correctionDeadline ?? 2;

  // Returns true if the missed punch correction window has NOT expired
  bool get canSubmitCorrection {
    if (_missedPunchDate == null) return false;
    final deadline = _missedPunchDate!.add(Duration(days: correctionDeadlineDays));
    return DateTime.now().isBefore(deadline);
  }

  AttendanceProvider(this._authService, [this._contextService]) {
    _attendanceService = AttendanceService(_authService.dio);
    _lastUserId = _authService.user?.employeeId;
    _authService.addListener(_onAuthChanged);
    _contextService?.addListener(_onContextChanged);
    // Kick off policy + missed punch check on construction
    _initShiftPolicyAndMissedPunch();
  }

  void _onContextChanged() {
    fetchShiftPolicy().then((_) {
      _scheduleShiftStartNotification();
      _scheduleShiftEndNotification();
    }).catchError((_) {});
  }

  void _onAuthChanged() {
    final currentUserId = _authService.user?.employeeId ?? _authService.user?.id;
    if (_lastUserId != null && currentUserId != _lastUserId) {
      debugPrint('AttendanceProvider: User changed from $_lastUserId to $currentUserId. Clearing cache.');
      clearCache();
      _lastUserId = currentUserId;
      _initShiftPolicyAndMissedPunch();
    } else if (_lastUserId == null && currentUserId != null) {
      _lastUserId = currentUserId;
    }
  }

  @override
  void dispose() {
    _syncTimer1?.cancel();
    _syncTimer2?.cancel();
    _authService.removeListener(_onAuthChanged);
    _contextService?.removeListener(_onContextChanged);
    super.dispose();
  }

  String? _lastUserId;

  // Getters
  List<AttendanceRecord> get records => _currentRecords;
  List<AttendanceRecord> _todayRecords = [];
  List<AttendanceRecord> get todayRecords => _todayRecords;

  /// Returns records for a specific date from cache, todayRecords, or currentRecords
  List<AttendanceRecord> getRecordsForDate(DateTime date) {
    final dateStr = DateFormat('yyyy-MM-dd').format(date);
    final todayStr = DateFormat('yyyy-MM-dd').format(DateTime.now());
    final isTodayDate = dateStr == todayStr;

    if (isTodayDate && _todayRecords.isNotEmpty) {
      return _todayRecords.where((r) => _isToday(r.timeIn)).toList();
    }

    final userId = _authService.user?.employeeId ?? _authService.user?.id ?? 'anon';
    final key = '${userId}_$dateStr';
    if (_recordsCache.containsKey(key)) {
      final cached = _recordsCache[key]!;
      return isTodayDate ? cached.where((r) => _isToday(r.timeIn)).toList() : cached;
    }

    for (final entry in _recordsCache.entries) {
      if (entry.key.endsWith('_$dateStr')) {
        return isTodayDate ? entry.value.where((r) => _isToday(r.timeIn)).toList() : entry.value;
      }
    }

    if (_currentRecords.isNotEmpty) {
      final matches = _currentRecords.where((r) {
        if (r.timeIn == null) return false;
        try {
          return DateFormat('yyyy-MM-dd').format(DateTime.parse(r.timeIn!).toLocal()) == dateStr;
        } catch (_) {
          return false;
        }
      }).toList();
      if (matches.isNotEmpty) {
        return isTodayDate ? matches.where((r) => _isToday(r.timeIn)).toList() : matches;
      }
    }

    return [];
  }

  /// Helper to check if an AttendanceRecord belongs to today
  bool isRecordToday(AttendanceRecord r) => _isToday(r.timeIn);

  /// Returns true if the employee has an active open session today (timed in without timing out)
  bool get isCheckedInToday {
    if (_todayRecords.any((r) => r.timeIn != null && r.timeOut == null && _isToday(r.timeIn))) {
      return true;
    }
    for (final r in _currentRecords) {
      if (r.timeIn != null && r.timeOut == null && _isToday(r.timeIn)) {
        return true;
      }
    }
    final todayStr = DateFormat('yyyy-MM-dd').format(DateTime.now());
    for (final entry in _recordsCache.entries) {
      if (entry.key.endsWith('_$todayStr')) {
        if (entry.value.any((r) => r.timeIn != null && r.timeOut == null && _isToday(r.timeIn))) {
          return true;
        }
      }
    }
    return false;
  }

  /// Returns the active session record if any for today
  AttendanceRecord? get activeSessionRecord {
    try {
      return _todayRecords.firstWhere((r) => r.timeIn != null && r.timeOut == null && _isToday(r.timeIn));
    } catch (_) {
      try {
        return _currentRecords.firstWhere((r) => r.timeIn != null && r.timeOut == null && _isToday(r.timeIn));
      } catch (_) {
        final todayStr = DateFormat('yyyy-MM-dd').format(DateTime.now());
        for (final entry in _recordsCache.entries) {
          if (entry.key.endsWith('_$todayStr')) {
            try {
              return entry.value.firstWhere((r) => r.timeIn != null && r.timeOut == null && _isToday(r.timeIn));
            } catch (_) {}
          }
        }
        return null;
      }
    }
  }

  static bool _isToday(String? isoString) {
    if (isoString == null) return false;
    try {
      final dt = DateTime.parse(isoString).toLocal();
      final now = DateTime.now();
      return dt.year == now.year && dt.month == now.month && dt.day == now.day;
    } catch (_) {
      return false;
    }
  }

  bool get isLoading => _isLoading;
  bool get isRangeLoading => _isRangeLoading;
  String? get error => _error;

  // ── Shift Policy ──────────────────────────────────────────────────────────

  Future<void> _initShiftPolicyAndMissedPunch() async {
    await fetchShiftPolicy();
    await checkMissedPunch();
  }

  Future<void> fetchShiftPolicy() async {
    // 1. Try resolving from ContextService memory (R5, R13)
    final contextShift = _contextService?.effectiveShift;
    if (contextShift != null) {
      final policy = Shift(
        id: contextShift.shiftId,
        name: contextShift.name,
        startTime: contextShift.startTime,
        endTime: contextShift.endTime,
        gracePeriodMins: contextShift.graceMinutes,
        isOvertimeEnabled: contextShift.overtime['enabled'] == true,
        overtimeThresholdHours: (contextShift.overtime['threshold'] as num?)?.toDouble() ?? 8.0,
        policyRules: {
          'shift_timing': {
            'start_time': contextShift.startTime,
            'end_time': contextShift.endTime,
          },
          'grace_period': {'minutes': contextShift.graceMinutes},
          'overtime': contextShift.overtime,
          'entry_requirements': contextShift.entryRequirements,
          'exit_requirements': contextShift.exitRequirements,
          'crosses_midnight': contextShift.crossesMidnight,
        },
      );
      if (_shiftPolicy?.id != policy.id ||
          _shiftPolicy?.name != policy.name ||
          _shiftPolicy?.startTime != policy.startTime ||
          _shiftPolicy?.endTime != policy.endTime ||
          _shiftPolicy?.gracePeriodMins != policy.gracePeriodMins ||
          _shiftPolicy?.entrySelfie != policy.entrySelfie ||
          _shiftPolicy?.exitSelfie != policy.exitSelfie ||
          _shiftPolicy?.entryGeofence != policy.entryGeofence ||
          _shiftPolicy?.exitGeofence != policy.exitGeofence) {
        _shiftPolicy = policy;
        notifyListeners();
      }
      return;
    }

    // 2. Fallback to existing legacy endpoint if context baseline is empty or expired (R5)
    try {
      final policy = await _attendanceService.getMyShiftPolicy();
      if (_shiftPolicy != policy) {
        _shiftPolicy = policy;
        notifyListeners();
      }
    } catch (e) {
      debugPrint('AttendanceProvider: Could not fetch shift policy: $e');
    }
  }


  // ── Missed Punch Detection ────────────────────────────────────────────────

  /// Checks yesterday's (and up to correctionDeadlineDays back) attendance records
  /// for sessions that have a time-in but no time-out. Surfaces the most recent one.
  Future<void> checkMissedPunch() async {
    final deadline = correctionDeadlineDays;
    final today = DateTime.now();
    DateTime? found;

    // 1. Fetch pending correction requests to exclude dates already submitted
    Set<String> pendingDates = {};
    try {
      final pendingRequests = await _attendanceService.getCorrectionRequests(
        status: 'pending',
        userId: _authService.user?.employeeId,
      );
      pendingDates = pendingRequests
          .map((req) => DateFormat('yyyy-MM-dd').format(req.requestDate))
          .toSet();
    } catch (e) {
      debugPrint('Error fetching pending corrections for missed punch check: $e');
    }

    for (int i = 1; i <= deadline; i++) {
      final checkDate = today.subtract(Duration(days: i));
      final checkStr = DateFormat('yyyy-MM-dd').format(checkDate);

      // If a correction request is already pending for this date, ignore it
      if (pendingDates.contains(checkStr)) {
        continue;
      }

      final userId = _authService.user?.employeeId ?? 'anon';
      final cacheKey = '${userId}_$checkStr';

      List<AttendanceRecord> dayRecords;
      if (_recordsCache.containsKey(cacheKey)) {
        dayRecords = _recordsCache[cacheKey]!;
      } else {
        try {
          dayRecords = await _attendanceService.getMyRecords(
            fromDate: checkStr,
            toDate: checkStr,
          );
          _recordsCache[cacheKey] = dayRecords;
        } catch (_) {
          dayRecords = [];
        }
      }

      // A missed punch = session that was clocked in but never clocked out
      final hasMissedPunch = dayRecords.any((r) => r.timeIn != null && r.timeOut == null);
      if (hasMissedPunch) {
        found = checkDate;
        break; // Surface the most recent (closest to today) missed day
      }
    }

    if (_missedPunchDate != found) {
      _missedPunchDate = found;
      notifyListeners();
    }
  }

  /// Call this after a correction request is submitted to hide the banner
  void clearMissedPunch() {
    _missedPunchDate = null;
    notifyListeners();
  }

  // ── Records ───────────────────────────────────────────────────────────────

  // Fetch Records for a specific date
  Future<void> fetchRecords(DateTime date, {bool forceRefresh = false, bool silentRefresh = false}) async {
    final dateStr = DateFormat('yyyy-MM-dd').format(date);
    final userId = _authService.user?.employeeId ?? 'anon';
    final cacheKey = '${userId}_$dateStr';
    final isToday = dateStr == DateFormat('yyyy-MM-dd').format(DateTime.now());
    _error = null;

    // 1. Return from memory cache if available and not forcing refresh
    if (!forceRefresh && _recordsCache.containsKey(cacheKey)) {
      final cached = _recordsCache[cacheKey]!;
      if (_currentRecords != cached) {
        _currentRecords = cached;
        if (isToday) _todayRecords = cached;
        notifyListeners();
      }
      // If today, revalidate in background so live punches/updates aren't missed
      if (isToday) {
        _executeFetchRecords(date, dateStr, cacheKey, true, true);
      }
      return;
    }

    // Deduplicate in-flight fetches for the exact same key
    if (!forceRefresh && _inFlightFetches.containsKey(cacheKey)) {
      return _inFlightFetches[cacheKey]!;
    }

    final fetchFuture = _executeFetchRecords(date, dateStr, cacheKey, forceRefresh, silentRefresh);
    _inFlightFetches[cacheKey] = fetchFuture;

    try {
      await fetchFuture;
    } finally {
      _inFlightFetches.remove(cacheKey);
    }
  }

  Future<void> _executeFetchRecords(
    DateTime date,
    String dateStr,
    String cacheKey,
    bool forceRefresh,
    bool silentRefresh,
  ) async {
    final todayStr = DateFormat('yyyy-MM-dd').format(DateTime.now());
    final isTargetToday = dateStr == todayStr;

    // Try to load from persistent cache first only if memory cache is empty and not forcing refresh
    if (!forceRefresh && !_recordsCache.containsKey(cacheKey)) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final cachedStr = prefs.getString('cached_attendance_$cacheKey');
        if (cachedStr != null) {
          final List<dynamic> decoded = jsonDecode(cachedStr);
          final list = decoded.map((item) => AttendanceRecord.fromJson(item)).toList();
          _recordsCache[cacheKey] = list;
          _currentRecords = list;
          if (isTargetToday) {
            _todayRecords = list.where((r) => _isToday(r.timeIn)).toList();
          }
          notifyListeners();
        }
      } catch (e) {
        debugPrint("Error loading persistent records cache: $e");
      }
    }

    // 2. Fetch from API
    try {
      if (!silentRefresh) {
        _isLoading = true;
        notifyListeners();
      }

      final data = await _attendanceService.getMyRecords(
        fromDate: dateStr, 
        toDate: dateStr,
      );
      
      // Update Cache directly with server response (source of truth)
      _recordsCache[cacheKey] = data;
      _currentRecords = data;
      if (isTargetToday) {
        _todayRecords = data.where((r) => _isToday(r.timeIn)).toList();
      }

      // Save to SharedPreferences for persistence
      try {
        final prefs = await SharedPreferences.getInstance();
        final serialized = jsonEncode(data.map((r) => r.toJson()).toList());
        await prefs.setString('cached_attendance_$cacheKey', serialized);
      } catch (e) {
        debugPrint("Error saving persistent records cache: $e");
      }

      if (isTargetToday) {
        _scheduleShiftEndNotification();
        _scheduleShiftStartNotification();
      }
      
    } catch (e) {
      _error = e.toString();
      // Keep cached records if available only when network/API fails
      if (_recordsCache.containsKey(cacheKey) && _recordsCache[cacheKey]!.isNotEmpty) {
        _currentRecords = _recordsCache[cacheKey]!;
      } else if (isTargetToday && _todayRecords.isNotEmpty) {
        _currentRecords = _todayRecords;
      }
    } finally {
      if (!silentRefresh) {
        _isLoading = false;
      }
      notifyListeners();
      if (forceRefresh) {
        checkMissedPunch();
      }
    }
  }

  // Fetch Records for a range
  Future<List<AttendanceRecord>> fetchRange(DateTime from, DateTime to, {bool forceRefresh = false}) async {
    final fromStr = DateFormat('yyyy-MM-dd').format(from);
    final toStr = DateFormat('yyyy-MM-dd').format(to);
    final userId = _authService.user?.employeeId ?? 'anon';
    final cacheKey = '${userId}_${fromStr}_$toStr';
    
    // 1. Return from Cache
    if (!forceRefresh && _rangeCache.containsKey(cacheKey)) {
      return _rangeCache[cacheKey]!;
    }

    try {
      _isRangeLoading = true;

      final data = await _attendanceService.getMyRecords(
        fromDate: fromStr, 
        toDate: toStr,
      );
      
      // 2. Update Cache
      _rangeCache[cacheKey] = data;
      return data;
    } catch (e) {
      _error = e.toString();
      return [];
    } finally {
      _isRangeLoading = false;
    }
  }

  // Invalidate cache for today (e.g. after punching in/out)
  void invalidateCache(DateTime date) {
    final dateStr = DateFormat('yyyy-MM-dd').format(date);
    final userId = _authService.user?.employeeId ?? _authService.user?.id ?? 'anon';
    _recordsCache.remove('${userId}_$dateStr');
    _recordsCache.removeWhere((key, _) => key.endsWith('_$dateStr'));
    if (dateStr == DateFormat('yyyy-MM-dd').format(DateTime.now())) {
      _todayRecords = [];
    }
    
    // Also clear range cache to be safe as it might include this date
    _rangeCache.clear();
    
    // Clear SharedPreferences persistent cache too!
    SharedPreferences.getInstance().then((prefs) {
      prefs.remove('cached_attendance_${userId}_$dateStr');
      final keys = prefs.getKeys();
      for (final k in keys) {
        if (k.startsWith('cached_attendance_') && k.endsWith('_$dateStr')) {
          prefs.remove(k);
        }
      }
    }).catchError((e) {
      debugPrint("Error clearing persistent cache: $e");
    });
  }

  // Polls the server after a punch to fetch geocoded address and image URL in real time.
  // Suppresses shift-notification scheduling during the poll window to prevent
  // 3× redundant schedule/cancel cycles from firing in rapid succession.
  // Uses silentRefresh to prevent flickering the UI or showing full-page spinners.
  void startRealtimeSync(DateTime date) {
    _syncTimer1?.cancel();
    _syncTimer2?.cancel();
    _suppressShiftNotifications = true;

    _syncTimer1 = Timer(const Duration(milliseconds: 2500), () {
      fetchRecords(date, forceRefresh: true, silentRefresh: true);
    });

    _syncTimer2 = Timer(const Duration(milliseconds: 5500), () {
      fetchRecords(date, forceRefresh: true, silentRefresh: true);
      // Re-enable scheduling after the last poll; fire once cleanly
      _suppressShiftNotifications = false;
      _scheduleShiftEndNotification();
      _scheduleShiftStartNotification();
    });
  }

  // Pending correction requests count
  int _pendingCorrectionCount = 0;
  int get pendingCorrectionCount => _pendingCorrectionCount;

  Future<void> fetchPendingCorrectionCount({String? userId}) async {
    try {
      final list = await _attendanceService.getCorrectionRequests(
        status: 'pending',
        userId: userId,
      );
      _pendingCorrectionCount = list.length;
      notifyListeners();
    } catch (e) {
      debugPrint('Error fetching pending correction count: $e');
    }
  }

  void updatePendingCorrectionCount(int count) {
    _pendingCorrectionCount = count;
    notifyListeners();
  }

  // Clear all caches (e.g. on logout)
  void clearCache() {
    _recordsCache.clear();
    _rangeCache.clear();
    _currentRecords = [];
    _todayRecords = [];
    _pendingCorrectionCount = 0;
    _missedPunchDate = null;
    _shiftPolicy = null;
    LocalNotificationService.cancelNotification(1001);
    LocalNotificationService.cancelNotification(1002);
    notifyListeners();
  }

  void _scheduleShiftEndNotification() {
    if (_suppressShiftNotifications) return; // Guard: don't fire during realtime sync
    final todayRecords = _currentRecords;
    final latestRecord = todayRecords.isNotEmpty ? todayRecords.last : null;
    
    // Check if clocked in (timeIn is present and timeOut is null)
    final isClockedIn = latestRecord != null && latestRecord.timeIn != null && latestRecord.timeOut == null;
    
    const notificationId = 1001;
    
    if (isClockedIn) {
      final endStr = _shiftPolicy?.endTime ?? '18:00';
      try {
        final parts = endStr.split(':');
        if (parts.length >= 2) {
          final hour = int.parse(parts[0]);
          final minute = int.parse(parts[1]);
          
          final now = DateTime.now();
          final shiftEnd = DateTime(now.year, now.month, now.day, hour, minute);
          
          // Schedule 15 minutes prior to shift end
          final scheduledTime = shiftEnd.subtract(const Duration(minutes: 15));
          
          if (scheduledTime.isAfter(now)) {
            LocalNotificationService.scheduleNotification(
              id: notificationId,
              title: 'Shift Ending Soon',
              body: 'Your shift ends in 15 minutes at $endStr. Please remember to clock out!',
              scheduledDateTime: scheduledTime,
            );
          } else {
            // Already past the warning threshold, cancel any scheduled
            LocalNotificationService.cancelNotification(notificationId);
          }
        }
      } catch (e) {
        debugPrint('AttendanceProvider: Error parsing shift end time for notification: $e');
      }
    } else {
      // Not clocked in or already clocked out, cancel scheduled notification
      LocalNotificationService.cancelNotification(notificationId);
    }
  }

  void _scheduleShiftStartNotification() {
    if (_suppressShiftNotifications) return; // Guard: don't fire during realtime sync
    final todayRecords = _currentRecords;
    final latestRecord = todayRecords.isNotEmpty ? todayRecords.last : null;
    
    // Check if clocked in (timeIn is present)
    final hasClockedIn = latestRecord != null && latestRecord.timeIn != null;
    
    const notificationId = 1002;
    
    if (!hasClockedIn) {
      final startStr = _shiftPolicy?.startTime ?? '09:00';
      try {
        final parts = startStr.split(':');
        if (parts.length >= 2) {
          final hour = int.parse(parts[0]);
          final minute = int.parse(parts[1]);
          
          final now = DateTime.now();
          final shiftStart = DateTime(now.year, now.month, now.day, hour, minute);
          
          // Schedule 15 minutes prior to shift start
          final scheduledTime = shiftStart.subtract(const Duration(minutes: 15));
          
          if (scheduledTime.isAfter(now)) {
            LocalNotificationService.scheduleNotification(
              id: notificationId,
              title: 'Shift Starting Soon',
              body: 'Your shift starts in 15 minutes at $startStr. Please remember to clock in!',
              scheduledDateTime: scheduledTime,
            );
          } else {
            // Already past the warning threshold, cancel any scheduled
            LocalNotificationService.cancelNotification(notificationId);
          }
        }
      } catch (e) {
        debugPrint('AttendanceProvider: Error parsing shift start time for notification: $e');
      }
    } else {
      // Clocked in, cancel scheduled notification
      LocalNotificationService.cancelNotification(notificationId);
    }
  }


  // Checkpoint / Location Ping
  Future<Map<String, dynamic>> markCheckpoint({
    required double latitude,
    required double longitude,
    double? accuracy,
    String? note,
    File? imageFile,
    String? clientGeofenceResult,
    int? contextUserVersion,
  }) async {
    try {
      final result = await _attendanceService.markCheckpoint(
        latitude: latitude,
        longitude: longitude,
        accuracy: accuracy,
        note: note,
        imageFile: imageFile,
        clientGeofenceResult: clientGeofenceResult,
        contextUserVersion: contextUserVersion ?? _contextService?.userVersion,
      );
      // Force refresh today's records so the new checkpoint appears in Today's Logs immediately
      await fetchRecords(DateTime.now(), forceRefresh: true, silentRefresh: true);
      return result;
    } catch (e) {
      rethrow;
    }
  }
}

// commit-marker: 2026-02-17T11:00:00+05:30

// [mod:2026-02-17T11:30:00+05:30]

// [upd:2026-04-30T09:00:00+05:30]
