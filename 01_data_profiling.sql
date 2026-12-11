/* =====================================================================
   PayU Merchant Risk — Data profiling pack v1  (2026-12-11)
   ---------------------------------------------------------------------
   HOW TO USE
   * Run the queries in order. Each one is labelled Q-<section><n>.
   * Photograph the output and name the photo after the query, e.g. Q-E4.png.
   * Every query returns a small aggregated table: no customer emails,
     phones, cards or names are shown.
   * Each query is tagged with a runtime estimate:
       [LIGHT] small tables · [MEDIUM] scans one month of transactions
       [HEAVY] scans 12+ months of transactions; run when the warehouse is quiet
   * SQL dialect: Redshift, which fits Nikhil's DATEDIFF(days, ...) usage.
     If Q-A1 shows a different engine, send the photo and I will convert.
   * Column names come from PayU_Table_Column_Inventory.xlsx.
     If a query fails on a column name, photograph the error.
   * If created_timestamp turns out to be text rather than a timestamp
     (check Q-A2), replace it with CAST(created_timestamp AS TIMESTAMP).
   ===================================================================== */


/* =====================================================================
   SECTION A — ENVIRONMENT AND SCHEMA
   ===================================================================== */

-- Q-A1 [LIGHT] Engine and version
SELECT version(), current_date, current_user;

-- Q-A2 [LIGHT] Data types of the key columns (~40 rows)
SELECT table_name, column_name, data_type, is_nullable
FROM information_schema.columns
WHERE (table_schema = 'consolidated_db' AND table_name = 'transactions'
       AND column_name IN ('id','merchant_id','amount','action','mode','status_code',
                           'created_timestamp','created_time_id','payment_flow',
                           'test_transaction','soft_delete','txn_type'))
   OR (table_schema = 'salesforce' AND table_name = 'opportunity_mv'
       AND column_name IN ('id','name','merchant_id__c','prod_mid__c','prod_merchant_id__c',
                           'createddate','settlement_status__c','mcc_code__c','isdeleted'))
   OR (table_schema = 'salesforce' AND table_name = 'risk_status_detail_mv'
       AND column_name IN ('id','mid__c','opportunity__c','hold_type__c','current_status__c',
                           'enforced_date__c','release_date__c','createddate','isdeleted'))
   OR (table_schema = 'salesforce' AND table_name = 'risk_status_detail_history_mv')
ORDER BY table_name, column_name;
-- If this returns nothing (materialized views are sometimes hidden there), use:
-- SELECT tablename, "column", type FROM pg_table_def WHERE schemaname IN ('salesforce','consolidated_db');
-- (pg_table_def may require: SET search_path TO salesforce, consolidated_db;)

-- Q-A3 [LIGHT] Column count and type mix per table (one row per table per type)
SELECT table_name, data_type, COUNT(*) AS n_cols
FROM information_schema.columns
WHERE (table_schema = 'consolidated_db' AND table_name = 'transactions')
   OR (table_schema = 'salesforce' AND table_name IN
       ('opportunity_mv','risk_status_detail_mv','risk_status_detail_history_mv'))
GROUP BY 1, 2
ORDER BY 1, 3 DESC;


/* =====================================================================
   SECTION B — TABLE SIZE AND DATE RANGES
   ===================================================================== */

-- Q-B1 [LIGHT] Salesforce tables: rows, distinct keys, date range
SELECT 'opportunity_mv' AS tbl, COUNT(*) AS n_rows, COUNT(DISTINCT id) AS n_ids,
       MIN(createddate) AS min_created, MAX(createddate) AS max_created
FROM salesforce.opportunity_mv
UNION ALL
SELECT 'risk_status_detail_mv', COUNT(*), COUNT(DISTINCT id), MIN(createddate), MAX(createddate)
FROM salesforce.risk_status_detail_mv
UNION ALL
SELECT 'risk_status_detail_history_mv', COUNT(*), COUNT(DISTINCT id), MIN(createddate), MAX(createddate)
FROM salesforce.risk_status_detail_history_mv;

-- Q-B2 [HEAVY] Transactions: total size and full date range
SELECT COUNT(*)                     AS n_rows,
       COUNT(DISTINCT merchant_id)  AS n_merchants,
       MIN(created_timestamp)       AS min_ts,
       MAX(created_timestamp)       AS max_ts,
       MIN(created_time_id)         AS min_time_id,
       MAX(created_time_id)         AS max_time_id
FROM consolidated_db.transactions;

-- Q-B3 [HEAVY] Transactions by year (full history; ~12 rows)
SELECT LEFT(CAST(created_time_id AS VARCHAR), 4) AS yr,
       COUNT(*)                    AS n_txn,
       COUNT(DISTINCT merchant_id) AS n_merchants
FROM consolidated_db.transactions
GROUP BY 1
ORDER BY 1;


/* =====================================================================
   SECTION C — TRANSACTIONS PROFILE
   ===================================================================== */

-- Q-C1 [HEAVY] Monthly volume, last 24 months
SELECT DATE_TRUNC('month', created_timestamp)                  AS mth,
       COUNT(*)                                                 AS n_txn,
       COUNT(DISTINCT merchant_id)                              AS n_merchants,
       SUM(CASE WHEN action = 'capture' THEN 1 ELSE 0 END)      AS n_capture,
       ROUND(SUM(CASE WHEN action = 'capture' THEN amount ELSE 0 END) / 1e7, 2) AS capture_amt_cr
FROM consolidated_db.transactions
WHERE created_timestamp >= DATEADD(month, -24, DATE_TRUNC('month', CURRENT_DATE))
GROUP BY 1
ORDER BY 1;

