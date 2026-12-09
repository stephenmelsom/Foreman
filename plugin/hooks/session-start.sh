#!/bin/sh
# SessionStart hook. In a session Foreman started on a feature, prints the feature briefing as the hook's JSON
# ({"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"…"}}). Ordinary sessions get nothing.
# Never fails the session: any problem is reported on stderr and the hook exits 0.
[ -n "$FOREMAN_FEATURE_ID" ] || exit 0
LAUNCHER="$(dirname "$0")/../bin/foreman-mcp"
if ! OUTPUT="$(sh "$LAUNCHER" context --hook)"; then
    echo "foreman: couldn't load feature #$FOREMAN_FEATURE_ID for this session." >&2
    exit 0
fi
[ -n "$OUTPUT" ] && printf '%s\n' "$OUTPUT"
exit 0
