-- -------------------------------------------------------------------------------------
-- 0. Property graph (re-create so it reflects the backfilled CS_TRANSACTION)
--    Property graphs are metadata over the tables - no data is copied, so no refresh needed.
-- -------------------------------------------------------------------------------------
CREATE OR REPLACE PROPERTY GRAPH <DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
  VERTEX TABLES (
    CS_CUSTOMER KEY (CUSTOMER_ID) LABEL CUSTOMER
      PROPERTIES (CUSTOMER_ID, CUSTOMER_NAME, COUNTRY, KYC_STATUS, CUSTOMER_TIER, CUSTOMER_RISK_SCORE),
    CS_ACCOUNT  KEY (ACCOUNT_ID)  LABEL ACCOUNT
      PROPERTIES (ACCOUNT_ID, ACCOUNT_TYPE, ACCOUNT_STATUS, BALANCE, CURRENCY),
    CS_DEVICE   KEY (DEVICE_ID)   LABEL DEVICE
      PROPERTIES (DEVICE_ID, DEVICE_TYPE, IP_ADDRESS, FINGERPRINT, IS_TRUSTED),
    CS_MERCHANT KEY (MERCHANT_ID) LABEL MERCHANT
      PROPERTIES (MERCHANT_ID, MERCHANT_NAME, MCC_CODE, MERCHANT_RISK_SCORE)
  )
  EDGE TABLES (
    CS_CUSTOMER_ACCOUNT KEY (CUSTOMER_ID, ACCOUNT_ID)
      SOURCE KEY (CUSTOMER_ID) REFERENCES CS_CUSTOMER (CUSTOMER_ID)
      DESTINATION KEY (ACCOUNT_ID) REFERENCES CS_ACCOUNT (ACCOUNT_ID)
      LABEL OWNS PROPERTIES (EFFECTIVE_START, EFFECTIVE_END, IS_ACTIVE),
    CS_CUSTOMER_DEVICE KEY (CUSTOMER_ID, DEVICE_ID)
      SOURCE KEY (CUSTOMER_ID) REFERENCES CS_CUSTOMER (CUSTOMER_ID)
      DESTINATION KEY (DEVICE_ID) REFERENCES CS_DEVICE (DEVICE_ID)
      LABEL USES_DEVICE PROPERTIES (EFFECTIVE_START, EFFECTIVE_END),
    CS_CUSTOMER_LINK KEY (CUSTOMER_ID, LINKED_CUSTOMER_ID, LINK_TYPE)
      SOURCE KEY (CUSTOMER_ID) REFERENCES CS_CUSTOMER (CUSTOMER_ID)
      DESTINATION KEY (LINKED_CUSTOMER_ID) REFERENCES CS_CUSTOMER (CUSTOMER_ID)
      LABEL CUSTOMER_LINK PROPERTIES (LINK_TYPE),
    CS_TRANSACTION AS TXN KEY (TRANSACTION_ID)
      SOURCE KEY (FROM_ACCOUNT_ID) REFERENCES CS_ACCOUNT (ACCOUNT_ID)
      DESTINATION KEY (TO_ACCOUNT_ID) REFERENCES CS_ACCOUNT (ACCOUNT_ID)
      LABEL TRANSFERRED PROPERTIES (TRANSACTION_ID, AMOUNT, TRANSACTION_TS, CHANNEL, FRAUD_SCORE)
  );


-- =====================================================================================
-- 0b. NG_WCC  - connected components in ONE pass (union-find with path compression)
--     Replaces the iterative label-propagation loop (9-20 iterations x 3 statements, each
--     paying ~0.3-0.5s compile + execution). Label = smallest node id in the component, so
--     output is identical to the previous loop. Call with OVER (PARTITION BY 1) so all edges
--     reach one instance; graph sizes here (<5M edges) fit comfortably in memory.
-- =====================================================================================
CREATE OR REPLACE FUNCTION <DB_NAME>.GRAPH_ONTOLOGY.NG_WCC(SRC VARCHAR, DST VARCHAR)
RETURNS TABLE (NODE VARCHAR, COMP VARCHAR)
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
HANDLER = 'Wcc'
COMMENT = 'Weakly connected components (union-find). Use: TABLE(NG_WCC(src, dst) OVER (PARTITION BY 1))'
AS
$$
class Wcc:
    def __init__(self):
        self.parent = {}

    def _find(self, x):
        p = self.parent
        root = x
        while p[root] != root:
            root = p[root]
        while p[x] != root:          # path compression
            p[x], x = root, p[x]
        return root

    def process(self, src, dst):
        if src is None or dst is None:
            return
        p = self.parent
        p.setdefault(src, src)
        p.setdefault(dst, dst)
        a, b = self._find(src), self._find(dst)
        if a != b:
            if a < b:
                p[b] = a             # smallest id becomes the component label
            else:
                p[a] = b

    def end_partition(self):
        for n in list(self.parent):
            yield (n, self._find(n))
