import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:invoiso/database/company_registry_service.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/user.dart';
import 'package:invoiso/providers/repositories.dart';
import 'package:invoiso/services/backend_services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AccountSettingsScreen extends StatefulWidget {
  const AccountSettingsScreen({
    super.key,
    required this.user,
    this.onUsernameChanged,
  });

  final User user;
  final VoidCallback? onUsernameChanged;

  @override
  State<AccountSettingsScreen> createState() => _AccountSettingsScreenState();
}

class _AccountSettingsScreenState extends State<AccountSettingsScreen> {
  late String _username = widget.user.username;

  @override
  void didUpdateWidget(covariant AccountSettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.user.username != widget.user.username) {
      _username = widget.user.username;
    }
  }

  Future<void> _changeUsername() async {
    final updated = await showChangeUsernameDialog(
      context,
      widget.user,
      currentUsername: _username,
    );
    if (!mounted || updated == null) return;
    setState(() => _username = updated);
    widget.onUsernameChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            ListTile(
              leading: const Icon(Icons.account_circle_outlined),
              title: Text(_username),
              subtitle: Text(l10n.userMgmtThisIsYourAccountMessage),
            ),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: FilledButton.icon(
                onPressed: _changeUsername,
                icon: const Icon(Icons.edit_outlined),
                label: Text(l10n.userMgmtChangeUsernameTitle),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<String?> showChangeUsernameDialog(BuildContext context, User user,
    {String? currentUsername}) {
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _ChangeUsernameDialog(
        user: user, currentUsername: currentUsername ?? user.username),
  );
}

class _ChangeUsernameDialog extends ConsumerStatefulWidget {
  const _ChangeUsernameDialog(
      {required this.user, required this.currentUsername});

  final User user;
  final String currentUsername;

  @override
  ConsumerState<_ChangeUsernameDialog> createState() =>
      _ChangeUsernameDialogState();
}

class _ChangeUsernameDialogState extends ConsumerState<_ChangeUsernameDialog> {
  final _form = GlobalKey<FormState>();
  final _password = TextEditingController();
  late final _username = TextEditingController(text: widget.currentUsername);
  UsernameChangeResult? _problem;
  bool _saving = false;
  bool _failed = false;

  Future<void> _save() async {
    if (_saving || !_form.currentState!.validate()) return;
    final username = _username.text.trim();
    setState(() {
      _saving = true;
      _failed = false;
      _problem = null;
    });
    final auth = ref.read(authRepositoryProvider);
    try {
      final result = await auth.changeUsername(
        userId: widget.user.id,
        newUsername: username,
        currentPassword: _password.text,
      );
      if (!mounted) return;
      _password.clear();
      if (result != UsernameChangeResult.changed) {
        setState(() => _problem = result);
        return;
      }
      try {
        final companyId =
            await BackendServices.companyRegistry.getActiveCompanyId();
        if (companyId != null && mounted) {
          final prefs = await SharedPreferences.getInstance();
          final key = loginUsernamePrefsKey(companyId);
          if (prefs.getString(key) == widget.currentUsername) {
            await prefs.setString(key, username);
          }
        }
      } catch (_) {
        // A failed login hint update does not affect the saved account name.
      }
      if (mounted) Navigator.of(context).pop(username);
    } catch (_) {
      if (mounted) {
        _password.clear();
        setState(() => _failed = true);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        scrollable: true,
        title: Text(l10n.userMgmtChangeUsernameTitle),
        content: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                controller: _username,
                enabled: !_saving,
                autocorrect: false,
                textInputAction: TextInputAction.next,
                decoration: InputDecoration(
                  labelText: l10n.userMgmtUsernameRequiredLabel,
                  errorText: switch (_problem) {
                    UsernameChangeResult.taken =>
                      l10n.userMgmtUsernameTakenMessage,
                    UsernameChangeResult.invalidUsername =>
                      l10n.userMgmtUsernameMinLengthMessage,
                    _ => null,
                  },
                ),
                onChanged: (_) => setState(() => _problem = null),
                validator: (value) {
                  final name = value?.trim() ?? '';
                  if (name.isEmpty) return l10n.userMgmtUsernameRequiredMessage;
                  if (name.length < 3) {
                    return l10n.userMgmtUsernameMinLengthMessage;
                  }
                  return null;
                },
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _password,
                enabled: !_saving,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.done,
                onFieldSubmitted: (_) => _save(),
                onChanged: (_) => setState(() => _problem = null),
                decoration: InputDecoration(
                  labelText: l10n.userMgmtCurrentPasswordLabel,
                  errorText: _problem == UsernameChangeResult.incorrectPassword
                      ? l10n.userMgmtCurrentPasswordIncorrectMessage
                      : null,
                ),
                validator: (value) => value == null || value.isEmpty
                    ? l10n.userMgmtCurrentPasswordRequiredMessage
                    : null,
              ),
              if (_failed)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(l10n.userMgmtSaveErrorMessage(l10n.actionRetry),
                      style: TextStyle(
                          color: Theme.of(context).colorScheme.error)),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(),
            child: Text(l10n.actionCancel),
          ),
          FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(l10n.actionSave),
          ),
        ],
      ),
    );
  }
}
