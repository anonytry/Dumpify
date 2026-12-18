#!/usr/bin/env bash
set -uo pipefail

RED='\033[0;31m'; GRN='\033[0;32m'; YLW='\033[0;33m'; CYN='\033[0;36m'; BLD='\033[1m'; DIM='\033[2m'; RST='\033[0m'
ok()   { echo -e "  ${GRN}✓${RST} $*"; }
fail() { echo -e "  ${RED}✗${RST} $*"; }
warn() { echo -e "  ${YLW}!${RST} $*"; }
info() { echo -e "  ${CYN}i${RST} $*"; }
die()  { fail "$*"; exit 1; }

prompt() { # var prompt
  local __v="$1" __p="$2" __ans=""
  if [[ -t 0 ]]; then
    read -r -e -p "$__p" __ans
  elif [[ -r /dev/tty ]]; then
    read -r -e -p "$__p" __ans < /dev/tty
  else
    return 1
  fi
  printf -v "$__v" '%s' "$__ans"
}
prompt_secret() {
  local __v="$1" __p="$2" __ans=""
  if [[ -t 0 ]]; then
    read -r -s -p "$__p" __ans; echo "" >&2
  elif [[ -r /dev/tty ]]; then
    read -r -s -p "$__p" __ans < /dev/tty; echo "" >&2
  else
    return 1
  fi
  printf -v "$__v" '%s' "$__ans"
}

