#!/usr/bin/env bash
# Runs the pipeline four times and checks the warehouse against the source files, row by row.
# WARNING: it empties the warehouse first.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
get_sqlcmd
SERVER=$(out sqlServerName); DB=$(out databaseName)
BASE="https://management.azure.com$(out factoryId)"
API="api-version=2018-06-01"
SOURCE="https://raw.githubusercontent.com/akshayytondak/fabric-medallion-sample-data/main"
SAMPLES="akshayytondak/azure-end-to-end-sales-warehouse/main/samples"
BAD=0
TMP=$(mktemp -d); trap 'rm -rf "$TMP" "$ERR"' EXIT
wake_sql
sql -i sql/04_empty_warehouse.sql

run() { # optional sample file name; sets RUN and STATUS
  local BODY='{}'
  if [ -n "${1:-}" ]; then BODY="{\"files\":[{\"name\":\"$1\",\"path\":\"$SAMPLES/$1.csv\"}]}"; fi
  RUN=$(az rest --method post --url "$BASE/pipelines/pl_sales_warehouse/createRun?$API" --body "$BODY" --query runId -o tsv)
  while :; do
    STATUS=$(az rest --method get --url "$BASE/pipelineruns/$RUN?$API" --query status -o tsv)
    case "$STATUS" in Succeeded|Failed|Cancelled) return;; esac
    sleep 10
  done
}
check() { # label, expected "status loaded skipped rejected"
  local GOT RESULT=OK
  GOT="$STATUS $(value "SELECT CONCAT(COALESCE(SUM(rows_loaded),0), ' ', COALESCE(SUM(rows_already_loaded),0), ' ', COALESCE(SUM(rows_rejected),0)) FROM etl.load_log WHERE run_id = '$RUN'")"
  if [ "$GOT" != "$2" ]; then RESULT="WRONG, expected $2"; BAD=1; fi
  # shellcheck disable=SC2086
  printf '%-29s %-9s %6s %7s %8s  %s\n' "$1" $GOT "$RESULT"
}
compare() { # source files: rebuild the expected warehouse from them and compare every sale
  sql -h -1 -W -s '|' -Q "SET NOCOUNT ON;
    SELECT f.order_number, f.line_number, CONVERT(char(10), f.date_key, 23), c.customer_name, p.item,
           CONVERT(char(10), p.valid_from, 23), CONVERT(char(10), p.valid_to, 23), p.list_price, f.quantity, f.unit_price, f.tax
    FROM dw.fact_sales f JOIN dw.dim_customer c ON c.customer_key = f.customer_key
    JOIN dw.dim_product p ON p.product_key = f.product_key" > "$TMP/warehouse.txt"
  python3 scripts/compare.py "$TMP/warehouse.txt" "$@" || BAD=1
}

for Y in 2019 2020 2021; do curl -fsSL "$SOURCE/$Y.csv" -o "$TMP/$Y.csv"; done

printf '%-29s %-9s %6s %7s %8s  %s\n' case run loaded skipped rejected result
run;                       check "1 load three yearly files" "Succeeded 32718 0 0"
run;                       check "2 load the same files again" "Succeeded 0 32718 0"
compare "$TMP/2019.csv" "$TMP/2020.csv" "$TMP/2021.csv"
sql -h -1 -W -s ',' -Q "SET NOCOUNT ON; SELECT CONVERT(char(7), month_start, 23), category, orders, units, revenue
  FROM rpt.monthly_sales ORDER BY month_start, category" > monthly_sales.csv
python3 scripts/make_chart.py monthly_sales.csv docs/monthly_revenue.svg

run sales_2022_some_bad;   check "3 file with 4 bad rows of 100" "Succeeded 96 0 4"
run sales_2022_mostly_bad; check "4 file with 6 bad rows of 10" "Failed 0 0 6"
compare "$TMP/2019.csv" "$TMP/2020.csv" "$TMP/2021.csv" samples/sales_2022_some_bad.csv

if [ "$(value "SELECT COUNT(*) FROM stg.sales")" != 0 ]; then echo "  emails left in staging: WRONG"; BAD=1; fi

echo; echo "Rejected rows:"
value "SELECT CONCAT('  ', file_name, ': ', reason, ' x', COUNT(*)) FROM etl.rejected_sales GROUP BY file_name, reason ORDER BY file_name DESC, reason"
echo "Price history of one product:"
value "SELECT CONCAT('  ', valid_from, ' to ', valid_to, '  price ', list_price, '  units ', units) FROM rpt.price_history WHERE item = 'Road-650 Black, 62' ORDER BY valid_from"
exit $BAD
