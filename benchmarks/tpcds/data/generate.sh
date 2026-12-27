#!/bin/bash
#
# generate.sh - generate the TPC-DS tables at a scale factor with dsdgen, the
# TPC's own generator as DuckDB's tpcds extension runs it (in parallel, on
# every core), and write them as parquet, one directory per table
# (<dir>/<table>/*.parquet), with the column types of pivot/create.sql. SF100
# is ~35 GB of parquet and takes a few minutes on 16 cores; it needs about
# three times that in disk while it runs (the DuckDB database it generates
# into, removed at the end).
#
# Usage: ./generate.sh <scale factor> <output dir>

set -eu

sf="$1"
out=$(realpath -m "$2")
here=$(cd "$(dirname "$0")" && pwd)

# duckdb-dsdgen 2.0.1: pinned, so a scale factor always yields the same files,
# in its own directory under ~/.duckdb, beside whichever DuckDB the duckdb
# engines install.
version=2.0.1
duckdb="$HOME/.duckdb/cli/$version/duckdb"
if [ ! -x "$duckdb" ]; then
    curl https://install.duckdb.org | DUCKDB_VERSION="$version" sh
fi

db="$out.duckdb"
rm -rf "$out" "$db" "$db.wal" "$db.tmp"
mkdir -p "$out"

# dsdgen makes its own tables in the main schema, typed its own way; the
# suite's schema goes beside them in `spec`, only to name each column's type.
schema=$(sed 's/^) SORTED BY .*;$/);/' "$here/../pivot/create.sql")
"$duckdb" "$db" -c "INSTALL tpcds; LOAD tpcds; CALL dsdgen(sf = $sf);
                    CREATE SCHEMA spec; USE spec; $schema"

tables=$("$duckdb" -readonly -noheader -list "$db" -c "SELECT table_name FROM duckdb_tables() WHERE schema_name = 'spec' ORDER BY table_name")
[ "$(wc -w <<< "$tables")" -eq 24 ]
for table in $tables; do
    columns=$("$duckdb" -readonly -noheader -list "$db" -c "
        SELECT string_agg(column_name || '::' || data_type || ' AS ' || column_name, ', ' ORDER BY column_index)
        FROM duckdb_columns() WHERE schema_name = 'spec' AND table_name = '$table'")
    "$duckdb" -readonly "$db" -c "COPY (SELECT $columns FROM main.$table)
                                  TO '$out/$table' (FORMAT parquet, FILE_SIZE_BYTES '1GB')"
done

rm -rf "$db" "$db.wal" "$db.tmp"
du -sh "$out"