-- Q-C2 [MEDIUM] Category distributions, last 1 month (top 15 values per column)
WITH t AS (
    SELECT * FROM consolidated_db.transactions
    WHERE created_timestamp >= DATEADD(month, -1, CURRENT_DATE)
),
u AS (
    SELECT 'action' AS col,           CAST(action AS VARCHAR(200)) AS val, COUNT(*) AS n FROM t GROUP BY 2
    UNION ALL SELECT 'mode',          CAST(mode AS VARCHAR(200)),          COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'status_code',   CAST(status_code AS VARCHAR(200)),   COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'txn_type',      CAST(txn_type AS VARCHAR(200)),      COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'payment_flow',  CAST(payment_flow AS VARCHAR(200)),  COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'payment_source',CAST(payment_source AS VARCHAR(200)),COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'riskaction',    CAST(riskaction AS VARCHAR(200)),    COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'source',        CAST(source AS VARCHAR(200)),        COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'card_type',     CAST(card_type AS VARCHAR(200)),     COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'currency_code', CAST(currency_code AS VARCHAR(200)), COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'test_transaction', CAST(test_transaction AS VARCHAR(200)), COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'soft_delete',   CAST(soft_delete AS VARCHAR(200)),   COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'payment_merchant_type', CAST(payment_merchant_type AS VARCHAR(200)), COUNT(*) FROM t GROUP BY 2
)
SELECT col, val, n, ROUND(100.0 * n / SUM(n) OVER (PARTITION BY col), 2) AS pct
FROM (SELECT u.*, ROW_NUMBER() OVER (PARTITION BY col ORDER BY n DESC) AS rk FROM u) x
WHERE rk <= 15
ORDER BY col, n DESC;

-- Q-C3 [MEDIUM] Amount distribution of captured transactions, last 1 month
--   (if PERCENTILE_CONT is too slow, swap in APPROXIMATE PERCENTILE_DISC)
SELECT COUNT(*) AS n,
       MIN(amount) AS min_amt,
       PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY amount) AS p01,
       PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY amount) AS p25,
       PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY amount) AS p50,
       PERCENTILE_CONT(0.75) WITHIN GROUP (ORDER BY amount) AS p75,
       PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY amount) AS p95,
       PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY amount) AS p99,
       MAX(amount) AS max_amt,
       ROUND(AVG(amount), 2) AS mean_amt
FROM consolidated_db.transactions
WHERE created_timestamp >= DATEADD(month, -1, CURRENT_DATE)
  AND action = 'capture';

-- Q-C4 [MEDIUM] Round-amount share (a PayU feature idea), last 1 month, captured
SELECT ROUND(100.0 * AVG(CASE WHEN amount = ROUND(amount, 0) AND MOD(CAST(amount AS BIGINT), 100)  = 0 THEN 1.0 ELSE 0 END), 2) AS pct_mult_100,
       ROUND(100.0 * AVG(CASE WHEN amount = ROUND(amount, 0) AND MOD(CAST(amount AS BIGINT), 1000) = 0 THEN 1.0 ELSE 0 END), 2) AS pct_mult_1000,
       ROUND(100.0 * AVG(CASE WHEN amount < 10 THEN 1.0 ELSE 0 END), 2) AS pct_below_10
FROM consolidated_db.transactions
WHERE created_timestamp >= DATEADD(month, -1, CURRENT_DATE)
  AND action = 'capture';

-- Q-C5 [MEDIUM] Field coverage (% usable, placeholders excluded), last 1 month
--   This shows how much customer identity and device data we really have.
SELECT COUNT(*) AS n,
  ROUND(100.0*AVG(CASE WHEN NULLIF(LOWER(TRIM(CAST(email_clean AS VARCHAR(300)))),'') NOT IN ('na','null','none','-') THEN 1.0 ELSE 0 END),1) AS pct_email,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(phone_clean AS VARCHAR(50))),'') NOT IN ('na','null','9999999999','0000000000','-') THEN 1.0 ELSE 0 END),1) AS pct_phone,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(upi_handle AS VARCHAR(300))),'') IS NOT NULL THEN 1.0 ELSE 0 END),1) AS pct_upi,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(card_hashed AS VARCHAR(300))),'') NOT IN ('XXXX','XXXXX','na') THEN 1.0 ELSE 0 END),1) AS pct_card_hash,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(bank_card_id AS VARCHAR(300))),'') NOT IN ('0','na') THEN 1.0 ELSE 0 END),1) AS pct_bank_card_id,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(ip AS VARCHAR(100))),'') NOT IN ('na','0.0.0.0') THEN 1.0 ELSE 0 END),1) AS pct_ip,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(cookie_id AS VARCHAR(300))),'') IS NOT NULL THEN 1.0 ELSE 0 END),1) AS pct_cookie,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(user_agent AS VARCHAR(1000))),'') IS NOT NULL THEN 1.0 ELSE 0 END),1) AS pct_user_agent,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(device_brand AS VARCHAR(200))),'') IS NOT NULL THEN 1.0 ELSE 0 END),1) AS pct_device_brand,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(city AS VARCHAR(200))),'') NOT IN ('na') THEN 1.0 ELSE 0 END),1) AS pct_city
FROM consolidated_db.transactions
WHERE created_timestamp >= DATEADD(month, -1, CURRENT_DATE);

