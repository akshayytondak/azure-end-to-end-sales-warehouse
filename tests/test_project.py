"""Offline checks: no Azure account needed. Run with: python -m unittest discover tests"""
import json, pathlib, re, sys, unittest
ROOT = pathlib.Path(__file__).parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
from compare import expected, price_versions, read

def sale(order, day, price, item="Bike", name="Ann", email="ann@example.com"):
    return [order, "1", day, name, email, item, "1", price, "0"]

class Project(unittest.TestCase):
    def setUp(self):
        self.pipeline = json.loads((ROOT / "adf/pl_sales_warehouse.json").read_text())
        self.bicep = (ROOT / "infra/main.bicep").read_text()
        self.load_sql = (ROOT / "sql/02_load_sales.sql").read_text()
        self.steps = self.pipeline["activities"][0]["typeProperties"]["activities"]

    def test_files_never_mix_in_staging(self):
        self.assertEqual(self.pipeline["concurrency"], 1)
        self.assertTrue(self.pipeline["activities"][0]["typeProperties"]["isSequential"])
        self.assertIn("DELETE FROM stg.sales", self.steps[1]["typeProperties"]["sink"]["preCopyScript"])

    def test_mapping_fills_every_staging_column_in_order(self):
        table = re.search(r"CREATE TABLE stg\.sales \((.*?)\n\);", (ROOT / "sql/01_tables.sql").read_text(), re.S).group(1)
        columns = re.findall(r"(\w+) nvarchar", table)
        mappings = self.steps[1]["typeProperties"]["translator"]["mappings"]
        self.assertEqual([m["sink"]["name"] for m in mappings], columns)
        self.assertEqual([m["source"]["ordinal"] for m in mappings], list(range(1, len(columns) + 1)))

    def test_procedure_parameters_match(self):
        header = re.search(r"PROCEDURE etl\.load_sales(.*?)\nAS", self.load_sql, re.S).group(1)
        self.assertEqual(set(re.findall(r"@(\w+)", header)),
                         set(self.steps[2]["typeProperties"]["storedProcedureParameters"]))

    def test_pipeline_references_exist_in_bicep(self):
        used = set(re.findall(r'"referenceName": "(\w+)"', json.dumps(self.pipeline)))
        self.assertEqual(len(used), 5)
        for name in used:
            self.assertIn(f"name: '{name}'", self.bicep)

    def test_no_passwords_and_no_plain_emails(self):
        self.assertIn("azureADOnlyAuthentication: true", self.bicep)
        self.assertIn("allowSharedKeyAccess: false", self.bicep)
        self.assertNotIn("administratorLoginPassword", self.bicep)
        tables = (ROOT / "sql/01_tables.sql").read_text()
        self.assertEqual(len(re.findall(r"\bemail nvarchar", tables)), 1)  # staging only
        # emptied before a file can be refused, so emails never stay behind
        self.assertLess(self.load_sql.index("DELETE stg.sales"), self.load_sql.index("THROW 50001"))

    def test_price_change_starts_a_new_version(self):
        got = price_versions([sale("A", "2020-01-01", "10"), sale("B", "2020-02-01", "10"), sale("C", "2020-03-01", "12")])
        self.assertEqual([(v[0], v[1], int(v[2])) for v in got["Bike"]],
                         [("1900-01-01", "2020-03-01", 10), ("2020-03-01", "9999-12-31", 12)])

    def test_old_sale_keeps_the_old_price(self):
        rows, _ = expected([sale("A", "2020-01-01", "10"), sale("B", "2020-03-01", "12", name="Ann B", email="ANN@example.com")])
        self.assertEqual({(r[0], int(r[7]), r[3]) for r in rows}, {("A", 10, "Ann B"), ("B", 12, "Ann B")})

    def test_sample_files_have_the_bad_rows_we_expect(self):
        self.assertEqual(len(read([ROOT / "samples/sales_2022_some_bad.csv"])), 96)
        self.assertEqual(len(read([ROOT / "samples/sales_2022_mostly_bad.csv"])), 4)

if __name__ == "__main__":
    unittest.main()
