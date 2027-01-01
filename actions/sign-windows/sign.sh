#!/bin/bash
# Signs $SIGNING_FILES with the Azure Artifact Signing account in $SIGNING_CONFIG.
set -euo pipefail

JSIGN_VERSION=7.7
JSIGN_SHA256=61045bff112a523422fc0a8aa90b45c3606666608ad07b180809adc25dea4db1

fail() { echo "::error::$*"; exit 1; }

if [ -z "$SIGNING_CONFIG" ]; then
  echo "::notice::Windows signing is not configured, so these files stay unsigned"
  echo "signed=false" >> "$GITHUB_OUTPUT"
  exit 0
fi

setting() {
  jq -er --arg key "$1" '.[$key] // empty' <<< "$SIGNING_CONFIG" | tr -d '\r' ||
    fail "The signing config has no $1" >&2
}
tenant=$(setting tenant_id)
client=$(setting client_id)
endpoint=$(setting endpoint)
account=$(setting account)
profile=$(setting profile)
authority=$(jq -r '.authority // "https://login.microsoftonline.com"' <<< "$SIGNING_CONFIG" | tr -d '\r')

# A pattern that matches nothing means the build changed, not that all is well.
files=()
while IFS= read -r pattern; do
  [ -n "$pattern" ] || continue
  matches=$(compgen -G "$pattern") || fail "No file matches $pattern"
  while IFS= read -r file; do files+=("$file"); done <<< "$matches"
done <<< "$SIGNING_FILES"
[ "${#files[@]}" -gt 0 ] || fail "No files to sign"

[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || fail "Signing needs 'id-token: write' in the job's permissions"

jsign="$RUNNER_TEMP/jsign-$JSIGN_VERSION.jar"
curl -fsSL --retry 3 -o "$jsign" "https://github.com/ebourg/jsign/releases/download/$JSIGN_VERSION/jsign-$JSIGN_VERSION.jar"
[ "$(openssl dgst -sha256 -r < "$jsign" | cut -d ' ' -f 1)" = "$JSIGN_SHA256" ] || fail "jsign-$JSIGN_VERSION.jar has the wrong checksum"

github_token=$(curl -fsS --retry 3 -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
  "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=api://AzureADTokenExchange" | jq -er .value | tr -d '\r')
echo "::add-mask::$github_token"

# Entra explains a refusal, such as a branch it does not trust, in the body.
response=$(curl -sS --retry 3 "$authority/$tenant/oauth2/v2.0/token" \
  -d grant_type=client_credentials \
  --data-urlencode "client_id=$client" \
  --data-urlencode "scope=https://codesigning.azure.net/.default" \
  --data-urlencode "client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer" \
  --data-urlencode "client_assertion=$github_token")
AZURE_TOKEN=$(jq -r '.access_token // empty' <<< "$response" | tr -d '\r')
[ -n "$AZURE_TOKEN" ] || fail "Azure refused the sign-in: $(jq -r '.error_description // .error // "no reason given"' <<< "$response" | head -1)"
echo "::add-mask::$AZURE_TOKEN"
export AZURE_TOKEN

# The certificates last three days. The timestamp is what keeps a signature valid.
java -jar "$jsign" sign --storetype TRUSTEDSIGNING --keystore "$endpoint" --storepass env:AZURE_TOKEN \
  --alias "$account/$profile" --alg SHA-256 --replace \
  --tsaurl http://timestamp.acs.microsoft.com --tsmode RFC3161 --tsretries 5 --tsretrywait 10 \
  "${files[@]}"

echo "signed=true" >> "$GITHUB_OUTPUT"
# shellcheck disable=SC2016 # the backticks are Markdown
printf -- '- Signed `%s`\n' "${files[@]}" >> "$GITHUB_STEP_SUMMARY"
