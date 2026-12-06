#!/bin/bash
# Runs once, on the very first Postgres start (empty data volume).
# One database + one user per app, so neither app can touch the other's data.
set -euo pipefail
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" <<-EOSQL
	CREATE USER vikunja WITH PASSWORD '${VIKUNJA_DB_PASSWORD}';
	CREATE DATABASE vikunja OWNER vikunja;
	CREATE USER n8n WITH PASSWORD '${N8N_DB_PASSWORD}';
	CREATE DATABASE n8n OWNER n8n;
EOSQL
