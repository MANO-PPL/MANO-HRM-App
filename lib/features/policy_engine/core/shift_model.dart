import 'dart:convert';

bool _asBool(dynamic val, {bool defaultValue = false}) {
  if (val == null) return defaultValue;
  if (val is bool) return val;
  if (val is num) return val != 0;
  if (val is Map) {
    if (val.containsKey('required')) return _asBool(val['required'], defaultValue: defaultValue);
    if (val.containsKey('enabled')) return _asBool(val['enabled'], defaultValue: defaultValue);
    if (val.containsKey('value')) return _asBool(val['value'], defaultValue: defaultValue);
    if (val.isEmpty) return defaultValue;
    return true;
  }
  if (val is String) {
    final s = val.toLowerCase().trim();
    if (s == 'true' || s == '1' || s == 'yes' || s == 'on' || s == 'active') return true;
    if (s == 'false' || s == '0' || s == 'no' || s == 'off') return false;
  }
  return defaultValue;
}

dynamic _parseJson(dynamic raw) {
  if (raw == null) return null;
  if (raw is String) {
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }
  return raw;
}

class Shift {
  final int? id;
  final String name;
  final String startTime; // "HH:MM"
  final String endTime;   // "HH:MM"
  final int gracePeriodMins;
  final bool isOvertimeEnabled;
  final double overtimeThresholdHours;
  final int version;

  final Map<String, dynamic> policyRules;

  bool get isAssigned {
    if (id == null || id == 0) return false;
    final lowerName = name.toLowerCase().trim();
    if (lowerName == 'open shift' || lowerName == 'no shift' || lowerName.isEmpty) return false;
    return true;
  }

  bool get entrySelfie {
    if (!isAssigned) return false;
    final entry = _parseJson(policyRules['entry_requirements'] ?? policyRules['entryRequirements']);
    if (entry is Map && entry.containsKey('selfie')) return _asBool(entry['selfie'], defaultValue: false);
    return false;
  }
  bool get entryGeofence {
    if (!isAssigned) return false;
    final entry = _parseJson(policyRules['entry_requirements'] ?? policyRules['entryRequirements']);
    if (entry is Map && entry.containsKey('geofence')) return _asBool(entry['geofence'], defaultValue: false);
    return false;
  }
  bool get exitSelfie {
    if (!isAssigned) return false;
    final exit = _parseJson(policyRules['exit_requirements'] ?? policyRules['exitRequirements']);
    if (exit is Map && exit.containsKey('selfie')) return _asBool(exit['selfie'], defaultValue: false);
    return false;
  }
  bool get exitGeofence {
    if (!isAssigned) return false;
    final exit = _parseJson(policyRules['exit_requirements'] ?? policyRules['exitRequirements']);
    if (exit is Map && exit.containsKey('geofence')) return _asBool(exit['geofence'], defaultValue: false);
    return false;
  }
  bool get checkpointEnabled {
    final cp = _parseJson(policyRules['checkpoint_requirements'] ?? policyRules['checkpointRequirements']);
    if (cp is Map && cp.containsKey('enabled')) return _asBool(cp['enabled'], defaultValue: true);
    return true;
  }
  bool get checkpointSelfie {
    if (!isAssigned) return false;
    final cp = _parseJson(policyRules['checkpoint_requirements'] ?? policyRules['checkpointRequirements']);
    if (cp is Map && cp.containsKey('selfie')) return _asBool(cp['selfie'], defaultValue: false);
    return false;
  }
  double get overtimeBuffer {
    final ot = policyRules['overtime'];
    if (ot is Map && ot.containsKey('buffer')) {
      final b = ot['buffer'];
      if (b is num) return b.toDouble();
      return double.tryParse(b?.toString() ?? '') ?? 0.5;
    }
    return 0.5;
  }
  double get overtimeMaxHours {
    final ot = policyRules['overtime'];
    if (ot is Map) {
      final m = ot['max_overtime'] ?? ot['maxOvertime'];
      if (m is num) return m.toDouble();
      return double.tryParse(m?.toString() ?? '') ?? 3.0;
    }
    return 3.0;
  }
  int get correctionDeadline => policyRules['correction_deadline'] is int 
      ? policyRules['correction_deadline'] 
      : (int.tryParse(policyRules['correction_deadline']?.toString() ?? '') ?? 2);

