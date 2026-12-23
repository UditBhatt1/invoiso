import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:invoiso/backup/android_backup_schedule.dart';
import 'package:invoiso/backup/backup_manager.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/database/company_registry_service.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/backup_info.dart';
import 'package:invoiso/utils/device_secrets.dart';
import 'package:invoiso/widgets/restart_required_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

class BackupManagementScreen extends StatefulWidget {
  const BackupManagementScreen({super.key});

  @override
  State<BackupManagementScreen> createState() => _BackupManagementScreenState();
}

class _BackupManagementScreenState extends State<BackupManagementScreen> {
  final _manager = BackupManager();
  final _secrets = DeviceSecrets();
  final _dateFormat = DateFormat.yMMMd().add_jm();
  List<BackupInfo> _backups = [];
  SharedPreferences? _prefs;
  bool _busy = false;
  bool _hasPassphrase = false;
  bool _folderAvailable = false;
  int? _freeBytes;
  List<String> _externalBackups = [];

  @override
  void initState() {
    super.initState();
    _run(() async {});
  }

  void _message(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _run(Future<void> Function() action,
      {bool refresh = true}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      if (refresh && mounted) await _load();
    } catch (error) {
      _message(switch (error) {
        FormatException() => error.message,
        StateError() => error.message,
        PlatformException() when error.message != null => error.message!,
        _ =>
          'The operation could not finish. Check storage access and try again.',
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load() async {
    final company =
        await CompanyRegistryService.getActiveCompanyId() ?? defaultCompanyId;
    _backups = await _manager.getBackupList(company);
    if (!Platform.isAndroid) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    _prefs = prefs;
    try {
      _hasPassphrase =
          await _secrets.read(AndroidBackupSchedule.passphraseKey) != null;
    } catch (_) {
      _hasPassphrase = false;
    }
    final folder = prefs.getString(AndroidBackupSchedule.folder);
    _folderAvailable = false;
    _freeBytes = null;
    _externalBackups = [];
    if (folder != null) {
      try {
        final files = await AndroidBackupStorage.list(folder);
        _externalBackups = files
            .where((name) => AndroidBackupSchedule.dayFromName(name) != null)
            .toList()
          ..sort((a, b) => b.compareTo(a));
        _folderAvailable = true;
        _freeBytes = await AndroidBackupStorage.freeBytes(folder);
      } catch (_) {
        // The folder can be removed or its permission revoked outside this app.
      }
    }
  }

  Future<String?> _askPassphrase({required bool configure}) async {
    if (!mounted) return null;
    var value = '';
    var confirmation = '';
    String? error;
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          scrollable: true,
          title: Text(configure ? 'Set recovery passphrase' : 'Unlock backup'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (configure)
                const Text(
                  'Keep this passphrase somewhere separate from the phone. '
                  'Losing it can make encrypted backups unrecoverable. '
                  'Existing backups keep their original passphrase.',
                ),
              TextField(
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                decoration:
                    InputDecoration(labelText: 'Passphrase', errorText: error),
                onChanged: (text) => value = text,
              ),
              if (configure)
                TextField(
                  obscureText: true,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration:
                      const InputDecoration(labelText: 'Confirm passphrase'),
                  onChanged: (text) => confirmation = text,
                ),
            ],
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Cancel')),
            FilledButton(
              onPressed: () {
                if (value.isEmpty ||
                    (configure &&
                        (value.length < 12 || value != confirmation))) {
                  setDialogState(() => error = configure
                      ? 'Use at least 12 characters and enter it twice.'
                      : 'Enter the recovery passphrase.');
                  return;
                }
                Navigator.pop(dialogContext, value);
              },
              child: Text(configure ? 'Save' : 'Unlock'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _configureEncryption() async {
    final phrase = await _askPassphrase(configure: true);
    if (phrase == null) return;
    await _secrets.write(AndroidBackupSchedule.passphraseKey, phrase);
    await _prefs?.remove(AndroidBackupSchedule.lastAttempt);
  }

  Future<void> _chooseFolder() async {
    final folder = await AndroidBackupStorage.chooseFolder();
    if (folder != null) {
      await _prefs!.setString(AndroidBackupSchedule.folder, folder);
      await _prefs!.remove(AndroidBackupSchedule.lastAttempt);
      await _prefs!.remove(AndroidBackupSchedule.lastSuccess);
    }
  }

  Future<void> _schedule(bool enabled, int hours) async {
    if (enabled && (!_folderAvailable || !_hasPassphrase)) {
      throw StateError(
          'Choose an accessible folder and set a recovery passphrase first.');
    }
    await AndroidBackupStorage.schedule(enabled, hours);
    await _prefs!.setBool(AndroidBackupSchedule.enabled, enabled);
    await _prefs!.setInt(AndroidBackupSchedule.cadence, hours);
    if (enabled) {
      await _prefs!.remove(AndroidBackupSchedule.lastAttempt);
      await AndroidBackupSchedule.runDue();
    }
  }

  Future<void> _create(
      {BackupType type = BackupType.database, bool all = false}) async {
    String? phrase;
    if (type == BackupType.database) {
      if (Platform.isAndroid) {
        try {
          phrase = await _secrets.read(AndroidBackupSchedule.passphraseKey);
        } on PlatformException {
          // A manual backup can still use a one-time recovery passphrase.
        }
      }
      phrase ??= await _askPassphrase(configure: true);
      if (phrase == null) return;
    }
    final companyId =
        await CompanyRegistryService.getActiveCompanyId() ?? defaultCompanyId;
    final result = await _manager.createBackup(
      companyId: companyId,
      companyName: await CompanyRegistryService.getActiveCompanyName(),
      type: type,
      allCompanies: all,
      passphrase: phrase,
    );
    if (!result.success) throw StateError(result.message);
    _message(type == BackupType.json
        ? 'JSON export created for data portability.'
        : 'Backup created. Use Export or Share to keep a copy outside the app.');
  }

  Future<void> _restore(String? path) async {
    if (path == null) return;
    String? phrase;
    if (await _manager.isEncryptedBackup(path)) {
      phrase = await _askPassphrase(configure: false);
      if (phrase == null) return;
    }
    final fingerprint = await _manager.backupFingerprint(path);
    final details = await _manager.previewRestore(path, passphrase: phrase);
    if (!await _confirm('Restore backup', details)) return;
    final result = await _manager.restoreBackup(
        backupPath: path, passphrase: phrase, expectedFingerprint: fingerprint);
    if (!result.success) throw StateError(result.message);
    if (!mounted) return;
    final l10n = AppLocalizations.of(context)!;
    showRestartRequiredDialog(context,
        title: l10n.backupRestoreSuccessTitle,
        body: l10n.backupRestoreSuccessBody);
  }

  Future<void> _transfer(BackupInfo backup, {required bool share}) async {
    if (backup.type == BackupType.database &&
        !await _manager.isEncryptedBackup(backup.filePath)) {
      throw StateError(
          'Create a new encrypted backup before exporting or sharing.');
    }
    if (share) {
      await _manager.shareBackup(backup.filePath);
    } else if (Platform.isAndroid) {
      if (await AndroidBackupStorage.export(backup.filePath) != null) {
        _message('Backup exported.');
      }
    } else {
      final result = await _manager.downloadBackup(backup.filePath);
      if (!result.success) throw StateError(result.message);
      _message(result.message);
    }
  }

  Future<bool> _confirm(String title, String text) async {
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            scrollable: true,
            title: Text(title),
            content: Text(text),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('Cancel')),
              FilledButton(
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: const Text('Confirm')),
            ],
          ),
        ) ??
        false;
  }

  String _date(DateTime? date) =>
      date == null ? 'None' : _dateFormat.format(date.toLocal());

  Widget _automaticSettings(SharedPreferences prefs) {
    final enabled = prefs.getBool(AndroidBackupSchedule.enabled) ?? false;
    final hours = prefs.getInt(AndroidBackupSchedule.cadence) ?? 12;
    final success = DateTime.tryParse(
        prefs.getString(AndroidBackupSchedule.lastSuccess) ?? '');
    final attempt = DateTime.tryParse(
        prefs.getString(AndroidBackupSchedule.lastAttempt) ?? '');
    final result = prefs.getString(AndroidBackupSchedule.lastResult);
    final size = prefs.getInt(AndroidBackupSchedule.lastSize);
    final folder = prefs.getString(AndroidBackupSchedule.folder);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Automatic backups'),
          subtitle: Text(enabled
              ? 'Daily recovery points and weekly checkpoints'
              : 'Automatic backups are disabled'),
          value: enabled,
          onChanged:
              _busy ? null : (value) => _run(() => _schedule(value, hours)),
        ),
        DropdownButtonFormField<int>(
          value: hours,
          isExpanded: true,
          decoration:
              const InputDecoration(labelText: 'Check for a due backup'),
          items: [6, 12, 24]
              .map((hours) => DropdownMenuItem(
                  value: hours, child: Text('About every $hours hours')))
              .toList(),
          onChanged: _busy
              ? null
              : (value) {
                  if (value != null) _run(() => _schedule(enabled, value));
                },
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('External backup folder'),
          subtitle: Text(folder == null
              ? 'No external folder selected'
              : !_folderAvailable
                  ? 'Folder unavailable. Select it again.'
                  : Uri.decodeComponent(folder.split('/').last)),
          onTap: _busy ? null : () => _run(_chooseFolder),
          trailing: const Icon(Icons.folder_open),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Recovery passphrase'),
          subtitle: Text(_hasPassphrase
              ? 'Configured on this device'
              : 'Recovery passphrase required'),
          onTap: _busy ? null : () => _run(_configureEncryption),
          trailing: const Icon(Icons.lock_outline),
        ),
        Text('Last successful external backup · ${_date(success)}'
            '${size == null ? '' : ' · ${(size / (1024 * 1024)).toStringAsFixed(1)} MB'}'),
        Text('Last attempt · ${_date(attempt)}'),
        if (result != null) Text(result),
        if (enabled)
          Text(
              'Next approximate check · ${_date(attempt?.add(Duration(hours: hours)))}. '
              'Opening the app also checks whether a backup is due.'),
        if (enabled &&
            (success == null || DateTime.now().difference(success).inDays > 1))
          const Text(
              'The last external recovery point is more than a day old or missing.'),
        const SizedBox(height: 8),
        if (_freeBytes case final free?)
          Text(
              'Available space · ${(free / (1024 * 1024)).toStringAsFixed(0)} MB'),
        const Text('Keep a copy off the phone. Backups kept only in the app '
            'are removed when app storage is cleared.'),
        if (_externalBackups.isNotEmpty)
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: const Text('Automatic backups in selected folder'),
            children: [
              for (final name in _externalBackups) ListTile(title: Text(name))
            ],
          ),
        const Divider(),
      ],
    );
  }

  Widget _backupTile(BackupInfo backup) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(backup.fileName),
      subtitle: Text('${backup.formattedSize} · ${_date(backup.createdAt)}'),
      trailing: PopupMenuButton<String>(
        enabled: !_busy,
        onSelected: (value) => _run(() async {
          switch (value) {
            case 'restore':
              await _restore(backup.filePath);
            case 'export':
              await _transfer(backup, share: false);
            case 'share':
              await _transfer(backup, share: true);
            case 'delete':
              if (await _confirm(
                      'Delete backup', 'Delete ${backup.fileName}?') &&
                  !await _manager.deleteBackup(backup.filePath)) {
                throw StateError('The backup could not be deleted.');
              }
          }
        }),
        itemBuilder: (_) => const [
          PopupMenuItem(value: 'restore', child: Text('Restore')),
          PopupMenuItem(value: 'export', child: Text('Export')),
          PopupMenuItem(value: 'share', child: Text('Share')),
          PopupMenuItem(value: 'delete', child: Text('Delete')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.backupManagementTitle),
        actions: [
          IconButton(
              onPressed: _busy ? null : () => _run(() async {}),
              icon: const Icon(Icons.refresh),
              tooltip: 'Refresh'),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (Platform.isAndroid && _prefs != null)
                _automaticSettings(_prefs!),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton(
                      onPressed: _busy ? null : () => _run(_create),
                      child: const Text('Backup now')),
                  OutlinedButton(
                      onPressed:
                          _busy ? null : () => _run(() => _create(all: true)),
                      child: const Text('Back up all companies')),
                  OutlinedButton(
                      onPressed: _busy
                          ? null
                          : () => _run(() => _create(type: BackupType.json)),
                      child: Text(l10n.backupExportJsonButton)),
                  OutlinedButton(
                      onPressed: _busy
                          ? null
                          : () => _run(() async {
                                await _restore(await _manager.pickBackup());
                              }),
                      child: const Text('Restore backup')),
                ],
              ),
              const Divider(),
              if (_backups.isEmpty) Text(l10n.backupNoBackupsFoundMessage),
              ..._backups.map(_backupTile),
            ],
          ),
        ),
      ),
    );
  }
}
