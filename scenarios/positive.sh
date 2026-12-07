#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"

delivery() {
    local order reservation on_hand reserved
    order=$(new_order)
    IFS='|' read -r on_hand reserved <<< "$(sql "$hq" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row")"
    reservation=$(sql "$hq" "$(new_reservation_sql "$order" 2)")
    add_delivery "$order" PROGRESS
    expect "$hq" "$(order_query "$order")" NEW
    await_value "$hq" "$(reservation_query "$reservation")" RESERVED
    await_value "$hq" "SELECT delivery_status FROM deliveries WHERE order_id = '$order'" NEW
    await_value "$moscow" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row" "$on_hand|$((reserved + 2))"
    add_payment "$order" 10000
    add_payment "$order" 15000
    sql "$hq" "$(order_update "$order" PAID)"
    start_execution "$order" PAID
    expect "$novosibirsk" "$(order_query "$order" order_execution_state)" ''
    sql "$moscow" "$(order_update "$order" READY order_execution)"
    await_value "$hq" "$(order_query "$order")" READY
    await_value "$moscow" "$(order_query "$order" order_execution)" READY
    await_stock_readiness "$moscow" "$order"
    sql "$moscow" "UPDATE deliveries SET delivery_status = 'PROGRESS' WHERE order_id = '$order'"
    await_value "$hq" "$(reservation_query "$reservation")" PICKED
    sql "$moscow" "UPDATE deliveries SET delivery_status = 'PROGRESS' WHERE order_id = '$order'"
    expect "$hq" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row" "$((on_hand - 2))|$reserved"
    expect "$moscow" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row" "$((on_hand - 2))|$reserved"
    sql "$moscow" "UPDATE deliveries SET delivery_status = 'DONE' WHERE order_id = '$order'"
    await_value "$hq" "SELECT delivery_status FROM deliveries WHERE order_id = '$order'" DONE
    sql "$moscow" "$(order_update "$order" FULFILLED order_execution)"
    await_value "$hq" "$(order_query "$order")" FULFILLED
    await_value "$moscow" "$(order_query "$order" order_execution)" FULFILLED
    expect "$hq" "SELECT count(*) FROM order_status_history WHERE order_id = '$order'" 2
}

pickup() {
    local order reservation on_hand reserved
    order=$(new_order)
    IFS='|' read -r on_hand reserved <<< "$(sql "$hq" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row")"
    reservation=$(sql "$hq" "$(new_reservation_sql "$order" 1)")
    add_pickup "$order" 'now()'
    await_value "$hq" "SELECT pickup_at IS NULL FROM pickups WHERE order_id = '$order'" t
    await_value "$hq" "$(reservation_query "$reservation")" RESERVED
    add_payment "$order" 13000
    sql "$hq" "$(order_update "$order" PAID)"
    start_execution "$order" PAID
    sql "$moscow" "$(order_update "$order" READY order_execution)"
    await_value "$moscow" "$(order_query "$order" order_execution)" READY
    await_stock_readiness "$moscow" "$order"
    sql "$moscow" "UPDATE pickups SET pickup_at = now() WHERE order_id = '$order'"
    await_value "$hq" "$(reservation_query "$reservation")" PICKED
    await_value "$hq" "SELECT pickup_at IS NOT NULL FROM pickups WHERE order_id = '$order'" t
    expect "$hq" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row" "$((on_hand - 1))|$reserved"
    expect "$moscow" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row" "$((on_hand - 1))|$reserved"
    sql "$moscow" "$(order_update "$order" FULFILLED order_execution)"
    await_value "$hq" "$(order_query "$order")" FULFILLED
    await_value "$moscow" "$(order_query "$order" order_execution)" FULFILLED
}

cancel() {
    local order first second initial_stock
    order=$(new_order)
    initial_stock=$(sql "$hq" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row")
    first=$(sql "$hq" "$(new_reservation_sql "$order" 1)")
    second=$(sql "$hq" "$(new_reservation_sql "$order" 2 2)")
    add_delivery "$order"
    await_value "$moscow" "SELECT delivery_status FROM deliveries WHERE order_id = '$order'" NEW
    await_value "$hq" "$(reservation_query "$first")" RESERVED
    await_value "$hq" "$(reservation_query "$second")" RESERVED
    start_execution "$order" NEW
    sql "$moscow" "$(order_update "$order" CANCELLED order_execution)"
    await_value "$hq" "$(order_query "$order")" CANCELLED
    await_value "$moscow" "$(order_query "$order" order_execution)" CANCELLED
    expect "$hq" "SELECT delivery_status FROM deliveries WHERE order_id = '$order'" CANCELLED
    expect "$moscow" "SELECT delivery_status FROM deliveries WHERE order_id = '$order'" CANCELLED
    expect "$hq" "SELECT count(*) FROM order_status_history WHERE order_id = '$order'" 1
    await_value "$hq" "$(reservation_query "$first")" RELEASED
    await_value "$hq" "$(reservation_query "$second")" RELEASED
    expect "$hq" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row" "$initial_stock"
    await_value "$moscow" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row" "$initial_stock"
}

if (($# == 0)); then
    set -- delivery pickup cancel
fi
for name in "$@"; do
    case "$name" in delivery|pickup|cancel) ;; *) fail "сценарий: $name" ;; esac
done
run_scenarios "$@"
