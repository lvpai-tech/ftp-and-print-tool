import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../branding.dart';
import '../workstation_account.dart';
import 'workstation_home.dart';
import 'design.dart';
import 'workstation_notice.dart';

class WorkstationLogin extends StatefulWidget {
  const WorkstationLogin({
    super.key,
    required this.account,
    required this.onLogin,
    this.notice,
  });

  final WorkstationAccount account;
  final Future<void> Function(WorkstationIdentity) onLogin;
  final String? notice;

  @override
  State<WorkstationLogin> createState() => _WorkstationLoginState();
}

class _WorkstationLoginState extends State<WorkstationLogin> {
  final _phone = TextEditingController();
  final _credential = TextEditingController();
  final _phoneFocus = FocusNode();
  final _credentialFocus = FocusNode();
  Timer? _clock;
  DateTime? _resendAt;
  var _passwordMode = false;
  var _busy = false;
  var _sending = false;
  String? _phoneError, _credentialError, _feedback;

  int get _remaining {
    final until = _resendAt;
    if (until == null) return 0;
    final seconds = (until.difference(DateTime.now()).inMilliseconds / 1000)
        .ceil();
    return seconds > 0 ? seconds : 0;
  }

  bool _validPhone() {
    if (RegExp(r'^1[0-9]{10}$').hasMatch(_phone.text)) return true;
    setState(() => _phoneError = '请输入有效的 11 位手机号');
    _phoneFocus.requestFocus();
    return false;
  }

