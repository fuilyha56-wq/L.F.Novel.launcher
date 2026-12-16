import 'package:flutter/material.dart';

/// Website mark with a narrow light keyline so the black disc stays visible
/// on dark surfaces. The triangle and disc come from the website favicon.
class LfnMark extends StatelessWidget {
  const LfnMark({super.key, required this.size});

  final double size;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: DecoratedBox(
      decoration: const BoxDecoration(
        shape: BoxShape.circle,
        color: Colors.white,
      ),
      child: Padding(
        padding: EdgeInsets.all(size * .04),
        child: Image.asset('assets/icons/Icon.png', excludeFromSemantics: true),
      ),
    ),
  );
}
