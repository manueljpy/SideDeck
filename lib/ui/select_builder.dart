import 'package:flutter/widgets.dart';

/// Rebuilds only when the value read by [select] changes, not on every
/// notification from [listenable]. Select a record to watch several values.
class SelectBuilder<T> extends StatefulWidget {
  const SelectBuilder({
    super.key,
    required this.listenable,
    required this.select,
    required this.builder,
  });

  final Listenable listenable;
  final T Function() select;
  final Widget Function(BuildContext context, T value) builder;

  @override
  State<SelectBuilder<T>> createState() => _SelectBuilderState<T>();
}

class _SelectBuilderState<T> extends State<SelectBuilder<T>> {
  late T _value;

  @override
  void initState() {
    super.initState();
    _value = widget.select();
    widget.listenable.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(SelectBuilder<T> old) {
    super.didUpdateWidget(old);
    if (!identical(widget.listenable, old.listenable)) {
      old.listenable.removeListener(_onChanged);
      widget.listenable.addListener(_onChanged);
    }
    _value = widget.select();
  }

  void _onChanged() {
    final next = widget.select();
    if (next == _value) return;
    setState(() => _value = next);
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_onChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _value);
}
