#!/usr/bin/env bash

bd_sql() {
    local node=$1
    shift
    docker compose exec -T "$node" \
        psql -X -v ON_ERROR_STOP=1 -U bd_admin -d bd_klt "$@"
}