$$;


-- =====================================================================================
-- 1. SP_NG_CLUSTER_DETECTION  (replaces SP_CLUSTER_DETECTION / _OPTIMIZED / _ULTRA_OPTIMIZED)
--    Weakly-connected components over a customer graph whose edges come from 3 native
--    MATCH patterns: shared device, direct customer link, money flow between owners.
--    HAS_CYCLE = component has >= as many undirected edges as nodes.
--    v2: one-pass NG_WCC instead of an iterative loop; edges stored once (undirected).
--    P_MAX_ITER is kept for signature compatibility and is no longer used.
-- =====================================================================================
CREATE OR REPLACE PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_CLUSTER_DETECTION(
    P_MIN_CLUSTER_SIZE  NUMBER  DEFAULT 3,
    P_MAX_DEVICE_USERS  NUMBER  DEFAULT 20,     -- skew filter: ignore devices shared by > N customers
    P_MAX_ACCT_OWNERS   NUMBER  DEFAULT 5,      -- skew filter: ignore accounts with > N owners
    P_MAX_ITER          NUMBER  DEFAULT 50,     -- unused since v2 (kept for compatibility)
    P_REPLACE           BOOLEAN DEFAULT TRUE)   -- TRUE = overwrite CLUSTER_ANALYSIS_RESULTS
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS OWNER
AS
$$
DECLARE
    n_rows   INTEGER DEFAULT 0;
    run_ts   TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()::TIMESTAMP_NTZ;
BEGIN
    -- Undirected, de-duplicated customer edges (src < dst) from native graph patterns
    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_E AS
    WITH hub_dev AS (
        SELECT device_id FROM <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER_DEVICE
        GROUP BY 1 HAVING COUNT(DISTINCT customer_id) > :P_MAX_DEVICE_USERS
    ),
    hub_acct AS (
        SELECT account_id FROM <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER_ACCOUNT
        GROUP BY 1 HAVING COUNT(DISTINCT customer_id) > :P_MAX_ACCT_OWNERS
    ),
    raw AS (
        SELECT src, dst FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
            MATCH (c1:CUSTOMER)-[:USES_DEVICE]->(d:DEVICE)<-[:USES_DEVICE]-(c2:CUSTOMER)
            WHERE c1.CUSTOMER_ID < c2.CUSTOMER_ID
              AND d.DEVICE_ID NOT IN (SELECT device_id FROM hub_dev)
            COLUMNS (c1.CUSTOMER_ID AS src, c2.CUSTOMER_ID AS dst))
        UNION ALL
        SELECT src, dst FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
            MATCH (c1:CUSTOMER)-[:CUSTOMER_LINK]->(c2:CUSTOMER)
            COLUMNS (c1.CUSTOMER_ID AS src, c2.CUSTOMER_ID AS dst))
        UNION ALL
        SELECT src, dst FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
            MATCH (c1:CUSTOMER)-[:OWNS]->(a:ACCOUNT)-[:TRANSFERRED]->(b:ACCOUNT)<-[:OWNS]-(c2:CUSTOMER)
            WHERE c1.CUSTOMER_ID <> c2.CUSTOMER_ID
              AND a.ACCOUNT_ID NOT IN (SELECT account_id FROM hub_acct)
              AND b.ACCOUNT_ID NOT IN (SELECT account_id FROM hub_acct)
            COLUMNS (c1.CUSTOMER_ID AS src, c2.CUSTOMER_ID AS dst))
    )
    SELECT DISTINCT LEAST(src, dst) AS src, GREATEST(src, dst) AS dst FROM raw WHERE src <> dst;

    -- One-pass connected components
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

    RETURN 'SP_NG_CLUSTER_DETECTION: ' || n_rows || ' customer rows written (one-pass WCC)';
