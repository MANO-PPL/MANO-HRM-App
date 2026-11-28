class WorkLocation {
  final int id;
  final String name;
  final String address;
  final double latitude;
  final double longitude;
  final int radius; // in meters
  final bool isActive;
  final int version;

  WorkLocation({
    required this.id,
    required this.name,
    required this.address,
    required this.latitude,
    required this.longitude,
    required this.radius,
    required this.isActive,
    this.version = 1,
  });

  WorkLocation copyWith({
    int? radius,
    bool? isActive,
    int? version,
  }) {
    return WorkLocation(
      id: id,
      name: name,
      address: address,
      latitude: latitude,
      longitude: longitude,
      radius: radius ?? this.radius,
      isActive: isActive ?? this.isActive,
      version: version ?? this.version,
    );
  }

  factory WorkLocation.fromJson(Map<String, dynamic> json) {
    return WorkLocation(
      id: json['location_id'],
      name: json['location_name'],
      address: json['address'] ?? '',
      latitude: double.parse(json['latitude'].toString()),
      longitude: double.parse(json['longitude'].toString()),
      radius: json['radius'] ?? 100,
      isActive: json['is_active'] == 1,
      version: (json['version'] as num?)?.toInt() ?? 1,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'location_name': name,
      'address': address,
      'latitude': latitude,
      'longitude': longitude,
      'radius': radius,
      'is_active': isActive ? 1 : 0,
      'version': version,
    };
  }
}

// [mod:2026-02-24T09:00:00+05:30]

// [upd:2026-05-06T14:00:00+05:30]
