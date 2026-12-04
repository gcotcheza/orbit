#!/bin/sh
printf 'docs-only %s\n' "$*" >> "${FAKE_BREACH_LOG}"
printf 'fake classifier: rc=%s for %s\n' "${FAKE_CLASSIFY_RC}" "$1"
exit "${FAKE_CLASSIFY_RC}"
