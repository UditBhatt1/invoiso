import 'package:flutter/material.dart';
import 'package:invoiso/backup/android_backup_schedule.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:invoiso/database/company_registry_service.dart';
import 'package:invoiso/database/database_helper.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/company_profile.dart';
import 'package:invoiso/screens/auth/login_screen.dart';
import 'package:invoiso/utils/company_switch_navigation.dart';
import 'package:invoiso/utils/window_title.dart';

class SplashScreen extends ConsumerStatefulWidget {
  const SplashScreen({super.key});

  @override
  ConsumerState<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends ConsumerState<SplashScreen> {
  bool _loading = false;
  String? _error;
  List<CompanyProfile> _companies = [];

  @override
  void initState() {
    super.initState();
    _initializeApp();
  }

  Future<void> _initializeApp({String? recoveredId}) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
      _companies = [];
    });
    try {
      await DatabaseHelper().close();
      if (recoveredId != null) {
        await CompanyRegistryService.selectRecoveryCompany(recoveredId);
      }
      await CompanyRegistryService.ensureDefaultCompanyRegistered();
      DatabaseHelper().setActiveFileNameBeforeFirstOpen(
        await CompanyRegistryService.getActiveCompanyDbFileName(),
        allowCreate: false,
      );
      await DatabaseHelper().database;
      if (!mounted) return;
      await reloadCompanySettings(ref);
      await refreshWindowTitle();
      if (!mounted) return;
      AndroidBackupSchedule.instance.start();
      Navigator.pushReplacement(
          context,
          MaterialPageRoute(
              builder: (_) =>
                  LoginScreen(restoreSession: recoveredId == null)));
    } catch (error) {
      List<CompanyProfile> candidates = [];
      try {
        candidates = await CompanyRegistryService.recoveryCandidates();
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _loading = false;
        _companies = candidates;
        _error = error is CompanySelectionRequired
            ? 'Choose the existing company you want to open.'
            : 'Invoiso could not open the company database. Check available storage and try again. The original files were kept.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      body: SafeArea(
        child: _loading
            ? Center(
                child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 16,
                children: [
                  Text(l10n.splashInitializingMessage),
                  const CircularProgressIndicator()
                ],
              ))
            : ListView(
                padding: const EdgeInsets.all(24),
                children: [
                  Text(_error ?? l10n.splashInitializingMessage),
                  if (_companies.isNotEmpty)
                    for (final company in _companies)
                      ListTile(
                        title: Text(company.name),
                        subtitle: Text(company.dbFileName),
                        onTap: () => _initializeApp(recoveredId: company.id),
                      ),
                  if (_companies.isEmpty)
                    const Text(
                        'Keep your existing files and backups. If retrying fails, contact support before clearing app storage.'),
                  TextButton(
                      onPressed: _initializeApp, child: Text(l10n.actionRetry)),
                ],
              ),
      ),
    );
  }
}
