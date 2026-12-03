#!/usr/bin/env bash
# Verifies a live deployment against PRODUCTION_CHECKLIST.md: the things a
# green CI cannot tell you because they live in the VPS, not the code.
#
# Run it in the `api` service's console in EasyPanel (the image ships bash,
# curl, psql, node and prisma; it does NOT ship ts-node, which is why this is
# not a TypeScript script like scripts/smoke/*):
#
#   npm run verify:prod
#
# Or only the public, outside-in checks, from anywhere with curl:
#
#   bash scripts/verify-production.sh --public-only https://tudominio.com
#
# Read-only apart from one small marker file in the uploads volume (see
# "Uploads volume"). Never prints a secret value. Exit code is 1 if any check
# FAILs, 0 otherwise (WARNs are advice, not blockers).
set -uo pipefail

PUBLIC_ONLY=false
PUBLIC_URL_ARG=""
CLEANUP=false
for arg in "$@"; do
  case "$arg" in
    --public-only) PUBLIC_ONLY=true ;;
    --cleanup) CLEANUP=true ;;
    http://*|https://*) PUBLIC_URL_ARG="$arg" ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done

PASS=0; WARN=0; FAIL=0
if [ -t 1 ]; then G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; B=$'\033[1m'; N=$'\033[0m'; else G=; Y=; R=; B=; N=; fi
pass() { PASS=$((PASS + 1)); echo "  ${G}PASS${N}  $1"; }
warn() { WARN=$((WARN + 1)); echo "  ${Y}WARN${N}  $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  ${R}FAIL${N}  $1"; }
section() { echo; echo "${B}== $1${N}"; }
is_set() { [ -n "${!1:-}" ]; }

# TCP connect with a timeout, no netcat needed (bash's /dev/tcp).
tcp_open() { timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }

# Prisma-style URLs carry params libpq rejects (schema=, connection_limit=...).
psql_url() {
  printf '%s' "$1" | sed -E 's/([?&])(schema|connection_limit|pool_timeout|pgbouncer)=[^&]*(&|$)/\1/g; s/[?&]$//'
}

# ---------------------------------------------------------------------------
if [ "$PUBLIC_ONLY" = false ]; then

section "Environment"
if [ "${NODE_ENV:-}" = "production" ]; then pass "NODE_ENV=production"; else fail "NODE_ENV is '${NODE_ENV:-unset}', expected production"; fi
for v in DATABASE_URL JWT_SECRET JWT_REFRESH_SECRET JWT_CUSTOMER_SECRET JWT_CUSTOMER_REFRESH_SECRET ENCRYPTION_KEY CORS_ORIGINS PUBLIC_WEB_URL; do
  if is_set "$v"; then pass "$v is set"; else fail "$v is not set"; fi
done
# The API refuses to boot on weak or repeated secrets, so reaching this point
# already proves that; this only catches the distinct-from-each-other part.
secrets=$(for v in JWT_SECRET JWT_REFRESH_SECRET JWT_CUSTOMER_SECRET JWT_CUSTOMER_REFRESH_SECRET ENCRYPTION_KEY; do printf '%s\n' "${!v:-}"; done | sort | uniq -d | wc -l)
if [ "$secrets" -eq 0 ]; then pass "the five secrets are all different"; else fail "two or more secrets share the same value"; fi
if [ "${ENCRYPTION_KEY:-}" = "insecure-dev-key" ]; then fail "ENCRYPTION_KEY is the dev fallback"; fi
if is_set TRUST_PROXY; then pass "TRUST_PROXY=${TRUST_PROXY}"; else warn "TRUST_PROXY unset: every visitor counts as one IP for rate limits (use the number of proxies in front, e.g. 1 or 2)"; fi
case "${PUBLIC_WEB_URL:-}" in https://*) pass "PUBLIC_WEB_URL is https" ;; "") ;; *) warn "PUBLIC_WEB_URL is not https: ${PUBLIC_WEB_URL}" ;; esac
if is_set STOREFRONT_ROOT_DOMAIN; then pass "STOREFRONT_ROOT_DOMAIN=${STOREFRONT_ROOT_DOMAIN}"; else warn "STOREFRONT_ROOT_DOMAIN unset: fine if stores live only at /store/<slug>, card checkout breaks on store subdomains"; fi
if is_set STRIPE_SECRET_KEY && is_set STRIPE_WEBHOOK_SECRET; then pass "Stripe keys are set"; else warn "Stripe not fully configured (ignore if you do not take cards through it)"; fi
case "${STRIPE_SECRET_KEY:-}" in sk_test_*) warn "STRIPE_SECRET_KEY is a TEST key" ;; esac
if [ "${PAYPAL_MODE:-}" = "live" ]; then pass "PAYPAL_MODE=live"; elif is_set PAYPAL_CLIENT_ID; then warn "PayPal configured but PAYPAL_MODE='${PAYPAL_MODE:-unset}', not live"; fi
if is_set SENTRY_DSN; then pass "SENTRY_DSN is set"; else warn "SENTRY_DSN unset: 5xx errors only reach the logs"; fi