-- Q-C6 [MEDIUM] Same coverage split by payment_flow (does non-seamless really carry IP and browser data?)
SELECT CAST(payment_flow AS VARCHAR(100)) AS payment_flow, COUNT(*) AS n,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(ip AS VARCHAR(100))),'') NOT IN ('na','0.0.0.0') THEN 1.0 ELSE 0 END),1) AS pct_ip,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(user_agent AS VARCHAR(1000))),'') IS NOT NULL THEN 1.0 ELSE 0 END),1) AS pct_user_agent,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(cookie_id AS VARCHAR(300))),'') IS NOT NULL THEN 1.0 ELSE 0 END),1) AS pct_cookie,
  ROUND(100.0*AVG(CASE WHEN NULLIF(LOWER(TRIM(CAST(email_clean AS VARCHAR(300)))),'') NOT IN ('na','null','none','-') THEN 1.0 ELSE 0 END),1) AS pct_email,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(phone_clean AS VARCHAR(50))),'') NOT IN ('na','null','9999999999','0000000000','-') THEN 1.0 ELSE 0 END),1) AS pct_phone
FROM consolidated_db.transactions
WHERE created_timestamp >= DATEADD(month, -1, CURRENT_DATE)
GROUP BY 1
ORDER BY n DESC
LIMIT 15;

-- Q-C7 [LIGHT-MEDIUM] Is transactions.id unique? (last 7 days)
SELECT COUNT(*) AS n_rows, COUNT(DISTINCT id) AS n_ids,
       COUNT(DISTINCT merchant_txn_id) AS n_merchant_txn_ids
FROM consolidated_db.transactions
WHERE created_timestamp >= DATEADD(day, -7, CURRENT_DATE);

-- Q-C8 [HEAVY] Merchant activity distribution, last 12 months (one row per bucket)
WITH m AS (
    SELECT merchant_id,
           COUNT(*) AS n_txn,
           COUNT(DISTINCT DATE_TRUNC('month', created_timestamp)) AS active_months,
           SUM(CASE WHEN action = 'capture' THEN amount ELSE 0 END) AS gmv
    FROM consolidated_db.transactions
    WHERE created_timestamp >= DATEADD(month, -12, CURRENT_DATE)
    GROUP BY 1
)
SELECT CASE WHEN n_txn = 1 THEN '01: 1'
            WHEN n_txn <= 10 THEN '02: 2-10'
            WHEN n_txn <= 100 THEN '03: 11-100'
            WHEN n_txn <= 1000 THEN '04: 101-1k'
            WHEN n_txn <= 10000 THEN '05: 1k-10k'
            WHEN n_txn <= 100000 THEN '06: 10k-100k'
            WHEN n_txn <= 1000000 THEN '07: 100k-1M'
            ELSE '08: >1M' END AS txn_bucket,
       COUNT(*) AS n_merchants,
       ROUND(AVG(active_months), 1) AS avg_active_months,
       ROUND(SUM(gmv) / 1e7, 2) AS gmv_cr
FROM m
GROUP BY 1
ORDER BY 1;

-- Q-C9 [HEAVY] Merchant vintage: first-transaction year (full history)
WITH f AS (
    SELECT merchant_id, MIN(created_time_id) AS first_tid, MAX(created_time_id) AS last_tid
    FROM consolidated_db.transactions
    GROUP BY 1
)
SELECT LEFT(CAST(first_tid AS VARCHAR), 4) AS first_txn_year,
       COUNT(*) AS n_merchants,
       SUM(CASE WHEN last_tid >= CAST(TO_CHAR(DATEADD(month, -3, CURRENT_DATE), 'YYYYMMDD') AS INT)
                THEN 1 ELSE 0 END) AS still_active_last_3m
FROM f
GROUP BY 1
ORDER BY 1;

-- Q-C10 [MEDIUM] Is payment_flow fixed per merchant? Last 1 month
WITH m AS (
    SELECT merchant_id,
           SUM(CASE WHEN payment_flow ILIKE 'seamless%'     THEN 1 ELSE 0 END) AS n_seam,
           SUM(CASE WHEN payment_flow ILIKE 'non-seamless%' THEN 1 ELSE 0 END) AS n_nonseam,
           COUNT(*) AS n
    FROM consolidated_db.transactions
    WHERE created_timestamp >= DATEADD(month, -1, CURRENT_DATE)
    GROUP BY 1
)
SELECT CASE WHEN n_seam = n THEN 'all seamless'
            WHEN n_nonseam = n THEN 'all non-seamless'
            WHEN n_seam + n_nonseam = 0 THEN 'neither / other'
            WHEN 1.0 * n_seam / n >= 0.9 THEN 'mostly seamless (>=90%)'
            WHEN 1.0 * n_nonseam / n >= 0.9 THEN 'mostly non-seamless (>=90%)'
            ELSE 'mixed' END AS flow_profile,
       COUNT(*) AS n_merchants, SUM(n) AS n_txn
FROM m
GROUP BY 1
ORDER BY 2 DESC;


/* =====================================================================
   SECTION D — MERCHANT MASTER (salesforce.opportunity_mv)
   ===================================================================== */

-- Q-D1 [LIGHT] Candidate merchant-key columns: fill rate and uniqueness
SELECT COUNT(*) AS n_rows,
       SUM(CASE WHEN isdeleted THEN 1 ELSE 0 END) AS n_deleted,
       COUNT(prod_mid__c)          AS nn_prod_mid,          COUNT(DISTINCT prod_mid__c)          AS nd_prod_mid,
       COUNT(merchant_id__c)       AS nn_merchant_id,       COUNT(DISTINCT merchant_id__c)       AS nd_merchant_id,
       COUNT(prod_merchant_id__c)  AS nn_prod_merchant_id,  COUNT(DISTINCT prod_merchant_id__c)  AS nd_prod_merchant_id,
       COUNT(name)                 AS nn_name,              COUNT(DISTINCT name)                 AS nd_name,
       COUNT(accountid)            AS nn_accountid,         COUNT(DISTINCT accountid)            AS nd_accountid
FROM salesforce.opportunity_mv;
-- If isdeleted is not boolean, use CASE WHEN CAST(isdeleted AS VARCHAR) IN ('true','TRUE','1') ...

