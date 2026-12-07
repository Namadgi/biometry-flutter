import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:io';

import 'package:biometry/biometry.dart';
import 'package:biometry/biometry_scanner_widget.dart';
import 'package:flutter/material.dart';

/// How a result is presented in the results panel.
enum ResultStatus { success, warning, failure }

// theme constants
class AppTheme {
  static const primaryColor = Color(0xFF1A2132);
  static const accentColor = Color.fromARGB(255, 105, 124, 164);
  static const successColor = Color(0xFF4CAF50);
  static const errorColor = Color(0xFFEF5350);
  static const warningColor = Color(0xFFFBBF24);
  static const textColorSecondary = Color(0xFF6B7280);
  static const textColorDisabled = Color(0xFFB0BEC5);

  static final containerDecoration = BoxDecoration(
    color: primaryColor,
    borderRadius: BorderRadius.circular(12),
    boxShadow: [
      BoxShadow(
        color: Colors.black.withValues(alpha: 0.2),
        blurRadius: 4,
        offset: Offset(0, 2),
      ),
    ],
  );
}

void main() {
  runApp(const BiometryApp());
}

class BiometryApp extends StatelessWidget {
  const BiometryApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: const BiometryHomePage(),
    );
  }
}

class BiometryHomePage extends StatefulWidget {
  const BiometryHomePage({super.key});

  @override
  BiometryHomePageState createState() => BiometryHomePageState();
}