END;
$$;


-- =====================================================================================
-- 2. SP_NG_SHARED_DEVICE_NETWORK  (replaces SP_SHARED_DEVICE_NETWORK_DETECTION and its
--    _OPTIMIZED / _ULTRA / _ULTRAOPTIMISED / _V2 / _WITH_SKEW_FILTER variants)
--    Native MATCH (c)-[:USES_DEVICE]->(d) + one-pass NG_WCC to form rings.
--    v2: rings are built from "star" edges (each user -> the device's smallest user id),
--    which gives the same components with O(users) edges instead of O(users^2) pairs.
--    Output keeps the SHARED_DEVICE_NETWORK_RESULTS contract used by CS_SHARED_DEVICE_RING.
--    P_MAX_ITER is kept for signature compatibility and is no longer used.
-- =====================================================================================
CREATE OR REPLACE PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_SHARED_DEVICE_NETWORK(
    MIN_SHARED_USERS  NUMBER  DEFAULT 2,
    MIN_NETWORK_SIZE  NUMBER  DEFAULT 3,
    MAX_SHARED_USERS  NUMBER  DEFAULT 20,     -- skew filter (39 devices have >20 users, max 447,367)
    P_MAX_ITER        NUMBER  DEFAULT 50,     -- unused since v2 (kept for compatibility)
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
    -- Device -> users (native), skew-filtered
    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_DU AS
    SELECT device_id, customer_id, COUNT(*) OVER (PARTITION BY device_id) AS shared_user_count
    FROM (SELECT DISTINCT device_id, customer_id FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
            MATCH (c:CUSTOMER)-[:USES_DEVICE]->(d:DEVICE)
            COLUMNS (d.DEVICE_ID AS device_id, c.CUSTOMER_ID AS customer_id)))
    QUALIFY shared_user_count BETWEEN :MIN_SHARED_USERS AND :MAX_SHARED_USERS;

    -- One-pass connected components over star edges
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
         deg AS (SELECT a.customer_id AS node, COUNT(DISTINCT b.customer_id) AS d   -- distinct co-users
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

    RETURN 'SP_NG_SHARED_DEVICE_NETWORK: ' || n_rows || ' device/customer rows (one-pass WCC)';
END;
$$;

-- =====================================================================================
-- 3. SP_NG_GET_HIGH_RISK_NODES  (replaces SP_GET_HIGH_RISK_NODES)
--    Same parameters + return columns as the original, plus PAGERANK_SCORE / PAGERANK_PCTL.
--    * Degree      : native MATCH on TRANSFERRED (accounts) and OWNS/USES_DEVICE/LINK (customers)
--    * PageRank    : power iteration (d=0.85, dangling mass redistributed) on the account
--                    money-flow graph extracted with GRAPH_TABLE; customers inherit the SUM of
--                    their owned accounts' PageRank.
--    * Fan-in/out  : read from FAN_IN/FAN_OUT_DETECTION_RESULTS as before (re-run the existing
--                    SP_FAN_*_ULTRA_OPTIMIZED after the backfill so they reflect new edges).
--    Combined = 0.3*fan_in + 0.3*fan_out + 0.2*LEAST(100,degree) + 0.2*(PageRank percentile*100)
-- =====================================================================================
CREATE OR REPLACE PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_GET_HIGH_RISK_NODES(
    P_CONNECTIVITY_THRESHOLD NUMBER  DEFAULT 50,
    P_INCLUDE_FAN_IN         BOOLEAN DEFAULT TRUE,
    P_INCLUDE_FAN_OUT        BOOLEAN DEFAULT TRUE,
    P_MIN_RISK_SCORE         NUMBER  DEFAULT 50,
    P_PR_ITER                NUMBER  DEFAULT 20,
    P_MAX_ACCT_OWNERS        NUMBER  DEFAULT 5)
RETURNS TABLE (NODE_ID VARCHAR, NODE_TYPE VARCHAR, NODE_NAME VARCHAR, TOTAL_DEGREE NUMBER,
               FAN_IN_RISK_SCORE FLOAT, FAN_OUT_RISK_SCORE FLOAT, PAGERANK_SCORE FLOAT, PAGERANK_PCTL FLOAT,
               COMBINED_RISK_SCORE FLOAT, RISK_FACTORS ARRAY, CONNECTIVITY_PROFILE VARCHAR)
LANGUAGE SQL
EXECUTE AS OWNER
AS
$$
DECLARE
    i        INTEGER DEFAULT 0;
    n_nodes  FLOAT;
    dangling FLOAT;
    res      RESULTSET;
BEGIN
    -- Weighted account->account edges (native)
    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_PR_E AS
    SELECT src, dst, COUNT(*)::FLOAT AS w
    FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
        MATCH (a:ACCOUNT)-[t:TRANSFERRED]->(b:ACCOUNT)
        COLUMNS (a.ACCOUNT_ID AS src, b.ACCOUNT_ID AS dst))
    WHERE src <> dst
    GROUP BY 1, 2;

    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_PR_OUT AS
        SELECT src, SUM(w) AS out_w FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_PR_E GROUP BY 1;

    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_PR AS
        SELECT node, 0::FLOAT AS pr FROM (
            SELECT src AS node FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_PR_E
            UNION SELECT dst FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_PR_E);

    SELECT COUNT(*) INTO :n_nodes FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_PR;
    UPDATE <DB_NAME>.GRAPH_ONTOLOGY.NG_PR SET pr = 1.0 / :n_nodes;

    WHILE (i < P_PR_ITER) DO
        SELECT COALESCE(SUM(r.pr), 0) INTO :dangling
        FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_PR r
        LEFT JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_PR_OUT o ON o.src = r.node
        WHERE o.src IS NULL;

        CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_PR AS
        WITH inc AS (
            SELECT e.dst AS node, SUM(r.pr * e.w / o.out_w) AS contrib
            FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_PR_E e
            JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_PR     r ON r.node = e.src
            JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_PR_OUT o ON o.src  = e.src
            GROUP BY e.dst
        )
        SELECT n.node, 0.15 / :n_nodes + 0.85 * (COALESCE(inc.contrib, 0) + :dangling / :n_nodes) AS pr
        FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_PR n
        LEFT JOIN inc ON inc.node = n.node;
        i := i + 1;
    END WHILE;

    -- Node universe with native degrees
    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_NODES AS
    WITH acct_deg AS (
        SELECT node, COUNT(DISTINCT other) AS d FROM (
            SELECT src AS node, dst AS other FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_PR_E
            UNION ALL SELECT dst, src FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_PR_E)
        GROUP BY 1
    ),
    hub AS (
        SELECT account_id FROM <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER_ACCOUNT
        GROUP BY 1 HAVING COUNT(DISTINCT customer_id) > :P_MAX_ACCT_OWNERS
    ),
    cust_edges AS (
        SELECT cust, other, kind FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
            MATCH (c:CUSTOMER)-[:OWNS]->(a:ACCOUNT)
            COLUMNS (c.CUSTOMER_ID AS cust, a.ACCOUNT_ID AS other, 'OWNS' AS kind))
        UNION ALL
        SELECT cust, other, kind FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
            MATCH (c:CUSTOMER)-[:USES_DEVICE]->(d:DEVICE)
            COLUMNS (c.CUSTOMER_ID AS cust, d.DEVICE_ID AS other, 'DEVICE' AS kind))
        UNION ALL
        SELECT cust, other, kind FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
            MATCH (c:CUSTOMER)-[:CUSTOMER_LINK]-(c2:CUSTOMER)
            COLUMNS (c.CUSTOMER_ID AS cust, c2.CUSTOMER_ID AS other, 'LINK' AS kind))
    ),
    cust_deg AS (SELECT cust AS node, COUNT(DISTINCT other) AS d FROM cust_edges GROUP BY 1),
    cust_pr AS (
        SELECT e.cust AS node, SUM(p.pr) AS pr
        FROM cust_edges e JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_PR p ON p.node = e.other
        WHERE e.kind = 'OWNS' AND e.other NOT IN (SELECT account_id FROM hub)
        GROUP BY 1
    )
    SELECT ad.node AS node_id, 'Account' AS node_type, ad.d AS total_degree, COALESCE(p.pr, 0) AS pr
    FROM acct_deg ad LEFT JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_PR p ON p.node = ad.node
    UNION ALL
    SELECT cd.node, 'Customer', cd.d, COALESCE(cp.pr, 0)
    FROM cust_deg cd LEFT JOIN cust_pr cp ON cp.node = cd.node;

    res := (
        WITH ranked AS (
            SELECT n.*, PERCENT_RANK() OVER (PARTITION BY node_type ORDER BY pr) AS pr_pctl
            FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_NODES n
        ),
        fi AS (SELECT dst_node_id AS node_id, MAX(risk_score) AS s
               FROM <DB_NAME>.GRAPH_ONTOLOGY.FAN_IN_DETECTION_RESULTS
               WHERE :P_INCLUDE_FAN_IN GROUP BY 1),
        fo AS (SELECT node_id, MAX(risk_score) AS s
               FROM <DB_NAME>.GRAPH_ONTOLOGY.FAN_OUT_DETECTION_RESULTS
               WHERE :P_INCLUDE_FAN_OUT GROUP BY 1),
        scored AS (
            SELECT r.node_id, r.node_type, r.total_degree, r.pr, r.pr_pctl,
                   COALESCE(fi.s, 0) AS fan_in, COALESCE(fo.s, 0) AS fan_out,
                   ROUND(COALESCE(fi.s, 0) * 0.3 + COALESCE(fo.s, 0) * 0.3
                         + LEAST(100, r.total_degree) * 0.2 + r.pr_pctl * 100 * 0.2, 2) AS combined
            FROM ranked r
            LEFT JOIN fi ON fi.node_id = r.node_id
            LEFT JOIN fo ON fo.node_id = r.node_id
            WHERE r.total_degree >= :P_CONNECTIVITY_THRESHOLD
               OR r.pr_pctl >= 0.99
               OR fi.s IS NOT NULL OR fo.s IS NOT NULL
        )
        -- Explicit casts: RETURNS TABLE requires exact types (FAN_OUT RISK_SCORE is NUMBER,
        -- ROUND() yields NUMBER(p,2)) or the call fails with "data type of returned table ...".
        SELECT s.node_id::VARCHAR, s.node_type::VARCHAR,
               COALESCE(c.customer_name, a.account_number, s.node_id)::VARCHAR AS node_name,
               s.total_degree::NUMBER, s.fan_in::FLOAT, s.fan_out::FLOAT, s.pr::FLOAT, s.pr_pctl::FLOAT,
               s.combined::FLOAT,
               ARRAY_CONSTRUCT_COMPACT(
                   IFF(s.fan_in  >= 50, 'HIGH_FAN_IN',  NULL),
                   IFF(s.fan_out >= 50, 'HIGH_FAN_OUT', NULL),
                   IFF(s.pr_pctl >= 0.99, 'HIGH_PAGERANK', NULL),
                   IFF(s.total_degree >= 100, 'SUPER_CONNECTOR', NULL))::ARRAY,
               (CASE WHEN s.total_degree >= 100 THEN 'SUPER_CONNECTOR'
                    WHEN s.total_degree >= 20  THEN 'HUB'
                    WHEN s.total_degree >= 5   THEN 'CONNECTED'
                    ELSE 'SPARSE' END)::VARCHAR
        FROM scored s
        LEFT JOIN <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER c ON s.node_type = 'Customer' AND c.customer_id = s.node_id
        LEFT JOIN <DB_NAME>.GRAPH_ONTOLOGY.CS_ACCOUNT  a ON s.node_type = 'Account'  AND a.account_id  = s.node_id
        WHERE s.combined >= :P_MIN_RISK_SCORE
        ORDER BY s.combined DESC, s.total_degree DESC
    );
    RETURN TABLE(res);
