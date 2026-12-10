import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../../core/services/supabase_service.dart';
import '../../../core/theme/app_theme.dart';
import 'otp_verification_screen.dart';
import 'role_selection_screen.dart';

// shortcut: SMS OTP temporarily disabled during further testing; set to true to re-enable OtpVerificationScreen
const bool kEnableSmsOtp = false;

class PhoneInputScreen extends StatefulWidget {
  final bool initialIsRegisterMode;

  const PhoneInputScreen({
    super.key,
    this.initialIsRegisterMode = false,
  });

  @override
  State<PhoneInputScreen> createState() => _PhoneInputScreenState();
}

class _PhoneInputScreenState extends State<PhoneInputScreen> {
  final _formKey = GlobalKey<FormState>();
  final _phoneController = TextEditingController();
  late bool _isRegisterMode;
  bool _isCheckingAccount = false;

  @override
  void initState() {
    super.initState();
    _isRegisterMode = widget.initialIsRegisterMode;
  }

  @override
  void dispose() {
    _phoneController.dispose();
    super.dispose();
  }

  Future<void> _onContinue() async {
    if (!_formKey.currentState!.validate()) return;

    final fullPhoneNumber = '+63${_phoneController.text.trim()}';

    setState(() => _isCheckingAccount = true);
    final existingUser = await SupabaseService.findUserByPhone(fullPhoneNumber);
    if (!mounted) return;
    setState(() => _isCheckingAccount = false);

    if (_isRegisterMode) {
      if (existingUser != null) {
        final shouldLogin = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: const Text('Phone Number Already Registered'),
            content: Text(
              kEnableSmsOtp
                  ? 'An account for $fullPhoneNumber already exists in PasadaNorte. '
                      'Please log in with OTP to access your account or check your review status.'
                  : 'An account for $fullPhoneNumber already exists in PasadaNorte. '
                      'Please log in to access your account or check your review status.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              ElevatedButton(
                onPressed: () => Navigator.pop(ctx, true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.accentEmerald,
                  minimumSize: const Size(120, 44),
                ),
                child: const Text(kEnableSmsOtp ? 'Log In with OTP' : 'Log In'),
              ),
            ],
          ),
        );

        if (shouldLogin != true || !mounted) return;
        setState(() => _isRegisterMode = false);

