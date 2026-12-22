# 🚴 End-to-end sales data warehouse on Azure

[![ci](https://github.com/akshayytondak/azure-end-to-end-sales-warehouse/actions/workflows/ci.yml/badge.svg)](https://github.com/akshayytondak/azure-end-to-end-sales-warehouse/actions/workflows/ci.yml) ![Azure Data Factory](https://img.shields.io/badge/Azure%20Data%20Factory-0078D4?logo=microsoftazure&logoColor=white) ![ADLS Gen2](https://img.shields.io/badge/ADLS-Gen2-0078D4) ![Azure SQL](https://img.shields.io/badge/Azure%20SQL-serverless-0078D4) ![Bicep](https://img.shields.io/badge/IaC-Bicep-0078D4) ![License](https://img.shields.io/badge/license-MIT-green)

Three years of raw sales files go in. A checked star schema and a sales report come out. **The warehouse remembers old prices**, so a sale from 2019 still shows the 2019 price after the price goes up.

```mermaid
flowchart LR
  F[(CSV files over HTTPS)] --> B[Bronze: raw copy in ADLS]
  B --> S[Staging: all text]
  S --> C{Too many bad rows?}
  C -- yes --> X[Refuse the file]
  C -- no --> D[Star schema in Azure SQL]
  C -. bad rows .-> R[(Rejected rows, with a reason)]
  D --> K[Check the whole warehouse]
  K --> P[Report views]
```

![Bar chart of monthly revenue from July 2019 to December 2021](docs/monthly_revenue.svg)

*Drawn by the test script from the `rpt.monthly_sales` view.*

## What you will learn
- Building a full pipeline: **raw file → data lake → staging → star schema → report**
- Keeping price history with a **type 2 slowly changing dimension**, and joining each sale to the price of its day
- Sending bad rows to a table with a reason, and refusing a file when too many rows are bad
- Making a load safe to repeat: the same file twice adds nothing
- Connecting everything with a **managed identity**: SQL passwords and storage keys are switched off
- Testing a warehouse with a **second, separate calculation** instead of only counting rows

## Run it yourself
You need an Azure subscription where you are **Owner** (the template assigns roles). Open [Azure Cloud Shell](https://shell.azure.com) in **Bash** mode.

```bash
git clone https://github.com/akshayytondak/azure-end-to-end-sales-warehouse
cd azure-end-to-end-sales-warehouse

az account show --query name -o tsv     # check this is the subscription you want
export LOCATION=eastus                  # any region your subscription allows

./scripts/deploy.sh                     # about 4 minutes
./scripts/run_and_verify.sh             # about 8 minutes, empties the warehouse first
```

The test script runs the pipeline four times, twice with bad data on purpose. Output from a real run:

```
case                          run       loaded skipped rejected  result
1 load three yearly files     Succeeded  32718       0        0  OK
2 load the same files again   Succeeded      0   32718        0  OK
  32718 sales in the warehouse, 32718 expected, revenue 20,928,022.43
  130 products, 28 with a price change: every row matches
3 file with 4 bad rows of 100 Succeeded     96       0        4  OK
4 file with 6 bad rows of 10  Failed         0       0        6  OK
  32814 sales in the warehouse, 32814 expected, revenue 20,982,261.11
  131 products, 28 with a price change: every row matches

Rejected rows:
  sales_2022_some_bad: bad order date x1
  sales_2022_some_bad: bad quantity x1
  sales_2022_some_bad: bad unit price x1
  sales_2022_some_bad: duplicate in file x1
  sales_2022_mostly_bad: bad order date x6

Price history of one product:
  1900-01-01 to 2020-06-03  price 699.0982  units 23
  2020-06-03 to 2022-02-01  price 782.9900  units 43
  2022-02-01 to 9999-12-31  price 799.0000  units 2
```

`Failed` in case 4 is the correct result: the file was refused and nothing from it was loaded.

## The star schema
```mermaid
erDiagram
  dim_date ||--o{ fact_sales : "order date"
  dim_customer ||--o{ fact_sales : "who"
  dim_product ||--o{ fact_sales : "what, at which price"
  dim_product {
    int product_key
    string item
    decimal list_price
    date valid_from
    date valid_to
    bit is_current
  }
  dim_customer {
    int customer_key
    binary email_hash
    string customer_name
  }
  fact_sales {
    string order_number
    int line_number
    int quantity
    decimal unit_price
  }
```

**Products are type 2.** 28 of the 130 products change price in this data. Each price gets its own row with `valid_from` and `valid_to`, and each sale points to the row that was valid on its order date. The test includes a sale from December 2019 that arrives in a 2022 file. It gets the 2019 price.

**Customers are type 1.** One row each, always with the newest name.

## How the checks work
**Staging is all text.** A price of `n/a` would make a typed copy fail. Here it lands as text, and [`etl.load_sales`](sql/02_load_sales.sql) uses `TRY_CONVERT` to find it, give it a reason and carry on with the good rows. If more than 5% of a file is bad, the whole file is refused. Change the limit with the `max_reject_pct` pipeline parameter.

**All or nothing.** Customers, products, sales and the log are written in one transaction.

**Every row is compared.** [`scripts/compare.py`](scripts/compare.py) works out the expected warehouse straight from the source files, in Python, without using the SQL. Then it compares every sale: customer, product, price period, quantity, price and tax.

## Load your own files
Files need the same nine columns, comma-separated, with no header row: order number, line number, order date (`YYYY-MM-DD`), customer, email, item, quantity, unit price, tax. In [Data Factory Studio](https://adf.azure.com), choose **Add trigger → Trigger now** and set `files`:

```json
[{ "name": "sales_2022", "path": "your-account/your-repo/main/sales_2022.csv" }]
```

`path` is added to `https://raw.githubusercontent.com/`. Change that with the `sourceBaseUrl` Bicep parameter. Load files from oldest to newest.

## What it does not do
- **It does not know real price lists.** A new price starts on the day of the first sale at that price.
- **Late files do not rewrite history.** A late sale is joined to the right price period, but it cannot create a new one in the past.
- **Corrections are ignored.** An order line that is already loaded is skipped, even if its values changed.
- **Raw files keep the emails.** The warehouse stores only a hash, but the bronze files are exact copies. A hash can still be matched by someone who knows the email, so treat it as personal data too.
- **The firewall lets in all Azure services**, so that Data Factory and Cloud Shell can connect. They still need an Entra sign-in with rights on the database. For production, look at private endpoints.

## Clean up
```bash
./scripts/teardown.sh    # deletes the resource group and everything in it
```

**Cost:** the database uses the [Azure SQL free offer](https://learn.microsoft.com/azure/azure-sql/database/free-offer) and pauses when the monthly free amount is used up. You pay for pipeline runs ([Data Factory pricing](https://azure.microsoft.com/pricing/details/data-factory/)) and a few MB of storage. There is no trigger, so nothing runs until you start it.

If the free offer is not available to you, run `FREE_SQL=false ./scripts/deploy.sh`. You then pay for the seconds the database is awake. I have not tested this option.

## Good to know
**"Location not allowed" errors.** Some subscriptions limit which regions you can use. List yours, then set `LOCATION` to one of them:

```bash
az policy assignment list --query "[].parameters.listOfAllowedLocations.value" -o json
```

**A sleeping database refuses the first connection.** The free database pauses after an hour without use. The scripts wait for it, and the first pipeline step that needs it tries again up to three times, one minute apart.

## What is in the repo
| Path | Purpose |
|---|---|
| `infra/main.bicep` | Storage, SQL server and database, factory, roles, datasets |
| `adf/pl_sales_warehouse.json` | The pipeline |
| `sql/` | Tables and report views, the load and check procedures, the factory's rights |
| `samples/` | Two small files with bad rows |
| `scripts/` | Deploy, run and verify, compare, chart, tear down |
| `tests/` | Offline checks, run on every push |

## Ideas to extend it
- Connect Power BI to the `rpt` views
- Get the prices from a real price list
- Start the pipeline when a new file lands, as in [azure-event-driven-file-validation](https://github.com/akshayytondak/azure-event-driven-file-validation)

## 👤 Author
**Akshay Tondak**, Microsoft Certified Trainer · [LinkedIn](https://www.linkedin.com/in/akshay-tondak)

Data: fictional Adventure Works sales from [fabric-medallion-sample-data](https://github.com/akshayytondak/fabric-medallion-sample-data). The rows in `samples/` are invented.
