-- =====================================================================================
-- 03_graph_projections_and_clustering.sql
--
--   A. NG_CUSTOMER_EDGES      - persisted customer-to-customer edge projection
--                               (alternative to a dynamic table: a regular table rebuilt
--                               by SP_NG_REFRESH_PROJECTIONS at the end of each load)
--   B. NG_HUB_DEVICE / NG_HUB_ACCOUNT - persisted device-user / account-owner counts
--      + NG_SHARED_DEVICE_USERS      - device/customer pairs for shared devices
--   C. Clustering of CS_CUSTOMER_ACCOUNT, CS_CUSTOMER_DEVICE, CS_TRANSACTION
--   D. SP_NG_SHARED_DEVICE_NETWORK / SP_NG_CLUSTER_DETECTION / SP_NG_CUST2CUST rewritten
--      to read the projections (same signatures, same output tables / columns)
--
-- Run as the schema owner. Run sections in order: A/B objects -> refresh -> C -> D.
-- =====================================================================================

-- =====================================================================================
-- B. Persistent hub lists
--    Store the COUNT for every shared device / jointly-owned account, not just the hubs,
--    so each procedure can keep its own threshold parameter (e.g. P_MAX_DEVICE_USERS = 20):
--      hub devices  = NG_HUB_DEVICE  WHERE user_count  > :threshold
--      hub accounts = NG_HUB_ACCOUNT WHERE owner_count > :threshold
--    Devices / accounts with a single user / owner are not stored (count = 1 implied).
-- =====================================================================================
CREATE TABLE IF NOT EXISTS NG_HUB_DEVICE (
    DEVICE_ID     VARCHAR NOT NULL,
    USER_COUNT    NUMBER  NOT NULL,
    REFRESHED_AT  TIMESTAMP_NTZ
) COMMENT = 'Devices used by >= 2 customers with distinct user count. Rebuilt by SP_NG_REFRESH_PROJECTIONS.';

CREATE TABLE IF NOT EXISTS NG_HUB_ACCOUNT (
    ACCOUNT_ID    VARCHAR NOT NULL,
    OWNER_COUNT   NUMBER  NOT NULL,
    REFRESHED_AT  TIMESTAMP_NTZ
) COMMENT = 'Accounts owned by >= 2 customers with distinct owner count. Rebuilt by SP_NG_REFRESH_PROJECTIONS.';

-- Device -> customer pairs for shared devices (input to the shared-device network).
-- Devices above the 100-user build cap (the 39 hub devices, max 447,367 users) are left out;
-- procedures can still apply any lower threshold via USER_COUNT.
CREATE TABLE IF NOT EXISTS NG_SHARED_DEVICE_USERS (
    DEVICE_ID     VARCHAR NOT NULL,
    CUSTOMER_ID   VARCHAR NOT NULL,
    USER_COUNT    NUMBER  NOT NULL
) COMMENT = 'Customer/device pairs for devices with 2..100 users. Rebuilt by SP_NG_REFRESH_PROJECTIONS.';


