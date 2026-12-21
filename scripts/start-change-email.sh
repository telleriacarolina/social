#!/usr/bin/env bash
set -Eeuo pipefail

: "${SOCIAL_APP_URL:?Set SOCIAL_APP_URL}"
CHANGE_EMAIL_PATH="${CHANGE_EMAIL_PATH:-/auth/change-email}"
SOCIAL_APP_URL="${SOCIAL_APP_URL%/}"
CHANGE_EMAIL_PATH="/${CHANGE_EMAIL_PATH#/}"
CHANGE_EMAIL_URL="${SOCIAL_APP_URL}${CHANGE_EMAIL_PATH}"

echo "Change Email URL: ${CHANGE_EMAIL_URL}"
echo "Open this URL in your browser."
