-- Used by the test script to start from zero. Keeps the tables and the calendar.
SET NOCOUNT ON;
DELETE dw.fact_sales; DELETE dw.dim_product; DELETE dw.dim_customer;
DELETE etl.load_log; DELETE etl.rejected_sales; DELETE stg.sales;
GO
