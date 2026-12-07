-- BD_KLT, t-2. Схема PostgreSQL для первоначального запуска в пустой базе.
-- Общая схема HQ и регионов. Остатки заполняются на региональных узлах.
BEGIN;

-- Каталог и характеристики.

CREATE TABLE manufacturers (
    manufacturer_id UUID PRIMARY KEY,
    name VARCHAR(200) NOT NULL UNIQUE
);

CREATE TABLE categories (
    category_id UUID PRIMARY KEY,
    parent_category_id UUID REFERENCES categories (category_id),
    name VARCHAR(150) NOT NULL UNIQUE,
    CHECK (parent_category_id <> category_id)
);

CREATE TABLE products (
    product_id UUID PRIMARY KEY,
    category_id UUID NOT NULL REFERENCES categories (category_id),
    manufacturer_id UUID NOT NULL REFERENCES manufacturers (manufacturer_id),
    sku VARCHAR(60) NOT NULL UNIQUE,
    name VARCHAR(200) NOT NULL
);

CREATE TABLE characteristic_types (
    type_id SMALLINT PRIMARY KEY,
    code VARCHAR(20) NOT NULL UNIQUE,
    name VARCHAR(80) NOT NULL
);

CREATE TABLE units (
    unit_id SMALLINT PRIMARY KEY,
    code VARCHAR(16) NOT NULL UNIQUE,
    name VARCHAR(80) NOT NULL
);

CREATE TABLE characteristics (
    characteristic_id UUID PRIMARY KEY,
    type_id SMALLINT NOT NULL REFERENCES characteristic_types (type_id),
    unit_id SMALLINT REFERENCES units (unit_id),
    name VARCHAR(150) NOT NULL UNIQUE
);

CREATE TABLE category_characteristic_rules (
    category_id UUID REFERENCES categories (category_id),
    characteristic_id UUID REFERENCES characteristics (characteristic_id),
    required BOOLEAN NOT NULL,
    min_value NUMERIC,
    max_value NUMERIC,
    default_value NUMERIC,
    PRIMARY KEY (category_id, characteristic_id),
    CHECK (min_value <= max_value),
    CHECK (default_value >= min_value),
    CHECK (default_value <= max_value)
);

CREATE TABLE product_characteristic_values (
    product_id UUID REFERENCES products (product_id),
    characteristic_id UUID REFERENCES characteristics (characteristic_id),
    numeric_value NUMERIC,
    text_value VARCHAR(150),
    PRIMARY KEY (product_id, characteristic_id),
    CONSTRAINT one_characteristic_value
        CHECK ((numeric_value IS NULL) <> (text_value IS NULL))
);

-- География и места хранения.

CREATE TABLE address_levels (
    level_id SMALLINT PRIMARY KEY,
    code VARCHAR(30) NOT NULL UNIQUE,
    name VARCHAR(80) NOT NULL,
    sort_order SMALLINT NOT NULL
);

CREATE TABLE addresses (
    address_id UUID PRIMARY KEY,
    parent_address_id UUID REFERENCES addresses (address_id),
    level_id SMALLINT NOT NULL REFERENCES address_levels (level_id),
    name VARCHAR(150) NOT NULL,
    postal_code VARCHAR(20),
    CHECK (parent_address_id <> address_id)
);

CREATE FUNCTION public.check_region_address() RETURNS trigger
LANGUAGE plpgsql
AS $function$
BEGIN
    IF NOT EXISTS (
        SELECT FROM public.addresses a
        JOIN public.address_levels l ON l.level_id = a.level_id
        WHERE a.address_id = NEW.region_address_id AND l.code = 'REGION'
    ) THEN
        RAISE EXCEPTION 'Адрес % должен иметь уровень REGION', NEW.region_address_id
            USING ERRCODE = '23514';
    END IF;

    RETURN NEW;
END;
$function$;

CREATE TABLE regional_offers (
    offer_id UUID PRIMARY KEY,
    region_address_id UUID NOT NULL REFERENCES addresses (address_id),
    product_id UUID NOT NULL REFERENCES products (product_id),
    current_price NUMERIC(12,2) NOT NULL,
    UNIQUE (region_address_id, product_id)
);

CREATE TRIGGER check_region_address
    BEFORE INSERT OR UPDATE OF region_address_id ON public.regional_offers
    FOR EACH ROW EXECUTE FUNCTION public.check_region_address();

CREATE TABLE location_types (
    location_type_id SMALLINT PRIMARY KEY,
    code VARCHAR(20) NOT NULL UNIQUE,
    name VARCHAR(80) NOT NULL
);

CREATE TABLE locations (
    location_id UUID PRIMARY KEY,
    address_id UUID NOT NULL REFERENCES addresses (address_id),
    location_type_id SMALLINT NOT NULL REFERENCES location_types (location_type_id),
    name VARCHAR(150) NOT NULL,
    address_line VARCHAR(250)
);

CREATE TABLE stock_balances (
    location_id UUID REFERENCES locations (location_id),
    product_id UUID REFERENCES products (product_id),
    region_address_id UUID NOT NULL,
    on_hand INTEGER NOT NULL,
    reserved INTEGER NOT NULL,
    PRIMARY KEY (location_id, product_id),
    CHECK (0 <= reserved AND reserved <= on_hand)
);

