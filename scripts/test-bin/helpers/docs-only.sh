#!/bin/sh
printf 'fake classifier: rc=%s for %s\n' "${FAKE_CLASSIFY_RC}" "$1"
exit "${FAKE_CLASSIFY_RC}"
