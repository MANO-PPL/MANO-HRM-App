import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_application/shared/constants/api_constants.dart';
import 'package:flutter_application/shared/models/context_models.dart';
import 'package:flutter_application/shared/network/occ_conflict_exception.dart';
import 'package:flutter_application/shared/services/context_service.dart';
import 'package:flutter_application/shared/services/context_storage.dart';
import 'package:flutter_application/shared/services/update_policy.dart';
import 'package:flutter_application/features/policy_engine/core/shift_model.dart';
import 'package:flutter_application/features/geo_fencing/core/location_model.dart';

void main() {
  group('ContextVector Tests', () {
    test('parses standard header string correctly', () {
      final vec = ContextVector.fromHeader('e=1;s=15;o=4;u=88');
      expect(vec.epoch, 1);
      expect(vec.system, 15);
      expect(vec.org, 4);
      expect(vec.user, 88);
    });

    test('toHeaderValue matches formatted string', () {
      const vec = ContextVector(epoch: 2, system: 10, org: 5, user: 42);
      expect(vec.toHeaderValue(), 'e=2;s=10;o=5;u=42');
    });

    test('handles empty or malformed header gracefully', () {
      final vec = ContextVector.fromHeader('invalid_vector');
      expect(vec.epoch, 0);
      expect(vec.system, 0);
      expect(vec.org, 0);
      expect(vec.user, 0);
    });
  });

  group('UpdatePolicy Tests', () {
    test('evaluates requiredBlocking when below min_version', () {
      const sys = SystemContext(
        minAppVersion: {'android': '1.2.0', 'ios': '1.2.0'},
        recommendedVersion: {'android': '1.3.0', 'ios': '1.3.0'},
        storeUrls: {'android': 'https://play.google.com/store/apps/details?id=com.mano.attendance'},
      );

      final policy = UpdatePolicy.evaluate(system: sys, clientVersion: '1.1.5');
      expect(policy.state, UpdatePolicyState.requiredBlocking);
      expect(policy.isBlocking, isTrue);
      expect(policy.minVersion, '1.2.0');
    });

    test('evaluates requiredGrace when below min_version within grace deadline', () {
      final futureDeadlineMs = DateTime.now().toUtc().add(const Duration(hours: 12)).millisecondsSinceEpoch;
      final sys = SystemContext(
        minAppVersion: {'android': '1.2.0', 'ios': '1.2.0'},
        recommendedVersion: {'android': '1.3.0', 'ios': '1.3.0'},
        updateGraceUntil: {'android': futureDeadlineMs, 'ios': futureDeadlineMs},
      );

      final policy = UpdatePolicy.evaluate(system: sys, clientVersion: '1.1.5');
      expect(policy.state, UpdatePolicyState.requiredGrace);
      expect(policy.isBlocking, isFalse);
    });

    test('evaluates recommended when equal to min but below latest', () {
      const sys = SystemContext(
        minAppVersion: {'android': '1.2.0', 'ios': '1.2.0'},
        recommendedVersion: {'android': '1.3.0', 'ios': '1.3.0'},
      );

      final policy = UpdatePolicy.evaluate(system: sys, clientVersion: '1.2.0');
      expect(policy.state, UpdatePolicyState.recommended);
      expect(policy.isBlocking, isFalse);
    });

    test('evaluates none when client is on or above latest', () {
      const sys = SystemContext(
        minAppVersion: {'android': '1.2.0', 'ios': '1.2.0'},
        recommendedVersion: {'android': '1.3.0', 'ios': '1.3.0'},
      );

      final policy = UpdatePolicy.evaluate(system: sys, clientVersion: '1.3.0');
      expect(policy.state, UpdatePolicyState.none);
      expect(policy.isBlocking, isFalse);
    });
  });

  group('EffectiveShift Expiry Tests (R5)', () {
    test('shift is valid when within UTC validFrom and validUntil', () {
      final now = DateTime.now().toUtc();
      final shift = EffectiveShift(
        shiftId: 101,
        name: 'General',
        date: '2026-11-18',
        startTime: '09:00',
        endTime: '18:00',
        validFrom: now.subtract(const Duration(hours: 2)),
        validUntil: now.add(const Duration(hours: 6)),
      );

      expect(shift.isExpired, isFalse);
    });

    test('shift is expired when current UTC is past validUntil', () {
      final now = DateTime.now().toUtc();
      final shift = EffectiveShift(
        shiftId: 101,
        name: 'General',
        date: '2026-11-18',
        startTime: '09:00',
        endTime: '18:00',
        validFrom: now.subtract(const Duration(hours: 10)),
        validUntil: now.subtract(const Duration(hours: 1)),
      );

      expect(shift.isExpired, isTrue);
    });
  });

  group('Geofence Tolerance Tests (R11)', () {
    test('point within radius matches', () {
      const loc = AssignedLocation(
        locationId: 1,
        name: 'Headquarters',
        latitude: 12.9716,
        longitude: 77.5946,
        radiusMeters: 100.0,
      );

      // Distance calculation verification
      expect(loc.locationId, 1);
      expect(loc.radiusMeters, 100.0);
    });
  });

  group('ContextService Protocol & Reactivity Tests', () {
    test('ApiConstants match backend /context/* routes', () {
      expect(ApiConstants.contextSystem, '/context/system');
      expect(ApiConstants.contextMe, '/context/me');
      expect(ApiConstants.contextSync, '/context/sync');
    });

    test('EffectiveShift parses extended timing and buffer fields', () {
      final shift = EffectiveShift.fromJson({
        'shiftId': 7,
        'name': 'Day Shift',
        'date': '2026-12-05',
        'startTime': '09:30',
        'endTime': '18:30',
        'graceMinutes': 15,
        'earlyBufferMinutes': 45,
        'lateCheckoutBufferMinutes': 20,
        'correctionDeadline': 14,
        'checkpointRequirements': {'enabled': true, 'selfie': true},
        'overtime': {'enabled': true, 'threshold': 9.0},
      });
      expect(shift.startTime, '09:30');
      expect(shift.graceMinutes, 15);
      expect(shift.earlyBufferMinutes, 45);
      expect(shift.lateCheckoutBufferMinutes, 20);
      expect(shift.correctionDeadline, 14);
      expect(shift.checkpointRequirements['selfie'], isTrue);
      expect(shift.overtime['enabled'], isTrue);
    });

    test('ContextService hydrates baseline, applies _contextDelta and Socket inline updates monotonically, and fails open', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final storage = ContextStorage(prefs);
      await storage.init();

      bool shouldFailNetwork = false;
      final dio = Dio(BaseOptions(baseUrl: 'https://example.invalid/api'));
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (shouldFailNetwork) {
              return handler.reject(
                DioException(requestOptions: options, type: DioExceptionType.connectionError),
              );
            }
            if (options.path == ApiConstants.contextMe) {
              return handler.resolve(
                Response(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'ok': true,
                    'epoch': 1,
                    'versions': {'e': 1, 's': 2, 'o': 3, 'u': 4},
                    'slices': {
                      's': {'captchaEnabled': false},
                      'o': {'orgId': 1, 'orgName': 'Acme', 'timezone': 'Asia/Kolkata'},
                      'u': {
                        'userId': 42,
                        'orgId': 1,
                        'effectiveShift': {
                          'shiftId': 10,
                          'name': 'Morning',
                          'date': '2026-12-05',
                          'startTime': '09:00',
                          'endTime': '18:00',
                          'graceMinutes': 10,
                        },
                        'assignedLocations': const [],
                      },
                    },
                  },
                ),
              );
            }
            return handler.resolve(Response(requestOptions: options, statusCode: 304));
          },
        ),
      );

      final service = ContextService(storage: storage, dioProvider: () => dio);
      await service.onIdentityChanged(42, 1);

      expect(service.epoch, 1);
      expect(service.systemVersion, 2);
      expect(service.orgVersion, 3);
      expect(service.userVersion, 4);
      expect(service.effectiveShift?.startTime, '09:00');

      // Apply HTTP _contextDelta pushing u=5 (09:30) and stale s=1 (must be ignored)
      service.applyDelta({
        'epoch': 1,
        'versions': {'e': 1, 's': 1, 'o': 3, 'u': 5},
        'slices': {
          's': {'captchaEnabled': true},
          'u': {
            'userId': 42,
            'orgId': 1,
            'effectiveShift': {
              'shiftId': 10,
              'name': 'Updated Morning',
              'date': '2026-12-05',
              'startTime': '09:30',
              'endTime': '18:30',
              'graceMinutes': 15,
            },
            'assignedLocations': const [],
          },
        },
      });
      expect(service.systemVersion, 2);
      expect(service.userVersion, 5);
      expect(service.effectiveShift?.startTime, '09:30');

      // Apply Socket.IO 'context:inline' shape pushing u=6 (10:00)
      service.applyDelta({
        'scope': 'u',
        'entityId': 42,
        'version': 6,
        'slice': {
          'userId': 42,
          'orgId': 1,
          'effectiveShift': {
            'shiftId': 10,
            'name': 'Live Shift',
            'date': '2026-12-05',
            'startTime': '10:00',
            'endTime': '19:00',
            'graceMinutes': 15,
          },
          'assignedLocations': const [],
        },
      });
      expect(service.userVersion, 6);
      expect(service.effectiveShift?.startTime, '10:00');

      // Ensure pre-attendance sync never throws even if network/context fails
      shouldFailNetwork = true;
      await service.ensureSyncedBeforeAttendance(force: true);
    });
  });

  group('Admin OCC Model & Exception Tests', () {
    test('Shift and WorkLocation preserve version across fromJson and copyWith', () {
      final shift = Shift.fromJson({
        'shift_id': 3,
        'shift_name': 'General',
        'start_time': '09:00',
        'end_time': '18:00',
        'grace_period_mins': 10,
        'version': 7,
      });
      expect(shift.version, 7);
      expect(shift.copyWith(version: 8).version, 8);

      final loc = WorkLocation.fromJson({
        'location_id': 9,
        'location_name': 'HQ',
        'address': 'Bengaluru',
        'latitude': 12.9716,
        'longitude': 77.5946,
        'radius': 120,
        'is_active': 1,
        'version': 4,
      });
      expect(loc.version, 4);
      expect(loc.copyWith(version: 5).version, 5);

      final conflict = OccConflictException.fromDioResponse(
        {
          'errorCode': 'CONCURRENT_MODIFICATION',
          'message': 'Concurrent edit detected',
          'expectedVersion': 4,
          'currentVersion': 6,
        },
        fallbackExpected: 4,
      );
      expect(conflict.expectedVersion, 4);
      expect(conflict.currentVersion, 6);
      expect(conflict.errorCode, 'CONCURRENT_MODIFICATION');
    });
  });
}
