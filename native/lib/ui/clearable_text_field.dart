// #1326: the one shared single-line text field. A clear (x) button appears
// only while the field is non-empty; tapping it empties the field, fires
// onChanged('') and keeps focus (the keyboard stays up). Every single-line
// field in the app routes through this (multi-line editors stay TextField).
//
// [fieldKey] goes on the inner [TextField] (so `find.byKey(...)` and
// `tester.widget<TextField>` keep working); the clear button gets
// `<fieldKey value>-clear` when the key is a string ValueKey.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// The suffix a field shows while it has text: the clear button, plus an
/// optional [extra] widget (the password eye) after it.
Widget? clearSuffix({
  required TextEditingController controller,
  required FocusNode focusNode,
  Key? clearKey,
  ValueChanged<String>? onChanged,
  Widget? extra,
}) {
  if (controller.text.isEmpty) return extra;
  final clear = IconButton(
    key: clearKey,
    icon: const Icon(Icons.clear),
    iconSize: 18,
    tooltip: 'Clear',
    visualDensity: VisualDensity.compact,
    onPressed: () {
      controller.clear();
      onChanged?.call('');
      focusNode.requestFocus();
    },
  );
  if (extra == null) return clear;
  return Row(mainAxisSize: MainAxisSize.min, children: [clear, extra]);
}

Key? clearKeyFor(Key? fieldKey) {
  if (fieldKey is ValueKey<String>) return Key('${fieldKey.value}-clear');
  return null;
}

class ClearableTextField extends StatefulWidget {
  const ClearableTextField({
    super.key,
    this.fieldKey,
    required this.controller,
    this.decoration = const InputDecoration(),
    this.focusNode,
    this.keyboardType,
    this.textInputAction,
    this.inputFormatters,
    this.style,
    this.autofocus = false,
    this.autocorrect = true,
    this.enableSuggestions = true,
    this.onChanged,
    this.onSubmitted,
  });

  final Key? fieldKey;
  final TextEditingController controller;
  final InputDecoration decoration;
  final FocusNode? focusNode;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final List<TextInputFormatter>? inputFormatters;
  final TextStyle? style;
  final bool autofocus;
  final bool autocorrect;
  final bool enableSuggestions;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<ClearableTextField> createState() => _ClearableTextFieldState();
}

class _ClearableTextFieldState extends State<ClearableTextField> {
  FocusNode? _ownFocus;
  FocusNode get _focus => widget.focusNode ?? (_ownFocus ??= FocusNode());

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onText);
  }

  @override
  void didUpdateWidget(ClearableTextField old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_onText);
      widget.controller.addListener(_onText);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onText);
    _ownFocus?.dispose();
    super.dispose();
  }

  void _onText() => setState(() {});

  @override
  Widget build(BuildContext context) {
    return TextField(
      key: widget.fieldKey,
      controller: widget.controller,
      focusNode: _focus,
      decoration: widget.decoration.suffixIcon != null
          ? widget.decoration
          : widget.decoration.copyWith(
              suffixIcon: clearSuffix(
                controller: widget.controller,
                focusNode: _focus,
                clearKey: clearKeyFor(widget.fieldKey),
                onChanged: widget.onChanged,
              ),
            ),
      keyboardType: widget.keyboardType,
      textInputAction: widget.textInputAction,
      inputFormatters: widget.inputFormatters,
      style: widget.style,
      autofocus: widget.autofocus,
      autocorrect: widget.autocorrect,
      enableSuggestions: widget.enableSuggestions,
      onChanged: widget.onChanged,
      onSubmitted: widget.onSubmitted,
    );
  }
}
