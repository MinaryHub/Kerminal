import 'package:flutter/material.dart';

import '../../domain/entities/ssh_connection_request.dart';

/// Distinct accent colors assigned per open session (by tab order). The same
/// color marks a session's tab and its terminal header/border, so it is always
/// obvious which host the visible terminal belongs to — reducing the risk of
/// typing a command into the wrong tab.
const List<Color> kSessionPalette = [
  Color(0xFF26A69A), // teal
  Color(0xFFFB8C00), // orange
  Color(0xFFAB47BC), // purple
  Color(0xFF42A5F5), // blue
  Color(0xFFEC407A), // pink
  Color(0xFF66BB6A), // green
  Color(0xFF8D6E63), // brown
  Color(0xFF7E57C2), // deep purple
];

Color sessionAccent(int index) => kSessionPalette[index % kSessionPalette.length];

/// Red for servers marked as production. Kept out of [kSessionPalette] so a
/// red tab always means production.
const kProductionRed = Color(0xFFE53935);

/// The accent for the tab at [index]: production red, or the palette colour.
Color sessionAccentFor(SshConnectionRequest request, int index) =>
    request.production ? kProductionRed : sessionAccent(index);

/// The small red "PROD" label next to a production server's name.
class ProductionBadge extends StatelessWidget {
  const ProductionBadge({super.key});

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          color: kProductionRed,
          borderRadius: BorderRadius.circular(4),
        ),
        child: const Text(
          'PROD',
          style: TextStyle(
            color: Colors.white,
            fontSize: 10,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.5,
          ),
        ),
      );
}