-- =====================================================================================
-- A. NG_CUSTOMER_EDGES - customer-to-customer edge projection (dynamic-table alternative)
--    One row per DIRECTED (src, dst, edge_kind, link_type); both directions are stored so
--    "neighbours of X" is a single filter on SRC_CUSTOMER_ID.
--      EDGE_KIND : CUSTOMER_LINK | SHARED_DEVICE | SHARED_ACCOUNT | MONEY_FLOW
--      LINK_TYPE : REFERRED/CO_OWNER/... for CUSTOMER_LINK, otherwise = EDGE_KIND
--      VIA_ID    : device / account / one example transaction (NULL for CUSTOMER_LINK)
--      VIA_SIZE  : users on the device, or max owners of the account(s) - lets procedures
--                  apply their skew thresholds at query time
--      TXN_COUNT / TOTAL_AMOUNT : money-flow strength (all transfers between the pair)
--    Build caps: devices <= 100 users, accounts <= 20 owners.
--    The table is rewritten sorted by SRC_CUSTOMER_ID, so lookups by customer prune
--    micro-partitions without paying for automatic clustering.
-- =====================================================================================
CREATE TABLE IF NOT EXISTS NG_CUSTOMER_EDGES (
    SRC_CUSTOMER_ID  VARCHAR NOT NULL,
    DST_CUSTOMER_ID  VARCHAR NOT NULL,
    EDGE_KIND        VARCHAR NOT NULL,
    LINK_TYPE        VARCHAR NOT NULL,
    VIA_ID           VARCHAR,
    VIA_SIZE         NUMBER,
    TXN_COUNT        NUMBER,
    TOTAL_AMOUNT     FLOAT,
    REFRESHED_AT     TIMESTAMP_NTZ
) COMMENT = 'Customer-to-customer edge projection of FINCRIME_GRAPH (both directions). Rebuilt by SP_NG_REFRESH_PROJECTIONS.';


-- -------------------------------------------------------------------------------------
-- Refresh procedure: rebuilds B and A from the base tables.
-- Call at the end of every load that changes CS_CUSTOMER_ACCOUNT, CS_CUSTOMER_DEVICE,
-- CS_CUSTOMER_LINK or CS_TRANSACTION:
--     CALL SP_NG_REFRESH_PROJECTIONS();
-- Each table is replaced with INSERT OVERWRITE, so it is never seen half-built and
-- grants are kept.
-- -------------------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_REFRESH_PROJECTIONS(
    P_DEVICE_USER_CAP  NUMBER DEFAULT 100,    -- max users per device kept in projections
    P_ACCT_OWNER_CAP   NUMBER DEFAULT 20)     -- max owners per account kept in projections
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS OWNER
AS
$$
DECLARE
    run_ts  TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()::TIMESTAMP_NTZ;
    n_dev   INTEGER;
    n_acct  INTEGER;
    n_du    INTEGER;
    n_edge  INTEGER;
