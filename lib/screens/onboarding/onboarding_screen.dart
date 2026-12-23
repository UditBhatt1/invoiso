import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as img;
import 'package:invoiso/common/common.dart';
import 'package:invoiso/services/backend_services.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/company_info.dart';
import 'package:invoiso/models/user.dart';
import 'package:invoiso/providers/purchase_bills_settings_provider.dart';
import 'package:invoiso/providers/repositories.dart';
import 'package:invoiso/screens/dashboard_screen.dart';
import 'package:invoiso/screens/onboarding/onboarding_step_appearance.dart';
import 'package:invoiso/screens/onboarding/onboarding_step_company.dart';
import 'package:invoiso/screens/onboarding/onboarding_step_done.dart';
import 'package:invoiso/screens/onboarding/onboarding_step_invoice.dart';
import 'package:invoiso/screens/onboarding/onboarding_step_purchase_bills.dart';
import 'package:invoiso/utils/formatters.dart';

/// One-time, skippable first-login setup wizard. Each step persists its own
/// fields immediately on "Next" so progress survives even if the app is
/// closed before the wizard is finished; "Skip" advances without saving
/// that step's fields, leaving existing defaults in place.
class OnboardingScreen extends ConsumerStatefulWidget {
  final User user;

  const OnboardingScreen(this.user, {super.key});

  @override
  ConsumerState<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends ConsumerState<OnboardingScreen> {
  static const _stepCount = 5;
  // Keeps form fields readable instead of stretching edge-to-edge on
  // desktop/tablet windows; has no effect once the window is narrower
  // than this (mobile just fills the available width as before).
  static const _maxContentWidth = 640.0;

  int _currentStep = 0;
  bool _isBusy = false;

  // Step 1 — Company
  final _nameController = TextEditingController();
  String _selectedCountry = 'India';
  File? _logoFile;
  String? _base64Logo;
  CompanyInfo? _existingCompanyInfo;

  // Step 2 — Invoice
  String _selectedCurrencyCode = 'INR';
  DateFormatOption _selectedDateFormat = DateFormatOption.ddmmyyyy;
  final _startingNumberController = TextEditingController(text: '1');
  bool _leadingZeros = true;
  final _taxRateController = TextEditingController(text: '18');

  // Step 3 — Purchase Bills & Suppliers
  bool _enablePurchaseBillsAndSuppliers = false;

  // Step 4 — Appearance
  PageSize _pageSize = PageSize.a4;
  InvoiceTemplate _template = InvoiceTemplate.classic;

  @override
  void initState() {
    super.initState();
    _loadExisting();
  }

  Future<void> _loadExisting() async {
    final companyRepo = ref.read(companyInfoRepositoryProvider);
    final settingsRepo = ref.read(settingsRepositoryProvider);

    final results = await Future.wait([
      companyRepo.getCompanyInfo(),
      settingsRepo.getCompanyLogo(),
      settingsRepo.getCurrency(),
      settingsRepo.getDateFormat(),
      settingsRepo.getSetting(SettingKey.invoiceStartingNumber),
      settingsRepo.getSetting(SettingKey.invoiceLeadingZeros),
      settingsRepo.getSetting(SettingKey.defaultTaxRate),
      settingsRepo.getPageSize(),
      settingsRepo.getInvoiceTemplate(),
      settingsRepo.getSetting(SettingKey.enablePurchaseBillsAndSuppliers),
    ]);

    if (!mounted) return;
    final info = results[0] as CompanyInfo?;
    setState(() {
      _existingCompanyInfo = info;
      if (info != null) {
        _nameController.text = info.name;
        _selectedCountry = info.country.isEmpty ? 'India' : info.country;
      }
      final base64Logo = results[1] as String?;
      if (base64Logo != null && base64Logo.isNotEmpty) _base64Logo = base64Logo;
      _selectedCurrencyCode = (results[2] as CurrencyOption).code;
      _selectedDateFormat = results[3] as DateFormatOption;
      _startingNumberController.text = (results[4] as String?) ?? '1';
      _leadingZeros = (results[5] as String?) != 'false';
      _taxRateController.text = (results[6] as String?) ?? '18';
      _pageSize = results[7] as PageSize;
      _template = results[8] as InvoiceTemplate;
      _enablePurchaseBillsAndSuppliers = (results[9] as String?) == 'true';
    });
  }

  @override
  void dispose() {
    _nameController.dispose();
    _startingNumberController.dispose();
    _taxRateController.dispose();
    super.dispose();
  }

  Future<void> _pickLogo() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['png', 'jpg', 'jpeg'],
    );
    if (result == null || result.files.single.path == null) return;

    final file = File(result.files.single.path!);
    final bytes = await file.readAsBytes();
    if (bytes.length > 2 * 1024 * 1024) return;

