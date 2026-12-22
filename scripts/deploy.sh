#!/usr/bin/env bash
# Deploys everything into ONE resource group in your current subscription.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
LOCATION="${LOCATION:-eastus}"
FREE_SQL="${FREE_SQL:-true}"

echo "Resource group: $RG ($LOCATION)"
for NS in Microsoft.Sql Microsoft.DataFactory Microsoft.Storage; do
  az provider register --namespace "$NS" --wait
done
az group create --name "$RG" --location "$LOCATION" --output none
az deployment group create --resource-group "$RG" --name warehouse \
  --template-file infra/main.bicep --parameters useFreeLimit="$FREE_SQL" --output none

echo "Creating tables, procedures and the factory's database user..."
get_sqlcmd
SERVER=$(out sqlServerName); DB=$(out databaseName); FACTORY=$(out factoryName)
wake_sql
sql -i sql/01_tables.sql
sql -i sql/02_load_sales.sql
sql -i sql/03_grant_factory.sql -v FACTORY="$FACTORY"
echo "Deployed. Next: ./scripts/run_and_verify.sh"