BEGIN
    -- B1. Device user counts
    INSERT OVERWRITE INTO <DB_NAME>.GRAPH_ONTOLOGY.NG_HUB_DEVICE
    SELECT device_id, COUNT(DISTINCT customer_id), :run_ts
    FROM <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER_DEVICE
    GROUP BY 1 HAVING COUNT(DISTINCT customer_id) >= 2
    ORDER BY 1;
    n_dev := SQLROWCOUNT;

    -- B2. Account owner counts
    INSERT OVERWRITE INTO <DB_NAME>.GRAPH_ONTOLOGY.NG_HUB_ACCOUNT
    SELECT account_id, COUNT(DISTINCT customer_id), :run_ts
    FROM <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER_ACCOUNT
    GROUP BY 1 HAVING COUNT(DISTINCT customer_id) >= 2
    ORDER BY 1;
    n_acct := SQLROWCOUNT;

    -- B3. Shared device users (devices with 2..cap users)
    INSERT OVERWRITE INTO <DB_NAME>.GRAPH_ONTOLOGY.NG_SHARED_DEVICE_USERS
    SELECT DISTINCT cd.device_id, cd.customer_id, h.user_count
    FROM <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER_DEVICE cd
    JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_HUB_DEVICE h ON h.device_id = cd.device_id
    WHERE h.user_count <= :P_DEVICE_USER_CAP
    ORDER BY 1, 2;
    n_du := SQLROWCOUNT;

    -- A. Customer edge projection (native MATCH patterns for link / account / money flow)
    INSERT OVERWRITE INTO <DB_NAME>.GRAPH_ONTOLOGY.NG_CUSTOMER_EDGES
    WITH own AS (      -- owner count per account (1 when not in NG_HUB_ACCOUNT)
        SELECT account_id, owner_count FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_HUB_ACCOUNT
    ),
    big_acct AS (
        SELECT account_id FROM own WHERE owner_count > :P_ACCT_OWNER_CAP
    ),
    links AS (         -- direct customer links, both directions
        SELECT src, dst, 'CUSTOMER_LINK' AS edge_kind, link_type, NULL::VARCHAR AS via_id,
               NULL::NUMBER AS via_size, NULL::NUMBER AS txn_count, NULL::FLOAT AS total_amount
        FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
            MATCH (a:CUSTOMER)-[l:CUSTOMER_LINK]-(b:CUSTOMER)
            COLUMNS (a.CUSTOMER_ID AS src, b.CUSTOMER_ID AS dst, l.LINK_TYPE AS link_type))
        WHERE src <> dst
    ),
    shared_dev AS (    -- customers sharing a device (one row per pair, smallest device id as via)
        SELECT a.customer_id AS src, b.customer_id AS dst, 'SHARED_DEVICE' AS edge_kind,
               'SHARED_DEVICE' AS link_type, MIN(a.device_id) AS via_id, MIN(a.user_count) AS via_size,
               NULL::NUMBER AS txn_count, NULL::FLOAT AS total_amount
        FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_SHARED_DEVICE_USERS a
        JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_SHARED_DEVICE_USERS b
          ON b.device_id = a.device_id AND b.customer_id <> a.customer_id
        GROUP BY 1, 2
    ),
    shared_acct AS (   -- co-owners of an account with 2..cap owners
        SELECT src, dst, 'SHARED_ACCOUNT' AS edge_kind, 'SHARED_ACCOUNT' AS link_type,
               MIN(via) AS via_id, MIN(o.owner_count) AS via_size,
               NULL::NUMBER AS txn_count, NULL::FLOAT AS total_amount
        FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
            MATCH (a:CUSTOMER)-[:OWNS]->(x:ACCOUNT)<-[:OWNS]-(b:CUSTOMER)
            WHERE a.CUSTOMER_ID <> b.CUSTOMER_ID
              AND x.ACCOUNT_ID IN (SELECT account_id FROM own WHERE owner_count <= :P_ACCT_OWNER_CAP)
            COLUMNS (a.CUSTOMER_ID AS src, b.CUSTOMER_ID AS dst, x.ACCOUNT_ID AS via)) g
        JOIN own o ON o.account_id = g.via
        GROUP BY 1, 2
    ),
    money AS (         -- money flow between owners, aggregated per directed pair
        SELECT src, dst, MIN(txn) AS via_id,
               GREATEST(MAX(COALESCE(oa.owner_count, 1)), MAX(COALESCE(ob.owner_count, 1))) AS via_size,
               COUNT(*) AS txn_count, SUM(amount) AS total_amount
        FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
            MATCH (c1:CUSTOMER)-[:OWNS]->(a:ACCOUNT)-[t:TRANSFERRED]->(b:ACCOUNT)<-[:OWNS]-(c2:CUSTOMER)
            WHERE c1.CUSTOMER_ID <> c2.CUSTOMER_ID
              AND a.ACCOUNT_ID NOT IN (SELECT account_id FROM big_acct)
              AND b.ACCOUNT_ID NOT IN (SELECT account_id FROM big_acct)
            COLUMNS (c1.CUSTOMER_ID AS src, c2.CUSTOMER_ID AS dst, a.ACCOUNT_ID AS acct_a,
                     b.ACCOUNT_ID AS acct_b, t.TRANSACTION_ID AS txn, t.AMOUNT AS amount)) g
        LEFT JOIN own oa ON oa.account_id = g.acct_a
        LEFT JOIN own ob ON ob.account_id = g.acct_b
        GROUP BY 1, 2
    ),
    money_both AS (    -- store both directions so neighbour lookups are a single SRC filter
        SELECT src, dst, via_id, via_size, txn_count, total_amount FROM money
        UNION ALL
        SELECT dst, src, via_id, via_size, txn_count, total_amount FROM money
    ),
    money_pairs AS (   -- merge A->B and B->A into one undirected-strength row per direction
        SELECT src, dst, 'MONEY_FLOW' AS edge_kind, 'MONEY_FLOW' AS link_type,
               MIN(via_id) AS via_id, MAX(via_size) AS via_size,
               SUM(txn_count) AS txn_count, SUM(total_amount) AS total_amount
        FROM money_both GROUP BY 1, 2
    ),
    all_edges AS (
        SELECT * FROM links
        UNION ALL SELECT * FROM shared_dev
        UNION ALL SELECT * FROM shared_acct
        UNION ALL SELECT * FROM money_pairs
    )
    SELECT src, dst, edge_kind, link_type, via_id, via_size, txn_count, total_amount, :run_ts
    FROM all_edges
    QUALIFY ROW_NUMBER() OVER (PARTITION BY src, dst, edge_kind, link_type ORDER BY via_id) = 1
    ORDER BY src, dst;                      -- sorted write = natural clustering on SRC
    n_edge := SQLROWCOUNT;

    RETURN 'SP_NG_REFRESH_PROJECTIONS: NG_HUB_DEVICE=' || n_dev || ', NG_HUB_ACCOUNT=' || n_acct
        || ', NG_SHARED_DEVICE_USERS=' || n_du || ', NG_CUSTOMER_EDGES=' || n_edge;