        if (!kEnableSmsOtp) {
          await OtpVerificationScreen.completeLogin(
            context,
            phoneNumber: fullPhoneNumber,
            existingUser: existingUser,
          );
          return;
        }

        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (context) => OtpVerificationScreen(
              phoneNumber: fullPhoneNumber,
              existingUser: existingUser,
            ),
          ),
        );
        return;
      }

      if (!kEnableSmsOtp) {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (context) =>
                RoleSelectionScreen(phoneNumber: fullPhoneNumber),
          ),
        );
        return;
      }

      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (context) =>
              OtpVerificationScreen(phoneNumber: fullPhoneNumber),
        ),
      );
      return;
    }

    // Login Mode
    if (existingUser != null) {
      final roleStr = (existingUser['role'] as String?) ?? 'rider';
      if (roleStr == 'toda_admin' || roleStr == 'minc_admin') {
        if (mounted) {
          await showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              title: const Text('Web Admin Account'),
              content: const Text(
                'MINC and TODA administrator accounts sign in through the PasadaNorte Web Admin Portal.',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('OK'),
                ),
              ],
            ),
          );
        }
        return;
      }

      if (!kEnableSmsOtp) {
        await OtpVerificationScreen.completeLogin(
          context,
          phoneNumber: fullPhoneNumber,
          existingUser: existingUser,
        );
        return;
      }

      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (context) => OtpVerificationScreen(
            phoneNumber: fullPhoneNumber,
            existingUser: existingUser,
          ),
        ),
      );
      return;
    }

    final shouldRegister = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text('Account Not Found'),
        content: Text(
          'No PasadaNorte account was found for $fullPhoneNumber. '
          'Would you like to register as a Passenger or Driver?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: AppTheme.accentEmerald,
              minimumSize: const Size(120, 44),
            ),
            child: const Text('Register Now'),
          ),
        ],
      ),
    );

    if (shouldRegister != true || !mounted) return;
    setState(() => _isRegisterMode = true);

    if (!kEnableSmsOtp) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (context) =>
              RoleSelectionScreen(phoneNumber: fullPhoneNumber),
        ),
      );
      return;
    }

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) =>
            OtpVerificationScreen(phoneNumber: fullPhoneNumber),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        foregroundColor: AppTheme.primarySlate,
        elevation: 0,
        leading: Navigator.canPop(context)
            ? IconButton(
                tooltip: 'Back',
                icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
                onPressed: () => Navigator.pop(context),
              )
            : null,
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 12.0),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Modern Pill Toggle (Log In vs Register)
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Material(
                          color: !_isRegisterMode ? Colors.white : Colors.transparent,
                          borderRadius: BorderRadius.circular(12),
                          elevation: !_isRegisterMode ? 1 : 0,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () => setState(() => _isRegisterMode = false),
                            child: Container(
                              constraints: const BoxConstraints(minHeight: 48),
                              alignment: Alignment.center,
                              child: Text(
                                'Log In',
                                style: TextStyle(
                                  fontWeight: FontWeight.w800,
                                  color: !_isRegisterMode
                                      ? AppTheme.primarySlate
                                      : AppTheme.textSubtle,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      Expanded(
                        child: Material(
                          color: _isRegisterMode ? Colors.white : Colors.transparent,
                          borderRadius: BorderRadius.circular(12),
                          elevation: _isRegisterMode ? 1 : 0,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () => setState(() => _isRegisterMode = true),
                            child: Container(
                              constraints: const BoxConstraints(minHeight: 48),
                              alignment: Alignment.center,
                              child: Text(
                                'Create Account',
                                style: TextStyle(
                                  fontWeight: FontWeight.w800,
                                  color: _isRegisterMode
                                      ? AppTheme.primarySlate
                                      : AppTheme.textSubtle,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 28),

                Text(
                  _isRegisterMode ? 'Get moving with PasadaNorte' : 'Welcome back',
                  style: const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    color: AppTheme.primarySlate,
                    letterSpacing: -0.6,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  _isRegisterMode
                      ? 'Enter your mobile number. Next, you\'ll choose whether you are a Passenger or a Tricycle Driver.'
                      : 'Enter your registered Philippine mobile number to continue.',
                  style: TextStyle(color: Colors.grey.shade600, fontSize: 14, height: 1.4),
                ),

                const SizedBox(height: 24),

                // Uber / Grab Style Phone Field
                TextFormField(
                  controller: _phoneController,
                  keyboardType: TextInputType.phone,
                  style: const TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.5,
                  ),
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(10),
                  ],
                  decoration: InputDecoration(
                    hintText: '917 123 4567',
                    hintStyle: const TextStyle(color: AppTheme.textMuted, fontWeight: FontWeight.w500),
                    prefixIcon: Container(
                      margin: const EdgeInsets.only(left: 12, right: 10),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.phone_android_rounded, size: 18, color: AppTheme.accentEmerald),
                          SizedBox(width: 6),
                          Text(
                            '+63',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                              color: AppTheme.primarySlate,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  validator: (value) {
                    if (value == null || value.trim().isEmpty) {
                      return 'Please enter your mobile phone number';
                    }
                    if (!value.trim().startsWith('9')) {
                      return 'Philippine mobile numbers must start with 9';
                    }
                    if (value.trim().length != 10) {
                      return 'Enter a valid 10-digit mobile number';
                    }
                    return null;
                  },
                ),

                const SizedBox(height: 20),

                // Primary CTA Button
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: ElevatedButton(
                    onPressed: _isCheckingAccount ? null : _onContinue,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _isRegisterMode ? AppTheme.accentEmerald : AppTheme.primarySlate,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      elevation: 0,
                    ),
                    child: _isCheckingAccount
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5),
                          )
                        : Text(
                            kEnableSmsOtp && _isRegisterMode
                                ? 'Send Verification Code'
                                : 'Continue',
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                  ),
                ),

                const SizedBox(height: 12),

                // Bottom Mode Switcher
                Center(
                  child: TextButton(
                    onPressed: () {
                      setState(() {
                        _isRegisterMode = !_isRegisterMode;
                      });
                    },
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    child: RichText(
                      text: TextSpan(
                        style: TextStyle(
                          fontSize: 14,
                          color: Colors.grey.shade700,
                                    ),
                        children: [
                          TextSpan(
                            text: _isRegisterMode
                                ? 'Already have an account? '
                                : "Don't have an account? ",
                          ),
                          TextSpan(
                            text: _isRegisterMode ? 'Log In' : 'Create Account',
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              color: AppTheme.accentEmerald,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 24),
              ],
            ),
          ),
        ),
          ),
        ),
      ),
    );
  }
}
