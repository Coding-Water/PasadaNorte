enum UserRole {
  rider,
  driver,
  todaAdmin,
  mincAdmin,
  none;

  bool get isDriver => this == UserRole.driver;
  bool get isRider => this == UserRole.rider;
  bool get isTodaAdmin => this == UserRole.todaAdmin;
  bool get isMincAdmin => this == UserRole.mincAdmin;
  bool get isAdmin => this == UserRole.todaAdmin || this == UserRole.mincAdmin;

  static UserRole fromDbString(String? role) {
    switch (role) {
      case 'driver':
        return UserRole.driver;
      case 'rider':
        return UserRole.rider;
      case 'toda_admin':
      case 'todaAdmin':
        return UserRole.todaAdmin;
      case 'minc_admin':
      case 'mincAdmin':
        return UserRole.mincAdmin;
      default:
        return UserRole.none;
    }
  }

  String toDbString() {
    switch (this) {
      case UserRole.driver:
        return 'driver';
      case UserRole.rider:
        return 'rider';
      case UserRole.todaAdmin:
        return 'toda_admin';
      case UserRole.mincAdmin:
        return 'minc_admin';
      case UserRole.none:
        return 'none';
    }
  }
}

enum VerificationStatus { pending, approved, rejected, reUploadRequested }