    final decodedImage = img.decodeImage(bytes);
    if (decodedImage == null) return;
    if (!mounted || decodedImage.width > 1080 || decodedImage.height > 1080) {
      return;
    }

    setState(() {
      _logoFile = file;
      _base64Logo = base64Encode(bytes);
    });
  }

  Future<void> _saveCompanyStep() async {
    final companyRepo = ref.read(companyInfoRepositoryProvider);
    final settingsRepo = ref.read(settingsRepositoryProvider);
    final info = _existingCompanyInfo;
    final newInfo = CompanyInfo(
      id: info?.id,
      name: _nameController.text,
      address: info?.address ?? '',
      phone: info?.phone ?? '',
      email: info?.email ?? '',
      website: info?.website ?? '',
      gstin: info?.gstin ?? '',
      panNumber: info?.panNumber ?? '',
      fssaiCode: info?.fssaiCode ?? '',
      country: _selectedCountry,
    );
    await Future.wait([
      info == null
          ? companyRepo.insertCompanyInfo(newInfo)
          : companyRepo.updateCompanyInfo(newInfo),
      if (_base64Logo != null) settingsRepo.setCompanyLogo(_base64Logo!),
    ]);
    // Keep the registry label in sync, as Company Info does — it's what the
    // company pickers show while this company isn't the active one.
    final activeCompanyId =
        await BackendServices.companyRegistry.getActiveCompanyId();
    if (activeCompanyId != null) {
      await BackendServices.companyRegistry
          .renameCompany(activeCompanyId, newInfo.name);
    }
    _existingCompanyInfo = newInfo;
  }

  Future<void> _saveInvoiceStep() async {
    final settingsRepo = ref.read(settingsRepositoryProvider);
    final taxRate = double.tryParse(_taxRateController.text.trim()) ?? 18.0;
    // New setups get grouped amounts (lakh for INR); a choice already made
    // in Invoice Settings is kept. Existing installs stay ungrouped.
    final hasSeparator =
        await settingsRepo.getSetting(SettingKey.amountSeparator) != null;
    await Future.wait([
      settingsRepo.setCurrency(_selectedCurrencyCode),
      settingsRepo.setDateFormat(_selectedDateFormat),
      if (!hasSeparator)
        settingsRepo.setAmountSeparator(
            AmountSeparatorExtension.defaultFor(_selectedCurrencyCode)),
      settingsRepo.setSetting(
          SettingKey.invoiceStartingNumber,
          (int.tryParse(_startingNumberController.text.trim()) ?? 1)
              .clamp(1, 99999999)
              .toString()),
      settingsRepo.setSetting(
          SettingKey.invoiceLeadingZeros, _leadingZeros.toString()),
      settingsRepo.setSetting(SettingKey.defaultTaxRate,
          AppFormatters.formatTaxRate(taxRate.clamp(0, 100))),
    ]);
  }

  Future<void> _savePurchaseBillsStep() async {
    final settingsRepo = ref.read(settingsRepositoryProvider);
    await settingsRepo.setSetting(SettingKey.enablePurchaseBillsAndSuppliers,
        _enablePurchaseBillsAndSuppliers.toString());
    ref.read(enablePurchaseBillsAndSuppliersProvider.notifier).state =
        _enablePurchaseBillsAndSuppliers;
  }

  Future<void> _saveAppearanceStep() async {
    final settingsRepo = ref.read(settingsRepositoryProvider);
    await Future.wait([
      settingsRepo.setPageSize(_pageSize),
      settingsRepo.setInvoiceTemplate(_template),
    ]);
  }

  void _goToPage(int index) {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _currentStep = index);
  }

  Future<void> _handleNext() async {
    if (_isBusy) return;
    setState(() => _isBusy = true);
    try {
      switch (_currentStep) {
        case 0:
          await _saveCompanyStep();
        case 1:
          await _saveInvoiceStep();
        case 2:
          await _savePurchaseBillsStep();
        case 3:
          await _saveAppearanceStep();
      }
      if (!mounted) return;
      _goToPage(_currentStep + 1);
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  void _handleSkip() => _goToPage(_currentStep + 1);

  void _handleBack() => _goToPage(_currentStep - 1);

  Future<void> _finish() async {
    if (_isBusy) return;
    setState(() => _isBusy = true);
    await ref
        .read(settingsRepositoryProvider)
        .setSetting(SettingKey.onboardingCompleted, 'true');
    if (!mounted) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (context) => DashboardScreen(widget.user)),
    );
  }

  ({IconData icon, String title, String subtitle}) _headerFor(
      AppLocalizations l10n, int step) {
    return switch (step) {
      0 => (
          icon: Icons.business_rounded,
          title: l10n.onboardingStepCompanyTitle,
          subtitle: l10n.onboardingStepCompanySubtitle
        ),
      1 => (
          icon: Icons.receipt_long_rounded,
          title: l10n.onboardingStepInvoiceTitle,
          subtitle: l10n.onboardingStepInvoiceSubtitle
        ),
      2 => (
          icon: Icons.local_shipping_rounded,
          title: l10n.onboardingStepPurchaseBillsTitle,
          subtitle: l10n.onboardingStepPurchaseBillsSubtitle
        ),
      _ => (
          icon: Icons.palette_rounded,
          title: l10n.onboardingStepAppearanceTitle,
          subtitle: l10n.onboardingStepAppearanceSubtitle
        ),
    };
  }

  Widget _stepBody() => switch (_currentStep) {
        0 => OnboardingStepCompany(
            nameController: _nameController,
            selectedCountry: _selectedCountry,
            onCountryChanged: (country) =>
                setState(() => _selectedCountry = country),
            logoFile: _logoFile,
            base64Logo: _base64Logo,
            onPickLogo: _pickLogo,
          ),
        1 => OnboardingStepInvoice(
            selectedCurrencyCode: _selectedCurrencyCode,
            onCurrencyChanged: (currency) =>
                setState(() => _selectedCurrencyCode = currency),
            selectedDateFormat: _selectedDateFormat,
            onDateFormatChanged: (format) =>
                setState(() => _selectedDateFormat = format),
            startingNumberController: _startingNumberController,
            leadingZeros: _leadingZeros,
            onLeadingZerosChanged: (value) =>
                setState(() => _leadingZeros = value),
            taxRateController: _taxRateController,
          ),
        2 => OnboardingStepPurchaseBills(
            enabled: _enablePurchaseBillsAndSuppliers,
            onChanged: (value) =>
                setState(() => _enablePurchaseBillsAndSuppliers = value),
          ),
        3 => OnboardingStepAppearance(
            pageSize: _pageSize,
            template: _template,
            onPageSizeChanged: (size) => setState(() {
              _pageSize = size;
              _template = effectiveInvoiceTemplateForPageSize(_template, size);
            }),
            onTemplateChanged: (template) =>
                setState(() => _template = template),
          ),
        _ => const OnboardingStepDone(),
      };

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;
    final last = _currentStep == _stepCount - 1;
    final header = _headerFor(l10n, _currentStep);
    final content = [
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          children: [
            for (var index = 0; index < _stepCount; index++)
              Container(
                width: index == _currentStep ? 28 : 6,
                height: 6,
                decoration: BoxDecoration(
                  color: index <= _currentStep
                      ? primary
                      : theme.colorScheme.outlineVariant,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
          ],
        ),
      ),
      if (!last)
        ColoredBox(
          color: primary.withValues(alpha: 0.08),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Icon(header.icon, size: 28, color: primary),
                const SizedBox(width: 12),
                Expanded(
                    child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(header.title, style: theme.textTheme.titleLarge),
                    Text(header.subtitle, style: theme.textTheme.bodyMedium),
                  ],
                )),
              ],
            ),
          ),
        ),
      _stepBody(),
    ];
    final actions = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 4,
        runSpacing: 4,
        children: [
          if (_currentStep > 0)
            TextButton(
                onPressed: _isBusy ? null : _handleBack,
                child: Text(l10n.actionBack)),
          if (!last)
            TextButton(
                onPressed: _isBusy ? null : _handleSkip,
                child: Text(l10n.actionSkip)),
          FilledButton.icon(
            onPressed: _isBusy ? null : (last ? _finish : _handleNext),
            icon: _isBusy
                ? const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(last
                    ? Icons.rocket_launch_rounded
                    : Icons.arrow_forward_rounded),
            label: Text(last ? l10n.actionGetStarted : l10n.actionNext),
          ),
        ],
      ),
    );
    return Scaffold(
      backgroundColor: theme.colorScheme.surfaceContainer,
      body: SafeArea(
        minimum: const EdgeInsets.all(8),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: _maxContentWidth),
            child: Material(
              color: theme.colorScheme.surface,
              borderRadius: BorderRadius.circular(20),
              clipBehavior: Clip.antiAlias,
              child: LayoutBuilder(builder: (context, constraints) {
                final short = constraints.maxHeight <
                    MediaQuery.textScalerOf(context).scale(135);
                final scroll = ListView(
                  key: ValueKey(_currentStep),
                  padding: EdgeInsets.zero,
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  children: [...content, if (short) actions],
                );
                return short
                    ? scroll
                    : Column(children: [Expanded(child: scroll), actions]);
              }),
            ),
          ),
        ),
      ),
    );
  }
}
