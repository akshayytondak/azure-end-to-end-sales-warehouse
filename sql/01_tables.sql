-- Schemas: stg = raw text, etl = control and checks, dw = star schema, rpt = views for reports.
SET NOCOUNT ON;
IF SCHEMA_ID('stg') IS NULL EXEC('CREATE SCHEMA stg AUTHORIZATION dbo');
IF SCHEMA_ID('etl') IS NULL EXEC('CREATE SCHEMA etl AUTHORIZATION dbo');
IF SCHEMA_ID('dw')  IS NULL EXEC('CREATE SCHEMA dw AUTHORIZATION dbo');
IF SCHEMA_ID('rpt') IS NULL EXEC('CREATE SCHEMA rpt AUTHORIZATION dbo');
GO
-- Everything is text here, so a bad value is caught by our own rules and not by a failed copy.
IF OBJECT_ID('stg.sales') IS NULL
CREATE TABLE stg.sales (
  order_number nvarchar(400) NULL, line_number nvarchar(400) NULL, order_date nvarchar(400) NULL,
  customer_name nvarchar(400) NULL, email nvarchar(400) NULL, item nvarchar(400) NULL,
  quantity nvarchar(400) NULL, unit_price nvarchar(400) NULL, tax nvarchar(400) NULL
);

IF OBJECT_ID('etl.load_log') IS NULL
CREATE TABLE etl.load_log (
  load_id int IDENTITY PRIMARY KEY, run_id varchar(50) NOT NULL, file_name varchar(100) NOT NULL,
  status varchar(10) NOT NULL, rows_in_file int NOT NULL, rows_loaded int NOT NULL,
  rows_already_loaded int NOT NULL, rows_rejected int NOT NULL,
  finished_at datetime2(0) NOT NULL DEFAULT SYSUTCDATETIME()
);

-- The email is left out on purpose: rejected rows should not become a second copy of personal data.
IF OBJECT_ID('etl.rejected_sales') IS NULL
CREATE TABLE etl.rejected_sales (
  file_name varchar(100) NOT NULL, reason varchar(60) NOT NULL,
  order_number nvarchar(400) NULL, line_number nvarchar(400) NULL, order_date nvarchar(400) NULL,
  item nvarchar(400) NULL, quantity nvarchar(400) NULL, unit_price nvarchar(400) NULL, tax nvarchar(400) NULL
);

IF OBJECT_ID('dw.dim_date') IS NULL
BEGIN
  CREATE TABLE dw.dim_date (
    date_key date PRIMARY KEY, year_number smallint NOT NULL, month_number tinyint NOT NULL,
    month_start date NOT NULL, weekday_name varchar(10) NOT NULL
  );
  INSERT dw.dim_date
  SELECT d, YEAR(d), MONTH(d), DATEFROMPARTS(YEAR(d), MONTH(d), 1), DATENAME(weekday, d)
  FROM (SELECT DATEADD(day, value, CAST('2019-01-01' AS date)) AS d
        FROM GENERATE_SERIES(0, DATEDIFF(day, '2019-01-01', '2030-12-31'))) AS days;
END

-- One row per customer, always the latest name (type 1). The email is stored only as a hash.
IF OBJECT_ID('dw.dim_customer') IS NULL
CREATE TABLE dw.dim_customer (
  customer_key int IDENTITY PRIMARY KEY, email_hash binary(32) NOT NULL UNIQUE,
  customer_name nvarchar(200) NOT NULL, last_order_date date NOT NULL
);

-- One row per product AND price (type 2). valid_to is the first day the row is no longer valid.
IF OBJECT_ID('dw.dim_product') IS NULL
CREATE TABLE dw.dim_product (
  product_key int IDENTITY PRIMARY KEY, item nvarchar(200) NOT NULL,
  category varchar(30) NOT NULL, list_price decimal(19, 4) NOT NULL,
  valid_from date NOT NULL, valid_to date NOT NULL, is_current bit NOT NULL,
  UNIQUE (item, valid_from), CHECK (valid_from < valid_to)
);

IF OBJECT_ID('dw.fact_sales') IS NULL
CREATE TABLE dw.fact_sales (
  order_number varchar(20) NOT NULL, line_number int NOT NULL,
  date_key date NOT NULL REFERENCES dw.dim_date, customer_key int NOT NULL REFERENCES dw.dim_customer,
  product_key int NOT NULL REFERENCES dw.dim_product,
  quantity int NOT NULL, unit_price decimal(19, 4) NOT NULL, tax decimal(19, 4) NOT NULL,
  file_name varchar(100) NOT NULL,
  PRIMARY KEY (order_number, line_number)
);
GO
CREATE OR ALTER VIEW rpt.monthly_sales AS
SELECT d.month_start, p.category, COUNT(DISTINCT f.order_number) AS orders,
       SUM(f.quantity) AS units, SUM(f.quantity * f.unit_price) AS revenue
FROM dw.fact_sales AS f
JOIN dw.dim_date AS d ON d.date_key = f.date_key
JOIN dw.dim_product AS p ON p.product_key = f.product_key
GROUP BY d.month_start, p.category;
GO
-- Units sold at each price of every product whose price changed.
CREATE OR ALTER VIEW rpt.price_history AS
SELECT p.item, p.list_price, p.valid_from, p.valid_to, p.is_current,
       SUM(f.quantity) AS units, SUM(f.quantity * f.unit_price) AS revenue
FROM dw.dim_product AS p
JOIN dw.fact_sales AS f ON f.product_key = p.product_key
WHERE p.item IN (SELECT item FROM dw.dim_product GROUP BY item HAVING COUNT(*) > 1)
GROUP BY p.item, p.list_price, p.valid_from, p.valid_to, p.is_current;
GO