section "Database"
if ! command -v psql >/dev/null; then
  warn "psql not found, skipping database checks"
elif is_set DATABASE_URL; then
  row=$(psql "$(psql_url "$DATABASE_URL")" -Atc "SELECT rolsuper::text || ',' || rolbypassrls::text FROM pg_roles WHERE rolname = current_user" 2>&1)
  case "$row" in
    false,false) pass "DATABASE_URL role is not SUPERUSER and not BYPASSRLS (row-level security isolates the stores)" ;;
    true,*|*,true) fail "DATABASE_URL role bypasses row-level security (rolsuper,rolbypassrls=$row): any query sees every store's data" ;;
    *) fail "could not query the database: $(printf '%s' "$row" | head -1)" ;;
  esac
  rls_off=$(psql "$(psql_url "$DATABASE_URL")" -Atc "SELECT count(*) FROM pg_tables t JOIN pg_class c ON c.relname = t.tablename AND c.relnamespace = 'public'::regnamespace WHERE t.schemaname = 'public' AND t.tablename IN ('products','orders','customers') AND NOT c.relforcerowsecurity" 2>/dev/null)
  if [ "${rls_off:-x}" = "0" ]; then pass "row-level security is forced on products/orders/customers"; elif [ -n "${rls_off:-}" ]; then fail "$rls_off of products/orders/customers do not have FORCE ROW LEVEL SECURITY"; fi

  if [ -x node_modules/.bin/prisma ]; then
    if out=$(timeout 60 node_modules/.bin/prisma migrate status 2>&1); then pass "Prisma migrations are all applied"; else fail "prisma migrate status: $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; fi
  fi
fi

section "Backups"
if is_set BACKUP_DATABASE_URL && is_set BACKUP_S3_ENDPOINT && is_set BACKUP_S3_BUCKET && is_set BACKUP_S3_ACCESS_KEY_ID && is_set BACKUP_S3_SECRET_ACCESS_KEY; then
  pass "BACKUP_* variables are all set"
  if command -v psql >/dev/null; then
    row=$(psql "$(psql_url "$BACKUP_DATABASE_URL")" -Atc "SELECT current_user || ',' || rolbypassrls::text FROM pg_roles WHERE rolname = current_user" 2>&1)
    case "$row" in
      *,true)
        pass "BACKUP_DATABASE_URL role can read through RLS (pg_dump will work)"
        if [ "${row%%,*}" = "$(psql "$(psql_url "$DATABASE_URL")" -Atc 'SELECT current_user' 2>/dev/null)" ]; then fail "BACKUP_DATABASE_URL uses the same role as DATABASE_URL: never give the app role BYPASSRLS"; fi ;;
      *,false) fail "BACKUP_DATABASE_URL role lacks BYPASSRLS: pg_dump will fail on the RLS tables" ;;
      *) fail "could not connect with BACKUP_DATABASE_URL: $(printf '%s' "$row" | head -1)" ;;
    esac
  fi
  warn "a backup that was never restored proves nothing: POST /platform/backups/run then /platform/backups/restore into a scratch database"
else
  fail "backups are disabled (a BACKUP_* variable is missing)"
fi

