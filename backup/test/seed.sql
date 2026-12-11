CREATE TABLE "_prisma_migrations" (
    id varchar(36) PRIMARY KEY,
    checksum varchar(64) NOT NULL,
    finished_at timestamptz,
    migration_name varchar(255) NOT NULL,
    logs text,
    rolled_back_at timestamptz,
    started_at timestamptz NOT NULL DEFAULT now(),
    applied_steps_count integer NOT NULL DEFAULT 0
);

INSERT INTO "_prisma_migrations" (id, checksum, finished_at, migration_name, applied_steps_count)
SELECT
    md5('migration-' || gs.n)::uuid::text,
    md5('checksum-' || gs.n),
    now(),
    m.name,
    1
FROM generate_series(1, 7) AS gs(n)
JOIN (VALUES
    (1, '20260101000000_init'),
    (2, '20260201000000_company_branch'),
    (3, '20260301000000_inventory'),
    (4, '20260401000000_billing'),
    (5, '20260501000000_reports'),
    (6, '20260601000000_audit'),
    (7, '20261205000000_incremental_sync')
) AS m(i, name) ON m.i = gs.n;

CREATE TABLE customers (
    id text PRIMARY KEY,
    branch_id text NOT NULL,
    name text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE orders (
    id text PRIMARY KEY,
    branch_id text NOT NULL,
    customer_id text NOT NULL REFERENCES customers(id),
    total numeric(12,2) NOT NULL CHECK (total >= 0),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE bills (
    id text PRIMARY KEY,
    order_id text NOT NULL REFERENCES orders(id),
    amount numeric(12,2) NOT NULL,
    issued_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE invoices (
    id bigserial PRIMARY KEY,
    order_id text REFERENCES orders(id),
    issued_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app_settings (
    key text PRIMARY KEY,
    value jsonb NOT NULL,
    tags text[] NOT NULL DEFAULT '{}'
);

CREATE INDEX idx_orders_customer_id ON orders(customer_id);
CREATE INDEX idx_bills_order_id ON bills(order_id);

CREATE VIEW customer_totals AS
SELECT c.id AS customer_id, c.name, count(o.id) AS order_count, coalesce(sum(o.total), 0) AS lifetime_total
FROM customers c
LEFT JOIN orders o ON o.customer_id = c.id
GROUP BY c.id, c.name;

COMMENT ON TABLE customers IS 'E2E seed table for backup restore verification';

INSERT INTO customers (id, branch_id, name, created_at)
SELECT
    'cust-' || lpad(i::text, 4, '0'),
    'branch-' || ((i % 5) + 1),
    'Customer ' || i || ' ग्राहक',
    now() - (i || ' minutes')::interval
FROM generate_series(1, 500) AS i;

INSERT INTO orders (id, branch_id, customer_id, total, created_at)
SELECT
    'ord-' || lpad(i::text, 5, '0'),
    'branch-' || ((i % 5) + 1),
    'cust-' || lpad(((i % 500) + 1)::text, 4, '0'),
    (i * 7.25)::numeric(12,2),
    now() - (i || ' minutes')::interval
FROM generate_series(1, 2000) AS i;

INSERT INTO bills (id, order_id, amount, issued_at)
SELECT
    'bill-' || lpad(i::text, 5, '0'),
    'ord-' || lpad(i::text, 5, '0'),
    (i * 3.50)::numeric(12,2),
    now()
FROM generate_series(1, 1000) AS i;

INSERT INTO invoices (order_id, issued_at)
SELECT 'ord-' || lpad(i::text, 5, '0'), now()
FROM generate_series(1, 100) AS i;

INSERT INTO app_settings (key, value, tags)
VALUES
    ('company', '{"name":"KMJ ERP","currency":"INR","active":true}'::jsonb, ARRAY['core', 'config']),
    ('features', '{"incrementalSync":true,"whatsapp":false}'::jsonb, ARRAY['feature']),
    ('unicode', '{"text":"नमस्ते दुनिया"}'::jsonb, ARRAY['i18n', 'test']);

CREATE TABLE seed_marker (
    id integer PRIMARY KEY DEFAULT 1 CHECK (id = 1),
    seeded_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO seed_marker DEFAULT VALUES;
