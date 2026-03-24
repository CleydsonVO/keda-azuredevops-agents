#!/bin/bash
set -e

if [ -z "${AZP_URL}" ]; then
  echo 1>&2 "error: missing AZP_URL environment variable"
  exit 1
fi

if [ -n "$AZURE_FEDERATED_TOKEN_FILE" ]; then
  echo "Using workload identity to get token"
  az login --federated-token "$(cat "$AZURE_FEDERATED_TOKEN_FILE")" \
    --service-principal \
    --username "$AZURE_CLIENT_ID" \
    --tenant "$AZURE_TENANT_ID" \
    --allow-no-subscriptions
  # 499b84ac-1321-427f-aa17-267ca6975798 = Azure DevOps resource ID (Microsoft-owned, all regions)
  AZP_TOKEN=$(az account get-access-token \
    --resource "499b84ac-1321-427f-aa17-267ca6975798" \
    --query accessToken --output tsv)
  echo "Token retrieved via workload identity"
elif [ -n "$AZP_CLIENTID" ]; then
  echo "Using service principal credentials to get token"
  az login --allow-no-subscriptions --service-principal --username "$AZP_CLIENTID" --password "$AZP_CLIENTSECRET" --tenant "$AZP_TENANTID"
  AZP_TOKEN=$(az account get-access-token --query accessToken --output tsv)
  echo "Token retrieved via service principal"
fi

if [ -z "${AZP_TOKEN_FILE}" ]; then
  if [ -z "${AZP_TOKEN}" ]; then
    echo 1>&2 "error: missing AZP_TOKEN environment variable"
    exit 1
  fi

  AZP_TOKEN_FILE="/azp/.token"
  echo -n "${AZP_TOKEN}" > "${AZP_TOKEN_FILE}"
fi

unset AZP_CLIENTSECRET
unset AZP_TOKEN

if [ -n "${AZP_WORK}" ]; then
  mkdir -p "${AZP_WORK}"
fi

cleanup() {
  trap "" EXIT

  if [ -e ./config.sh ]; then
    print_header "Cleanup. Removing Azure Pipelines agent..."

    # Refresh token before deregistration (original token may have expired after long-running jobs)
    if [ -n "$AZURE_FEDERATED_TOKEN_FILE" ] && [ -f "$AZURE_FEDERATED_TOKEN_FILE" ]; then
      echo "Refreshing token via workload identity for cleanup..."
      az login --federated-token "$(cat "$AZURE_FEDERATED_TOKEN_FILE")" \
        --service-principal \
        --username "$AZURE_CLIENT_ID" \
        --tenant "$AZURE_TENANT_ID" \
        --allow-no-subscriptions 2>/dev/null || true
      NEW_TOKEN=$(az account get-access-token \
        --resource "499b84ac-1321-427f-aa17-267ca6975798" \
        --query accessToken --output tsv 2>/dev/null) || true
      if [ -n "$NEW_TOKEN" ]; then
        echo -n "$NEW_TOKEN" > "${AZP_TOKEN_FILE}"
        echo "Token refreshed successfully"
      fi
    elif [ -n "$AZP_CLIENTID" ]; then
      echo "Refreshing token via service principal for cleanup..."
      az login --allow-no-subscriptions --service-principal \
        --username "$AZP_CLIENTID" --password "$AZP_CLIENTSECRET" --tenant "$AZP_TENANTID" 2>/dev/null || true
      NEW_TOKEN=$(az account get-access-token --query accessToken --output tsv 2>/dev/null) || true
      if [ -n "$NEW_TOKEN" ]; then
        echo -n "$NEW_TOKEN" > "${AZP_TOKEN_FILE}"
        echo "Token refreshed successfully"
      fi
    fi

    # If the agent has some running jobs, the configuration removal process will fail.
    # So, give it some time to finish the job. Limit retries to avoid infinite loops.
    MAX_RETRIES=5
    RETRY_COUNT=0
    while [ $RETRY_COUNT -lt $MAX_RETRIES ]; do
      ./config.sh remove --unattended --auth "PAT" --token $(cat "${AZP_TOKEN_FILE}") && break

      RETRY_COUNT=$((RETRY_COUNT + 1))
      if [ $RETRY_COUNT -lt $MAX_RETRIES ]; then
        echo "Retrying in 30 seconds... (attempt $RETRY_COUNT/$MAX_RETRIES)"
        sleep 30
      else
        echo "Max retries ($MAX_RETRIES) reached. Exiting without successful deregistration."
      fi
    done
  fi
}

print_header() {
  lightcyan="\033[1;36m"
  nocolor="\033[0m"
  echo -e "\n${lightcyan}$1${nocolor}\n"
}

# Let the agent ignore the token env variables
export VSO_AGENT_IGNORE="AZP_TOKEN,AZP_TOKEN_FILE"

print_header "1. Determining matching Azure Pipelines agent..."

AZP_AGENT_PACKAGES=$(curl -LsS \
    -u user:$(cat "${AZP_TOKEN_FILE}") \
    -H "Accept:application/json" \
    "${AZP_URL}/_apis/distributedtask/packages/agent?platform=${TARGETARCH}&top=1")

AZP_AGENT_PACKAGE_LATEST_URL=$(echo "${AZP_AGENT_PACKAGES}" | jq -r ".value[0].downloadUrl")

if [ -z "${AZP_AGENT_PACKAGE_LATEST_URL}" -o "${AZP_AGENT_PACKAGE_LATEST_URL}" == "null" ]; then
  echo 1>&2 "error: could not determine a matching Azure Pipelines agent"
  echo 1>&2 "check that account "${AZP_URL}" is correct and the token is valid for that account"
  exit 1
fi

print_header "2. Downloading and extracting Azure Pipelines agent..."

curl -LsS "${AZP_AGENT_PACKAGE_LATEST_URL}" | tar -xz & wait $!

source ./env.sh

trap "cleanup; exit 0" EXIT
trap "cleanup; exit 130" INT
trap "cleanup; exit 143" TERM

print_header "3. Configuring Azure Pipelines agent..."

# Despite it saying "PAT", it can be the token through the service principal
./config.sh --unattended \
  --agent "${AZP_AGENT_NAME:-$(hostname)}" \
  --url "${AZP_URL}" \
  --auth "PAT" \
  --token $(cat "${AZP_TOKEN_FILE}") \
  --pool "${AZP_POOL:-Default}" \
  --work "${AZP_WORK:-_work}" \
  --replace \
  --acceptTeeEula & wait $!

print_header "4. Running Azure Pipelines agent..."

chmod +x ./run.sh

# To be aware of TERM and INT signals call ./run.sh
# Running it with the --once flag at the end will shut down the agent after the build is executed
./run.sh "$@" --once & wait $!
