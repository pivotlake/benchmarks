# TPC-DS

The 99 TPC-DS queries on pivot, over parquet files written by pivot: on the
local disk, and the same files in S3.

| engine | reads |
|---|---|
| `pivot` | the parquet files in place |
| `pivot-s3` | the same parquet files in an S3 bucket |

This suite is written for pivot's `main`: its `CREATE TABLE ... SORTED BY`,
and the queries main runs that the 0.1.1 release does not. Until a release
has them, give it a pivot built from main:

```sh
export PIVOT_BINARY=~/pivot/target/release/pivot
./run-all.sh 100 pivot-s3                          # over the files in S3
DATASETS_URL=s3://pivotbench/datasets ./run-all.sh 100 pivot   # fetched to the local disk
BENCH_QUERIES="q01 q03 q07" ./run-all.sh 100 pivot # only these queries
```

It runs exactly like `../tpch` (see its README): a power run, the queries back
to back in one session from a cold start, timed end to end, with the same
engine scripts and driver, and this suite's schema, queries and generator.
A query that fails ends a power run without a score, so while pivot cannot
run all 99 (see [Queries](#queries)), `BENCH_QUERIES` names the ones to run.

`pivot-s3` reads `DATASETS_URL/tpcds/sf<N>`, the dataset `../lib/dataset.sh`
built there (`s3://pivotbench/datasets` by default, which holds SF100), and
keeps its datastore beside it in the bucket (`sf<N>-pivot/`), as the TPC-H
README's [Reading from S3](../tpch/README.md#reading-from-s3) describes. Unlike
TPC-H's, it needs no user's access key: main's server signs with the
credentials in its environment, a role's session token included, or as the
instance's role.

## Data

`data/generate.sh` generates the 24 tables with dsdgen, the TPC's own
generator, as DuckDB's `tpcds` extension runs it (DuckDB 2.0.1, pinned so a
scale factor always gives the same rows), and writes them as parquet with the
column types of `pivot/create.sql`: the spec's, with `INTEGER` surrogate keys
and `DECIMAL(7,2)` money, and `VARCHAR` for every `char(n)`. A fact table's
key columns and the dimension keys they join have the same type, which
pivot's join filters need.

`../lib/pivot-style.sh` then rewrites them into the files pivot itself
writes, as for TPC-H: each table is copied into a pivot table with its sort
key and settled with `COMPACT FINAL` (131,072-row row groups, Snappy, min/max
statistics on every column, files of up to 1 GiB). Building a dataset takes
the same pivot from main, and `PIVOT_TABLE_FORMAT=delta`, since main's tables
are Iceberg by default and the script collects a table's files from its Delta
log:

```sh
PIVOT_BINARY=~/pivot/target/release/pivot PIVOT_TABLE_FORMAT=delta PIVOT_COMMIT="main <commit>" \
    ../lib/dataset.sh build . 100 s3://pivotbench/datasets/tpcds/sf100
```

SF100 is 34 GB generated and 26 GB rewritten, 44 files; generating and
rewriting it take 6 minutes on 16 cores. (pivot 0.1.1 cannot rewrite it on a
32 GB machine: its `COMPACT inventory FINAL` merges seven files of 57 million
rows each, and was past 66 GB of memory and swap, still growing, when it was
stopped.)

SF1000 (`s3://pivotbench/datasets/tpcds/sf1000`, written by main 6e66ab85) is
341 GB generated and 257 GB rewritten, 256 files. The same 16 cores with
30 GB of memory generate and rewrite it in 65 minutes, about half of it
each, and upload it in 6; the build peaks at 28 GB of memory and 1.3 TB of
disk (the DuckDB database dsdgen fills, the generated files, and pivot's
tables before and after compaction).

Every file is sorted by the key, but main's `COMPACT FINAL` does not leave
every table sorted across its files: at SF100, 5 of `store_sales`' 10 files
and 4 of `catalog_sales`' 9 still overlap in their dates. They are the files
that hold the rows whose date key is NULL (4.5% of `store_sales`; NULLs sort
first). A range of dates still reads only its own row groups of each file,
and the measurements below are of this layout. SF1000 is laid out the same
way: 44 of `store_sales`' 99 files and 31 of `catalog_sales`' 79 hold such
rows.

## Sort order

| table | sorted by |
|---|---|
| `store_sales` | `ss_sold_date_sk, ss_ticket_number, ss_item_sk` |
| `catalog_sales`, `web_sales` | `*_sold_date_sk, *_order_number, *_item_sk` |
| `store_returns` | `sr_returned_date_sk, sr_ticket_number, sr_item_sk` |
| `catalog_returns`, `web_returns` | `*_returned_date_sk, *_order_number, *_item_sk` |
| `inventory` | `inv_date_sk, inv_item_sk, inv_warehouse_sk` |
| the 17 dimensions | their surrogate key (`d_date_sk`, `i_item_sk`, ...) |

TPC-H and SSB here sort every table by its primary key. A TPC-DS sales
table's primary key is `(item, ticket or order number)`, and sorting by it
scatters every date over the whole table, while the date is what the queries
filter on: of the 67 queries that read `store_sales`, 58 join it to
`date_dim` on `ss_sold_date_sk` (32 of 39 for `catalog_sales`, 29 of 36 for
`web_sales`), nearly always under a filter on the year, the month or a range
of days. That filter is on `date_dim`, not on the fact table, so it prunes
only in an engine that passes the range of the join's keys on to the fact
table's scan. pivot does: a filtered `date_dim` gives the scan a `>= min` and
`<= max` on the date key, and the row groups outside it are never read.
`d_date_sk` grows with the date, so a year or a month is one run of keys.

What other systems publish for TPC-DS:

| layout of the sales and returns tables | systems |
|---|---|
| sorted by `(date, item, ticket/order number)` | Doris, StarRocks (its SF500 and SF1000 DDL), Hologres |
| sorted or clustered by the date alone | Redshift (sort key), Databricks liquid clustering, Actian Vector |
| partitioned by the date | Spark and Delta (spark-sql-perf), Hive, Impala, Trino, Greenplum |
| sorted by the primary key, `(item, ticket/order number)` | ClickHouse, StarRocks (its SF100 DDL), SingleStore |

`inventory` is `(date, item, warehouse)` nearly everywhere, and every system
keys the dimensions by their surrogate key. The date leads wherever the
layout was tuned; the item leads only where the spec's primary key was taken
as it is.

After the date, the ticket or order number rather than the item: it is the
order dsdgen emits, the rows of one ticket stay together, and the columns
that are the same for all of them (customer, address, demographics, store,
time) compress to runs. A day of `store_sales` at SF100 is about 158,000
rows, little more than one row group, so the second column prunes nothing
either way.

Measured at SF100 on a c8gn.4xlarge (16 cores, 32 GB, gp3), each order
written by pivot main (9d0e74df) and read by it and by DuckDB 2.0.1 over the
same files, a query at a time: the cold pass, and the better of two warm ones
per query, summed over the queries the engine ran in all three orders (55 on
pivot, 99 on DuckDB).

| order of the sales and returns tables | size | pivot, cold | pivot, warm | DuckDB, cold | DuckDB, warm |
|---|---|---|---|---|---|
| date, ticket/order number, item (this suite) | 26.1 GB | 16.0 s | 13.4 s | 62.7 s | 58.4 s |
| date, item, ticket/order number | 31.0 GB | 18.5 s | 15.6 s | 63.9 s | 58.4 s |
| item, ticket/order number (the primary key) | 32.8 GB | 50.1 s | 31.5 s | 108.9 s | 94.3 s |

By the primary key, 43 of pivot's 55 queries are more than 10% (and 50 ms)
slower than by the date and item, and 3 faster; 70 and 2 of DuckDB's 99. (pivot's are not a release's
times: the binary was a plain `cargo build --release`, without the profile a
release is built with.)

