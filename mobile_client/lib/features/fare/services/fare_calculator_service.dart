enum PassengerCategory { regular, student, senior, pwd }

/// Canonical parser for stored `users.id_type` strings (`[STUDENT] ...`, `[PWD] ...`, `[SENIOR] ...`).
PassengerCategory parsePassengerCategoryFromIdType(String? idType) {
  final upper = (idType ?? '').toUpperCase();
  if (upper.contains('[STUDENT]')) return PassengerCategory.student;
  if (upper.contains('[PWD]')) return PassengerCategory.pwd;
  if (upper.contains('[SENIOR]')) return PassengerCategory.senior;
  return PassengerCategory.regular;
}

enum TripType { standard, specialPakyaw, pabiliPadala }

class FareConfig {
  double regularFirstKmFare;
  double discountedFirstKmFare;
  double succeedingKmRate; // 2nd to 4th km rate under City Ordinance No. 2023-005
  double fifthKmOnwardRate; // 5th km and thereafter rate under City Ordinance No. 2023-005
  double baseDistanceKm;
  double succeedingDiscountRate;
  double ltfrbPlatformShareRatio; // LTFRB MC No. 2025-10 50%-50% platform-operator discount sharing
  double intraCityThresholdKm; // <= 8 km: Laoag City & San Nicolas Metro ordinance rate
  double interMunicipalityKmRate; // > 8 km: Ilocos Norte inter-municipality highway / pakyaw rate
  String ordinanceLabel;

  FareConfig({
    this.regularFirstKmFare = 20.00,
    this.discountedFirstKmFare = 15.00,
    this.succeedingKmRate = 3.00,
    this.fifthKmOnwardRate = 5.00,
    this.baseDistanceKm = 1.00,
    this.succeedingDiscountRate = 0.00,
    this.ltfrbPlatformShareRatio = 0.00,
    this.intraCityThresholdKm = 8.00,
    this.interMunicipalityKmRate = 15.00,
    this.ordinanceLabel =
        'City Ordinance No. 2023-005 (₱20 Reg / ₱15 Disc; +₱3/km 2nd–4th km, +₱5/km 5th+ km)',
  });

  Map<String, dynamic> toJson() => {
        'regular_first_km_fare': regularFirstKmFare,
        'discounted_first_km_fare': discountedFirstKmFare,
        'succeeding_km_rate': succeedingKmRate,
        'fifth_km_onward_rate': fifthKmOnwardRate,
        'base_distance_km': baseDistanceKm,
        'succeeding_discount_rate': succeedingDiscountRate,
        'ltfrb_platform_share_ratio': ltfrbPlatformShareRatio,
        'intra_city_threshold_km': intraCityThresholdKm,
        'inter_municipality_km_rate': interMunicipalityKmRate,
        'ordinance_label': ordinanceLabel,
      };

  factory FareConfig.fromJson(Map<String, dynamic> json) => FareConfig(
        regularFirstKmFare: (json['regular_first_km_fare'] as num?)?.toDouble() ?? 20.00,
        discountedFirstKmFare: (json['discounted_first_km_fare'] as num?)?.toDouble() ?? 15.00,
        succeedingKmRate: (json['succeeding_km_rate'] as num?)?.toDouble() ?? 3.00,
        fifthKmOnwardRate: (json['fifth_km_onward_rate'] as num?)?.toDouble() ?? 5.00,
        baseDistanceKm: (json['base_distance_km'] as num?)?.toDouble() ?? 1.00,
        succeedingDiscountRate: (json['succeeding_discount_rate'] as num?)?.toDouble() ?? 0.00,
        ltfrbPlatformShareRatio: (json['ltfrb_platform_share_ratio'] as num?)?.toDouble() ?? 0.00,
        intraCityThresholdKm: (json['intra_city_threshold_km'] as num?)?.toDouble() ?? 8.00,
        interMunicipalityKmRate: (json['inter_municipality_km_rate'] as num?)?.toDouble() ?? 15.00,
        ordinanceLabel: json['ordinance_label'] ??
            'City Ordinance No. 2023-005 (₱20 Reg / ₱15 Disc; +₱3/km 2nd–4th km, +₱5/km 5th+ km)',
      );
}

class FareBreakdown {
  final double distanceKm;
  final double baseDistanceKm;
  final double baseFare;
  final double distanceFare;
  final double subtotal;
  final double discountAmount;
  final double platformDiscountShare; // 50% TNC share under LTFRB MC No. 2025-10
  final double operatorDiscountShare; // 50% Operator share under LTFRB MC No. 2025-10
  final double tripTypeMultiplier;
  final double finalFare;
  final PassengerCategory category;
  final TripType tripType;
  final bool isInterMunicipality;

  /// Full pre-discount fare including any TripType multiplier (e.g. 1.25x PasaDeliver, 1.5x Pakyaw).
  double get grossFare =>
      double.parse((subtotal * tripTypeMultiplier).toStringAsFixed(2));

  FareBreakdown({
    required this.distanceKm,
    required this.baseDistanceKm,
    required this.baseFare,
    required this.distanceFare,
    required this.subtotal,
    required this.discountAmount,
    required this.platformDiscountShare,
    required this.operatorDiscountShare,
    required this.tripTypeMultiplier,
    required this.finalFare,
    required this.category,
    required this.tripType,
    this.isInterMunicipality = false,
  });
}