  Future<void> _send() async {
    if (_busy || _sending || _remaining > 0 || !_validPhone()) return;
    setState(() {
      _sending = true;
      _feedback = _phoneError = _credentialError = null;
    });
    try {
      final retry = await widget.account.sendCode(_phone.text);
      if (!mounted) return;
      _resendAt = DateTime.now().add(Duration(seconds: retry));
      _clock?.cancel();
      _clock = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (_remaining == 0) timer.cancel();
        if (mounted) setState(() {});
      });
      _feedback = '验证码请求已受理，请查看短信。';
      _credentialFocus.requestFocus();
    } on WorkstationAccountError catch (error) {
      if (mounted) _phoneError = error.message;
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _login() async {
    if (_busy || _sending || !_validPhone()) return;
    final valid = _passwordMode
        ? _credential.text.trim().isNotEmpty
        : RegExp(r'^[0-9]{6}$').hasMatch(_credential.text);
    if (!valid) {
      setState(
        () => _credentialError = _passwordMode ? '请输入商户后台密码' : '请输入 6 位短信验证码',
      );
      _credentialFocus.requestFocus();
      return;
    }
    setState(() {
      _busy = true;
      _feedback = _credentialError = null;
    });
    try {
      final identity = _passwordMode
          ? await widget.account.loginWithPassword(
              _phone.text,
              _credential.text,
            )
          : await widget.account.login(_phone.text, _credential.text);
      await widget.onLogin(identity);
    } on WorkstationAccountError catch (error) {
      if (mounted) _credentialError = error.message;
    } catch (_) {
      if (mounted) _credentialError = '无法保存工作台会话，请检查系统安全存储权限';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _clock?.cancel();
    _phone.dispose();
    _credential.dispose();
    _phoneFocus.dispose();
    _credentialFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sending = OutlinedButton(
      onPressed: _busy || _sending || _remaining > 0 ? null : _send,
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(124, 48),
        shape: WorkstationStyle.controlShape,
        foregroundColor: WorkstationStyle.brandText,
      ),
      child: Text(
        _sending
            ? '发送中…'
            : _remaining > 0
            ? '$_remaining 秒后重发'
            : '获取验证码',
        style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
      ),
    );
    final credentialField = TextField(
      key: ValueKey(_passwordMode),
      controller: _credential,
      focusNode: _credentialFocus,
      readOnly: _busy || _sending,
      obscureText: _passwordMode,
      autocorrect: false,
      enableSuggestions: false,
      keyboardType: _passwordMode
          ? TextInputType.visiblePassword
          : TextInputType.number,
      autofillHints: _passwordMode ? null : const [AutofillHints.oneTimeCode],
      inputFormatters: _passwordMode
          ? null
          : [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(6),
            ],
      onSubmitted: (_) => _login(),
      onChanged: (_) {
        if (_credentialError != null) setState(() => _credentialError = null);
      },
      decoration: InputDecoration(
        labelText: _passwordMode ? '密码' : '短信验证码',
        hintText: _passwordMode ? '请输入商户后台密码' : '6 位验证码',
        errorText: _credentialError,
      ),
    );
    return WorkstationLoginFrame(
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: Image.asset(
            'assets/branding/wordmark.png',
            width: 124,
            semanticLabel: appBrandName,
          ),
        ),
        if (appBrandName != '帧集快拍')
          Text(appBrandName, style: Theme.of(context).textTheme.labelMedium),
        const SizedBox(height: 20),
        Text(
          '工作台登录',
          style: Theme.of(context).textTheme.headlineSmall
              ?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 16),
        SegmentedButton<bool>(
          showSelectedIcon: false,
          segments: const [
            ButtonSegment(value: false, label: Text('短信登录')),
            ButtonSegment(value: true, label: Text('密码登录')),
          ],
          selected: {_passwordMode},
          style: SegmentedButton.styleFrom(
            shape: WorkstationStyle.controlShape,
            selectedBackgroundColor: WorkstationStyle.accentSoft,
            selectedForegroundColor: WorkstationStyle.brandText,
            padding: const EdgeInsets.symmetric(horizontal: 4),
          ),
          onSelectionChanged: _busy || _sending
              ? null
              : (selection) {
                  setState(() {
                    _passwordMode = selection.single;
                    _credential.clear();
                    _feedback = _credentialError = null;
                  });
                  if (_phone.text.isEmpty) {
                    _phoneFocus.requestFocus();
                  } else {
                    _credentialFocus.requestFocus();
                  }
                },
        ),
        const SizedBox(height: 20),
        if (widget.notice case final notice?) ...[
          WorkstationNotice(notice, tone: NoticeTone.warning),
          const SizedBox(height: 16),
        ],
        TextField(
          controller: _phone,
          focusNode: _phoneFocus,
          autofocus: true,
          readOnly: _busy || _sending,
          keyboardType: TextInputType.phone,
          textInputAction: TextInputAction.next,
          autofillHints: const [AutofillHints.telephoneNumberNational],
          inputFormatters: [
            FilteringTextInputFormatter.digitsOnly,
            LengthLimitingTextInputFormatter(11),
          ],
          onSubmitted: (_) => _credentialFocus.requestFocus(),
          onChanged: (_) {
            if (_phoneError != null || _feedback != null) {
              setState(() => _phoneError = _feedback = null);
            }
          },
          decoration: InputDecoration(
            labelText: '手机号',
            hintText: '商户成员手机号',
            errorText: _phoneError,
          ),
        ),
        const SizedBox(height: 16),
        if (_passwordMode) ...[
          credentialField,
          const SizedBox(height: 8),
          Text(
            '使用商户后台密码。未设置或忘记密码，可用短信登录。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ] else
          LayoutBuilder(
            builder: (_, constraints) =>
                constraints.maxWidth < 310 ||
                    MediaQuery.textScalerOf(context).scale(14) > 17
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      credentialField,
                      const SizedBox(height: 8),
                      sending,
                    ],
                  )
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: credentialField),
                      const SizedBox(width: 12),
                      sending,
                    ],
                  ),
          ),
        if (_feedback case final message?) ...[
          const SizedBox(height: 12),
          WorkstationNotice(message, tone: NoticeTone.success),
        ],
        const SizedBox(height: 24),
        FilledButton(
          onPressed: _busy || _sending ? null : _login,
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          child: Text(_busy ? '正在登录…' : '登录'),
        ),
      ],
    );
  }
}

class WorkstationLoginFrame extends StatelessWidget {
  const WorkstationLoginFrame({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: workstationBackground,
    body: SafeArea(
      child: LayoutBuilder(
        builder: (context, bounds) => SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: (bounds.maxHeight - 40)
                  .clamp(0, double.infinity)
                  .toDouble(),
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 448),
                child: Card(
                  margin: EdgeInsets.zero,
                  elevation: 0,
                  color: Colors.white,
                  shape: WorkstationStyle.panelShape,
                  child: Padding(
                    padding: EdgeInsets.all(bounds.maxWidth >= 480 ? 32 : 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: children,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
