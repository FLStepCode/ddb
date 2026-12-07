BEGIN;

CREATE ROLE bd_replicator WITH LOGIN REPLICATION PASSWORD 'bd_klt_repl_demo';
GRANT CONNECT ON DATABASE bd_klt TO bd_replicator;
GRANT USAGE ON SCHEMA public TO bd_replicator;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO bd_replicator;
REVOKE SELECT ON public.orders, public.reservations FROM bd_replicator;
REVOKE SELECT ON public.stock_balances, public.stock_reservation_results,
    public.deliveries, public.pickups, public.order_cancellation_results FROM bd_replicator;

-- При UPDATE и DELETE поле фильтра должно входить в replica identity.
ALTER TABLE public.order_execution_state REPLICA IDENTITY FULL;
ALTER TABLE public.stock_reservation_commands REPLICA IDENTITY FULL;
ALTER TABLE public.payments REPLICA IDENTITY FULL;
ALTER TABLE public.order_cancellation_commands REPLICA IDENTITY FULL;

-- HQ публикует каталог, региональные предложения и справочники для обоих регионов.
CREATE PUBLICATION hq_common FOR TABLE
    public.manufacturers,
    public.categories,
    public.products,
    public.regional_offers,
    public.characteristic_types,
    public.units,
    public.characteristics,
    public.category_characteristic_rules,
    public.product_characteristic_values,
    public.address_levels,
    public.addresses,
    public.location_types,
    public.locations,
    public.customers,
    public.customer_phones,
    public.order_statuses,
    public.reservation_statuses,
    public.delivery_statuses
    WITH (publish = 'insert, update, delete');

-- UUID регионов взяты из 03_seed_hq.sql.
CREATE PUBLICATION hq_moscow FOR TABLE
    public.order_execution_state WHERE (region_address_id = '00000005-0000-4000-8000-000000000004'::uuid),
    public.payments WHERE (region_address_id = '00000005-0000-4000-8000-000000000004'::uuid),
    public.stock_reservation_commands WHERE (region_address_id = '00000005-0000-4000-8000-000000000004'::uuid),
    public.order_cancellation_commands WHERE (region_address_id = '00000005-0000-4000-8000-000000000004'::uuid)
    WITH (publish = 'insert, update, delete');

CREATE PUBLICATION hq_novosibirsk FOR TABLE
    public.order_execution_state WHERE (region_address_id = '00000005-0000-4000-8000-000000000005'::uuid),
    public.payments WHERE (region_address_id = '00000005-0000-4000-8000-000000000005'::uuid),
    public.stock_reservation_commands WHERE (region_address_id = '00000005-0000-4000-8000-000000000005'::uuid),
    public.order_cancellation_commands WHERE (region_address_id = '00000005-0000-4000-8000-000000000005'::uuid)
    WITH (publish = 'insert, update, delete');

COMMIT;
