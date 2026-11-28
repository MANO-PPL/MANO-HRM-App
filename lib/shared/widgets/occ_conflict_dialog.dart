import 'package:flutter/material.dart';
import 'package:flutter_application/shared/network/occ_conflict_exception.dart';

enum OccConflictAction {
  reviewEdits,
  reloadLatest,
  keepEditsAndRetry,
}

Future<OccConflictAction?> showOccConflictDialog({
  required BuildContext context,
  required OccConflictException conflict,
  required String resourceName,
  bool allowReviewEdits = false,
  String keepEditsLabel = 'Pull Latest & Keep My Edits',
}) {
  return showDialog<OccConflictAction>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) {
      final isDark = Theme.of(ctx).brightness == Brightness.dark;
      final bg = isDark ? const Color(0xFF1E293B) : Colors.white;
      final textPrimary = isDark ? Colors.white : const Color(0xFF0F172A);
      final textMuted = isDark ? Colors.white70 : const Color(0xFF475569);

      return AlertDialog(
        backgroundColor: bg,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.amber.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(Icons.warning_amber_rounded, color: Colors.amber),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Concurrent Edit Conflict',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: textPrimary,
                    ),
                  ),
                  Text(
                    '$resourceName was modified elsewhere',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: Colors.amber.shade700,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              conflict.message,
              style: TextStyle(fontSize: 13, color: textMuted, height: 1.4),
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
              decoration: BoxDecoration(
                color: isDark ? Colors.black26 : const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: isDark ? Colors.white12 : const Color(0xFFE2E8F0),
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      children: [
                        Text('Your Version', style: TextStyle(fontSize: 11, color: textMuted)),
                        const SizedBox(height: 4),
                        Text(
                          'v${conflict.expectedVersion} (Outdated)',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: Colors.amber.shade700,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Container(width: 1, height: 32, color: isDark ? Colors.white12 : const Color(0xFFE2E8F0)),
                  Expanded(
                    child: Column(
                      children: [
                        Text('Server Version', style: TextStyle(fontSize: 11, color: textMuted)),
                        const SizedBox(height: 4),
                        Text(
                          'v${conflict.currentVersion} (Latest)',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFF047857),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          if (allowReviewEdits)
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(OccConflictAction.reviewEdits),
              child: const Text('Review My Edits'),
            ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(OccConflictAction.reloadLatest),
            child: const Text('Reload Latest'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF4F46E5),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () => Navigator.of(ctx).pop(OccConflictAction.keepEditsAndRetry),
            child: Text('$keepEditsLabel (v${conflict.currentVersion})'),
          ),
        ],
      );
    },
  );
}
