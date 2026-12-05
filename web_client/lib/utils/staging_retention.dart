bool isStagingDocExpired(dynamic timestamp, {DateTime? now}) {
  final dt = DateTime.tryParse((timestamp ?? '').toString());
  if (dt == null) return false;
  final ref = (now ?? DateTime.now()).toUtc();
  return ref.difference(dt.toUtc()) > const Duration(hours: 72);
}