END;
$$;


-- =====================================================================================
-- 4. SP_NG_CUST2CUST  (replaces GRAPH_CUST2CUST)
--    Breadth-first expansion from CUSTOMER_KEY, one native MATCH per hop (variable-length
--    paths are not supported in this account, so hops are iterated in the procedure).
--    Link kinds: CUSTOMER_LINK (CO_OWNER/REFERRED/...), SHARED_DEVICE, SHARED_ACCOUNT, MONEY_FLOW.
--    BFS order means PATH for each customer is a shortest path. If TARGET_CUSTOMER is given,
--    the search stops when it is reached and only rows on that path are returned.
--    Note: the original returned a VARIANT with a Plotly figure; this returns rows. Keep the
--    original procedure if you need the chart.
-- =====================================================================================
CREATE OR REPLACE PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_CUST2CUST(
    CUSTOMER_KEY      VARCHAR,
    MAX_HOPS          NUMBER  DEFAULT 2,
    EDGE_LIMIT        NUMBER  DEFAULT 300,      -- per hop
    INCLUDE_SHARED    BOOLEAN DEFAULT TRUE,     -- shared device / shared account links
    TARGET_CUSTOMER   VARCHAR DEFAULT NULL,
    P_MAX_DEVICE_USERS NUMBER DEFAULT 20,
    P_MAX_ACCT_OWNERS  NUMBER DEFAULT 5)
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
    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_HUB_DEV AS
        SELECT device_id FROM <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER_DEVICE
        GROUP BY 1 HAVING COUNT(DISTINCT customer_id) > :P_MAX_DEVICE_USERS;
    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_HUB_ACCT AS
        SELECT account_id FROM <DB_NAME>.GRAPH_ONTOLOGY.CS_CUSTOMER_ACCOUNT
        GROUP BY 1 HAVING COUNT(DISTINCT customer_id) > :P_MAX_ACCT_OWNERS;

    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_V (cust VARCHAR, hop NUMBER, path ARRAY);
    CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_EDGES
        (hop NUMBER, src VARCHAR, dst VARCHAR, link_type VARCHAR, via VARCHAR, path ARRAY);
    INSERT INTO <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_V
        SELECT :CUSTOMER_KEY, 0, ARRAY_CONSTRUCT(:CUSTOMER_KEY);

    WHILE (h < MAX_HOPS AND found = 0) DO
        CREATE OR REPLACE TEMPORARY TABLE <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_F AS
            SELECT cust, path FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_V WHERE hop = :h;

        INSERT INTO <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_EDGES
        WITH nb AS (
            SELECT src, dst, link_type, via FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
                MATCH (a:CUSTOMER)-[l:CUSTOMER_LINK]-(b:CUSTOMER)
                WHERE a.CUSTOMER_ID IN (SELECT cust FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_F)
                COLUMNS (a.CUSTOMER_ID AS src, b.CUSTOMER_ID AS dst, l.LINK_TYPE AS link_type,
                         a.CUSTOMER_ID AS via))
            UNION ALL
            SELECT src, dst, link_type, via FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
                MATCH (a:CUSTOMER)-[:OWNS]->(x:ACCOUNT)-[t:TRANSFERRED]-(y:ACCOUNT)<-[:OWNS]-(b:CUSTOMER)
                WHERE a.CUSTOMER_ID IN (SELECT cust FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_F)
                  AND x.ACCOUNT_ID NOT IN (SELECT account_id FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_HUB_ACCT)
                  AND y.ACCOUNT_ID NOT IN (SELECT account_id FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_HUB_ACCT)
                COLUMNS (a.CUSTOMER_ID AS src, b.CUSTOMER_ID AS dst, 'MONEY_FLOW' AS link_type,
                         t.TRANSACTION_ID AS via))
            UNION ALL
            SELECT src, dst, link_type, via FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
                MATCH (a:CUSTOMER)-[:USES_DEVICE]->(d:DEVICE)<-[:USES_DEVICE]-(b:CUSTOMER)
                WHERE a.CUSTOMER_ID IN (SELECT cust FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_F)
                  AND d.DEVICE_ID NOT IN (SELECT device_id FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_HUB_DEV)
                COLUMNS (a.CUSTOMER_ID AS src, b.CUSTOMER_ID AS dst, 'SHARED_DEVICE' AS link_type,
                         d.DEVICE_ID AS via))
            WHERE :INCLUDE_SHARED
            UNION ALL
            SELECT src, dst, link_type, via FROM GRAPH_TABLE (<DB_NAME>.GRAPH_ONTOLOGY.FINCRIME_GRAPH
                MATCH (a:CUSTOMER)-[:OWNS]->(x:ACCOUNT)<-[:OWNS]-(b:CUSTOMER)
                WHERE a.CUSTOMER_ID IN (SELECT cust FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_F)
                  AND x.ACCOUNT_ID NOT IN (SELECT account_id FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_HUB_ACCT)
                COLUMNS (a.CUSTOMER_ID AS src, b.CUSTOMER_ID AS dst, 'SHARED_ACCOUNT' AS link_type,
                         x.ACCOUNT_ID AS via))
            WHERE :INCLUDE_SHARED
        )
        SELECT :h + 1, nb.src, nb.dst, nb.link_type,
               IFF(nb.link_type IN ('CO_OWNER','REFERRED','BENEFICIARY','AUTHORIZED_USER','RELATED_TO'), NULL, nb.via),
               ARRAY_APPEND(f.path, nb.dst)
        FROM nb
        JOIN <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_F f ON f.cust = nb.src
        WHERE nb.src <> nb.dst
          AND nb.dst NOT IN (SELECT cust FROM <DB_NAME>.GRAPH_ONTOLOGY.NG_BFS_V)
        QUALIFY ROW_NUMBER() OVER (PARTITION BY nb.src, nb.dst, nb.link_type ORDER BY nb.via) = 1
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
        SELECT e.hop, e.src, e.dst, e.link_type, e.via, e.path, c.customer_name, c.customer_risk_score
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


