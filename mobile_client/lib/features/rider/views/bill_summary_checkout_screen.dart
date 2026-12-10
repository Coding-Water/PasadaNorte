import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import '../../../core/services/location_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../fare/services/fare_calculator_service.dart';
import 'live_ride_tracking_screen.dart';

class BillSummaryCheckoutScreen extends StatefulWidget {
  final String fullName;
  final LocationPoint pickupPoint;
  final LocationPoint dropoffPoint;
  final List<LatLng> routePolyline;
  final int durationMinutes;
  final FareBreakdown fareBreakdown;
  final String deliveryNotes;
  final String pickupLandmarkNote;

  const BillSummaryCheckoutScreen({
    super.key,
    required this.fullName,
    required this.pickupPoint,
    required this.dropoffPoint,
    required this.routePolyline,
    required this.durationMinutes,
    required this.fareBreakdown,
    this.deliveryNotes = '',
    this.pickupLandmarkNote = '',
  });

  @override
  State<BillSummaryCheckoutScreen> createState() =>
      _BillSummaryCheckoutScreenState();
}

class _BillSummaryCheckoutScreenState extends State<BillSummaryCheckoutScreen> {
  static const String _selectedPaymentMethod = 'Cash (Pay Driver Directly)';
  bool _isDispatching = false;