END;
$$;

-- First build
CALL SP_NG_REFRESH_PROJECTIONS();

-- Sanity checks (expected today: ~14.9K devices, ~7.2K accounts, ~40.5K device users)
SELECT 'NG_HUB_DEVICE' t, COUNT(*) n, COUNT_IF(user_count > 20) hubs FROM NG_HUB_DEVICE
UNION ALL SELECT 'NG_HUB_ACCOUNT', COUNT(*), COUNT_IF(owner_count > 5) FROM NG_HUB_ACCOUNT
UNION ALL SELECT 'NG_SHARED_DEVICE_USERS', COUNT(*), COUNT(DISTINCT device_id) FROM NG_SHARED_DEVICE_USERS
UNION ALL SELECT 'NG_CUSTOMER_EDGES', COUNT(*), COUNT(DISTINCT src_customer_id) FROM NG_CUSTOMER_EDGES;

SELECT edge_kind, COUNT(*) edges, COUNT(DISTINCT src_customer_id) customers,
       MAX(via_size) max_via_size, MAX(txn_count) max_txn
FROM NG_CUSTOMER_EDGES GROUP BY 1 ORDER BY 2 DESC;

GRANT SELECT ON TABLE NG_HUB_DEVICE          TO ROLE <ROLE_NAME>;
GRANT SELECT ON TABLE NG_HUB_ACCOUNT         TO ROLE <ROLE_NAME>;
GRANT SELECT ON TABLE NG_SHARED_DEVICE_USERS TO ROLE <ROLE_NAME>;
GRANT SELECT ON TABLE NG_CUSTOMER_EDGES      TO ROLE <ROLE_NAME>;
GRANT USAGE  ON PROCEDURE SP_NG_REFRESH_PROJECTIONS(NUMBER, NUMBER) TO ROLE <ROLE_NAME>;

-- Optional: refresh on a schedule instead of at the end of the load (tasks are not dynamic tables)
-- CREATE OR REPLACE TASK TSK_NG_REFRESH_PROJECTIONS
--   WAREHOUSE = GBU_A01A0E_FINCRIME_DE_POC_WH_4XL
--   SCHEDULE  = 'USING CRON 0 2 * * * Australia/Sydney'
-- AS CALL SP_NG_REFRESH_PROJECTIONS();
-- ALTER TASK TSK_NG_REFRESH_PROJECTIONS RESUME;


