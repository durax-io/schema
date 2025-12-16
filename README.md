# Durax Schema

Shared database schema for [Durax](https://github.com/durax-io) - a multi-language durable execution framework.

## Overview

This repository contains database migrations managed by [dbmate](https://github.com/amacneil/dbmate), providing a language-agnostic way to manage schema across all Durax implementations:

- [edda](https://github.com/durax-io/edda) (Python)
- [romancy](https://github.com/durax-io/romancy) (Go)
- TypeScript, PHP, Ruby (planned)

## Installation

### dbmate

```bash
# macOS
brew install dbmate

# Linux (amd64)
curl -fsSL https://github.com/amacneil/dbmate/releases/latest/download/dbmate-linux-amd64 -o dbmate
chmod +x dbmate
sudo mv dbmate /usr/local/bin/

# Docker
docker run --rm -it ghcr.io/amacneil/dbmate:2 --help
```

## Usage

### Set Database URL

```bash
# PostgreSQL
export DATABASE_URL="postgresql://user:pass@localhost:5432/dbname?sslmode=disable"

# SQLite
export DATABASE_URL="sqlite:./db/development.db"

# MySQL
export DATABASE_URL="mysql://user:pass@localhost:3306/dbname"
```

### Run Migrations

```bash
# Apply all pending migrations
dbmate up

# Rollback the most recent migration
dbmate down

# Check migration status
dbmate status

# Dump current schema to db/schema.sql
dbmate dump
```

### Create New Migration

```bash
dbmate new add_some_feature
# Creates: db/migrations/YYYYMMDDHHmmss_add_some_feature.sql
```

## Migration Format

```sql
-- migrate:up
CREATE TABLE example (
    id INTEGER PRIMARY KEY,
    name TEXT NOT NULL
);

-- migrate:down
DROP TABLE IF EXISTS example;
```

## Integration with Language Implementations

Each language implementation should include this repository as a git submodule:

```bash
git submodule add https://github.com/durax-io/schema.git schema
```

Then run migrations before starting the application:

```bash
cd schema && dbmate up
```

## Supported Databases

- PostgreSQL 13+
- SQLite 3.35+
- MySQL 8.0+

## License

MIT