section "Redis"
if is_set REDIS_HOST; then
  if tcp_open "$REDIS_HOST" "${REDIS_PORT:-6379}"; then pass "Redis reachable at $REDIS_HOST:${REDIS_PORT:-6379}"; else fail "cannot reach Redis at $REDIS_HOST:${REDIS_PORT:-6379}"; fi
  is_set REDIS_PASSWORD || warn "REDIS_PASSWORD unset"
else
  fail "REDIS_HOST is not set"
fi

section "Mail (SMTP)"
if ! is_set SMTP_HOST; then
  fail "SMTP_HOST unset: invitations, password resets and plan notices will only be logged, never sent"
else
  port="${SMTP_PORT:-587}"
  case "$port" in
    25|465) fail "SMTP_PORT=$port: Hetzner blocks outbound 25 and 465 on cloud servers. Use 587" ;;
    *) pass "SMTP_PORT=$port is not one of the ports Hetzner blocks" ;;
  esac
  if tcp_open "$SMTP_HOST" "$port"; then pass "TCP connection to $SMTP_HOST:$port works"; else fail "cannot open a connection to $SMTP_HOST:$port (blocked by the host firewall?)"; fi
  # nodemailer is a production dependency; verify() logs in without sending.
  if is_set SMTP_USER; then
    if out=$(SMTP_PORT_V="$port" timeout 30 node -e "
      const nodemailer = require('nodemailer');
      const port = parseInt(process.env.SMTP_PORT_V, 10);
      nodemailer.createTransport({ host: process.env.SMTP_HOST, port, secure: port === 465,
        auth: { user: process.env.SMTP_USER, pass: process.env.SMTP_PASSWORD }, connectionTimeout: 15000, greetingTimeout: 15000 })
        .verify().then(() => process.exit(0), (e) => { console.error(e.message); process.exit(1) })
    " 2>&1); then pass "SMTP login succeeded (no mail was sent)"; else fail "SMTP login failed: $(printf '%s' "$out" | head -1)"; fi
  else
    warn "SMTP_USER unset, skipping the login check"
  fi
  if [ -z "${MAIL_FROM:-}" ]; then
    warn "MAIL_FROM unset"
  elif [ -n "${SMTP_USER:-}" ] && [[ "$MAIL_FROM" != *"$SMTP_USER"* ]]; then
    warn "MAIL_FROM ($MAIL_FROM) differs from SMTP_USER: Hostinger and most providers reject other senders"
  else
    pass "MAIL_FROM matches the SMTP mailbox"
  fi
fi

section "Uploads volume"
UPLOADS_DIR="${UPLOADS_DIR:-$(pwd)/uploads}"
MARKER="$UPLOADS_DIR/verify-persist.txt"
if [ ! -d "$UPLOADS_DIR" ]; then
  fail "$UPLOADS_DIR does not exist"
else
  if awk -v d="$UPLOADS_DIR" '$5 == d { found = 1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null; then
    pass "$UPLOADS_DIR is a mounted volume"
  else
    fail "$UPLOADS_DIR is NOT a mount: it lives in the container layer, so every redeploy deletes every store's images"
  fi
  if [ "$CLEANUP" = true ]; then
    rm -f "$MARKER" && pass "marker removed"
  elif [ -f "$MARKER" ]; then
    pass "marker from the earlier run is still here ($(cat "$MARKER")): the volume SURVIVED a redeploy"
  elif date -u +"created %Y-%m-%dT%H:%M:%SZ" > "$MARKER" 2>/dev/null; then
    warn "marker written to the volume. Redeploy the api service, then run this again: it must report that the marker survived (use --cleanup afterwards)"
  else
    fail "$UPLOADS_DIR is not writable"
  fi
fi

section "API (local)"
PORT="${PORT:-3000}"; PREFIX="${API_PREFIX:-api/v1}"
for path in health health/strict; do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$PORT/$PREFIX/$path" || true)
  if [ "$code" = "200" ]; then pass "GET /$PREFIX/$path -> 200"; else fail "GET /$PREFIX/$path -> ${code:-no response}"; fi
done

fi # PUBLIC_ONLY

# ---------------------------------------------------------------------------
section "Public site (outside-in)"
BASE="${PUBLIC_URL_ARG:-${PUBLIC_WEB_URL:-}}"
BASE="${BASE%/}"
if [ -z "$BASE" ]; then
  warn "no URL to check: pass one, or set PUBLIC_WEB_URL"
else
  host="${BASE#*://}"; host="${host%%/*}"
  headers=$(curl -sI --max-time 15 "$BASE/" 2>&1) || headers=""
  if [ -z "$headers" ]; then
    warn "could not reach $BASE from here (some hosts cannot loop back to their own domain: run with --public-only from your computer)"
  else
    status=$(printf '%s' "$headers" | head -1 | tr -d '\r')
    case "$status" in *" 200"*) pass "GET $BASE/ -> 200" ;; *) fail "GET $BASE/ -> $status" ;; esac
    hdr() { printf '%s' "$headers" | tr -d '\r' | grep -i "^$1:" | head -1; }
    if hdr strict-transport-security >/dev/null && [ -n "$(hdr strict-transport-security)" ]; then pass "HSTS: $(hdr strict-transport-security | cut -d' ' -f2-)"; else fail "no Strict-Transport-Security header on /"; fi
    csp=$(hdr content-security-policy)
    if printf '%s' "$csp" | grep -qi "^content-security-policy-report-only"; then warn "CSP is in REPORT-ONLY mode (CSP_REPORT_ONLY=true): it blocks nothing"
    elif [ -n "$csp" ]; then pass "Content-Security-Policy is enforced"; else fail "no Content-Security-Policy header on /"; fi
    [ -n "$(hdr x-frame-options)" ] && pass "X-Frame-Options present" || fail "no X-Frame-Options on /"
    [ -n "$(hdr x-content-type-options)" ] && pass "X-Content-Type-Options present" || fail "no X-Content-Type-Options on /"
    case "$BASE" in
      https://*)
        loc=$(curl -sI --max-time 15 "http://$host/" 2>/dev/null | tr -d '\r' | grep -i '^location:' | head -1)
        case "$loc" in *https://*) pass "http://$host redirects to https" ;; *) warn "http://$host does not redirect to https" ;; esac ;;
    esac
    cfg=$(curl -s --max-time 15 "$BASE/config.js" || true)
    if printf '%s' "$cfg" | grep -Eq "'__[A-Z_]+__'"; then
      fail "/config.js still has unsubstituted __PLACEHOLDERS__: the entrypoint did not run"
    elif printf '%s' "$cfg" | grep -q "apiUrl"; then
      pass "/config.js was written by the entrypoint"
    else
      fail "/config.js is missing or not the runtime config"
    fi
    case "$cfg" in *"sentryDsn: ''"*) warn "frontend SENTRY_DSN is empty: browser errors are not reported" ;; *sentryDsn*) pass "frontend Sentry DSN is set" ;; esac
  fi
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$BASE/api/v1/health/strict" || true)
  if [ "$code" = "200" ]; then pass "GET $BASE/api/v1/health/strict -> 200 (this is the URL for the uptime monitor)"; else fail "GET $BASE/api/v1/health/strict -> ${code:-no response}"; fi
  ctype=$(curl -s -o /dev/null -w '%{http_code} %{content_type}' --max-time 15 "$BASE/uploads/verify-persist.txt" || true)
  case "$ctype" in
    "200 text/plain"*) pass "/uploads reaches the API through the web service" ;;
    "200 text/html"*) fail "/uploads returns the SPA's HTML: the web service is not proxying it to the API (check UPLOADS_UPSTREAM)" ;;
    "404"*) warn "/uploads/verify-persist.txt not found: expected if you have not run this inside the api container yet" ;;
    "502"*) fail "/uploads -> 502: UPLOADS_UPSTREAM is unset on the web service" ;;
    *) warn "/uploads/verify-persist.txt -> ${ctype:-no response}" ;;
  esac
fi

echo
echo "${B}Result:${N} ${G}$PASS passed${N}, ${Y}$WARN warnings${N}, ${R}$FAIL failed${N}"
[ "$FAIL" -eq 0 ]