  void _confirmAndDispatch() {
    if (_isDispatching) return;
    setState(() => _isDispatching = true);
    final landmark = widget.pickupLandmarkNote.trim();
    final effectivePickup = landmark.isEmpty
        ? widget.pickupPoint
        : LocationPoint(
            latitude: widget.pickupPoint.latitude,
            longitude: widget.pickupPoint.longitude,
            name: '${widget.pickupPoint.name} • Landmark: $landmark',
            zoneCode: widget.pickupPoint.zoneCode,
          );
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => LiveRideTrackingScreen(
          passengerName: widget.fullName,
          pickupPoint: effectivePickup,
          dropoffPoint: widget.dropoffPoint,
          routePolyline: widget.routePolyline,
          fareBreakdown: widget.fareBreakdown,
          paymentMethod: _selectedPaymentMethod,
          deliveryNotes: widget.deliveryNotes,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final fb = widget.fareBreakdown;
    final isDelivery = fb.tripType == TripType.pabiliPadala;

    return Scaffold(
      appBar: AppBar(
        title: Text(isDelivery ? 'PasaDeliver Bill Summary' : 'Ride Bill Summary'),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 1. Route & Service Summary Card
              Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: Colors.grey.shade200),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: isDelivery
                                ? const Color(0xFFFEF3C7)
                                : const Color(0xFFDCFCE7),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            isDelivery ? 'PASADELIVER (PADALA / PABILI)' : 'STANDARD RIDE BOOKING',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: isDelivery ? const Color(0xFF92400E) : AppTheme.accentEmeraldDark,
                            ),
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${fb.distanceKm} km (~${widget.durationMinutes} mins)',
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 13,
                            color: AppTheme.primarySlate,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        const Icon(Icons.radio_button_checked, color: AppTheme.accentEmerald, size: 18),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            widget.pickupPoint.name,
                            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
                          ),
                        ),
                      ],
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8.0),
                      child: Divider(height: 1),
                    ),
                    Row(
                      children: [
                        const Icon(Icons.location_on_rounded, color: Colors.redAccent, size: 18),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            widget.dropoffPoint.name,
                            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
                          ),
                        ),
                      ],
                    ),
                    if (widget.pickupLandmarkNote.trim().isNotEmpty) ...[
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 8.0),
                        child: Divider(height: 1),
                      ),
                      Row(
                        children: [
                          const Icon(Icons.flag_rounded, color: AppTheme.accentEmerald, size: 18),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Pickup Landmark: ${widget.pickupLandmarkNote.trim()}',
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: AppTheme.primarySlate,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                    if (widget.deliveryNotes.trim().isNotEmpty) ...[
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 8.0),
                        child: Divider(height: 1),
                      ),
                      Row(
                        children: [
                          const Icon(Icons.inventory_2_outlined, color: Color(0xFFB45309), size: 18),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Item / Instructions: ${widget.deliveryNotes.trim()}',
                              style: const TextStyle(fontSize: 12.5, color: Colors.black87),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),

              const SizedBox(height: 18),

              // 2. Itemized Bill Breakdown Card (Locked Fare Tier)
              Semantics(
                header: true,
                child: const Text(
                  'Itemized Bill Summary',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    color: AppTheme.primarySlate,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              MergeSemantics(
                child: Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: Colors.grey.shade300),
                  ),
                  child: Column(
                    children: [
                      _buildBillRow(
                        'Passenger Tier',
                        fb.category.name.toUpperCase(),
                        isBold: true,
                      ),
                      const SizedBox(height: 8),
                      _buildBillRow(
                        'Base Fare (First ${fb.baseDistanceKm.toStringAsFixed(1)} km)',
                        '₱${fb.baseFare.toStringAsFixed(2)}',
                      ),
                      const SizedBox(height: 8),
                      _buildBillRow(
                        'Distance Fare (${fb.distanceKm.toStringAsFixed(1)} km total)',
                        '₱${fb.distanceFare.toStringAsFixed(2)}',
                      ),
                      if (fb.discountAmount > 0) ...[
                        const SizedBox(height: 8),
                        _buildBillRow(
                          '${fb.category.name.toUpperCase()} Discount',
                          '-₱${fb.discountAmount.toStringAsFixed(2)}',
                          valueColor: AppTheme.accentEmerald,
                          isBold: true,
                        ),
                      ],
                      if (isDelivery) ...[
                        const SizedBox(height: 8),
                        _buildBillRow(
                          'PasaDeliver Handling Multiplier',
                          '1.25x (Errand / Parcel Service)',
                          valueColor: const Color(0xFFB45309),
                        ),
                      ],
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 12.0),
                        child: Divider(thickness: 1.2),
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text(
                            'Total Amount Due',
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w900,
                              color: AppTheme.primarySlate,
                            ),
                          ),
                          Text(
                            '₱${fb.finalFare.toStringAsFixed(2)}',
                            style: const TextStyle(
                              fontSize: 24,
                              fontWeight: FontWeight.w900,
                              color: AppTheme.accentEmerald,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),

              const SizedBox(height: 18),

              // 3. Static Cash-Only Payment Info (Pilot Scope)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: const Color(0xFFF0FDF4),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: AppTheme.accentEmerald.withValues(alpha: 0.45),
                  ),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: AppTheme.accentEmerald.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Center(
                        child: Text(
                          '₱',
                          style: TextStyle(
                            color: AppTheme.accentEmerald,
                            fontSize: 20,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Payment: Cash',
                            style: TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 14,
                              color: AppTheme.primarySlate,
                            ),
                          ),
                          Text(
                            'Pay exact fare directly to your driver upon arrival',
                            style: TextStyle(
                              fontSize: 12,
                              color: AppTheme.textSubtle,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Icon(
                      Icons.check_circle_rounded,
                      color: AppTheme.accentEmerald,
                      size: 20,
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 18),

              ElevatedButton.icon(
                onPressed: _isDispatching ? null : _confirmAndDispatch,
                style: ElevatedButton.styleFrom(
                  backgroundColor: isDelivery ? const Color(0xFFB45309) : AppTheme.accentEmerald,
                ),
                icon: _isDispatching
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : Icon(isDelivery
                        ? Icons.local_shipping_rounded
                        : Icons.electric_rickshaw_rounded),
                label: Text(
                  isDelivery
                      ? 'Confirm PasaDeliver • ₱${fb.finalFare.toStringAsFixed(2)}'
                      : 'Confirm & Dispatch Ride • ₱${fb.finalFare.toStringAsFixed(2)}',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBillRow(
    String label,
    String value, {
    Color? valueColor,
    bool isBold = false,
  }) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Expanded(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              color: Colors.grey.shade700,
              fontWeight: isBold ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
        Text(
          value,
          style: TextStyle(
            fontSize: 13,
            fontWeight: isBold ? FontWeight.w800 : FontWeight.w600,
            color: valueColor ?? AppTheme.primarySlate,
          ),
        ),
      ],
    );
  }
}
