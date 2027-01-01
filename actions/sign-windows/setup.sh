#!/bin/bash
# Sets up the Azure Artifact Signing account that the sign-windows action uses.
# Needs az and gh, signed in as an owner of the subscription and of the repositories.
#
#   setup.sh account                   creates the account, which starts its monthly charge
#   setup.sh connect <validation id>   lets the repositories sign, and turns signing on
#
# Between the two, verify the company in the Azure portal. See the README.
set -euo pipefail

GROUP=${GROUP:-code-signing}
ACCOUNT=${ACCOUNT:-flanksource} # unique across Azure, 3 to 24 letters and numbers
LOCATION=eastus
ENDPOINT=https://eus.codesigning.azure.net # belongs to LOCATION
PROFILE=flanksource-public
APP="GitHub Windows signing"
# Only a release from this branch can sign.
REPOS=(time-kiosk:main mission-control:main canary-checker:master deps:main)

trust() {
  local name=$1 subject=$2
  az ad app federated-credential list --id "$app" --query '[].subject' -o tsv | grep -qxF "$subject" ||
    az ad app federated-credential create --id "$app" -o none --parameters "$(jq -n --arg name "$name" --arg subject "$subject" \
      '{name: $name, subject: $subject, issuer: "https://token.actions.githubusercontent.com", audiences: ["api://AzureADTokenExchange"]}')"
}

case "${1:-}" in
account)
  az provider register --namespace Microsoft.CodeSigning --wait
  az extension add --name artifact-signing --upgrade
  az group create --name "$GROUP" --location "$LOCATION" -o none
  az artifact-signing create --name "$ACCOUNT" --location "$LOCATION" --resource-group "$GROUP" --sku Basic -o none
  echo "Created $ACCOUNT. Now verify the company in the Azure portal."
  ;;
connect)
  validation=${2:?give the identity validation id from the Azure portal}
  az artifact-signing certificate-profile create --resource-group "$GROUP" --account-name "$ACCOUNT" --name "$PROFILE" \
    --profile-type PublicTrust --identity-validation-id "$validation" -o none

  app=$(az ad app list --display-name "$APP" --query '[0].appId' -o tsv)
  [ -n "$app" ] || app=$(az ad app create --display-name "$APP" --query appId -o tsv)
  az ad sp show --id "$app" -o none 2> /dev/null || az ad sp create --id "$app" -o none
  subscription=$(az account show --query id -o tsv)
  az role assignment create -o none \
    --assignee-object-id "$(az ad sp show --id "$app" --query id -o tsv)" --assignee-principal-type ServicePrincipal \
    --role "Artifact Signing Certificate Profile Signer" \
    --scope "/subscriptions/$subscription/resourceGroups/$GROUP/providers/Microsoft.CodeSigning/codeSigningAccounts/$ACCOUNT/certificateProfiles/$PROFILE"

  config=$(jq -cn --arg tenant "$(az account show --query tenantId -o tsv)" --arg client "$app" \
    --arg endpoint "$ENDPOINT" --arg account "$ACCOUNT" --arg profile "$PROFILE" \
    '{tenant_id: $tenant, client_id: $client, endpoint: $endpoint, account: $account, profile: $profile}')
  for entry in "${REPOS[@]}"; do
    repo=${entry%:*} branch=${entry#*:}
    # Repositories made since July 15, 2026 name themselves with their IDs, and older ones can be switched to that.
    ids=$(gh api "repos/flanksource/$repo" --jq '"flanksource@\(.owner.id)/\(.name)@\(.id)"')
    trust "$repo" "repo:flanksource/$repo:ref:refs/heads/$branch"
    trust "$repo-ids" "repo:$ids:ref:refs/heads/$branch"
    gh variable set WINDOWS_SIGNING --repo "flanksource/$repo" --body "$config"
  done
  echo "Signing is on. To turn it off: gh variable delete WINDOWS_SIGNING --repo flanksource/<repo>"
  ;;
*)
  sed -n '2,8s/^# \{0,1\}//p' "$0"
  exit 1
  ;;
esac
