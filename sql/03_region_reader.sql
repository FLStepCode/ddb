BEGIN;

CREATE ROLE bd_reader WITH LOGIN PASSWORD 'bd_klt_reader_demo';
GRANT CONNECT ON DATABASE bd_klt TO bd_reader;
GRANT USAGE ON SCHEMA public TO bd_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO bd_reader;

COMMIT;
