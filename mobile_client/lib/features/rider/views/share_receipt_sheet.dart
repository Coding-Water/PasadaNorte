import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import '../../../core/theme/app_theme.dart';
import '../models/activity_trip_model.dart';

class ShareReceiptSheet extends StatelessWidget {
  final ActivityTrip trip;

  const ShareReceiptSheet({super.key, required this.trip});

  static Future<void> show(BuildContext context, ActivityTrip trip) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => ShareReceiptSheet(trip: trip),
    );
  }

  String _buildReceiptText() {
    return 'PasadaNorte Official Ride Receipt\n'
        'Booking ID: ${trip.bookingId}\n'
        'Transaction ID: ${trip.transactionId}\n'
        'Route: ${trip.pickupLocation} -> ${trip.dropoffLocation}\n'
        'Total Paid: ₱${trip.totalPaid.toStringAsFixed(2)} (${trip.paymentMethod})\n'
        'Date: ${trip.dateTime.month}/${trip.dateTime.day}/${trip.dateTime.year}\n'
        'Driver: ${trip.driverName} (${trip.driverVehicle})';
  }

  Future<void> _copyReceipt(BuildContext context) async {
    final text = _buildReceiptText();
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) return;
    Navigator.pop(context);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Receipt copied to clipboard.'),
        backgroundColor: AppTheme.accentEmerald,
      ),
    );
  }

  Future<void> _shareReceipt(BuildContext context) async {
    final text = _buildReceiptText();
    Navigator.pop(context);
    try {
      await SharePlus.instance.share(
        ShareParams(
          text: text,
          subject: 'PasadaNorte Official Receipt - ${trip.bookingId}',
          title: 'Share PasadaNorte Receipt',
        ),
      );
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final dateLabel =
        '${trip.dateTime.month}/${trip.dateTime.day}/${trip.dateTime.year}';
    return Container(
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: const Color(0xFFD1D5DB),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              const Center(
                child: Text(
                  'Share Official Receipt',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    color: AppTheme.primarySlate,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: const Color(0xFFE8F8EF),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: const Icon(
                            Icons.receipt_long_rounded,
                            color: AppTheme.accentEmerald,
                            size: 22,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Booking ${trip.bookingId}',
                                style: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w800,
                                  color: AppTheme.primarySlate,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                              Text(
                                '$dateLabel • ${trip.paymentMethod}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: AppTheme.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Text(
                          '₱${trip.totalPaid.toStringAsFixed(2)}',
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w900,
                            color: AppTheme.accentEmerald,
                          ),
                        ),
                      ],
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Divider(height: 1, color: Color(0xFFE2E8F0)),
                    ),
                    _receiptLine('Route', '${trip.pickupLocation} -> ${trip.dropoffLocation}'),
                    const SizedBox(height: 6),
                    _receiptLine('Driver', '${trip.driverName} (${trip.driverVehicle})'),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => _copyReceipt(context),
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      label: const Text('Copy Text'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 50),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: () => _shareReceipt(context),
                      icon: const Icon(Icons.share_rounded, size: 18),
                      label: const Text('Share Receipt'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppTheme.accentEmerald,
                        foregroundColor: Colors.white,
                        minimumSize: const Size(0, 50),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _receiptLine(String label, String value) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 56,
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: AppTheme.textMuted,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: AppTheme.primarySlate,
            ),
          ),
        ),
      ],
    );
  }
}
