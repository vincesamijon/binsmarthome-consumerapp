class EffectiveDeliveryRate {
  const EffectiveDeliveryRate({
    required this.municipality,
    required this.originalDeliveryFee,
    required this.deliveryFee,
    required this.hasActivePromotion,
    this.promotionType,
    this.promotionPercentage,
  });

  final String municipality;
  final double originalDeliveryFee;
  final double deliveryFee;
  final bool hasActivePromotion;
  final String? promotionType;
  final double? promotionPercentage;

  String get promotionLabel {
    if (!hasActivePromotion) return '';
    if (promotionType == 'free') return 'Free shipping';
    if (promotionType == 'percentage' && promotionPercentage != null) {
      final percentage = promotionPercentage!;
      final text = percentage == percentage.roundToDouble()
          ? percentage.toStringAsFixed(0)
          : percentage.toString();
      return '$text% off delivery';
    }
    return 'Delivery fee promotion';
  }

  Map<String, dynamic> orderSnapshot(String selectedMunicipality) => {
    'delivery_municipality': selectedMunicipality,
    'delivery_fee': deliveryFee,
  };

  DeliveryCheckoutAmount checkoutAmount(double productSubtotal) =>
      DeliveryCheckoutAmount._(productSubtotal, deliveryFee);

  static EffectiveDeliveryRate forMunicipality(
    Iterable<Map<String, dynamic>> rows,
    String selectedMunicipality,
  ) {
    final normalizedMunicipality = _normalize(selectedMunicipality);
    for (final row in rows) {
      if (_normalize('${row['municipality']}') != normalizedMunicipality) {
        continue;
      }

      final originalFee = _readFee(row['original_delivery_fee']);
      final deliveryFee = _readFee(row['delivery_fee']);
      final hasActivePromotion = _readPromotionFlag(
        row['has_active_promotion'],
      );
      final promotionType = row['promotion_type']?.toString();
      final promotionPercentage = row['promotion_percentage'] == null
          ? null
          : _readFee(row['promotion_percentage']);

      if (hasActivePromotion && deliveryFee >= originalFee) {
        throw StateError(
          'The active delivery promotion for $selectedMunicipality is invalid.',
        );
      }

      return EffectiveDeliveryRate(
        municipality: '${row['municipality']}',
        originalDeliveryFee: originalFee,
        deliveryFee: deliveryFee,
        hasActivePromotion: hasActivePromotion,
        promotionType: promotionType,
        promotionPercentage: promotionPercentage,
      );
    }
    throw StateError(
      'No delivery fee is configured for $selectedMunicipality.',
    );
  }

  static String _normalize(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();

  static double _readFee(dynamic value) {
    final fee = value is num ? value.toDouble() : double.tryParse('$value');
    if (fee == null || !fee.isFinite || fee < 0) {
      throw StateError('The effective delivery rate is invalid.');
    }
    return fee;
  }

  static bool _readPromotionFlag(dynamic value) {
    if (value is bool) return value;
    if (value == 'true') return true;
    if (value == 'false') return false;
    throw StateError('The delivery promotion status is invalid.');
  }
}

class DeliveryCheckoutAmount {
  DeliveryCheckoutAmount._(double productSubtotal, double deliveryFee)
    : _productSubtotalCentavos = _toCentavos(productSubtotal),
      _deliveryFeeCentavos = _toCentavos(deliveryFee);

  final int _productSubtotalCentavos;
  final int _deliveryFeeCentavos;

  double get deliveryFee => _deliveryFeeCentavos / 100;
  double get total =>
      (_productSubtotalCentavos + _deliveryFeeCentavos) / 100;

  Map<String, dynamic> orderSnapshot(
    String selectedMunicipality,
  ) => {
    'delivery_municipality': selectedMunicipality,
    'delivery_fee': deliveryFee,
    'total_amount': total,
  };

  bool matchesPaymentResponse({
    required dynamic amount,
    required dynamic deliveryFee,
  }) {
    final returnedTotalCentavos = _tryToCentavos(amount);
    final returnedFeeCentavos = _tryToCentavos(deliveryFee);
    return returnedTotalCentavos != null &&
        returnedFeeCentavos != null &&
        returnedTotalCentavos ==
            _productSubtotalCentavos + _deliveryFeeCentavos &&
        returnedFeeCentavos == _deliveryFeeCentavos;
  }

  static int _toCentavos(double amount) {
    final centavos = _tryToCentavos(amount);
    if (centavos == null) {
      throw StateError('The checkout amount is invalid.');
    }
    return centavos;
  }

  static int? _tryToCentavos(dynamic value) {
    final amount = value is num ? value.toDouble() : double.tryParse('$value');
    if (amount == null || !amount.isFinite || amount < 0) return null;
    return (amount * 100).round();
  }
}
