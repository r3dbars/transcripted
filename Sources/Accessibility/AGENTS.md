# Accessibility

Owns the AX queries in `AccessibilityBridge.swift` that find the focused text field and its screen rect in the target app.

## Rules

- **Never expose secure fields.** Reject `AXSecureTextField` as role and as subrole; some AppKit hosts report it as a subrole of `AXTextField`. Keep both checks.
- **Time-bound every AX round trip** (2 s `messagingTimeout`). Set it on the application element and again on the focused element, never on the system-wide element, where it would replace the process-wide default. These calls run on the main actor, so a wedged target app would freeze the overlay.
- **Return nil, don't throw.** No permission, no focus or an unsupported role all mean nil; callers have placement fallbacks.
- Read AX values here. Product logic and any text capping or scrubbing belong in the caller.