  Shift({
    this.id,
    required this.name,
    required this.startTime,
    required this.endTime,
    required this.gracePeriodMins, 
    required this.isOvertimeEnabled,
    required this.overtimeThresholdHours,
    this.version = 1,
    this.policyRules = const {},
  });

  Shift copyWith({
    int? id,
    String? name,
    String? startTime,
    String? endTime,
    int? gracePeriodMins,
    bool? isOvertimeEnabled,
    double? overtimeThresholdHours,
    int? version,
    Map<String, dynamic>? policyRules,
  }) {
    return Shift(
      id: id ?? this.id,
      name: name ?? this.name,
      startTime: startTime ?? this.startTime,
      endTime: endTime ?? this.endTime,
      gracePeriodMins: gracePeriodMins ?? this.gracePeriodMins,
      isOvertimeEnabled: isOvertimeEnabled ?? this.isOvertimeEnabled,
      overtimeThresholdHours: overtimeThresholdHours ?? this.overtimeThresholdHours,
      version: version ?? this.version,
      policyRules: policyRules ?? this.policyRules,
    );
  }

  factory Shift.fromJson(Map<String, dynamic> json) {
    Map<String, dynamic> data = json;
    if (data['shift'] is Map) {
      data = Map<String, dynamic>.from(data['shift']);
    } else if (data['data'] is Map) {
      data = Map<String, dynamic>.from(data['data']);
    }

    final rawRules = _parseJson(data['rules'] ?? data['policy_rules']);
    final Map<String, dynamic> rulesMap = rawRules is Map
        ? Map<String, dynamic>.from(rawRules)
        : <String, dynamic>{};

    if (!rulesMap.containsKey('entry_requirements') && (data.containsKey('entry_requirements') || data.containsKey('entryRequirements'))) {
      rulesMap['entry_requirements'] = data['entry_requirements'] ?? data['entryRequirements'];
    }
    if (!rulesMap.containsKey('exit_requirements') && (data.containsKey('exit_requirements') || data.containsKey('exitRequirements'))) {
      rulesMap['exit_requirements'] = data['exit_requirements'] ?? data['exitRequirements'];
    }
    if (!rulesMap.containsKey('checkpoint_requirements') && (data.containsKey('checkpoint_requirements') || data.containsKey('checkpointRequirements'))) {
      rulesMap['checkpoint_requirements'] = data['checkpoint_requirements'] ?? data['checkpointRequirements'];
    }

    return Shift(
      id: data['shift_id'] ?? data['id'],
      name: data['shift_name'] ?? data['name'] ?? '',
      startTime: data['start_time'] ?? rulesMap['shift_timing']?['start_time'] ?? '09:00',
      endTime: data['end_time'] ?? rulesMap['shift_timing']?['end_time'] ?? '18:00',
      gracePeriodMins: data['grace_period_mins'] is int 
          ? data['grace_period_mins'] 
          : int.tryParse(data['grace_period_mins']?.toString() ?? rulesMap['grace_period']?['minutes']?.toString() ?? '0') ?? 0,
      isOvertimeEnabled: _asBool(data['is_overtime_enabled'] ?? rulesMap['overtime']?['enabled']),
      overtimeThresholdHours: double.tryParse(data['overtime_threshold_hours']?.toString() ?? rulesMap['overtime']?['threshold']?.toString() ?? '0') ?? 8.0,
      version: (data['version'] as num?)?.toInt() ?? 1,
      policyRules: rulesMap,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'shift_name': name,
      'start_time': startTime,
      'end_time': endTime,
      'grace_period_mins': gracePeriodMins,
      'is_overtime_enabled': isOvertimeEnabled,
      'overtime_threshold_hours': overtimeThresholdHours,
      'version': version,
      'policy_rules': policyRules,
    };
  }
}


// [mod:2026-03-18T09:00:00+05:30]

// [upd:2026-04-30T09:00:00+05:30]
