#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"

overbooking() {
    local order before available reservation
    order=$(new_order)
    before=$(sql "$hq" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row")
    await_value "$moscow" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row" "$before"
    available=$(sql "$hq" "SELECT on_hand - reserved FROM stock_balances WHERE $stock_row")
    reservation=$(sql "$hq" "$(new_reservation_sql "$order" "$((available + 1))")")
    await_value "$hq" "$(reservation_query "$reservation")" REJECTED
    expect "$hq" "SELECT (r.rejection_reason LIKE 'Недостаточно товара%') AND r.applied_at IS NOT NULL
                  FROM stock_reservation_commands AS c JOIN stock_reservation_results AS r USING (event_id)
                  WHERE c.reservation_id = '$reservation'" t
    expect "$hq" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row" "$before"
    expect "$moscow" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row" "$before"
}

payment() {
    local order reservation
    order=$(new_order)
    reservation=$(sql "$hq" "$(new_reservation_sql "$order" 2)")
    await_value "$hq" "$(reservation_query "$reservation")" RESERVED
    add_payment "$order" 10000
    add_payment "$order" 15000 NULL
    reject "$hq" "$(order_update "$order" PAID)" 'требуется 25000.00'
    expect "$hq" "$(order_query "$order")" NEW
    reject "$hq" "BEGIN;
        DELETE FROM regional_offers WHERE region_address_id = '$moscow_id' AND product_id = '$product';
        $(order_update "$order" PAID);
        ROLLBACK;" 'отсутствует региональная цена товара'
    expect "$hq" "SELECT count(*) FROM regional_offers WHERE region_address_id = '$moscow_id' AND product_id = '$product'" 1
    expect "$hq" "$(order_query "$order")" NEW
    sql "$hq" "$(order_update "$order" CANCELLED)"
    await_value "$hq" "$(reservation_query "$reservation")" RELEASED
}

transitions() {
    local order
    order=$(new_order)
    start_execution "$order" NEW
    reject "$moscow" "$(order_update "$order" READY order_execution)" 'Недопустимый переход заказа из NEW в READY'
    reject "$moscow" "$(order_update "$order" FULFILLED order_execution)" 'Недопустимый переход заказа из NEW в FULFILLED'
    reject "$moscow" "$(order_update "$order" PAID order_execution)" 'Оплату сначала должен подтвердить HQ'
    expect "$moscow" "SELECT count(*) FROM order_execution_outbox WHERE order_id = '$order'" 1
    expect "$hq" "$(order_query "$order")" NEW
    sql "$hq" "$(order_update "$order" CANCELLED)"
    await_value "$moscow" "$(order_query "$order" order_execution)" CANCELLED
    reject "$hq" "$(order_update "$order" NEW)" 'Нельзя изменить конечный статус заказа CANCELLED'
    reject "$hq" "$(new_reservation_sql "$order" 1)" 'Нельзя создать бронь для закрытого заказа'
    expect "$hq" "$(order_query "$order")" CANCELLED
}

fulfillment() {
    local delivery pickup reservation
    delivery=$(new_order)
    reservation=$(sql "$hq" "$(new_reservation_sql "$delivery" 1)")
    add_delivery "$delivery"
    await_value "$hq" "$(reservation_query "$reservation")" RESERVED
    reject "$hq" "$(order_update "$delivery" FULFILLED)" 'остались незакрытые брони'
    sql "$hq" "$(reservation_update "$reservation" RELEASED)"
    await_value "$hq" "$(reservation_query "$reservation")" RELEASED
    reject "$hq" "$(order_update "$delivery" FULFILLED)" 'нужна доставка DONE'
    expect "$hq" "$(order_query "$delivery")" NEW

    pickup=$(new_order)
    add_pickup "$pickup"
    reject "$hq" "$(order_update "$pickup" FULFILLED)" 'нужна доставка DONE'
    sql "$moscow" "UPDATE pickups SET pickup_at = now() WHERE order_id = '$pickup'"
    await_value "$hq" "SELECT pickup_at IS NOT NULL FROM pickups WHERE order_id = '$pickup'" t
    sql "$hq" "$(order_update "$pickup" FULFILLED)"
    reject "$hq" "$(order_update "$pickup" CANCELLED)" 'Нельзя изменить конечный статус заказа FULFILLED'
    expect "$hq" "$(order_query "$pickup")" FULFILLED
    sql "$hq" "$(order_update "$delivery" CANCELLED)"
    await_value "$hq" "$(order_query "$delivery")" CANCELLED
}

cancellation() {
    local delivery pickup cancelled
    delivery=$(new_order)
    add_delivery "$delivery"
    reject "$moscow" "UPDATE deliveries SET delivery_status = 'DONE' WHERE order_id = '$delivery'" 'Недопустимый переход доставки'
    sql "$moscow" "UPDATE deliveries SET delivery_status = 'PROGRESS' WHERE order_id = '$delivery'"
    sql "$hq" "$(order_update "$delivery" CANCELLED)"
    await_cancel_rejection "$delivery" 'доставка в статусе PROGRESS'
    reject "$moscow" "UPDATE deliveries SET delivery_status = 'NEW' WHERE order_id = '$delivery'" 'Недопустимый переход доставки'
    sql "$moscow" "UPDATE deliveries SET delivery_status = 'DONE' WHERE order_id = '$delivery'"
    sql "$hq" "$(order_update "$delivery" CANCELLED)"
    await_cancel_rejection "$delivery" 'доставка в статусе DONE'
    expect "$hq" "$(order_query "$delivery")" NEW

    pickup=$(new_order)
    add_pickup "$pickup"
    sql "$moscow" "UPDATE pickups SET pickup_at = now() WHERE order_id = '$pickup'"
    sql "$hq" "$(order_update "$pickup" CANCELLED)"
    await_cancel_rejection "$pickup" 'самовывоз уже состоялся'
    reject "$moscow" "UPDATE pickups SET pickup_at = NULL WHERE order_id = '$pickup'" 'Нельзя убрать время'

    cancelled=$(new_order)
    add_pickup "$cancelled"
    sql "$hq" "$(order_update "$cancelled" CANCELLED)"
    await_value "$hq" "$(order_query "$cancelled")" CANCELLED
    await_value "$moscow" "$(order_query "$cancelled" order_execution_state)" CANCELLED
    reject "$moscow" "UPDATE pickups SET pickup_at = now() WHERE order_id = '$cancelled'" 'Нельзя изменить способ получения закрытого заказа'
    expect "$hq" "SELECT pickup_at IS NULL FROM pickups WHERE order_id = '$cancelled'" t
}

exclusive_method() {
    local delivery pickup
    delivery=$(new_order)
    pickup=$(new_order)
    add_delivery "$delivery"
    add_pickup "$pickup"
    reject "$moscow" "INSERT INTO pickups (order_id, location_id) VALUES ('$delivery', '$location')" 'уже выбран другой способ получения'
    reject "$moscow" "INSERT INTO deliveries (order_id, destination_address_id) VALUES ('$pickup', '$address')" 'уже выбран другой способ получения'
    expect "$hq" "SELECT count(*) FROM pickups WHERE order_id = '$delivery'" 0
    expect "$hq" "SELECT count(*) FROM deliveries WHERE order_id = '$pickup'" 0
}

ownership() {
    local m_order n_order
    m_order=$(new_order)
    n_order=$(new_order "$novosibirsk_id")
    add_delivery "$m_order"
    add_pickup "$n_order" NULL "$novosibirsk"
    await_value "$hq" "SELECT region_address_id FROM deliveries WHERE order_id = '$m_order'" "$moscow_id"
    await_value "$hq" "SELECT region_address_id FROM pickups WHERE order_id = '$n_order'" "$novosibirsk_id"
    expect "$novosibirsk" "SELECT count(*) FROM deliveries WHERE order_id = '$m_order'" 0
    expect "$moscow" "SELECT count(*) FROM pickups WHERE order_id = '$n_order'" 0
    reject "$hq" "UPDATE deliveries SET delivery_status = 'PROGRESS' WHERE order_id = '$m_order'" 'доступна только для чтения'
    reject "$hq" "UPDATE pickups SET pickup_at = now() WHERE order_id = '$n_order'" 'доступна только для чтения'
    reject "$novosibirsk" "INSERT INTO deliveries (order_id, destination_address_id)
                          VALUES ('$m_order', '$address')" 'отсутствует в реплицированной таблице этого региона'
    reject "$moscow" "INSERT INTO pickups (order_id, location_id)
                      VALUES ('$n_order', '$location')" 'отсутствует в реплицированной таблице этого региона'
    sql "$hq" "$(order_update "$n_order" CANCELLED)"
    await_value "$hq" "$(order_query "$n_order")" CANCELLED
    expect "$moscow" "SELECT count(*) FROM order_cancellation_commands WHERE order_id = '$n_order'" 0
    expect "$hq" "SELECT r.region_address_id FROM order_cancellation_commands AS c
                   JOIN order_cancellation_results AS r USING (event_id)
                   WHERE c.order_id = '$n_order'" "$novosibirsk_id"
}

reservation_fields() {
    local order reservation picked field
    order=$(new_order)
    reservation=$(sql "$hq" "$(new_reservation_sql "$order" 1)")
    await_value "$hq" "$(reservation_query "$reservation")" RESERVED
    for field in "quantity = 2" "location_id = '00000006-0000-4000-8000-000000000003'" \
                 "product_id = '00000003-0000-4000-8000-000000000003'"; do
        reject "$hq" "UPDATE reservations SET $field WHERE reservation_id = '$reservation'" 'В существующей брони можно изменить только статус'
    done
    sql "$hq" "$(reservation_update "$reservation" RELEASED)"
    await_value "$hq" "$(reservation_query "$reservation")" RELEASED
    reject "$hq" "$(reservation_update "$reservation" RESERVED)" 'Нельзя изменить конечный статус брони RELEASED'
    expect "$hq" "$(reservation_query "$reservation")" RELEASED

    picked=$(sql "$hq" "$(new_reservation_sql "$order" 1 2)")
    await_value "$hq" "$(reservation_query "$picked")" RESERVED
    sql "$hq" "$(reservation_update "$picked" PICKED)"
    await_value "$hq" "$(reservation_query "$picked")" PICKED
    reject "$hq" "$(reservation_update "$picked" RESERVED)" 'Нельзя изменить конечный статус брони PICKED'
    expect "$hq" "$(reservation_query "$picked")" PICKED
    sql "$hq" "$(order_update "$order" CANCELLED)"
    await_value "$hq" "$(reservation_query "$picked")" RELEASED
}

deletion() {
    local node table
    local -a tables
    for node in "$hq" "$moscow" "$novosibirsk"; do
        tables=(deliveries pickups payments order_execution_state order_execution_outbox stock_reservation_commands stock_reservation_results order_cancellation_commands order_cancellation_results)
        if [[ "$node" == "$hq" ]]; then
            tables+=(orders reservations order_execution_inbox order_status_history)
        else
            tables+=(order_execution)
        fi

        for table in "${tables[@]}"; do
            reject "$node" "BEGIN; DELETE FROM public.$table WHERE false; ROLLBACK;" \
                "DELETE запрещён для таблицы public.$table"
            reject "$node" "BEGIN; TRUNCATE public.$table CASCADE; ROLLBACK;" \
                "TRUNCATE запрещён для таблицы public.$table"
        done
    done
}

pending() {
    local order statement
    order=$(new_order)
    for statement in "$(order_update "$order" PAID)" "$(order_update "$order" FULFILLED)"; do
        # Незавершённая транзакция удерживает команду в HQ до проверки.
        reject "$hq" "BEGIN; $(new_reservation_sql "$order" 1); $statement; ROLLBACK;" \
            'ждёт подтверждения складских операций'
    done
    expect "$hq" "SELECT count(*) FROM reservations WHERE order_id = '$order'" 0
    expect "$hq" "$(order_query "$order")" NEW
}

concurrent_reservations() {
    local first_order second_order on_hand reserved available stock_before first_pid second_pid
    first_order=$(new_order)
    second_order=$(new_order)
    IFS='|' read -r on_hand reserved <<< "$(sql "$moscow" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row")"
    stock_before="$on_hand|$reserved"
    available=$((on_hand - reserved))
    if ((available <= 0)); then
        fail 'для конкурентной проверки нужен хотя бы один свободный товар'
    fi
    sql "$hq" "$(new_reservation_sql "$first_order" "$available")" >/dev/null &
    first_pid=$!
    sql "$hq" "$(new_reservation_sql "$second_order" "$available")" >/dev/null &
    second_pid=$!
    wait "$first_pid"
    wait "$second_pid"
    await_value "$hq" "SELECT string_agg(s.name, ',' ORDER BY s.name)
        FROM reservations AS r JOIN reservation_statuses AS s USING (reservation_status_id)
        WHERE r.order_id IN ('$first_order', '$second_order')" 'REJECTED,RESERVED'
    expect "$moscow" "SELECT on_hand = reserved FROM stock_balances WHERE $stock_row" t
    sql "$hq" "UPDATE orders SET status_id = (SELECT status_id FROM order_statuses WHERE name = 'CANCELLED')
                WHERE order_id IN ('$first_order', '$second_order')"
    await_value "$hq" "SELECT on_hand, reserved FROM stock_balances WHERE $stock_row" "$stock_before"
}

if (($# == 0)); then
    set -- overbooking payment transitions fulfillment cancellation exclusive_method ownership reservation_fields deletion pending concurrent_reservations
fi
for name in "$@"; do
    case "$name" in overbooking|payment|transitions|fulfillment|cancellation|exclusive_method|ownership|reservation_fields|deletion|pending|concurrent_reservations) ;; *) fail "сценарий: $name" ;; esac
done
run_scenarios "$@"