class BiometryHomePageState extends State<BiometryHomePage>
    with SingleTickerProviderStateMixin {
  final _formKey = GlobalKey<FormState>();
  final TextEditingController _tokenController = TextEditingController();
  final TextEditingController _fullNameController = TextEditingController();
  final TextEditingController _userIdController = TextEditingController();

  File? _capturedVideo;
  String _result = '';
  ResultStatus _resultStatus = ResultStatus.failure;
  bool _isProcessing = false;
  Biometry? _biometry;
  bool _isBiometryInitialized = false;
  late AnimationController _animationController;
  bool _showResultsPanel = false;
  bool _obscureToken = true;
  // TODO: Recorded locally only. Enrollment checks an authorization/storage
  // consent that the SDK can't currently record; send this agreement to the
  // API once the backend/SDK adds a consent call for it.
  bool _hasAgreedToConsent = false;

  @override
  void initState() {
    super.initState();
    _animationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 300),
    );
  }

  @override
  void dispose() {
    _tokenController.dispose();
    _fullNameController.dispose();
    _userIdController.dispose();
    _animationController.dispose();
    super.dispose();
  }

  Future<void> _initializeBiometry() async {
    final token = _tokenController.text.trim();
    if (token.isEmpty) {
      _showSnackBar('Please enter a valid token.');
      return;
    }
    final fullName = _fullNameController.text.trim();
    if (fullName.isEmpty) {
      _showSnackBar('Please enter your full name.');
      return;
    }
    final userId = _userIdController.text.trim();
    if (userId.isEmpty) {
      _showSnackBar('Please enter a user ID.');
      return;
    }
    try {
      _biometry = await Biometry.initialize(
        token: token,
        userId: userId,
        fullName: fullName,
      );
      setState(() {
        _isBiometryInitialized = true;
        _hasAgreedToConsent = false;
      });

      _showSnackBar('Biometry initialized successfully');
    } catch (e) {
      _showSnackBar('Failed to initialize Biometry: $e');
    }
  }

  // method to handle biometric operations
  Future<void> _executeBiometricOperation({
    required Future<dynamic> Function() operationCallback,
    required String successMessage,
    required String errorMessage,
    bool requireVideo = false,
  }) async {
    if (!_formKey.currentState!.validate()) {
      _showSnackBar('Please provide all required information.');
      return;
    }
    if (_biometry == null || !_isBiometryInitialized) {
      _showSnackBar('Biometry is not initialized.');
      return;
    }
    if (requireVideo && _capturedVideo == null) {
      _showSnackBar('Please scan a person first.');
      return;
    }
    setState(() {
      _isProcessing = true;
      _result = '';
      _animationController.forward();
    });
    try {
      // The SDK throws on any non-2xx status, so a returned response only
      // means the request went through. When the body carries a `decision`
      // (e.g. endSession), that decision is the actual outcome.
      final response = await operationCallback();
      final decision = _decisionOf(response.body);
      if (decision == null) {
        _setResult('$successMessage\n${_formatBody(response.body)}',
            status: ResultStatus.success);
      } else {
        final reasons = decision.reasons.map((r) => '• $r').join('\n');
        _setResult(
          '$successMessage — decision: ${decision.status.toUpperCase()}'
          '${reasons.isEmpty ? '' : '\n$reasons'}'
          '\n\n${_formatBody(response.body)}',
          status: _statusForDecision(decision.status),
        );
      }
    } on BiometryApiException catch (e) {
      _setResult('$errorMessage (HTTP ${e.statusCode})\n${_formatBody(e.body)}',
          status: ResultStatus.failure);
    } on BiometryException catch (e) {
      _setResult('$errorMessage: ${e.message}', status: ResultStatus.failure);
    } on SocketException catch (e) {
      _setResult('Network error: ${e.message}', status: ResultStatus.failure);
    } on HttpException catch (e) {
      _setResult('Network error: ${e.message}', status: ResultStatus.failure);
    } on FormatException catch (e) {
      _setResult('Invalid response format: ${e.message}',
          status: ResultStatus.failure);
    } catch (e) {
      _setResult('Unexpected error: $e', status: ResultStatus.failure);
    } finally {
      setState(() {
        _isProcessing = false;
        _animationController.reverse();
      });
    }
  }

  void _setResult(String text, {required ResultStatus status}) {
    setState(() {
      _result = text;
      _resultStatus = status;
      _showResultsPanel = true;
    });
  }

  /// Reads the `decision` object (at the top level or under `data`) from a
  /// response body, or returns null if there is none.
  static ({String status, List<String> reasons})? _decisionOf(String body) {
    try {
      final json = jsonDecode(body);
      if (json is! Map) return null;
      final data = json['data'];
      final decision =
          json['decision'] ?? (data is Map ? data['decision'] : null);
      if (decision is! Map || decision['status'] is! String) return null;
      final reasons = decision['reasons'];
      return (
        status: decision['status'] as String,
        reasons: reasons is List ? reasons.map((r) => '$r').toList() : [],
      );
    } on FormatException {
      return null;
    }
  }

  /// Approved decisions are a success and rejections a failure. Anything
  /// else — `refer` or an unrecognised status — needs review.
  static ResultStatus _statusForDecision(String status) {
    switch (status.toLowerCase()) {
      case 'approve':
      case 'approved':
      case 'accept':
      case 'accepted':
      case 'pass':
      case 'passed':
        return ResultStatus.success;
      case 'reject':
      case 'rejected':
      case 'decline':
      case 'declined':
      case 'deny':
      case 'denied':
      case 'fail':
      case 'failed':
        return ResultStatus.failure;
      default:
        return ResultStatus.warning;
    }
  }

  Color get _resultColor => switch (_resultStatus) {
        ResultStatus.success => AppTheme.successColor,
        ResultStatus.warning => AppTheme.warningColor,
        ResultStatus.failure => AppTheme.errorColor,
      };

  IconData get _resultIcon => switch (_resultStatus) {
        ResultStatus.success => Icons.check_circle,
        ResultStatus.warning => Icons.help,
        ResultStatus.failure => Icons.error,
      };

  /// Pretty-prints a JSON response body, replacing very long strings (such
  /// as the base64 `portrait_photo` from docAuth) with a short placeholder.
  static String _formatBody(String body) {
    if (body.trim().isEmpty) return '';
    try {
      return const JsonEncoder.withIndent('  ')
          .convert(_shortenLongStrings(jsonDecode(body)));
    } on FormatException {
      return body;
    }
  }

  static Object? _shortenLongStrings(Object? value) {
    if (value is Map) {
      return value.map((k, v) => MapEntry(k, _shortenLongStrings(v)));
    }
    if (value is List) return value.map(_shortenLongStrings).toList();
    if (value is String && value.length > 200) {
      return '<${value.length} characters omitted>';
    }
    return value;
  }

  Future<void> _endSession() async {
    await _executeBiometricOperation(
      operationCallback: () => _biometry!.endSession(),
      successMessage: 'Session ended',
      errorMessage: 'Failed to end session',
    );
    // endSession() already deletes captures in the temp directory; delete
    // the video here too in case it was stored elsewhere.
    if (_capturedVideo != null) {
      if (await _capturedVideo!.exists()) {
        await _capturedVideo!.delete();
      }
      setState(() {
        _capturedVideo = null;
      });
    }
  }

  Future<void> _livenessCheck() async {
    await _executeBiometricOperation(
      operationCallback: () => _biometry!.livenessCheck(video: _capturedVideo!),
      successMessage: 'Liveness check completed',
      errorMessage: 'Failed to check liveness',
      requireVideo: true,
    );
  }

  Future<void> _faceVerify() async {
    await _executeBiometricOperation(
      operationCallback: () => _biometry!.faceVerify(video: _capturedVideo!),
      successMessage: 'Face verification completed',
      errorMessage: 'Failed to verify face',
      requireVideo: true,
    );
  }

  Future<void> _voiceVerify() async {
    await _executeBiometricOperation(
      operationCallback: () => _biometry!.voiceVerify(video: _capturedVideo!),
      successMessage: 'Voice verification completed',
      errorMessage: 'Failed to verify voice',
      requireVideo: true,
    );
  }

  Future<void> _deepfakeCheck() async {
    await _executeBiometricOperation(
      operationCallback: () => _biometry!.deepfakeCheck(video: _capturedVideo!),
      successMessage: 'Deepfake check submitted',
      errorMessage: 'Failed to submit deepfake check',
      requireVideo: true,
    );
  }

  Future<void> _processDocAuth() async {
    await _executeBiometricOperation(
      operationCallback: () => _biometry!.docAuth(),
      successMessage: 'Document check completed',
      errorMessage: 'Failed to authenticate document',
    );
  }

  Future<void> _faceMatch() async {
    await _executeBiometricOperation(
      operationCallback: () => _biometry!.faceMatch(),
      successMessage: 'Face match completed',
      errorMessage: 'Failed to match face',
    );
  }

  Future<void> _enrollVoice() async {
    await _executeBiometricOperation(
      operationCallback: () =>
          _biometry!.enrolVoice(videoFile: _capturedVideo!),
      successMessage: 'Voice enrolled',
      errorMessage: 'Failed to enroll voice',
      requireVideo: true,
    );
  }

  Future<void> _enrollFace() async {
    await _executeBiometricOperation(
      operationCallback: () => _biometry!.enrolFace(),
      successMessage: 'Face enrolled',
      errorMessage: 'Failed to enroll face',
    );
  }

  Future<void> _scanPerson() async {
    if (!_formKey.currentState!.validate()) {
      _showSnackBar('Please provide all required information.');
      return;
    }
    if (_biometry == null || !_isBiometryInitialized) {
      _showSnackBar('Biometry is not initialized.');
      return;
    }
    final phrase = _biometry!.phraseAsIntList;
    final captured = await showModalBottomSheet<File?>(
      backgroundColor: AppTheme.primaryColor,
      context: context,
      isScrollControlled: true,
      builder: (context) {
        return Column(
          children: [
            const Spacer(),
            Text(
              "Please Speak Only The Following Numbers",
              style: TextStyle(
                color: AppTheme.textColorSecondary,
                fontWeight: FontWeight.normal,
              ),
              semanticsLabel: 'Instruction to speak the displayed numbers',
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                const Spacer(),
                Icon(Icons.spatial_audio_off_rounded,
                    color: AppTheme.accentColor),
                const SizedBox(width: 10),
                Text(
                  phrase,
                  style: TextStyle(
                    color: AppTheme.accentColor,
                    fontWeight: FontWeight.bold,
                  ),
                  semanticsLabel: 'Numbers to speak: $phrase',
                ),
                const Spacer(),
              ],
            ),
            const SizedBox(height: 20),
            SizedBox(
              child: BiometryScannerWidget(
                phrase: phrase,
                onCapture: (capturedVideo) {
                  dev.log('Captured video: ${capturedVideo.path}');
                  Navigator.pop(context, capturedVideo);
                },
              ),
            ),
            const SizedBox(height: 20),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(
                'Cancel',
                style: TextStyle(color: AppTheme.errorColor, fontSize: 16),
                semanticsLabel: 'Cancel scanning',
              ),
            ),
            const Spacer(),
          ],
        );
      },
    );
    if (captured != null) {
      setState(() {
        _capturedVideo = captured;
        _showResultsPanel = true;
      });
      _showSnackBar('Person scanned successfully!');
    } else {
      _showSnackBar('Person scanning cancelled or failed.');
    }
  }

  void _showSnackBar(String message) {
    final isSuccess = message.contains('successfully');

    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            message,
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w600,
            ),
            semanticsLabel: message,
          ),
          duration: const Duration(seconds: 3),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          backgroundColor:
              isSuccess ? AppTheme.successColor : AppTheme.errorColor,
        ),
      );
  }

  Widget _buildActionButton({
    required String label,
    required VoidCallback? onPressed,
    IconData? icon,
    String? tooltip,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Tooltip(
        message: tooltip ?? '',
        child: ElevatedButton.icon(
          onPressed: onPressed,
          icon: icon != null
              ? Icon(icon,
                  size: 20,
                  color: onPressed != null
                      ? Colors.white
                      : AppTheme.textColorDisabled)
              : const SizedBox.shrink(),
          label: Text(
            label,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color:
                  onPressed != null ? Colors.white : AppTheme.textColorDisabled,
            ),
          ),
          style: ElevatedButton.styleFrom(
            minimumSize: const Size(double.infinity, 50),
            backgroundColor: onPressed != null
                ? AppTheme.accentColor
                : AppTheme.textColorSecondary,
            padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 24),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            elevation: 2,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Biometric Authentication'),
        backgroundColor: AppTheme.primaryColor,
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            icon: Icon(
              Icons.info,
              color: _showResultsPanel ? AppTheme.successColor : Colors.white,
            ),
            tooltip: _showResultsPanel ? 'Hide Results' : 'Show Results',
            onPressed: () {
              setState(() {
                _showResultsPanel = !_showResultsPanel;
              });
            },
          ),
        ],
      ),
      backgroundColor: AppTheme.primaryColor,
      body: Stack(
        children: [
          SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      decoration: AppTheme.containerDecoration,
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Initialize Session',
                            style: TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                              fontSize: 20,
                            ),
                            semanticsLabel: 'Initialize Session Section',
                          ),
                          const SizedBox(height: 16),
                          TextFormField(
                            controller: _tokenController,
                            obscureText: _obscureToken,
                            enableSuggestions: false,
                            autocorrect: false,
                            decoration: InputDecoration(
                              labelText: 'Token',
                              labelStyle:
                                  TextStyle(color: AppTheme.textColorSecondary),
                              prefixIcon: Icon(Icons.vpn_key,
                                  color: AppTheme.accentColor),
                              suffixIcon: IconButton(
                                icon: Icon(
                                  _obscureToken
                                      ? Icons.visibility
                                      : Icons.visibility_off,
                                  color: AppTheme.textColorSecondary,
                                ),
                                tooltip:
                                    _obscureToken ? 'Show token' : 'Hide token',
                                onPressed: () => setState(
                                    () => _obscureToken = !_obscureToken),
                              ),
                              filled: true,
                              fillColor: const Color(0xFF1F2937),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                                borderSide: BorderSide.none,
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 12),
                            ),
                            style: const TextStyle(color: Colors.white),
                            validator: (value) {
                              if (value == null || value.trim().isEmpty) {
                                return 'Please enter your token';
                              }
                              return null;
                            },
                            textInputAction: TextInputAction.next,
                          ),
                          const SizedBox(height: 12),
                          TextFormField(
                            controller: _fullNameController,
                            decoration: InputDecoration(
                              labelText: 'Full Name',
                              labelStyle:
                                  TextStyle(color: AppTheme.textColorSecondary),
                              prefixIcon: Icon(Icons.person,
                                  color: AppTheme.accentColor),
                              filled: true,
                              fillColor: const Color(0xFF1F2937),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                                borderSide: BorderSide.none,
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 12),
                            ),
                            style: const TextStyle(color: Colors.white),
                            validator: (value) {
                              if (value == null || value.trim().isEmpty) {
                                return 'Please enter your full name';
                              }
                              return null;
                            },
                            textInputAction: TextInputAction.next,
                          ),
                          const SizedBox(height: 12),
                          TextFormField(
                            controller: _userIdController,
                            decoration: InputDecoration(
                              labelText: 'User ID',
                              labelStyle:
                                  TextStyle(color: AppTheme.textColorSecondary),
                              prefixIcon: Icon(Icons.badge,
                                  color: AppTheme.accentColor),
                              filled: true,
                              fillColor: const Color(0xFF1F2937),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                                borderSide: BorderSide.none,
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 12),
                            ),
                            style: const TextStyle(color: Colors.white),
                            validator: (value) {
                              if (value == null || value.trim().isEmpty) {
                                return 'Please enter a user ID';
                              }
                              return null;
                            },
                            textInputAction: TextInputAction.done,
                          ),
                          const SizedBox(height: 16),
                          _buildActionButton(
                            label: 'Initialize Biometry',
                            onPressed: _initializeBiometry,
                            icon: Icons.start,
                            tooltip: 'Start the biometric session',
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 20),
                    if (_isBiometryInitialized) ...[
                      Container(
                        decoration: AppTheme.containerDecoration,
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Consent',
                              style: TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 20,
                              ),
                              semanticsLabel: 'Consent Section',
                            ),
                            const SizedBox(height: 8),
                            const Text(
                              'I agree to the processing of my biometric data '
                              'for identity verification.',
                              style: TextStyle(
                                color: Color(0xFF9CA3AF),
                                fontSize: 14,
                              ),
                            ),
                            const SizedBox(height: 12),
                            _buildActionButton(
                              label: _hasAgreedToConsent ? 'Agreed' : 'I Agree',
                              icon: Icons.check_circle,
                              onPressed: _hasAgreedToConsent
                                  ? null
                                  : () => setState(
                                      () => _hasAgreedToConsent = true),
                              tooltip: 'Agree to biometric data processing',
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 20),
                      Container(
                        decoration: AppTheme.containerDecoration,
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Biometric Actions',
                              style: TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 20,
                              ),
                              semanticsLabel: 'Biometric Actions Section',
                            ),
                            const SizedBox(height: 16),
                            _buildActionButton(
                              label: 'Scan Person',
                              onPressed: _scanPerson,
                              icon: Icons.camera_alt,
                              tooltip: 'Capture biometric video',
                            ),
                            if (_biometry?.phraseAsIntList != null) ...[
                              const SizedBox(height: 12),
                              Row(
                                children: [
                                  Icon(Icons.format_quote,
                                      color: AppTheme.accentColor),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      'Phrase: ${_biometry!.phraseAsIntList}',
                                      style: const TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold,
                                        color:
                                            Color.fromARGB(255, 119, 144, 199),
                                      ),
                                      semanticsLabel:
                                          'Phrase: ${_biometry!.phraseAsIntList}',
                                    ),
                                  ),
                                ],
                              ),
                            ],
                            const SizedBox(height: 16),
                            _buildActionButton(
                              label: 'Liveness Check',
                              onPressed: _capturedVideo != null
                                  ? _livenessCheck
                                  : null,
                              icon: Icons.videocam,
                              tooltip:
                                  'Check face liveness and anti-spoofing on the captured video',
                            ),
                            _buildActionButton(
                              label: 'Verify Face (video)',
                              onPressed:
                                  _capturedVideo != null ? _faceVerify : null,
                              icon: Icons.face_retouching_natural,
                              tooltip:
                                  'Verify the face in the captured video against the enrolled template',
                            ),
                            _buildActionButton(
                              label: 'Verify Voice',
                              onPressed:
                                  _capturedVideo != null ? _voiceVerify : null,
                              icon: Icons.record_voice_over,
                              tooltip:
                                  'Verify the speaker in the captured video against the enrolled template',
                            ),
                            _buildActionButton(
                              label: 'Deepfake Check',
                              onPressed: _capturedVideo != null
                                  ? _deepfakeCheck
                                  : null,
                              icon: Icons.security,
                              tooltip:
                                  'Submit the captured video for asynchronous deepfake analysis',
                            ),
                            _buildActionButton(
                              label: 'Document Auth',
                              onPressed: _processDocAuth,
                              icon: Icons.document_scanner,
                              tooltip: 'Scan document for authentication',
                            ),
                            _buildActionButton(
                              label: 'Enroll Face',
                              onPressed:
                                  _hasAgreedToConsent ? _enrollFace : null,
                              icon: Icons.face,
                              tooltip: _hasAgreedToConsent
                                  ? 'Enroll facial biometrics'
                                  : 'Agree to the consent above to enroll',
                            ),
                            _buildActionButton(
                              label: 'Enroll Voice',
                              onPressed:
                                  _hasAgreedToConsent && _capturedVideo != null
                                      ? _enrollVoice
                                      : null,
                              icon: Icons.mic,
                              tooltip: _hasAgreedToConsent
                                  ? 'Enroll voice biometrics'
                                  : 'Agree to the consent above to enroll',
                            ),
                            _buildActionButton(
                              label: 'Face Match',
                              onPressed: _faceMatch,
                              icon: Icons.compare,
                              tooltip: 'Match face against document',
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 20),
                      Container(
                        decoration: AppTheme.containerDecoration,
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Session Management',
                              style: TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 20,
                              ),
                              semanticsLabel: 'Session Management Section',
                            ),
                            const SizedBox(height: 16),
                            _buildActionButton(
                              label: 'End Session',
                              icon: Icons.stop,
                              onPressed: _endSession,
                              tooltip: 'End the biometric session',
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          if (_showResultsPanel &&
              (_capturedVideo != null ||
                  _biometry?.faceImagePath != null ||
                  _result.isNotEmpty))
            Positioned(
              bottom: 20,
              left: 20,
              right: 20,
              child: Container(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(context).size.height * 0.6,
                  minHeight: 100,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFF2A3447),
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.2),
                      blurRadius: 4,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text(
                            'Results',
                            style: TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                              fontSize: 20,
                            ),
                            semanticsLabel: 'Results Panel',
                          ),
                          IconButton(
                            icon: const Icon(Icons.close, color: Colors.white),
                            onPressed: () {
                              setState(() {
                                _showResultsPanel = false;
                              });
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      if (_capturedVideo != null)
                        ListTile(
                          leading: Icon(Icons.video_file,
                              color: AppTheme.accentColor),
                          title: Text(
                            'Video: ${_capturedVideo!.path.split('/').last}',
                            style: const TextStyle(
                                fontSize: 16, color: Colors.white),
                            semanticsLabel:
                                'Captured video: ${_capturedVideo!.path.split('/').last}',
                          ),
                        ),
                      if (_biometry?.faceImagePath?.isNotEmpty ?? false)
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Captured Face:',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                              semanticsLabel: 'Captured Face Image',
                            ),
                            const SizedBox(height: 8),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: Image.file(
                                File(_biometry!.faceImagePath!),
                                height: 150,
                                width: double.infinity,
                                fit: BoxFit.cover,
                                semanticLabel: 'Captured face image',
                              ),
                            ),
                          ],
                        ),
                      if (_result.isNotEmpty)
                        ListTile(
                          leading: Icon(_resultIcon, color: _resultColor),
                          title: Text(
                            _result,
                            style: TextStyle(
                              fontSize: 16,
                              color: _resultColor,
                            ),
                            semanticsLabel: _result,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          if (_isProcessing)
            FadeTransition(
              opacity: _animationController,
              child: Center(
                child: CircularProgressIndicator(
                  valueColor: AlwaysStoppedAnimation<Color>(
                      const Color.fromARGB(255, 255, 255, 255)),
                  semanticsLabel: 'Processing',
                ),
              ),
            ),
        ],
      ),
    );
  }
}
