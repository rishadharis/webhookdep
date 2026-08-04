#!/usr/bin/env bash
# Fail if the repo is about to expose secrets or runtime data.
# Run from repo root before git push / making the repo public:
#   bash scripts/check-no-secrets.sh

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

fail=0
warn=0

say_ok()   { echo -e "${GREEN}[ok]${NC} $*"; }
say_fail() { echo -e "${RED}[FAIL]${NC} $*"; fail=1; }
say_warn() { echo -e "${YELLOW}[warn]${NC} $*"; warn=1; }

echo "Checking repository for secrets / private data..."
echo "Root: $ROOT"
echo

# 1) Critical paths must be ignored
for path in .env logs logs/app.log logs/webhook_payloads.jsonl .bearer_token_once.txt; do
  if [[ -e "$path" ]]; then
    if git check-ignore -q "$path" 2>/dev/null; then
      say_ok "ignored: $path"
    else
      say_fail "NOT ignored by git: $path"
    fi
  else
    say_ok "absent (fine): $path"
  fi
done

# 2) Must never be tracked
TRACKED_BAD="$(git ls-files --error-unmatch .env logs 2>/dev/null || true)"
# git ls-files of patterns
while IFS= read -r f; do
  [[ -z "$f" ]] && continue
  case "$f" in
    .env|.env.*|logs/*|*.log|*.jsonl|*.pem|*.key|.bearer_token_once.txt|**/bearer_token*.txt)
      say_fail "tracked sensitive path: $f"
      ;;
  esac
done < <(git ls-files)

# Explicit checks
if git ls-files --error-unmatch .env >/dev/null 2>&1; then
  say_fail ".env is tracked"
else
  say_ok ".env is not tracked"
fi

if git ls-files 'logs/**' '**/*.log' '**/*.jsonl' 2>/dev/null | grep -q .; then
  say_fail "log/jsonl files are tracked:"
  git ls-files 'logs/**' '**/*.log' '**/*.jsonl' || true
else
  say_ok "no log/jsonl files tracked"
fi

# 3) Staged or unstaged content scan (tracked + staged only)
# Scan what git would publish: tracked + currently staged/untracked that match add patterns
SCAN_LIST="$(git ls-files; git diff --cached --name-only 2>/dev/null || true)"
# Also scan source tree files that are not ignored (would be added with git add .)
while IFS= read -r f; do
  [[ -z "$f" || ! -f "$f" ]] && continue
  # skip binary-ish
  case "$f" in
    *.png|*.jpg|*.jpeg|*.gif|*.webp|*.ico|*.woff*|*.zip|*.gz|*.pyc) continue ;;
  esac

  # High-signal secret patterns (not mere words like BEARER_TOKEN=placeholder)
  if grep -nE \
    -e 'BEARER_TOKEN=\s*[^c][A-Za-z0-9+/=_\-]{20,}' \
    -e 'BEARER_TOKEN=\s*[a-f0-9]{32,}' \
    -e '-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----' \
    -e 'AKIA[0-9A-Z]{16}' \
    -e 'ghp_[A-Za-z0-9]{20,}' \
    -e 'xox[baprs]-[A-Za-z0-9-]{10,}' \
    -e 'api[_-]?key\s*[:=]\s*['\''\"]?[A-Za-z0-9_\-]{20,}' \
    "$f" 2>/dev/null | grep -viE 'change-me|example|placeholder|your-|<.*>|generate|openssl' >/tmp/secret_hits.$$ 2>/dev/null; then
    if [[ -s /tmp/secret_hits.$$ ]]; then
      # Only fail if file is tracked or not ignored
      if git check-ignore -q "$f" 2>/dev/null; then
        say_warn "secret-like content in ignored file (will not publish): $f"
      else
        say_fail "secret-like content in publishable file: $f"
        cat /tmp/secret_hits.$$
      fi
    fi
  fi
  rm -f /tmp/secret_hits.$$
done < <(git ls-files; git ls-files --others --exclude-standard)

# 4) .env.example must only contain placeholders
if [[ -f .env.example ]]; then
  if grep -nE 'BEARER_TOKEN=\s*(change-me|your-|xxx|placeholder|<.*>)' .env.example >/dev/null \
     || grep -nE 'BEARER_TOKEN=\s*[A-Za-z0-9+/=_\-]{8,}' .env.example | grep -viE 'change-me|your-|xxx|placeholder|example|random-secret' >/dev/null; then
    # Allow known safe placeholders only
    if grep -nE '^BEARER_TOKEN=' .env.example | grep -viE 'change-me|your-|xxx|placeholder|example|random-secret|long-random' >/dev/null; then
      say_fail ".env.example may contain a real token:"
      grep -nE '^BEARER_TOKEN=' .env.example || true
    else
      say_ok ".env.example uses placeholder token"
    fi
  else
    say_ok ".env.example present"
  fi
else
  say_warn ".env.example missing (recommended for public repos)"
fi

# 5) Summary of what would be committed if user runs git add .
echo
echo "Files git would include with: git add .  (preview via dry-run status)"
git status --short --untracked-files=all | head -n 80 || true

echo
if [[ "$fail" -ne 0 ]]; then
  echo -e "${RED}FAILED: fix issues above before publishing.${NC}"
  exit 1
fi

if [[ "$warn" -ne 0 ]]; then
  echo -e "${YELLOW}PASSED with warnings. Review ignored local secrets; do not force-add them.${NC}"
  exit 0
fi

echo -e "${GREEN}PASSED: no private credentials detected in publishable paths.${NC}"
echo "Safe to publish after: git add of source files only (not .env / logs)."
exit 0