-- =====================================================================================
-- C. Clustering of the base tables
--    Today every micro-partition overlaps for these keys (CS_CUSTOMER_ACCOUNT / CS_CUSTOMER_DEVICE:
--    32 partitions, depth 32; CS_TRANSACTION: 154 partitions, depth ~146), so lookups by
--    customer / account read the whole table.
--
--    Option C1 (recommended to start): one-time sorted rewrite. No ongoing cost; order decays
--    as new data is loaded, so repeat it after large loads. INSERT OVERWRITE keeps grants,
--    and the previous version stays available through Time Travel.
--    Option C2: CLUSTER BY + automatic clustering. Keeps the order as data changes, but
--    reclustering runs in the background and consumes credits on 10M-30M row tables.
--    Do not run C1 and C2 together on the same table.
-- =====================================================================================

-- ---- C1. One-time sorted rewrite --------------------------------------------------
INSERT OVERWRITE INTO CS_CUSTOMER_ACCOUNT SELECT * FROM CS_CUSTOMER_ACCOUNT ORDER BY customer_id, account_id;
INSERT OVERWRITE INTO CS_CUSTOMER_DEVICE  SELECT * FROM CS_CUSTOMER_DEVICE  ORDER BY customer_id, device_id;
INSERT OVERWRITE INTO CS_TRANSACTION      SELECT * FROM CS_TRANSACTION      ORDER BY from_account_id, transaction_ts;

-- ---- C2. Automatic clustering (alternative to C1) ---------------------------------
-- ALTER TABLE CS_CUSTOMER_ACCOUNT CLUSTER BY (customer_id);
-- ALTER TABLE CS_CUSTOMER_DEVICE  CLUSTER BY (customer_id);
-- ALTER TABLE CS_TRANSACTION      CLUSTER BY (from_account_id);
-- To stop the background cost later:  ALTER TABLE <t> SUSPEND RECLUSTER;  or  ALTER TABLE <t> DROP CLUSTERING KEY;
--
-- Trade-off for CS_TRANSACTION: clustering on FROM_ACCOUNT_ID helps account-centric
-- graph lookups but removes date pruning. If most queries filter by date, use
-- CLUSTER BY (transaction_date, from_account_id) instead.

-- Verify (average_depth should drop from ~32 / ~146 towards 1-2)
SELECT SYSTEM$CLUSTERING_INFORMATION('CS_CUSTOMER_ACCOUNT', '(customer_id)');
SELECT SYSTEM$CLUSTERING_INFORMATION('CS_CUSTOMER_DEVICE',  '(customer_id)');
SELECT SYSTEM$CLUSTERING_INFORMATION('CS_TRANSACTION',      '(from_account_id)');


-- =====================================================================================
-- D. Procedures rewritten to read the projections (signatures and outputs unchanged)
--    Hub thresholds are applied with VIA_SIZE / USER_COUNT, so P_MAX_DEVICE_USERS can be
--    up to 100 and P_MAX_ACCT_OWNERS up to 20 (the build caps above).
-- =====================================================================================

-- ---- D1. SP_NG_SHARED_DEVICE_NETWORK --------------------------------------------------
CREATE OR REPLACE PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_SHARED_DEVICE_NETWORK(
    MIN_SHARED_USERS  NUMBER  DEFAULT 2,
    MIN_NETWORK_SIZE  NUMBER  DEFAULT 3,
    MAX_SHARED_USERS  NUMBER  DEFAULT 20,     -- skew filter; <= 100 (projection build cap)
    P_MAX_ITER        NUMBER  DEFAULT 50,     -- unused (kept for compatibility)
    P_REPLACE         BOOLEAN DEFAULT TRUE)
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS OWNER
AS
$$
DECLARE
    n_rows   INTEGER DEFAULT 0;
    run_ts   TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
