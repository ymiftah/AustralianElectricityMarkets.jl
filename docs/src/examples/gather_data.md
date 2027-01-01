# [Gather and manage market data](@id gather-data)

`AustralianElectricityMarketsData` downloads AEMO NEMWEB archives and writes them as
Hive-partitioned Parquet files. `AustralianElectricityMarkets.Readers` (re-exported from
`AustralianElectricityMarkets`) queries that cache through DuckDB.

## Configure the cache

By default, data is stored in `~/.nemdb_cache`. Pass a `HiveConfiguration` to `aem_connect`
to change the path or storage backend (`"file"`, `"s3"`, or `"gs"`):

```julia
using AustralianElectricityMarkets
using AustralianElectricityMarketsCache: cached_months, get_table

config = HiveConfiguration(
    hive_location = "/path/to/my_cache",
    filesystem = "file",
)
db = aem_connect(config)
```

Close the underlying DuckDB connection when finished:

```julia
close(db)
```

### Remote object storage (`s3` and `gs`)

For Amazon S3 or Google Cloud Storage, pass the bucket prefix as `hive_location` with its scheme
(`"s3://my-bucket/nemdb_cache"`), which also sets `filesystem`, or without it alongside
`filesystem = "s3"` or `"gs"`. `aem_connect`
installs and loads DuckDB's `httpfs` extension automatically. Configure credentials on `db.db`
with a DuckDB `CREATE SECRET` statement before calling `populate` or any reader:

```julia
using DuckDB

db = aem_connect(HiveConfiguration(hive_location = "s3://my-bucket/nemdb_cache"))
DuckDB.execute(db.db, "CREATE SECRET (TYPE s3, PROVIDER credential_chain)")
```

## List supported tables and cached months

`list_available_tables` is exported by `AustralianElectricityMarketsData` and
`AustralianElectricityMarketsCache`:

```julia
using AustralianElectricityMarketsData: list_available_tables

list_available_tables()
```

List the required tables for a network configuration, or inspect which archive months are
already cached for a table:

```julia
table_requirements(RegionalNetworkConfiguration())
table_requirements(NEMDEConfiguration())
cached_months(get_table(db, :DISPATCHPRICE))
```

## Populate the cache

`populate` downloads monthly NEMWEB archives for one table, a list of tables, or all
supported tables:

```julia
using Dates
using AustralianElectricityMarketsData: populate, populate_legacy_archive

# One table
populate(db, :DISPATCHREGIONSUM, Date(2024, 1, 1), Date(2024, 1, 2))

# Tables required by a configuration
populate(
    db, Date(2025, 1, 1), Date(2025, 1, 2);
    tables = table_requirements(NEMDEConfiguration()),
)

# All supported tables
populate(db, Date(2024, 1, 1), Date(2024, 1, 2))
```

`populate` is idempotent per archive month and skips months already present on disk. Pass
`force_new = true` to re-download existing months, for instance when a cached month lacks a column
of its table.

Constraint definitions revised before 2015 live only in NEMWEB's monolithic pre-2015
archives. Backfill them with `populate_legacy_archive`, which extracts only `GENCONDATA`
and the `SPD*CONSTRAINT` tables:

```julia
populate_legacy_archive(db)  # 2009-07 to 2014-12
```

## Query cached tables directly

Use the typed readers (`read_units`, `read_demand`, `read_prices`, `read_offers`, and others)
for standard queries, or call `read_hive` to get a DuckDB SQL source fragment:

```julia
using AustralianElectricityMarkets, DuckDB, DataFrames

db = aem_connect()
source = read_hive(db, :DISPATCHLOAD)
df_raw = DataFrame(DuckDB.execute(db.db, "SELECT * FROM $source LIMIT 10"))
units = read_units(db, DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2))
close(db)
```