check_deps() {
  local missing=()
  for cmd in curl jq git; do command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd"); done
  [[ ${#missing[@]} -eq 0 ]] || die "Missing deps: ${missing[*]}"
}

api() { # method url [data]
  local method="$1" url="$2" data="${3:-}"
  local hdr body
  hdr=$(mktemp); body=$(mktemp)
  local code
  if [[ -n "$data" ]]; then
    code=$(curl -sS -X "$method" -H "Authorization: token $G_TOKEN" -H "Accept: application/vnd.github+json" -H "Content-Type: application/json" -o "$body" -D "$hdr" -w '%{http_code}' --data "$data" "$url" || echo 000)
  else
    code=$(curl -sS -X "$method" -H "Authorization: token $G_TOKEN" -H "Accept: application/vnd.github+json" -o "$body" -D "$hdr" -w '%{http_code}' "$url" || echo 000)
  fi
  printf '%s\n' "$code"; cat "$hdr"; printf '\n---BODY---\n'; cat "$body"
  rm -f "$hdr" "$body"
}

input_fork() {
  local tries=0
  while true; do
    echo -e "\n${BLD}Fork URL${RST}"
    echo -e "  ${DIM}https://github.com/you/Dumpify${RST}"
    local url=""
    prompt url "  > " || die "No TTY for input"
    url=$(printf '%s' "$url" | sed 's|/$||;s|\.git$||' | tr -d '\r')
    local user repo
    user=$(printf '%s' "$url" | sed -E 's|.*github\.com[:/]||' | cut -d'/' -f1)
    repo=$(printf '%s' "$url" | sed -E 's|.*github\.com[:/]||' | cut -d'/' -f2)
    if [[ -n "$user" && -n "$repo" ]]; then
      printf "  Checking... "
      local code
      code=$(curl -sS -o /dev/null -w '%{http_code}' "https://api.github.com/repos/$user/$repo" || echo 000)
      if [[ "$code" == "200" ]]; then ok "$user/$repo"; G_USER="$user"; G_REPO="$repo"; return 0; fi
      fail "Repository not found (HTTP $code)"
    else
      fail "Invalid format"
    fi
    tries=$((tries+1)); [[ $tries -lt 3 ]] || die "Too many attempts"
  done
}

input_token() {
  local tries=0
  while true; do
    echo -e "\n${BLD}GitHub token${RST}"
    echo -e "  ${DIM}needs repo/workflow access for your fork${RST}"
    local token=""
    prompt_secret token "  > " || die "No TTY for input"
    token=$(printf '%s' "$token" | tr -d '\r\n' | xargs)
    [[ -n "$token" ]] || { fail "Empty"; tries=$((tries+1)); [[ $tries -lt 3 ]] || die "Too many attempts"; continue; }
    printf "  Verifying... "
    local hdr body login scopes
    hdr=$(mktemp); body=$(curl -sS -D "$hdr" -H "Authorization: token $token" -H "Accept: application/vnd.github+json" "https://api.github.com/user" || true)
    login=$(printf '%s' "$body" | jq -r '.login // empty' 2>/dev/null || true)
    scopes=$(grep -i '^x-oauth-scopes:' "$hdr" 2>/dev/null | head -1 | sed 's/^[^:]*: *//' | tr -d '\r' || true)
    rm -f "$hdr"
    if [[ -z "$login" ]]; then fail "Invalid token"; tries=$((tries+1)); [[ $tries -lt 3 ]] || die "Too many attempts"; continue; fi
    if [[ "$login" != "$G_USER" ]]; then fail "Token belongs to $login (expected $G_USER)"; tries=$((tries+1)); [[ $tries -lt 3 ]] || die "Too many attempts"; continue; fi
    ok "$login"
    if [[ -n "$scopes" && "$scopes" != *"repo"* && "$scopes" != *"workflow"* ]]; then
      warn "Token scopes may be insufficient ($scopes). Need repo/workflow."
    fi
    G_TOKEN="$token"; return 0
  done
}

input_url() {
  echo -e "\n${BLD}ROM / OTA URL${RST}"
  local ota_url=""
  prompt ota_url "  > " || die "No TTY for input"
  ota_url=$(printf '%s' "$ota_url" | tr -d '\r' | xargs)
  [[ -n "$ota_url" ]] || die "Empty URL"
  printf "  Checking... "
  local code
  code=$(curl -sS -I -o /dev/null -w '%{http_code}' --max-time 20 -L "$ota_url" || echo 000)
  if [[ "$code" =~ ^(200|206|301|302|303|307|308)$ ]]; then ok "Reachable (HTTP $code)"; else warn "URL check returned HTTP $code (continuing)"; fi
  G_OTA_URL="$ota_url"
}

maybe_cleanup_branches() {
  echo -e "\n${BLD}Branches${RST}"
  printf "  Scanning... "
  local branches
  branches=$(curl -sS -H "Authorization: token $G_TOKEN" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$G_USER/$G_REPO/branches?per_page=100" | jq -r '.[].name // empty' | grep -v '^master$' | grep -v '^main$' || true)
  if [[ -z "$branches" ]]; then ok "No existing dump branches"; return 0; fi
  echo ""; warn "Existing dump branches found:"
  while IFS= read -r b; do [[ -n "$b" ]] && echo "      $b"; done <<< "$branches"
  echo ""; local confirm=""
  prompt confirm "  Delete them before new dump? [y/N] " || confirm="N"
  [[ "$confirm" =~ ^[Yy]$ ]] || { info "Keeping existing branches"; return 0; }

  printf "  Checking delete permission... "
  local pcode
  pcode=$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE -H "Authorization: token $G_TOKEN" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$G_USER/$G_REPO/git/refs/heads/__dumpify_perm_test__" || echo 000)
  # 404/422 means endpoint reachable/auth ok enough to attempt; 401/403 means no permission
  if [[ "$pcode" == "401" || "$pcode" == "403" ]]; then
    fail "No delete permission (HTTP $pcode)"; echo "    Token needs contents write access."; return 1
  fi
  ok "ok"

  while IFS= read -r b; do
    [[ -n "$b" ]] || continue
    local enc resp code
    enc=$(jq -rn --arg v "$b" '$v|@uri')
    resp=$(curl -sS -w $'\n%{http_code}' -X DELETE -H "Authorization: token $G_TOKEN" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$G_USER/$G_REPO/git/refs/heads/$enc" || true)
    code=$(printf '%s' "$resp" | tail -n1)
    case "$code" in
      204) echo "      $b — deleted" ;;
      404|422) echo "      $b — already gone" ;;
      401|403) fail "$b — no permission (HTTP $code)"; return 1 ;;
      *) fail "$b — HTTP $code"; return 1 ;;
    esac
  done <<< "$branches"
}

trigger() {
  echo -e "\n${BLD}Trigger${RST}"
  printf "  Starting workflow... "
  local payload resp code
  payload=$(jq -n --arg url "$G_OTA_URL" '{ref:"master", inputs:{urls:$url}}')
  resp=$(curl -sS -w $'\n%{http_code}' -X POST -H "Authorization: token $G_TOKEN" -H "Accept: application/vnd.github+json" -H "Content-Type: application/json" "https://api.github.com/repos/$G_USER/$G_REPO/actions/workflows/dump.yml/dispatches" --data "$payload" || true)
  code=$(printf '%s' "$resp" | tail -n1)
  if [[ "$code" != "204" ]]; then
    fail "Dispatch failed (HTTP $code)"
    printf '%s\n' "$resp" | sed '$d' | sed 's/^/    /'
    return 1
  fi
  ok "dispatched"

  printf "  Waiting for run... "
  sleep 5
  local run_id="" run_url="" i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    local runs
    runs=$(curl -sS -H "Authorization: token $G_TOKEN" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$G_USER/$G_REPO/actions/runs?event=workflow_dispatch&per_page=10" || true)
    run_id=$(printf '%s' "$runs" | jq -r --arg actor "$G_USER" '.workflow_runs[] | select(.path==".github/workflows/dump.yml") | .id' | head -n1)
    run_url=$(printf '%s' "$runs" | jq -r --arg actor "$G_USER" '.workflow_runs[] | select(.path==".github/workflows/dump.yml") | .html_url' | head -n1)
    [[ -n "$run_id" && "$run_id" != "null" ]] && break
    sleep 2
  done
  [[ -n "$run_id" && "$run_id" != "null" ]] || { fail "Run not found"; return 1; }
  ok "run $run_id"
  echo -e "  ${DIM}${run_url}${RST}"
  G_RUN_ID="$run_id"; G_RUN_URL="$run_url"
}

show_failure() {
  local jobs step job_id
  jobs=$(curl -sS -H "Authorization: token $G_TOKEN" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$G_USER/$G_REPO/actions/runs/$G_RUN_ID/jobs?per_page=20" || true)
  step=$(printf '%s' "$jobs" | jq -r '.jobs[0].steps[]? | select(.conclusion=="failure") | .name' | head -n1)
  [[ -n "$step" && "$step" != "null" ]] && echo -e "  ${RED}Failed step:${RST} $step"
  job_id=$(printf '%s' "$jobs" | jq -r '.jobs[0].id // empty')
  if [[ -n "$job_id" ]]; then
    echo -e "  ${DIM}Last logs:${RST}"
    curl -sS -L -H "Authorization: token $G_TOKEN" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$G_USER/$G_REPO/actions/jobs/$job_id/logs" | tail -n 40 | sed 's/^/    /' || true
  fi
}

poll() {
  local t0; t0=$(date +%s)
  local last=""
  while true; do
    local run status conclusion
    run=$(curl -sS -H "Authorization: token $G_TOKEN" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$G_USER/$G_REPO/actions/runs/$G_RUN_ID" || true)
    status=$(printf '%s' "$run" | jq -r '.status // empty')
    conclusion=$(printf '%s' "$run" | jq -r '.conclusion // empty')
    local now elapsed msg
    now=$(date +%s); elapsed=$((now-t0))
    msg="status=${status:-?} elapsed=${elapsed}s"
    if [[ "$msg" != "$last" ]]; then echo "  $msg"; last="$msg"; fi
    if [[ "$status" == "completed" ]]; then
      if [[ "$conclusion" == "success" ]]; then
        ok "Workflow success"
        # show non-default branches (most recent commit first)
        local branches branch
        branches=$(curl -sS -H "Authorization: token $G_TOKEN" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$G_USER/$G_REPO/branches?per_page=100" | jq -r '.[].name // empty' | grep -v '^master$' | grep -v '^main$' || true)
        if [[ -n "$branches" ]]; then
          info "Dump branch(es):"
          while IFS= read -r branch; do
            [[ -n "$branch" ]] || continue
            echo "      https://github.com/$G_USER/$G_REPO/tree/$branch"
          done <<< "$branches"
        else
          warn "No dump branch found (push may have failed). Check run logs: $G_RUN_URL"
        fi
        return 0
      else
        fail "Workflow failed: ${conclusion:-unknown}"
        echo "  $G_RUN_URL"
        show_failure
        return 1
      fi
    fi
    sleep 8
  done
}

main() {
  echo -e "${BLD}  Dumpify${RST}"
  check_deps
  input_fork
  input_token
  input_url
  maybe_cleanup_branches || true
  trigger || exit 1
  poll || exit 1
}
main "$@"
