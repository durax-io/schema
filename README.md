# Durax Schema

Shared database schema for [Durax](https://github.com/durax-io) - a multi-language durable execution framework.

## Overview

This repository contains database migrations managed by [dbmate](https://github.com/amacneil/dbmate), providing a language-agnostic way to manage schema across all Durax implementations:

- [edda](https://github.com/durax-io/edda) (Python)
- [romancy](https://github.com/durax-io/romancy) (Go)

## Directory Structure

```
db/migrations/
├── postgresql/    # PostgreSQL-specific migrations
├── sqlite/        # SQLite-specific migrations
└── mysql/         # MySQL-specific migrations
```

## Installation

```bash
# macOS
brew install dbmate

# Linux (amd64)
curl -fsSL https://github.com/amacneil/dbmate/releases/latest/download/dbmate-linux-amd64 -o dbmate
chmod +x dbmate && sudo mv dbmate /usr/local/bin/
```

## Usage

### PostgreSQL

```bash
export DATABASE_URL="postgresql://user:pass@localhost:5432/dbname?sslmode=disable"
dbmate -d ./db/migrations/postgresql up
```

### SQLite

```bash
export DATABASE_URL="sqlite:./mydb.sqlite"
dbmate -d ./db/migrations/sqlite up
```

### MySQL

```bash
export DATABASE_URL="mysql://user:pass@localhost:3306/dbname"
dbmate -d ./db/migrations/mysql up
```

### Common Commands

```bash
dbmate status    # Check migration status
dbmate down      # Rollback the most recent migration
dbmate new NAME  # Create a new migration file
```

## Integration

Add this repository as a git submodule:

```bash
git submodule add https://github.com/durax-io/schema.git schema
```

## License

MIT