-- Покупатели, заказы и их исполнение.

CREATE TABLE customers (
    customer_id UUID PRIMARY KEY,
    name VARCHAR(50) NOT NULL,
    surname VARCHAR(50) NOT NULL,
    patronym VARCHAR(50),
    email VARCHAR(200) NOT NULL UNIQUE
);

CREATE TABLE customer_phones (
    phone_number VARCHAR(20) PRIMARY KEY,
    customer_id UUID NOT NULL REFERENCES customers (customer_id)
);

CREATE TABLE order_statuses (
    status_id SMALLINT PRIMARY KEY,
    name VARCHAR(80) NOT NULL UNIQUE
);

CREATE TABLE reservation_statuses (
    reservation_status_id SMALLINT PRIMARY KEY,
    name VARCHAR(80) NOT NULL UNIQUE
);

-- Проекция заказа для регионального исполнения.
CREATE TABLE order_execution_state (
    order_id UUID PRIMARY KEY,
    region_address_id UUID NOT NULL,
    status_id SMALLINT NOT NULL REFERENCES order_statuses (status_id),
    stock_pending BOOLEAN NOT NULL DEFAULT false
);

CREATE TABLE payments (
    payment_id UUID PRIMARY KEY,
    order_id UUID NOT NULL,
    region_address_id UUID NOT NULL,
    amount NUMERIC(12,2) NOT NULL CHECK (amount > 0),
    paid_at TIMESTAMPTZ
);

CREATE TABLE delivery_statuses (
    code VARCHAR(30) PRIMARY KEY
);

CREATE TABLE deliveries (
    order_id UUID PRIMARY KEY,
    region_address_id UUID NOT NULL,
    destination_address_id UUID NOT NULL REFERENCES addresses (address_id),
    delivery_status VARCHAR(30) NOT NULL REFERENCES delivery_statuses (code)
);

CREATE TABLE pickups (
    order_id UUID PRIMARY KEY,
    region_address_id UUID NOT NULL,
    location_id UUID NOT NULL REFERENCES locations (location_id),
    pickup_at TIMESTAMPTZ
);

CREATE FUNCTION public.stock_location_region(stock_location_id UUID) RETURNS UUID
LANGUAGE plpgsql
AS $function$
DECLARE
    region_id UUID;
BEGIN
    WITH RECURSIVE location_addresses AS (
        SELECT a.address_id, a.parent_address_id, a.level_id
        FROM public.locations AS l
        JOIN public.addresses AS a ON a.address_id = l.address_id
        WHERE l.location_id = stock_location_id
        UNION
        SELECT a.address_id, a.parent_address_id, a.level_id
        FROM public.addresses AS a
        JOIN location_addresses AS child ON child.parent_address_id = a.address_id
    )
    SELECT a.address_id INTO STRICT region_id
    FROM location_addresses AS a
    JOIN public.address_levels AS l ON l.level_id = a.level_id
    WHERE l.code = 'REGION';
    RETURN region_id;
END;
$function$;

CREATE FUNCTION public.set_stock_region() RETURNS trigger
LANGUAGE plpgsql
AS $function$
BEGIN
    NEW.region_address_id := public.stock_location_region(NEW.location_id);
    RETURN NEW;
END;
$function$;

CREATE TRIGGER set_stock_region
    BEFORE INSERT OR UPDATE OF location_id, region_address_id ON public.stock_balances
    FOR EACH ROW EXECUTE FUNCTION public.set_stock_region();

-- В HQ это outbox команд, а в регионе — inbox команд.
CREATE TABLE stock_reservation_commands (
    event_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    reservation_id UUID NOT NULL,
    line_no SMALLINT NOT NULL,
    region_address_id UUID NOT NULL,
    location_id UUID NOT NULL,
    product_id UUID NOT NULL,
    quantity INTEGER NOT NULL CHECK (quantity > 0),
    operation TEXT NOT NULL CHECK (operation IN ('RESERVE', 'PICK', 'RELEASE', 'RETURN')),
    requested_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

CREATE INDEX stock_reservation_commands_reservation_idx
    ON stock_reservation_commands (reservation_id, line_no);

-- В регионе это outbox результатов, а в HQ — inbox результатов.
CREATE TABLE stock_reservation_results (
    event_id UUID PRIMARY KEY,
    region_address_id UUID NOT NULL,
    rejection_reason TEXT,
    decided_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    applied_at TIMESTAMPTZ
);

-- HQ публикует запросы в регион заказа. Регион возвращает решение по тому же event_id.
CREATE TABLE order_cancellation_commands (
    event_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id UUID NOT NULL,
    region_address_id UUID NOT NULL,
    requested_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

CREATE INDEX order_cancellation_commands_order_idx ON order_cancellation_commands (order_id);

CREATE TABLE order_cancellation_results (
    event_id UUID PRIMARY KEY,
    region_address_id UUID NOT NULL,
    rejection_reason TEXT,
    decided_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

COMMIT;