The returns tables are sorted by the date they were returned on, which is
what their own date filters are on. They are a tenth of the sales tables and
are mostly joined to them on `(item, ticket or order number)`, a hash join in
pivot whatever the order.

Partitioning by the date instead would put each of some 1,800 days in a file
of its own, one row group each, for the pruning the sort already gives.

## Queries

`queries/` holds the 99 query texts DuckDB ships with its `tpcds` extension:
the official templates with their default substitution parameters, one
statement per query (of the two that the templates of q14, q23, q24 and q39
hold, DuckDB keeps one), with `NULLS FIRST` spelled out in the ORDER BYs of 45.
DuckDB's reference answers for them are in its repository
(`extension/tpcds/dsdgen/answers/sf1`, `sf100`).

pivot main (9d0e74df) runs 58 of them at SF100; on a c8gn.4xlarge their
power run takes 23.4 s on the local disk and 27.1 s over S3:

```sh
BENCH_QUERIES="q01 q02 q03 q04 q06 q07 q11 q12 q13 q15 q19 q20 q21 q24 q25 q26 q27 q30 q31 q32 q33 q34 q37 q42 q43 q44 q45 q46 q48 q50 q52 q54 q55 q56 q58 q59 q60 q62 q64 q65 q68 q69 q71 q73 q74 q75 q78 q79 q81 q82 q83 q85 q91 q92 q93 q96 q98 q99"
```

Their results are DuckDB's reference answers, for the 55 that have one at
SF100, but for q34, where DuckDB 2.0.1 itself differs from the stored answer;
at SF1 all 59 that run match. The other 41, by what stops them:

| queries | pivot's error |
|---|---|
| q09 q23 q28 q61 q77 q88 q90 | `Unsupported operator type: CROSS_PRODUCT` |
| q18 q22 q67 q70 q86 | `Unsupported aggregate function: combine_aggr` (ROLLUP) |
| q47 q53 q57 q63 q89 | `window aggregate avg is not supported; only a plain sum is` |
| q29 q40 q66 q76 | `Column 'v0' is declared as non-nullable but contains null values` |
| q14 q38 q87 | `joins must have an equality condition or exactly one comparison, got 3 comparisons` (INTERSECT, EXCEPT) |
| q05 q80 q84 | `Unsupported scalar function: concat` |
| q36 q49 | `Unsupported type for group by of column ...: Float64` |
| q16 q94 | `Unsupported aggregate expression: ... CountDistinct` |
| q51 q97 | `Unsupported join type: FULL` |
| q10 q35 | `Unsupported delim join type: MARK` |
| q17 q39 | `Unsupported aggregate function: stddev_samp` |
| q08 q41 | `Unsupported range join type: SEMI`, `RIGHT` |
| q72 | `Invalid date arithmetic operation: Date32 + Int32` |
| q95 | `Table Function with name web_sales does not exist!` |

The non-nullable error depends on the data and its layout: q20 and q66 fail
with it at SF1, q40, q66 and q76 at SF100, and q29 only in this suite's
order, not when the item is sorted before the ticket number.

At SF1000 a c8gn.4xlarge (16 cores, 30 GB) loads the tables from the bucket
in 8 s and main 6e66ab85 runs 51 of the 58, each once from a cold start
over S3, in 209 s between them. q04, q11, q65, q75, q78 and q85 stop with
`evict: still no evictable memory`: they need more working memory than the
machine's buffer pool holds. q25 fails with the non-nullable error.
