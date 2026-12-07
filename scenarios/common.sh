#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
source ./bd_sql.sh
hq=hq
moscow=region-moscow
novosibirsk=region-novosibirsk
moscow_id=00000005-0000-4000-8000-000000000004
novosibirsk_id=00000005-0000-4000-8000-000000000005
address=00000005-0000-4000-8000-000000000012
customer=00000007-0000-4000-8000-000000000001
location=00000006-0000-4000-8000-000000000001
product=00000003-0000-4000-8000-000000000002
stock_row="location_id = '$location' AND product_id = '$product'"

sql() { bd_sql "$1" -qAt -c "$2"; }

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

expect() {
    local actual
    actual=$(sql "$1" "$2")
    [[ "$actual" == "$3" ]] || fail "$1: ожидалось [$3], получено [$actual]. SQL: $2"
}

await_value() {
    local attempt actual
    for ((attempt=0; attempt<60; attempt++)); do
        actual=$(sql "$1" "$2")
        if [[ "$actual" == "$3" ]]; then
            return
        fi
        sleep 0.5
    done
    fail "$1: за 30 с ожидалось [$3], получено [$actual]. SQL: $2"
}

reject() {
    local output
    if output=$(sql "$1" "$2" 2>&1); then
        fail "команда неожиданно прошла: $2"
    fi
    [[ "$output" == *"$3"* ]] || fail "ожидалась ошибка [$3], получено [$output]"
}

new_order() {
    sql "$hq" "INSERT INTO orders (order_id, region_address_id, customer_id, created_at)
               VALUES (gen_random_uuid(), '${1:-$moscow_id}', '$customer', now()) RETURNING order_id"
}

new_reservation_sql() {
    printf "INSERT INTO reservations (reservation_id, line_no, order_id, location_id, product_id, quantity)
            VALUES (gen_random_uuid(), %s, '%s', '%s', '%s', %s) RETURNING reservation_id" \
           "${3:-1}" "$1" "$location" "$product" "$2"
}

add_payment() {
    sql "$hq" "INSERT INTO payments (payment_id, order_id, amount, paid_at)
               VALUES (gen_random_uuid(), '$1', $2, ${3:-now()})"
}

await_order_replica() {
    await_value "$1" "SELECT count(*) FROM order_execution_state WHERE order_id = '$2'" 1
}

await_stock_readiness() {
    await_value "$1" "SELECT NOT stock_pending FROM order_execution_state WHERE order_id = '$2'" t
}

await_cancel_rejection() {
    await_value "$hq" "SELECT r.rejection_reason LIKE '%$2%'
        FROM order_cancellation_commands AS c JOIN order_cancellation_results AS r USING (event_id)
        WHERE c.order_id = '$1' ORDER BY c.requested_at DESC LIMIT 1" t
}

add_delivery() {
    local node=${3:-$moscow}
    await_order_replica "$node" "$1"
    sql "$node" "INSERT INTO deliveries (order_id, destination_address_id, delivery_status)
               VALUES ('$1', '$address', '${2:-NEW}')"
}

add_pickup() {
    local node=${3:-$moscow}
    local pickup_location=$location
    if [[ "$node" == "$novosibirsk" ]]; then
        pickup_location=00000006-0000-4000-8000-000000000002
    fi
    await_order_replica "$node" "$1"
    sql "$node" "INSERT INTO pickups (order_id, location_id, pickup_at)
                 VALUES ('$1', '$pickup_location', ${2:-NULL})"
}

order_query() {
    printf "SELECT s.name FROM %s JOIN order_statuses AS s USING (status_id) WHERE order_id = '%s'" "${2:-orders}" "$1"
}

order_update() {
    printf "UPDATE %s SET status_id = (SELECT status_id FROM order_statuses WHERE name = '%s') WHERE order_id = '%s'" \
           "${3:-orders}" "$2" "$1"
}

reservation_query() {
    printf "SELECT s.name FROM reservations JOIN reservation_statuses AS s USING (reservation_status_id) WHERE reservation_id = '%s'" "$1"
}

reservation_update() {
    printf "UPDATE reservations SET reservation_status_id = (SELECT reservation_status_id FROM reservation_statuses WHERE name = '%s') WHERE reservation_id = '%s'" "$2" "$1"
}

start_execution() {
    await_value "$moscow" "$(order_query "$1" order_execution_state)" "$2"
    sql "$moscow" "INSERT INTO order_execution (order_id, status_id)
                   SELECT order_id, status_id FROM order_execution_state WHERE order_id = '$1'"
}

run_scenarios() {
    local scenario
    for scenario in "$@"; do
        printf 'RUN: %s\n' "$scenario"
        "$scenario"
        printf 'PASS: %s\n' "$scenario"
    done
}
