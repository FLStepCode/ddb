-- По одной подписке на регион. Остатки и результаты приходят вместе.
CREATE SUBSCRIPTION stock_from_moscow
    CONNECTION 'host=region-moscow port=5432 dbname=bd_klt user=bd_stock_replicator password=bd_klt_stock_demo connect_timeout=5'
    PUBLICATION regional_stock
    WITH (slot_name = 'stock_from_moscow', copy_data = true);

CREATE SUBSCRIPTION stock_from_novosibirsk
    CONNECTION 'host=region-novosibirsk port=5432 dbname=bd_klt user=bd_stock_replicator password=bd_klt_stock_demo connect_timeout=5'
    PUBLICATION regional_stock
    WITH (slot_name = 'stock_from_novosibirsk', copy_data = true);