-- Q-D2 [LIGHT] Example key values side by side (IDs only; no names)
SELECT id, name, merchant_id__c, prod_mid__c, prod_merchant_id__c, merchant_sub_id__c, parent_opportunity__c
FROM salesforce.opportunity_mv
WHERE prod_mid__c IS NOT NULL
ORDER BY createddate DESC
LIMIT 15;

-- Q-D3 [LIGHT] Opportunities per prod_mid__c (is the master one row per merchant?)
SELECT n_opps, COUNT(*) AS n_mids
FROM (SELECT prod_mid__c, COUNT(*) AS n_opps FROM salesforce.opportunity_mv
      WHERE prod_mid__c IS NOT NULL GROUP BY 1) x
GROUP BY 1
ORDER BY 1
LIMIT 20;

-- Q-D4 [LIGHT] Category distributions (top 15 values per column)
WITH o AS (SELECT * FROM salesforce.opportunity_mv),
u AS (
    SELECT 'settlement_status__c' AS col, CAST(settlement_status__c AS VARCHAR(300)) AS val, COUNT(*) AS n FROM o GROUP BY 2
    UNION ALL SELECT 'stagename',                 CAST(stagename AS VARCHAR(300)),                 COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'leadsource',                CAST(leadsource AS VARCHAR(300)),                COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'partner_source__c',         CAST(partner_source__c AS VARCHAR(300)),         COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'sub_source__c',             CAST(sub_source__c AS VARCHAR(300)),             COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'business_origin__c',        CAST(business_origin__c AS VARCHAR(300)),        COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'integration_type__c',       CAST(integration_type__c AS VARCHAR(300)),       COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'vertical__c',               CAST(vertical__c AS VARCHAR(300)),               COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'merchant_business_type_account__c', CAST(merchant_business_type_account__c AS VARCHAR(300)), COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'business_entity_formula__c',CAST(business_entity_formula__c AS VARCHAR(300)),COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'risk_level__c',             CAST(risk_level__c AS VARCHAR(300)),             COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'risk_classification_status_account__c', CAST(risk_classification_status_account__c AS VARCHAR(300)), COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'activation_status__c',      CAST(activation_status__c AS VARCHAR(300)),      COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'product_name__c',           CAST(product_name__c AS VARCHAR(300)),           COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'lead_type__c',              CAST(lead_type__c AS VARCHAR(300)),              COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'website_status__c',         CAST(website_status__c AS VARCHAR(300)),         COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'on_ob_hold__c',             CAST(on_ob_hold__c AS VARCHAR(300)),             COUNT(*) FROM o GROUP BY 2
)
SELECT col, val, n, ROUND(100.0 * n / SUM(n) OVER (PARTITION BY col), 2) AS pct
FROM (SELECT u.*, ROW_NUMBER() OVER (PARTITION BY col ORDER BY n DESC) AS rk FROM u) x
WHERE rk <= 15
ORDER BY col, n DESC;

-- Q-D5 [LIGHT] MCC: number of distinct codes, fill rate, top 30
SELECT CAST(mcc_code__c AS VARCHAR(50)) AS mcc, COUNT(*) AS n,
       ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 2) AS pct,
       COUNT(*) OVER () AS n_distinct_mcc
FROM salesforce.opportunity_mv
GROUP BY 1
ORDER BY n DESC
LIMIT 30;

-- Q-D6 [LIGHT] Opportunities created per year
SELECT EXTRACT(year FROM createddate) AS yr, COUNT(*) AS n_opps,
       SUM(CASE WHEN settlement_status__c ILIKE '%hold%' THEN 1 ELSE 0 END) AS n_any_hold_now
FROM salesforce.opportunity_mv
GROUP BY 1
ORDER BY 1;

-- Q-D7 [LIGHT] Hold reasons on the master: top 30 (generic text expected)
SELECT CAST(settlement_status__c AS VARCHAR(100)) AS settlement_status,
       LEFT(CAST(risk_hold_reason__c AS VARCHAR(500)), 80) AS reason_80, COUNT(*) AS n
FROM salesforce.opportunity_mv
WHERE settlement_status__c ILIKE '%hold%'
GROUP BY 1, 2
ORDER BY n DESC
LIMIT 30;


/* =====================================================================
   SECTION E — RISK HOLD TABLES
   ===================================================================== */

-- Q-E1 [LIGHT] Detail table: hold type × current status
SELECT CAST(hold_type__c AS VARCHAR(100)) AS hold_type,
       CAST(current_status__c AS VARCHAR(100)) AS current_status,
       COUNT(*) AS n_records, COUNT(DISTINCT mid__c) AS n_mids,
       SUM(CASE WHEN mid__c IS NULL THEN 1 ELSE 0 END) AS n_null_mid,
       MIN(createddate) AS min_created, MAX(createddate) AS max_created
FROM salesforce.risk_status_detail_mv
GROUP BY 1, 2
ORDER BY 1, 2;

-- Q-E2 [LIGHT] Records per (mid, hold type): expect 1
SELECT CAST(hold_type__c AS VARCHAR(100)) AS hold_type, recs_per_mid, COUNT(*) AS n_mids
FROM (SELECT hold_type__c, mid__c, COUNT(*) AS recs_per_mid
      FROM salesforce.risk_status_detail_mv GROUP BY 1, 2) x
GROUP BY 1, 2
ORDER BY 1, 2
LIMIT 30;

-- Q-E3 [LIGHT] History table: which fields are tracked, and from when
SELECT CAST(field AS VARCHAR(200)) AS field, COUNT(*) AS n,
       COUNT(DISTINCT parentid) AS n_parents,
       MIN(createddate) AS min_dt, MAX(createddate) AS max_dt