BEGIN
    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_DU AS
    SELECT device_id, customer_id, user_count AS shared_user_count
    FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_SHARED_DEVICE_USERS
    WHERE user_count BETWEEN :MIN_SHARED_USERS AND :MAX_SHARED_USERS;

    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_L AS
    WITH e AS (
        SELECT customer_id AS src, MIN(customer_id) OVER (PARTITION BY device_id) AS dst
        FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_DU
    )
    SELECT w.node, w.comp
    FROM e, TABLE(<DB_NAME>.GRAPH_ONTOLOGY.NG_WCC(e.src, e.dst) OVER (PARTITION BY 1)) w;

    IF (P_REPLACE) THEN
        DELETE FROM <DB_NAME>.GRAPH_ONTOLOGY.SHARED_DEVICE_NETWORK_RESULTS;
    END IF;

    INSERT INTO <DB_NAME>.GRAPH_ONTOLOGY.SHARED_DEVICE_NETWORK_RESULTS
        (NETWORK_ID, DEVICE_ID, DEVICE_NAME, CUSTOMER_ID, CUSTOMER_NAME, SHARED_USER_COUNT,
         NETWORK_SIZE, CONNECTION_STRENGTH, RISK_SCORE, DETECTED_AT, DEVICE_PROPS, CUSTOMER_PROPS)
    WITH sz  AS (SELECT comp, COUNT(*) AS n FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_L GROUP BY 1),
         deg AS (SELECT a.customer_id AS node, COUNT(DISTINCT b.customer_id) AS d
                 FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_DU a
                 JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_DU b
                   ON b.device_id = a.device_id AND b.customer_id <> a.customer_id
                 GROUP BY 1)
    SELECT 'NG_SDN_' || l.comp,
           du.device_id,
           dv.device_type || COALESCE(' / ' || dv.os, ''),
           du.customer_id,
           c.customer_name,
           du.shared_user_count,
           sz.n,
           deg.d,
           LEAST(100, du.shared_user_count * 10
                      + LEAST(sz.n, 30) * 2
                      + IFF(COALESCE(dv.is_trusted, FALSE), 0, 20)),
           :run_ts,
           OBJECT_CONSTRUCT('device_type', dv.device_type, 'os', dv.os, 'browser', dv.browser,
                            'ip_address', dv.ip_address, 'fingerprint', dv.fingerprint, 'is_trusted', dv.is_trusted),
           OBJECT_CONSTRUCT('country', c.country, 'kyc_status', c.kyc_status,
                            'customer_tier', c.customer_tier, 'customer_risk_score', c.customer_risk_score)
    FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_DU du
    JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_L  l  ON l.node = du.customer_id
    JOIN sz  ON sz.comp = l.comp
    JOIN deg ON deg.node = du.customer_id
    LEFT JOIN <DB_NAME>.GRAPH_ONTOLOGY.CS_DEVICE   dv ON dv.device_id  = du.device_id
    LEFT JOIN <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER c  ON c.customer_id = du.customer_id
    WHERE sz.n >= :MIN_NETWORK_SIZE;
    n_rows := SQLROWCOUNT;

    RETURN 'SP_NG_SHARED_DEVICE_NETWORK: ' || n_rows || ' device/customer rows (projection + one-pass WCC)';
END;
$$;


-- ---- D2. SP_NG_CLUSTER_DETECTION -----------------------------------------------------
--    Same edge set as before: shared device + customer link + money flow (no shared account).
CREATE OR REPLACE PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_CLUSTER_DETECTION(
    P_MIN_CLUSTER_SIZE  NUMBER  DEFAULT 3,
    P_MAX_DEVICE_USERS  NUMBER  DEFAULT 20,     -- <= 100 (projection build cap)
    P_MAX_ACCT_OWNERS   NUMBER  DEFAULT 5,      -- <= 20  (projection build cap)
    P_MAX_ITER          NUMBER  DEFAULT 50,     -- unused (kept for compatibility)
    P_REPLACE           BOOLEAN DEFAULT TRUE)
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS OWNER
AS
$$
DECLARE
    n_rows   INTEGER DEFAULT 0;
    run_ts   TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()::TIMESTAMP_NTZ;
