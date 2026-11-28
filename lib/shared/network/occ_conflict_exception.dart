/// Thrown when a server mutation rejects stale optimistic concurrency metadata
/// with HTTP 409 (`errorCode: 'CONCURRENT_MODIFICATION'`).
class OccConflictException implements Exception {
  final String message;
  final int currentVersion;
  final int expectedVersion;
  final String errorCode;

  const OccConflictException({
    required this.message,
    required this.currentVersion,
    required this.expectedVersion,
    this.errorCode = 'CONCURRENT_MODIFICATION',
  });

  factory OccConflictException.fromDioResponse(
    dynamic data, {
    int fallbackExpected = 1,
  }) {
    final map = data is Map ? Map<String, dynamic>.from(data) : <String, dynamic>{};
    final expected = (map['expectedVersion'] as num?)?.toInt() ?? fallbackExpected;
    final current = (map['currentVersion'] as num?)?.toInt() ?? (expected + 1);
    return OccConflictException(
      message: map['message']?.toString() ??
          'Another administrator modified this item while you were editing.',
      currentVersion: current,
      expectedVersion: expected,
      errorCode: map['errorCode']?.toString() ?? 'CONCURRENT_MODIFICATION',
    );
  }

  @override
  String toString() => message;
}