FROM salesforce.risk_status_detail_history_mv
GROUP BY 1
ORDER BY n DESC;

-- Q-E4 [LIGHT] Current_Status__c transitions by hold type
SELECT CAST(b.hold_type__c AS VARCHAR(100)) AS hold_type,
       CAST(c.oldvalue AS VARCHAR(100)) AS oldvalue,
       CAST(c.newvalue AS VARCHAR(100)) AS newvalue,
       COUNT(*) AS n
FROM salesforce.risk_status_detail_mv b
JOIN salesforce.risk_status_detail_history_mv c
  ON b.id = c.parentid AND c.field = 'Current_Status__c'
GROUP BY 1, 2, 3
ORDER BY 1, n DESC;

-- Q-E5 [LIGHT] Hold starts per month by hold type (does history really begin in Apr 2023?)
SELECT DATE_TRUNC('month', c.createddate) AS mth,
       SUM(CASE WHEN b.hold_type__c = 'Post Hold' THEN 1 ELSE 0 END) AS post_hold_starts,
       SUM(CASE WHEN b.hold_type__c = 'OB Hold'   THEN 1 ELSE 0 END) AS ob_hold_starts,
       SUM(CASE WHEN b.hold_type__c = 'Pre Hold'  THEN 1 ELSE 0 END) AS pre_hold_starts
FROM salesforce.risk_status_detail_mv b
JOIN salesforce.risk_status_detail_history_mv c
  ON b.id = c.parentid AND c.field = 'Current_Status__c'
WHERE c.oldvalue = 'Not On Hold' AND c.newvalue = 'On Hold'
GROUP BY 1
ORDER BY 1;

-- Q-E6 [LIGHT] Detail-table dates vs history: are there holds before the history starts?
SELECT CAST(hold_type__c AS VARCHAR(100)) AS hold_type,
       COUNT(*) AS n,
       COUNT(enforced_date__c) AS nn_enforced, MIN(enforced_date__c) AS min_enforced, MAX(enforced_date__c) AS max_enforced,
       COUNT(release_date__c)  AS nn_release,  MIN(release_date__c)  AS min_release,  MAX(release_date__c)  AS max_release,
       SUM(CASE WHEN enforced_date__c < '2023-04-23' THEN 1 ELSE 0 END) AS n_enforced_before_2023_04_23
FROM salesforce.risk_status_detail_mv
GROUP BY 1
ORDER BY 1;

-- Q-E7 [LIGHT] Hold reasons and sources by hold type (top 40)
SELECT CAST(hold_type__c AS VARCHAR(100)) AS hold_type,
       LEFT(CAST(risk_hold_reason__c AS VARCHAR(500)), 70) AS reason_70,
       LEFT(CAST(source_for_risk_hold__c AS VARCHAR(200)), 30) AS source_30,
       COUNT(*) AS n
FROM salesforce.risk_status_detail_mv
GROUP BY 1, 2, 3
ORDER BY n DESC
LIMIT 40;

