-- 1. Московская область.
CREATE SUBSCRIPTION order_execution_moscow
    CONNECTION 'host=region-moscow port=5432 dbname=bd_klt user=bd_order_replicator password=bd_klt_order_repl_demo connect_timeout=5'
    PUBLICATION order_execution_events
    WITH (slot_name = 'order_execution_moscow', copy_data = true, origin = none);

-- 2. Новосибирская область.
CREATE SUBSCRIPTION order_execution_novosibirsk
    CONNECTION 'host=region-novosibirsk port=5432 dbname=bd_klt user=bd_order_replicator password=bd_klt_order_repl_demo connect_timeout=5'
    PUBLICATION order_execution_events
    WITH (slot_name = 'order_execution_novosibirsk', copy_data = true, origin = none);
