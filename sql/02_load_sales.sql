-- Checks the file in stg.sales and loads the good rows. Safe to run again with the same file.
CREATE OR ALTER PROCEDURE etl.load_sales
  @file_name varchar(100), @run_id varchar(50), @max_reject_pct int
AS
BEGIN
  SET NOCOUNT ON;
  SET XACT_ABORT ON;

  -- 1. Turn text into real types. TRY_CONVERT gives NULL for a value that does not fit.
  SELECT *,
    ROW_NUMBER() OVER (PARTITION BY order_number, line_number ORDER BY (SELECT NULL)) AS copy_number,
    TRY_CONVERT(int, line_number) AS t_line,
    TRY_CONVERT(date, order_date, 23) AS t_date,
    TRY_CONVERT(int, quantity) AS t_quantity,
    TRY_CONVERT(decimal(19, 4), unit_price) AS t_price,
    TRY_CONVERT(decimal(19, 4), tax) AS t_tax
  INTO #typed
  FROM stg.sales;
  DELETE stg.sales; -- staging holds emails, so do not keep it, even when the file is refused

  -- 2. Give every bad row one reason.
  SELECT *, CASE
      WHEN order_number IS NULL OR LEN(order_number) > 20 OR t_line IS NULL THEN 'bad order or line number'
      WHEN t_date IS NULL OR t_date NOT BETWEEN '2019-01-01' AND '2030-12-31' THEN 'bad order date'
      WHEN customer_name IS NULL OR LEN(customer_name) > 200 OR email IS NULL THEN 'bad customer'
      WHEN item IS NULL OR LEN(item) > 200 THEN 'bad item'
      WHEN t_quantity IS NULL OR t_quantity < 1 THEN 'bad quantity'
      WHEN t_price IS NULL OR t_price < 0 THEN 'bad unit price'
      WHEN t_tax IS NULL OR t_tax < 0 THEN 'bad tax'
      WHEN copy_number > 1 THEN 'duplicate in file'
    END AS reason
  INTO #checked
  FROM #typed;

  DECLARE @total int = (SELECT COUNT(*) FROM #checked);
  DECLARE @rejected int = (SELECT COUNT(*) FROM #checked WHERE reason IS NOT NULL);
  DECLARE @loaded int, @message nvarchar(400);

  -- Saved before the load, so you can see what was wrong even when the file is refused.
  DELETE etl.rejected_sales WHERE file_name = @file_name;
  INSERT etl.rejected_sales
  SELECT @file_name, reason, order_number, line_number, order_date, item, quantity, unit_price, tax
  FROM #checked WHERE reason IS NOT NULL;

  IF @total = 0 OR @rejected * 100.0 / @total > @max_reject_pct
  BEGIN
    INSERT etl.load_log (run_id, file_name, status, rows_in_file, rows_loaded, rows_already_loaded, rows_rejected)
    VALUES (@run_id, @file_name, 'refused', @total, 0, 0, @rejected);
    SET @message = CONCAT(@file_name, ' refused: ', @rejected, ' of ', @total, ' rows are bad, the limit is ', @max_reject_pct, '%');
    THROW 50001, @message, 1;
  END;

  -- 3. Keep only the order lines that are not in the warehouse yet.
  SELECT c.order_number, c.t_line AS line_number, c.t_date AS order_date, c.customer_name,
         CONVERT(binary(32), HASHBYTES('SHA2_256', LOWER(TRIM(c.email)))) AS email_hash,
         c.item, c.t_quantity AS quantity, c.t_price AS unit_price, c.t_tax AS tax
  INTO #new
  FROM #checked AS c
  WHERE c.reason IS NULL
    AND NOT EXISTS (SELECT 1 FROM dw.fact_sales AS f
                    WHERE f.order_number = c.order_number AND f.line_number = c.t_line);

  BEGIN TRANSACTION;

  -- 4. Customers: one row each, with the name from their newest order.
  WITH newest AS (
    SELECT *, ROW_NUMBER() OVER (PARTITION BY email_hash ORDER BY order_date DESC, order_number DESC) AS n FROM #new
  )
  MERGE dw.dim_customer AS t
  USING (SELECT * FROM newest WHERE n = 1) AS s ON t.email_hash = s.email_hash
  WHEN MATCHED AND s.order_date >= t.last_order_date
    THEN UPDATE SET customer_name = s.customer_name, last_order_date = s.order_date
  WHEN NOT MATCHED THEN INSERT (email_hash, customer_name, last_order_date)
    VALUES (s.email_hash, s.customer_name, s.order_date);

  -- 5. Products: find the days when a price differs from the price before it.
  WITH prices AS (
    SELECT n.item, n.order_date, MAX(n.unit_price) AS price, MAX(p.list_price) AS current_price
    FROM #new AS n
    LEFT JOIN dw.dim_product AS p ON p.item = n.item AND p.is_current = 1
    WHERE p.item IS NULL OR n.order_date > p.valid_from
    GROUP BY n.item, n.order_date
  ), steps AS (
    SELECT *, LAG(price, 1, current_price) OVER (PARTITION BY item ORDER BY order_date) AS price_before FROM prices
  )
  SELECT item, price,
         CASE WHEN price_before IS NULL THEN '1900-01-01' ELSE order_date END AS valid_from
  INTO #changes
  FROM steps
  WHERE price_before IS NULL OR price <> price_before;

  -- Close the current version, then add the new ones.
  UPDATE p SET valid_to = c.first_change, is_current = 0
  FROM dw.dim_product AS p
  JOIN (SELECT item, MIN(valid_from) AS first_change FROM #changes GROUP BY item) AS c ON c.item = p.item
  WHERE p.is_current = 1;

  INSERT dw.dim_product (item, category, list_price, valid_from, valid_to, is_current)
  SELECT item,
    CASE WHEN item LIKE 'Mountain-[0-9]%' OR item LIKE 'Road-[0-9]%' OR item LIKE 'Touring-[0-9]%'
         THEN 'Bikes' ELSE 'Accessories and clothing' END,
    price, valid_from,
    LEAD(valid_from, 1, '9999-12-31') OVER (PARTITION BY item ORDER BY valid_from),
    CASE WHEN LEAD(valid_from) OVER (PARTITION BY item ORDER BY valid_from) IS NULL THEN 1 ELSE 0 END
  FROM #changes;

  -- 6. Sales: each one points to the product version that was valid on its order date.
  INSERT dw.fact_sales
  SELECT n.order_number, n.line_number, n.order_date, c.customer_key, p.product_key,
         n.quantity, n.unit_price, n.tax, @file_name
  FROM #new AS n
  JOIN dw.dim_customer AS c ON c.email_hash = n.email_hash
  JOIN dw.dim_product AS p ON p.item = n.item AND n.order_date >= p.valid_from AND n.order_date < p.valid_to;
  SET @loaded = @@ROWCOUNT;

  IF @loaded <> (SELECT COUNT(*) FROM #new)
    THROW 50002, 'Some rows found no customer or product version. Nothing was loaded.', 1;

  INSERT etl.load_log (run_id, file_name, status, rows_in_file, rows_loaded, rows_already_loaded, rows_rejected)
  VALUES (@run_id, @file_name, 'loaded', @total, @loaded, @total - @rejected - @loaded, @rejected);

  COMMIT;
END
GO
-- Checks the whole warehouse. The pipeline fails if one of these is not true.
CREATE OR ALTER PROCEDURE etl.check_warehouse
AS
BEGIN
  SET NOCOUNT ON;
  IF (SELECT COUNT(*) FROM dw.fact_sales) <> (SELECT COALESCE(SUM(rows_loaded), 0) FROM etl.load_log)
    THROW 50010, 'The number of sales does not match the load log.', 1;
  IF EXISTS (SELECT 1 FROM dw.dim_product GROUP BY item HAVING SUM(CAST(is_current AS int)) <> 1)
    THROW 50011, 'A product does not have exactly one current version.', 1;
  IF EXISTS (
    SELECT 1 FROM (SELECT valid_to, LEAD(valid_from, 1, '9999-12-31') OVER (PARTITION BY item ORDER BY valid_from) AS next_from
                   FROM dw.dim_product) AS v
    WHERE valid_to <> next_from)
    THROW 50012, 'A product has a gap or an overlap between versions.', 1;
END
GO