-- Q-E8 [LIGHT] Hold episodes (Nikhil's logic, all hold types) and duration buckets
WITH sh AS (
    SELECT b.id AS rec_id, CAST(b.hold_type__c AS VARCHAR(100)) AS hold_type,
           c.createddate, c.oldvalue, c.newvalue,
           LEAD(c.createddate) OVER (PARTITION BY b.id ORDER BY c.createddate) AS next_dt
    FROM salesforce.risk_status_detail_mv b
    JOIN salesforce.risk_status_detail_history_mv c
      ON b.id = c.parentid AND c.field = 'Current_Status__c'
),
h AS (
    SELECT hold_type, createddate AS start_dt, next_dt AS end_dt,
           DATEDIFF(day, createddate, COALESCE(next_dt, GETDATE())) AS days
    FROM sh
    WHERE oldvalue = 'Not On Hold' AND newvalue = 'On Hold'
)
SELECT hold_type,
       CASE WHEN end_dt IS NULL AND days < 30 THEN '9: open, <30d (censored)'
            WHEN end_dt IS NULL THEN '8: open, 30d+'
            WHEN days < 1   THEN '1: <1 day'
            WHEN days <= 7  THEN '2: 1-7 days'
            WHEN days < 30  THEN '3: 8-29 days'
            WHEN days <= 90 THEN '4: 30-90 days'
            WHEN days <= 180 THEN '5: 91-180 days'
            ELSE '6: >180 days' END AS duration_bucket,
       COUNT(*) AS n_episodes
FROM h
GROUP BY 1, 2
ORDER BY 1, 2;

-- Q-E9 [LIGHT] Post Hold episodes per merchant
WITH sh AS (
    SELECT b.mid__c, c.oldvalue, c.newvalue
    FROM salesforce.risk_status_detail_mv b
    JOIN salesforce.risk_status_detail_history_mv c
      ON b.id = c.parentid AND c.field = 'Current_Status__c'
    WHERE b.hold_type__c = 'Post Hold'
)
SELECT n_holds, COUNT(*) AS n_merchants
FROM (SELECT mid__c, COUNT(*) AS n_holds FROM sh
      WHERE oldvalue = 'Not On Hold' AND newvalue = 'On Hold' GROUP BY 1) x
GROUP BY 1
ORDER BY 1
LIMIT 20;

-- Q-E10 [LIGHT] Master's current settlement status vs the detail table's current Post Hold status
SELECT CAST(o.settlement_status__c AS VARCHAR(100)) AS opp_settlement_status,
       CAST(b.current_status__c AS VARCHAR(100))    AS post_hold_current_status,
       COUNT(*) AS n
FROM salesforce.risk_status_detail_mv b
LEFT JOIN salesforce.opportunity_mv o ON o.id = b.opportunity__c
WHERE b.hold_type__c = 'Post Hold'
GROUP BY 1, 2
ORDER BY n DESC
LIMIT 25;


/* =====================================================================
   SECTION F — JOIN KEYS (needed before any modelling)
   ===================================================================== */

-- Q-F1 [LIGHT] Detail → master via opportunity__c; which master column equals mid__c?
SELECT COUNT(*) AS n_detail,
       SUM(CASE WHEN o.id IS NOT NULL THEN 1 ELSE 0 END) AS n_matched_opp,
       SUM(CASE WHEN TRIM(CAST(o.prod_mid__c AS VARCHAR(64)))         = TRIM(CAST(b.mid__c AS VARCHAR(64))) THEN 1 ELSE 0 END) AS eq_prod_mid,
       SUM(CASE WHEN TRIM(CAST(o.merchant_id__c AS VARCHAR(64)))      = TRIM(CAST(b.mid__c AS VARCHAR(64))) THEN 1 ELSE 0 END) AS eq_merchant_id,
       SUM(CASE WHEN TRIM(CAST(o.prod_merchant_id__c AS VARCHAR(64))) = TRIM(CAST(b.mid__c AS VARCHAR(64))) THEN 1 ELSE 0 END) AS eq_prod_merchant_id,
       SUM(CASE WHEN TRIM(CAST(o.name AS VARCHAR(64)))                = TRIM(CAST(b.mid__c AS VARCHAR(64))) THEN 1 ELSE 0 END) AS eq_name
FROM salesforce.risk_status_detail_mv b
LEFT JOIN salesforce.opportunity_mv o ON o.id = b.opportunity__c;

-- Q-F2 [HEAVY] Transactions → master / hold tables: match rate per candidate key (merchants active in the last 3 months)
WITH tm AS (
    SELECT DISTINCT TRIM(CAST(merchant_id AS VARCHAR(64))) AS mk
    FROM consolidated_db.transactions
    WHERE created_timestamp >= DATEADD(month, -3, CURRENT_DATE)
),
k AS (
    SELECT 'opp.prod_mid__c' AS key_col, TRIM(CAST(prod_mid__c AS VARCHAR(64))) AS mk FROM salesforce.opportunity_mv
    UNION SELECT 'opp.merchant_id__c',      TRIM(CAST(merchant_id__c AS VARCHAR(64)))      FROM salesforce.opportunity_mv
    UNION SELECT 'opp.prod_merchant_id__c', TRIM(CAST(prod_merchant_id__c AS VARCHAR(64))) FROM salesforce.opportunity_mv
    UNION SELECT 'opp.name',                TRIM(CAST(name AS VARCHAR(64)))                FROM salesforce.opportunity_mv
    UNION SELECT 'opp.merchant_sub_id__c',  TRIM(CAST(merchant_sub_id__c AS VARCHAR(64)))  FROM salesforce.opportunity_mv
    UNION SELECT 'risk.mid__c',             TRIM(CAST(mid__c AS VARCHAR(64)))              FROM salesforce.risk_status_detail_mv
)
SELECT k.key_col,
       (SELECT COUNT(*) FROM tm) AS n_txn_merchants,
       COUNT(DISTINCT tm.mk) AS n_matched,
       ROUND(100.0 * COUNT(DISTINCT tm.mk) / (SELECT COUNT(*) FROM tm), 1) AS pct_matched
FROM tm JOIN k ON tm.mk = k.mk
GROUP BY 1
ORDER BY pct_matched DESC;

-- Q-F3 [LIGHT-MEDIUM] Range of IDs on both sides (shows whether the ID spaces even overlap)
SELECT 'txn.merchant_id (last 3m)' AS src,
       MIN(CAST(merchant_id AS BIGINT)) AS min_id, MAX(CAST(merchant_id AS BIGINT)) AS max_id, COUNT(DISTINCT merchant_id) AS n
FROM consolidated_db.transactions WHERE created_timestamp >= DATEADD(month, -3, CURRENT_DATE)
UNION ALL
SELECT 'opp.prod_mid__c', MIN(CAST(prod_mid__c AS BIGINT)), MAX(CAST(prod_mid__c AS BIGINT)), COUNT(DISTINCT prod_mid__c)
FROM salesforce.opportunity_mv WHERE prod_mid__c ~ '^[0-9]+$'
UNION ALL
SELECT 'risk.mid__c', MIN(CAST(mid__c AS BIGINT)), MAX(CAST(mid__c AS BIGINT)), COUNT(DISTINCT mid__c)
FROM salesforce.risk_status_detail_mv WHERE CAST(mid__c AS VARCHAR(64)) ~ '^[0-9]+$';
-- If prod_mid__c is already numeric, drop the "~ '^[0-9]+$'" filter on that line.


/* =====================================================================
   SECTION G — TARGET AND BASE RATE (provisional)
   Assumes transactions.merchant_id = risk_status_detail_mv.mid__c.
   If Q-F2 shows otherwise, skip this section and send Section F first.
   ===================================================================== */

-- Q-G1 [HEAVY] Monthly rate of new qualifying Post Holds among active merchants
WITH sh AS (
    SELECT TRIM(CAST(b.mid__c AS VARCHAR(64))) AS mk, c.createddate, c.oldvalue, c.newvalue,
           LEAD(c.createddate) OVER (PARTITION BY b.id ORDER BY c.createddate) AS next_dt
    FROM salesforce.risk_status_detail_mv b
    JOIN salesforce.risk_status_detail_history_mv c
      ON b.id = c.parentid AND c.field = 'Current_Status__c'
    WHERE b.hold_type__c = 'Post Hold'
),
q AS (   -- qualifying holds: 30+ days, with the censoring fix
    SELECT DISTINCT mk, DATE_TRUNC('month', createddate) AS mth
    FROM sh
    WHERE oldvalue = 'Not On Hold' AND newvalue = 'On Hold'
      AND DATEDIFF(day, createddate, COALESCE(next_dt, GETDATE())) >= 30
),
act AS (
    SELECT DATE_TRUNC('month', created_timestamp) AS mth,
           TRIM(CAST(merchant_id AS VARCHAR(64))) AS mk
    FROM consolidated_db.transactions
    WHERE created_timestamp >= '2023-01-01'
    GROUP BY 1, 2
)
SELECT a.mth,
       COUNT(DISTINCT a.mk) AS active_merchants,
       COUNT(DISTINCT q.mk) AS new_qualifying_holds,
       ROUND(100.0 * COUNT(DISTINCT q.mk) / NULLIF(COUNT(DISTINCT a.mk), 0), 3) AS pct
FROM act a
LEFT JOIN q ON q.mk = a.mk AND q.mth = a.mth
GROUP BY 1
ORDER BY 1;

-- Q-G2 [HEAVY] Onboarding-style label by first-transaction quarter:
--   share of merchants with a qualifying Post Hold within 3 / 6 / 12 months of their first transaction
WITH f AS (
    SELECT TRIM(CAST(merchant_id AS VARCHAR(64))) AS mk, MIN(created_timestamp) AS first_ts
    FROM consolidated_db.transactions
    GROUP BY 1
),
sh AS (
    SELECT TRIM(CAST(b.mid__c AS VARCHAR(64))) AS mk, c.createddate, c.oldvalue, c.newvalue,
           LEAD(c.createddate) OVER (PARTITION BY b.id ORDER BY c.createddate) AS next_dt
    FROM salesforce.risk_status_detail_mv b
    JOIN salesforce.risk_status_detail_history_mv c
      ON b.id = c.parentid AND c.field = 'Current_Status__c'
    WHERE b.hold_type__c = 'Post Hold'
),
q AS (
    SELECT mk, MIN(createddate) AS first_q_hold
    FROM sh
    WHERE oldvalue = 'Not On Hold' AND newvalue = 'On Hold'
      AND DATEDIFF(day, createddate, COALESCE(next_dt, GETDATE())) >= 30
    GROUP BY 1
)
SELECT DATE_TRUNC('quarter', f.first_ts) AS first_txn_qtr,
       COUNT(*) AS n_merchants,
       ROUND(100.0 * AVG(CASE WHEN q.first_q_hold <  DATEADD(month, 3,  f.first_ts) THEN 1.0 ELSE 0 END), 2) AS pct_3m,
       ROUND(100.0 * AVG(CASE WHEN q.first_q_hold <  DATEADD(month, 6,  f.first_ts) THEN 1.0 ELSE 0 END), 2) AS pct_6m,
       ROUND(100.0 * AVG(CASE WHEN q.first_q_hold <  DATEADD(month, 12, f.first_ts) THEN 1.0 ELSE 0 END), 2) AS pct_12m,
       ROUND(100.0 * AVG(CASE WHEN q.first_q_hold IS NOT NULL THEN 1.0 ELSE 0 END), 2) AS pct_ever
FROM f
LEFT JOIN q ON q.mk = f.mk
WHERE f.first_ts >= '2022-01-01'
GROUP BY 1
ORDER BY 1;

-- Q-G3 [HEAVY] Time from first transaction to first qualifying Post Hold (merchants that have one)
WITH f AS (
    SELECT TRIM(CAST(merchant_id AS VARCHAR(64))) AS mk, MIN(created_timestamp) AS first_ts
    FROM consolidated_db.transactions GROUP BY 1
),
sh AS (
    SELECT TRIM(CAST(b.mid__c AS VARCHAR(64))) AS mk, c.createddate, c.oldvalue, c.newvalue,
           LEAD(c.createddate) OVER (PARTITION BY b.id ORDER BY c.createddate) AS next_dt
    FROM salesforce.risk_status_detail_mv b
    JOIN salesforce.risk_status_detail_history_mv c
      ON b.id = c.parentid AND c.field = 'Current_Status__c'
    WHERE b.hold_type__c = 'Post Hold'
),
q AS (
    SELECT mk, MIN(createddate) AS first_q_hold FROM sh
    WHERE oldvalue = 'Not On Hold' AND newvalue = 'On Hold'
      AND DATEDIFF(day, createddate, COALESCE(next_dt, GETDATE())) >= 30
    GROUP BY 1
)
SELECT CASE WHEN f.first_ts IS NULL THEN '0: no transactions found'
            WHEN DATEDIFF(day, f.first_ts, q.first_q_hold) < 0   THEN '1: hold before first txn'
            WHEN DATEDIFF(day, f.first_ts, q.first_q_hold) <= 30  THEN '2: 0-30 days'
            WHEN DATEDIFF(day, f.first_ts, q.first_q_hold) <= 90  THEN '3: 31-90 days'
            WHEN DATEDIFF(day, f.first_ts, q.first_q_hold) <= 180 THEN '4: 91-180 days'
            WHEN DATEDIFF(day, f.first_ts, q.first_q_hold) <= 365 THEN '5: 181-365 days'
            WHEN DATEDIFF(day, f.first_ts, q.first_q_hold) <= 730 THEN '6: 1-2 years'
            ELSE '7: >2 years' END AS time_to_hold,
       COUNT(*) AS n_merchants
FROM q
LEFT JOIN f ON f.mk = q.mk
GROUP BY 1
ORDER BY 1;

-- Q-G4 [HEAVY] Do merchants keep transacting while on hold? (Post Hold episodes started in the last 12 months)
WITH sh AS (
    SELECT TRIM(CAST(b.mid__c AS VARCHAR(64))) AS mk, c.createddate, c.oldvalue, c.newvalue,
           LEAD(c.createddate) OVER (PARTITION BY b.id ORDER BY c.createddate) AS next_dt
    FROM salesforce.risk_status_detail_mv b
    JOIN salesforce.risk_status_detail_history_mv c
      ON b.id = c.parentid AND c.field = 'Current_Status__c'
    WHERE b.hold_type__c = 'Post Hold'
),
h AS (
    SELECT mk, createddate AS start_dt, COALESCE(next_dt, GETDATE()) AS end_dt
    FROM sh
    WHERE oldvalue = 'Not On Hold' AND newvalue = 'On Hold'
      AND createddate >= DATEADD(month, -12, CURRENT_DATE)
),
x AS (
    SELECT h.mk, h.start_dt,
           SUM(CASE WHEN t.created_timestamp >= DATEADD(day, -30, h.start_dt) AND t.created_timestamp < h.start_dt THEN 1 ELSE 0 END) AS txn_30d_before,
           SUM(CASE WHEN t.created_timestamp >= h.start_dt AND t.created_timestamp < LEAST(h.end_dt, DATEADD(day, 30, h.start_dt)) THEN 1 ELSE 0 END) AS txn_first_30d_on_hold
    FROM h
    LEFT JOIN consolidated_db.transactions t
      ON TRIM(CAST(t.merchant_id AS VARCHAR(64))) = h.mk
     AND t.created_timestamp >= DATEADD(day, -30, h.start_dt)
     AND t.created_timestamp <  DATEADD(day, 30, h.start_dt)
    GROUP BY 1, 2
)
SELECT COUNT(*) AS n_hold_episodes,
       SUM(CASE WHEN txn_30d_before > 0 THEN 1 ELSE 0 END)         AS n_with_txn_before,
       SUM(CASE WHEN txn_first_30d_on_hold > 0 THEN 1 ELSE 0 END)  AS n_with_txn_during_hold,
       SUM(txn_30d_before) AS total_txn_before, SUM(txn_first_30d_on_hold) AS total_txn_during
FROM x;

-- Q-G5 [HEAVY] Risky rate by segment: merchants active in the last 12 months, ever with a qualifying Post Hold
--   Uses opportunity_mv.prod_mid__c as the master key: change it if Q-F1/Q-F2 point elsewhere.
WITH act AS (
    SELECT DISTINCT TRIM(CAST(merchant_id AS VARCHAR(64))) AS mk
    FROM consolidated_db.transactions
    WHERE created_timestamp >= DATEADD(month, -12, CURRENT_DATE)
),
sh AS (
    SELECT TRIM(CAST(b.mid__c AS VARCHAR(64))) AS mk, c.createddate, c.oldvalue, c.newvalue,
           LEAD(c.createddate) OVER (PARTITION BY b.id ORDER BY c.createddate) AS next_dt
    FROM salesforce.risk_status_detail_mv b
    JOIN salesforce.risk_status_detail_history_mv c
      ON b.id = c.parentid AND c.field = 'Current_Status__c'
    WHERE b.hold_type__c = 'Post Hold'
),
q AS (
    SELECT DISTINCT mk FROM sh
    WHERE oldvalue = 'Not On Hold' AND newvalue = 'On Hold'
      AND DATEDIFF(day, createddate, COALESCE(next_dt, GETDATE())) >= 30
),
o AS (
    SELECT TRIM(CAST(prod_mid__c AS VARCHAR(64))) AS mk,
           MAX(CAST(leadsource AS VARCHAR(100)))          AS leadsource,
           MAX(CAST(integration_type__c AS VARCHAR(100))) AS integration_type,
           MAX(CAST(vertical__c AS VARCHAR(100)))         AS vertical,
           MAX(CAST(business_entity_formula__c AS VARCHAR(100))) AS entity
    FROM salesforce.opportunity_mv
    WHERE prod_mid__c IS NOT NULL
    GROUP BY 1
),
base AS (
    SELECT a.mk, o.leadsource, o.integration_type, o.vertical, o.entity,
           CASE WHEN q.mk IS NOT NULL THEN 1 ELSE 0 END AS risky
    FROM act a
    LEFT JOIN o ON o.mk = a.mk
    LEFT JOIN q ON q.mk = a.mk
),
u AS (
    SELECT 'leadsource' AS seg, COALESCE(leadsource, '(null)') AS val, COUNT(*) AS n, SUM(risky) AS n_risky FROM base GROUP BY 2
    UNION ALL SELECT 'integration_type', COALESCE(integration_type, '(null)'), COUNT(*), SUM(risky) FROM base GROUP BY 2
    UNION ALL SELECT 'vertical',         COALESCE(vertical, '(null)'),         COUNT(*), SUM(risky) FROM base GROUP BY 2
    UNION ALL SELECT 'entity',           COALESCE(entity, '(null)'),           COUNT(*), SUM(risky) FROM base GROUP BY 2
    UNION ALL SELECT 'ALL',              'all',                                COUNT(*), SUM(risky) FROM base
)
SELECT seg, val, n, n_risky, ROUND(100.0 * n_risky / NULLIF(n, 0), 2) AS pct_risky
FROM (SELECT u.*, ROW_NUMBER() OVER (PARTITION BY seg ORDER BY n DESC) AS rk FROM u) z
WHERE rk <= 12
ORDER BY seg, n DESC;

/* =====================================================================
   END. Priority if time is short:
   Q-A1, Q-A2, Q-B1, Q-E1, Q-E3, Q-E4, Q-E5, Q-E8, Q-F1, Q-F2, Q-D1, Q-D3
   (these settle the target and the join keys); then Section C; then G.
   ===================================================================== */
