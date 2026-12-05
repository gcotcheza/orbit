#!/bin/sh
printf 'verify %s\n' "$*" >> "${FAKE_BREACH_LOG}"
printf '%s\n' "$*" >> "${FAKE_LOG_DIR}/verify.argv"
printf 'ORBIT_DIR=%s\n' "${ORBIT_DIR:-unset}" >> "${FAKE_LOG_DIR}/verify.env"
case "$*" in
    *--before*) exit "${FAKE_BASELINE_RC:-0}" ;;
esac
exit "${FAKE_VERIFY_RC:-0}"