BEGIN
    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_E AS
    SELECT DISTINCT src_customer_id AS src, dst_customer_id AS dst
    FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_CUSTOMER_EDGES
    WHERE src_customer_id < dst_customer_id              -- one row per undirected pair
      AND (   (edge_kind = 'SHARED_DEVICE' AND via_size <= :P_MAX_DEVICE_USERS)
           OR  edge_kind = 'CUSTOMER_LINK'
           OR (edge_kind = 'MONEY_FLOW'    AND via_size <= :P_MAX_ACCT_OWNERS));

    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_L AS
    SELECT w.node, w.comp
    FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_E e,
         TABLE(<DB_NAME>.GRAPH_ONTOLOGY.NG_WCC(e.src, e.dst) OVER (PARTITION BY 1)) w;

    IF (P_REPLACE) THEN
        DELETE FROM <DB_NAME>.GRAPH_ONTOLOGY.CLUSTER_ANALYSIS_RESULTS;
    END IF;

    INSERT INTO <DB_NAME>.GRAPH_ONTOLOGY.CLUSTER_ANALYSIS_RESULTS
        (CLUSTER_ID, NODE_ID, NODE_TYPE, NODE_NAME, CLUSTER_SIZE, DEGREE, HAS_CYCLE, EXECUTION_TIMESTAMP)
    WITH sz  AS (SELECT comp, COUNT(*) AS n FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_L GROUP BY 1),
         deg AS (SELECT node, COUNT(*) AS d FROM (
                     SELECT src AS node FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_E
                     UNION ALL SELECT dst FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_E)
                 GROUP BY 1),
         ec  AS (SELECT l.comp, COUNT(*) AS m
                 FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_E e
                 JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_L l ON l.node = e.src
                 GROUP BY 1)
    SELECT 'NG_WCC_' || l.comp, l.node, 'Customer', c.customer_name,
           sz.n, deg.d, COALESCE(ec.m, 0) >= sz.n, :run_ts
    FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_L l
    JOIN sz  ON sz.comp = l.comp
    JOIN deg ON deg.node = l.node
    LEFT JOIN ec ON ec.comp = l.comp
    LEFT JOIN <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER c ON c.customer_id = l.node
    WHERE sz.n >= :P_MIN_CLUSTER_SIZE;
    n_rows := SQLROWCOUNT;

    RETURN 'SP_NG_CLUSTER_DETECTION: ' || n_rows || ' customer rows written (projection + one-pass WCC)';
END;
$$;


-- ---- D3. SP_NG_CUST2CUST -------------------------------------------------------------
--    One lookup on NG_CUSTOMER_EDGES per hop (filter on SRC_CUSTOMER_ID, pruned by the sorted
--    write) instead of compiling four GRAPH_TABLE patterns over the 10M-30M row base tables.
CREATE OR REPLACE PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_CUST2CUST(
    CUSTOMER_KEY       VARCHAR,
    MAX_HOPS           NUMBER  DEFAULT 2,
    EDGE_LIMIT         NUMBER  DEFAULT 300,      -- per hop
    INCLUDE_SHARED     BOOLEAN DEFAULT TRUE,     -- shared device / shared account links
    TARGET_CUSTOMER    VARCHAR DEFAULT NULL,
    P_MAX_DEVICE_USERS NUMBER  DEFAULT 20,       -- <= 100 (projection build cap)
    P_MAX_ACCT_OWNERS  NUMBER  DEFAULT 5)        -- <= 20  (projection build cap)
RETURNS TABLE (HOP NUMBER, SRC_CUSTOMER_ID VARCHAR, DST_CUSTOMER_ID VARCHAR, LINK_TYPE VARCHAR,
               VIA_ID VARCHAR, PATH ARRAY, DST_CUSTOMER_NAME VARCHAR, DST_RISK_SCORE FLOAT)
