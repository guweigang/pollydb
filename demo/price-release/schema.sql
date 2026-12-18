CREATE TABLE price_lists (
    price_list_id VARCHAR(64) PRIMARY KEY,
    name VARCHAR(120) NOT NULL,
    market_code VARCHAR(16) NOT NULL,
    channel_code VARCHAR(32) NOT NULL,
    currency_code CHAR(3) NOT NULL
);

CREATE TABLE price_list_items (
    price_list_id VARCHAR(64) NOT NULL REFERENCES price_lists(price_list_id),
    sku_id VARCHAR(64) NOT NULL,
    product_name VARCHAR(120) NOT NULL,
    unit_price_minor BIGINT NOT NULL CHECK (unit_price_minor >= 0),
    PRIMARY KEY (price_list_id, sku_id)
);