class FareCalculatorService {
  // Configurable ordinance fare-matrix engine supporting:
  // 1. Official in-cab City Ordinance No. 2023-005 (Unit #1474: ₱20 Reg / ₱15 Disc 1st km + ₱3/km 2nd–4th km, +₱5/km 5th+ km)
  // 2. Future officially posted fare guides (toggleable brackets / rates)
  // 3. Optional LTFRB MC No. 2025-10 discount cost-sharing fields for future commercial accreditation
  static FareConfig activeConfig = FareConfig();

  static void updateFareConfig({
    required double regularFirstKmFare,
    required double discountedFirstKmFare,
    required double succeedingKmRate,
    double? fifthKmOnwardRate,
    double? baseDistanceKm,
    double? succeedingDiscountRate,
    double? ltfrbPlatformShareRatio,
    String? ordinanceLabel,
    bool syncToCloud = true,
  }) {
    activeConfig.regularFirstKmFare = regularFirstKmFare;
    activeConfig.discountedFirstKmFare = discountedFirstKmFare;
    activeConfig.succeedingKmRate = succeedingKmRate;
    if (fifthKmOnwardRate != null) {
      activeConfig.fifthKmOnwardRate = fifthKmOnwardRate;
    }
    if (baseDistanceKm != null && baseDistanceKm > 0) {
      activeConfig.baseDistanceKm = baseDistanceKm;
    }
    if (succeedingDiscountRate != null) {
      activeConfig.succeedingDiscountRate = succeedingDiscountRate.clamp(0.0, 1.0);
    }
    if (ltfrbPlatformShareRatio != null) {
      activeConfig.ltfrbPlatformShareRatio = ltfrbPlatformShareRatio.clamp(0.0, 1.0);
    }
    if (ordinanceLabel != null && ordinanceLabel.trim().isNotEmpty) {
      activeConfig.ordinanceLabel = ordinanceLabel.trim();
    }
  }

  static FareBreakdown calculateFare({
    required double distanceKm,
    PassengerCategory category = PassengerCategory.regular,
    TripType tripType = TripType.standard,
  }) {
    final config = activeConfig;
    final double safeDistanceKm = distanceKm < 0 ? 0.0 : distanceKm;
    final bool isDiscounted = category != PassengerCategory.regular;

    // Flat ₱5.00 municipal tariff reduction on the base distance tier
    final double effectiveFirstKm =
        isDiscounted ? config.discountedFirstKmFare : config.regularFirstKmFare;
    final double firstKmSavings = config.regularFirstKmFare - effectiveFirstKm;

    double succeedingRaw = 0.0;
    double succeedingDiscount = 0.0;
    final bool isInterMunicipality = safeDistanceKm > config.intraCityThresholdKm;

    if (safeDistanceKm > config.baseDistanceKm) {
      final double extraInterTownDist = isInterMunicipality
          ? (safeDistanceKm - config.intraCityThresholdKm)
          : 0.0;

      // City Ordinance No. 2023-005 official sticker: +₱3/km (2nd–4th km) & +₱5/km (5th+ km)
      final double tier1End = config.baseDistanceKm < 4.0 ? 4.0 : config.baseDistanceKm;
      final double intraEnd = config.intraCityThresholdKm;
      final double tier1Km =
          safeDistanceKm.clamp(config.baseDistanceKm, tier1End) - config.baseDistanceKm;
      final double tier2Km = safeDistanceKm > tier1End
          ? safeDistanceKm.clamp(tier1End, intraEnd) - tier1End
          : 0.0;
      succeedingRaw =
          (tier1Km * config.succeedingKmRate) + (tier2Km * config.fifthKmOnwardRate);

      if (extraInterTownDist > 0) {
        succeedingRaw += extraInterTownDist * config.interMunicipalityKmRate;
      }

      if (isDiscounted && config.succeedingDiscountRate > 0) {
        succeedingDiscount = succeedingRaw * config.succeedingDiscountRate;
      }
    }

    final double regularSubtotal = config.regularFirstKmFare + succeedingRaw;
    final double totalDiscount = firstKmSavings + succeedingDiscount;
    final double discountedSubtotal = regularSubtotal - totalDiscount;

    // Optional trip type multiplier (Standard = 1.0x)
    double multiplier = 1.0;
    if (tripType == TripType.specialPakyaw) {
      multiplier = 1.5;
    } else if (tripType == TripType.pabiliPadala) {
      multiplier = 1.25;
    }

    final double finalFare = discountedSubtotal * multiplier;
    final double scaledDiscount = double.parse((totalDiscount * multiplier).toStringAsFixed(2));
    final double platformShare =
        double.parse((scaledDiscount * config.ltfrbPlatformShareRatio).toStringAsFixed(2));
    final double operatorShare =
        double.parse((scaledDiscount - platformShare).toStringAsFixed(2));

    return FareBreakdown(
      distanceKm: double.parse(safeDistanceKm.toStringAsFixed(2)),
      baseDistanceKm: config.baseDistanceKm,
      baseFare: config.regularFirstKmFare,
      distanceFare: double.parse(succeedingRaw.toStringAsFixed(2)),
      subtotal: double.parse(regularSubtotal.toStringAsFixed(2)),
      discountAmount: scaledDiscount,
      platformDiscountShare: platformShare,
      operatorDiscountShare: operatorShare,
      tripTypeMultiplier: multiplier,
      finalFare: double.parse(finalFare.toStringAsFixed(2)),
      category: category,
      tripType: tripType,
      isInterMunicipality: isInterMunicipality,
    );
  }
}
