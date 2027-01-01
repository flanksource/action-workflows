#!/bin/bash
# Runs sign.sh against fake-azure.py, and leaves the signed files in the given folder.
#   test.sh <folder>
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1"
cd "$1"
python=$(command -v python3 || command -v python)
"$python" "$here/fake-azure.py" . 8791 &
trap 'kill $!' EXIT
for _ in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:8791 && break; sleep 0.2; done

export RUNNER_TEMP=${RUNNER_TEMP:-$PWD} GITHUB_OUTPUT=$PWD/output GITHUB_STEP_SUMMARY=$PWD/summary
export ACTIONS_ID_TOKEN_REQUEST_URL='http://127.0.0.1:8791/github?api-version=2.0' ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token

config() {
  jq -cn --arg client "$1" '{authority: "http://127.0.0.1:8791", tenant_id: "test-tenant", client_id: $client,
    endpoint: "http://127.0.0.1:8791", account: "test-account", profile: "test-profile"}'
}
sign() { : > "$GITHUB_OUTPUT"; SIGNING_CONFIG=$1 SIGNING_FILES=$2 bash "$here/../sign.sh"; }
refuses() {
  local expected=$1 output
  shift
  if output=$(sign "$@" 2>&1); then echo "expected a failure: $expected"; exit 1; fi
  grep -q "$expected" <<< "$output" || { echo "expected: $expected"; echo "$output"; exit 1; }
  echo "ok: refuses with '$expected'"
}

printf 'package main\nfunc main() {}\n' > main.go
GOOS=windows GOARCH=amd64 go build -o amd64.exe main.go
GOOS=windows GOARCH=arm64 go build -o arm64.exe main.go
cp amd64.exe unsigned.exe

sign "" "*.exe"
grep -qx signed=false output
cmp amd64.exe unsigned.exe
echo "ok: does nothing without a config"

refuses "No file matches missing" "$(config test-client)" "missing*.exe"
refuses "The signing config has no tenant_id" '{}' "amd64.exe"
refuses "No matching federated identity record found" "$(config other-client)" "amd64.exe"
ACTIONS_ID_TOKEN_REQUEST_URL='' refuses "id-token: write" "$(config test-client)" "amd64.exe"
cmp amd64.exe unsigned.exe

files=$'amd64.exe\narm*.exe'
[ ! -f test.msi ] || files+=$'\ntest.msi'
sign "$(config test-client)" "$files"
grep -qx signed=true output
if cmp -s amd64.exe unsigned.exe; then echo "amd64.exe was not signed"; exit 1; fi
rm key.pem