-- -------------------------------------------------------------------------------------
-- 5. Grants for the service role
-- -------------------------------------------------------------------------------------
GRANT USAGE ON PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_CLUSTER_DETECTION(NUMBER, NUMBER, NUMBER, NUMBER, BOOLEAN)
    TO ROLE <ROLE_NAME>;
GRANT USAGE ON PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_SHARED_DEVICE_NETWORK(NUMBER, NUMBER, NUMBER, NUMBER, BOOLEAN)
    TO ROLE <ROLE_NAME>;
GRANT USAGE ON PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_GET_HIGH_RISK_NODES(NUMBER, BOOLEAN, BOOLEAN, NUMBER, NUMBER, NUMBER)
    TO ROLE <ROLE_NAME>;
GRANT USAGE ON PROCEDURE <DB_NAME>.GRAPH_ONTOLOGY.SP_NG_CUST2CUST(VARCHAR, NUMBER, NUMBER, BOOLEAN, VARCHAR, NUMBER, NUMBER)
    TO ROLE <ROLE_NAME>;


-- -------------------------------------------------------------------------------------
-- 6. Run + validate against the planted typologies (SYNTH_TYPOLOGY_LABELS from script 01)
-- -------------------------------------------------------------------------------------
/**
CALL SP_NG_SHARED_DEVICE_NETWORK(2, 3, 20);
CALL SP_NG_CLUSTER_DETECTION(3, 20, 5);
SELECT * FROM CS_SHARED_DEVICE_RING ORDER BY ring_risk_score DESC LIMIT 20;    -- CoWork view unchanged

-- Re-run existing fan-in/out so they see backfilled edges, then score:
-- CALL SP_FAN_IN_DETECTION_ULTRA_OPTIMIZED(...);  CALL SP_FAN_OUT_DETECTION_ULTRA_OPTIMIZED(...);
CALL SP_NG_GET_HIGH_RISK_NODES(50, TRUE, TRUE, 40);

-- Recall check: planted fan-in mules / fan-out sources should rank top by PageRank/degree
WITH hr AS (SELECT * FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())))
SELECT l.typology, COUNT(DISTINCT l.group_id) AS planted,
       COUNT(DISTINCT IFF(hr."NODE_ID" IS NOT NULL, l.group_id, NULL)) AS flagged
FROM (SELECT typology, group_id,
             IFF(typology = 'FAN_IN', ANY_VALUE(to_account_id), ANY_VALUE(from_account_id)) AS key_acct
      FROM SYNTH_TYPOLOGY_LABELS WHERE typology IN ('FAN_IN','FAN_OUT') GROUP BY 1, 2) l
LEFT JOIN hr ON hr."NODE_ID" = l.key_acct
GROUP BY 1;

CALL SP_NG_CUST2CUST('CUST00004467', 2, 300, TRUE);
CALL SP_NG_CUST2CUST('CUST00004467', 3, 1000, TRUE, 'CUST00016794');     -- shortest path to target

-- Native cycle check against planted CYCLE typology (3-hop shown; add 4/5/6-hop patterns the same way)
SELECT COUNT(*) AS three_hop_cycles
FROM GRAPH_TABLE (FINCRIME_GRAPH
    MATCH (a:ACCOUNT)-[t1:TRANSFERRED]->(b:ACCOUNT)-[t2:TRANSFERRED]->(c:ACCOUNT)-[t3:TRANSFERRED]->(a)
    WHERE t1.TRANSACTION_TS < t2.TRANSACTION_TS AND t2.TRANSACTION_TS < t3.TRANSACTION_TS   -- one rotation per cycle
    COLUMNS (a.ACCOUNT_ID AS a));
**/