-- Lets the factory's managed identity fill staging and run the two procedures. It cannot touch the star schema directly.
IF DATABASE_PRINCIPAL_ID('$(FACTORY)') IS NULL
  CREATE USER [$(FACTORY)] FROM EXTERNAL PROVIDER;
GRANT SELECT, INSERT, DELETE ON SCHEMA::stg TO [$(FACTORY)];
GRANT EXECUTE ON etl.load_sales TO [$(FACTORY)];
GRANT EXECUTE ON etl.check_warehouse TO [$(FACTORY)];
GO