LANGUAGE SQL
EXECUTE AS OWNER
AS
$$
DECLARE
    h      INTEGER DEFAULT 0;
    found  INTEGER DEFAULT 0;
    res    RESULTSET;
BEGIN
    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_V (cust VARCHAR, hop NUMBER, path ARRAY);
    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_EDGES
        (hop NUMBER, src VARCHAR, dst VARCHAR, link_type VARCHAR, via VARCHAR, path ARRAY);
    INSERT INTO <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_V
        SELECT :CUSTOMER_KEY, 0, ARRAY_CONSTRUCT(:CUSTOMER_KEY);

    WHILE (h < MAX_HOPS AND found = 0) DO
        INSERT INTO <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_EDGES
        SELECT :h + 1, e.src_customer_id, e.dst_customer_id, e.link_type, e.via_id,
               ARRAY_APPEND(f.path, e.dst_customer_id)
        FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_CUSTOMER_EDGES e
        JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_V f
          ON f.cust = e.src_customer_id AND f.hop = :h
        WHERE (   e.edge_kind = 'CUSTOMER_LINK'
               OR (e.edge_kind = 'MONEY_FLOW'     AND e.via_size <= :P_MAX_ACCT_OWNERS)
               OR (e.edge_kind = 'SHARED_DEVICE'  AND :INCLUDE_SHARED AND e.via_size <= :P_MAX_DEVICE_USERS)
               OR (e.edge_kind = 'SHARED_ACCOUNT' AND :INCLUDE_SHARED AND e.via_size <= :P_MAX_ACCT_OWNERS))
          AND e.dst_customer_id NOT IN (SELECT cust FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_V)
        QUALIFY ROW_NUMBER() OVER (PARTITION BY e.src_customer_id, e.dst_customer_id, e.link_type
                                   ORDER BY e.via_id) = 1
        LIMIT :EDGE_LIMIT;

        INSERT INTO <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_V
        SELECT dst, hop, path FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_EDGES
        WHERE hop = :h + 1
        QUALIFY ROW_NUMBER() OVER (PARTITION BY dst ORDER BY src, link_type) = 1;

        IF (TARGET_CUSTOMER IS NOT NULL) THEN
            SELECT COUNT(*) INTO :found FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_V
            WHERE cust = :TARGET_CUSTOMER;
        END IF;
        h := h + 1;
    END WHILE;

    res := (
        SELECT e.hop::NUMBER, e.src::VARCHAR, e.dst::VARCHAR, e.link_type::VARCHAR, e.via::VARCHAR,
               e.path::ARRAY, c.customer_name::VARCHAR, c.customer_risk_score::FLOAT
        FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_EDGES e
        LEFT JOIN <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER c ON c.customer_id = e.dst
        LEFT JOIN (SELECT ANY_VALUE(path) AS tp FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_V
                   WHERE cust = :TARGET_CUSTOMER) t ON TRUE
        WHERE :TARGET_CUSTOMER IS NULL
           OR (ARRAY_CONTAINS(e.src::VARIANT, t.tp) AND ARRAY_CONTAINS(e.dst::VARIANT, t.tp)
               AND ARRAY_POSITION(e.dst::VARIANT, t.tp) = ARRAY_POSITION(e.src::VARIANT, t.tp) + 1)
        ORDER BY e.hop, e.src, e.dst
    );
    RETURN TABLE(res);
END;
$$;


-- =====================================================================================
-- E. Re-run and compare
-- =====================================================================================
CALL SP_NG_SHARED_DEVICE_NETWORK(2, 3, 20);     -- expect 33,487 rows / 4,147 networks
CALL SP_NG_CLUSTER_DETECTION(3, 20, 5);         -- expect 142,464 rows / 361 clusters
CALL SP_NG_CUST2CUST('CUST00004467', 2, 300, TRUE);
CALL SP_NG_CUST2CUST('CUST00004467', 3, 1000, TRUE, 'CUST00016794');   -- expect 1 row via DEV00014209
