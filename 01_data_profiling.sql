/* =====================================================================
   PayU Merchant Risk: data profiling pack v2 (2026-12-11)
   Written to Akshat's rules for the big transactions table (call, 11 Dec)
   ---------------------------------------------------------------------
   RULES FOLLOWED IN EVERY QUERY
   1. Never SELECT *. The transactions table has 200+ columns, so each query
      reads at most about 10 named columns.
   2. Every transactions query has a date filter (created_time_id).
   3. A window is at most 6 months (Akshat: 6 months, all merchants, about
      10 columns runs in 15-20 min). The full history is never scanned at once.
   4. The limit is 30 minutes. The SET below cancels anything slower.
      If a query is cancelled, halve its date window and run it twice.
   5. Default history starts 2024-01-01 (the period PayU normally uses).

   HOW IT IS ORGANISED
   * A, B   : metadata and cheap probes. They check the date column and
              time ONE day, so we know how long a 6-month chunk will take.
   * C      : samples of the transactions table (1 day or 7 days).
   * T      : the ONE heavy step. A small merchant x month summary table
              (temp table "mm") is built in 6-month chunks, one INSERT per
              chunk. All trend, vintage, join-key and target queries then
              read "mm" instead of the big table.
   * D, E   : Salesforce tables (small). Specific columns only.
   * H      : hold episodes temp table "hold_ep" (built from small tables).
   * F, G   : join keys and target, using mm + hold_ep only.

   IMPORTANT
   * TEMP tables last only for the session: run T, H, F and G in the SAME
     editor tab/connection without reconnecting. If you have a personal or
     sandbox schema, replace "CREATE TEMP TABLE mm" with
     "CREATE TABLE <your_schema>.mm" so it survives (then drop it later).
   * Each query is labelled Q-xx. Photograph the output as Q-xx.png, and
     ALSO note the runtime the SQL client shows (needed for B3 and T).
   * Outputs are aggregated: no emails, phones, cards or names.
   * Dialect: Redshift. If Q-A1 says otherwise, send the photo.
   * created_time_id is assumed to be an integer YYYYMMDD (e.g. 20261209).
     Q-A5 checks this. If it is wrong, tell me before running C and T.
   * Dates are fixed literals (today = 2026-12-11). Edit them if you run later.
   ===================================================================== */

SET statement_timeout TO 1800000;   -- 30 minutes, in ms (Akshat's cap)


/* =====================================================================
   SECTION A: ENVIRONMENT AND SCHEMA (metadata only, no table scan)
   ===================================================================== */

-- Q-A1 Engine and version
SELECT version(), current_date, current_user;

-- Q-A2 Table size, sort key and distribution, read from the catalog (free; replaces COUNT(*))
SELECT "schema", "table", tbl_rows, size AS size_mb_blocks, diststyle, sortkey1, sortkey_num
FROM svv_table_info
WHERE "table" IN ('transactions','opportunity_mv','risk_status_detail_mv','risk_status_detail_history_mv')
   OR "table" ILIKE 'mv_tbl__%opportunity%'
   OR "table" ILIKE 'mv_tbl__%risk_status%';
-- sortkey1 tells us which date column the table is ordered by.
-- Filters on that column skip blocks; filters on other columns read the whole column.

-- Q-A3 Data types of the key columns (~40 rows)
SELECT table_name, column_name, data_type
FROM information_schema.columns
WHERE (table_schema = 'consolidated_db' AND table_name = 'transactions'
       AND column_name IN ('id','merchant_id','amount','action','mode','status_code',
                           'created_timestamp','created_time_id','payment_flow',
                           'test_transaction','soft_delete','txn_type'))
   OR (table_schema = 'salesforce' AND table_name = 'opportunity_mv'
       AND column_name IN ('id','name','merchant_id__c','prod_mid__c','prod_merchant_id__c',
                           'createddate','closedate','lead_created_date__c','settlement_status__c',
                           'mcc_code__c','isdeleted'))
   OR (table_schema = 'salesforce' AND table_name = 'risk_status_detail_mv'
       AND column_name IN ('id','mid__c','opportunity__c','hold_type__c','current_status__c',
                           'enforced_date__c','release_date__c','createddate','isdeleted'))
   OR (table_schema = 'salesforce' AND table_name = 'risk_status_detail_history_mv')
ORDER BY table_name, column_name;

-- Q-A4 Sort and dist keys of transactions (needs the schema on the search path)
SET search_path TO consolidated_db, salesforce, public;
SELECT tablename, "column", type, distkey, sortkey
FROM pg_table_def
WHERE tablename = 'transactions'
  AND (distkey = true OR sortkey <> 0
       OR "column" IN ('merchant_id','created_time_id','created_timestamp'));

-- Q-A5 Format check of the date columns (LIMIT 5 stops the scan early)
SELECT created_time_id, created_timestamp
FROM consolidated_db.transactions
WHERE created_time_id = 20261209
LIMIT 5;
-- If this returns 0 rows, run the version below and photograph it:
-- SELECT created_time_id, created_timestamp FROM consolidated_db.transactions
-- WHERE created_timestamp >= '2026-12-09' AND created_timestamp < '2026-12-10' LIMIT 5;


/* =====================================================================
   SECTION B: SIZE, HISTORY DEPTH AND TIMING (cheap probes)
   ===================================================================== */

-- Q-B1 Salesforce tables: rows, distinct keys, date range (small tables)
SELECT 'opportunity_mv' AS tbl, COUNT(*) AS n_rows, COUNT(DISTINCT id) AS n_ids,
       MIN(createddate) AS min_created, MAX(createddate) AS max_created
FROM salesforce.opportunity_mv
UNION ALL
SELECT 'risk_status_detail_mv', COUNT(*), COUNT(DISTINCT id), MIN(createddate), MAX(createddate)
FROM salesforce.risk_status_detail_mv
UNION ALL
SELECT 'risk_status_detail_history_mv', COUNT(*), COUNT(DISTINCT id), MIN(createddate), MAX(createddate)
FROM salesforce.risk_status_detail_history_mv;

-- Q-B2 History depth of transactions: ONE day per year (8 days in total, not the full table)
SELECT created_time_id, COUNT(*) AS n_txn, COUNT(DISTINCT merchant_id) AS n_merchants
FROM consolidated_db.transactions
WHERE created_time_id IN (20190615, 20200615, 20210615, 20220615,
                          20230615, 20240615, 20250615, 20260615)
GROUP BY 1
ORDER BY 1;
-- Years with 0 rows are not in this table (they may be in an archive table: ask Akshat/Nikhil).

-- Q-B3 TIMING TEST: one full day, the same 4 columns that section T reads
--   >>> Note the runtime. If 1 day takes t seconds, 6 months takes about 180 x t.
--   >>> If 180 x t is over 25 min, use 3-month chunks in section T (see note there).
SELECT COUNT(*) AS n_txn,
       COUNT(DISTINCT merchant_id) AS n_merchants,
       SUM(CASE WHEN action = 'capture' THEN 1 ELSE 0 END) AS n_capture,
       ROUND(SUM(CASE WHEN action = 'capture' THEN amount ELSE 0 END) / 1e7, 2) AS capture_amt_cr
FROM consolidated_db.transactions
WHERE created_time_id = 20261209;


/* =====================================================================
   SECTION C: TRANSACTIONS SAMPLES (1 day or 7 days, named columns only)
   ===================================================================== */

-- Q-C2a Category distributions, 1 day (top 15 values per column), part 1 (7 columns)
WITH t AS (
    SELECT action, mode, status_code, txn_type, payment_flow, test_transaction, soft_delete
    FROM consolidated_db.transactions
    WHERE created_time_id = 20261209
),
u AS (
              SELECT 'action' AS col,        CAST(action AS VARCHAR(200)) AS val, COUNT(*) AS n FROM t GROUP BY 2
    UNION ALL SELECT 'mode',                 CAST(mode AS VARCHAR(200)),             COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'status_code',          CAST(status_code AS VARCHAR(200)),      COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'txn_type',             CAST(txn_type AS VARCHAR(200)),         COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'payment_flow',         CAST(payment_flow AS VARCHAR(200)),     COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'test_transaction',     CAST(test_transaction AS VARCHAR(200)), COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'soft_delete',          CAST(soft_delete AS VARCHAR(200)),      COUNT(*) FROM t GROUP BY 2
)
SELECT col, val, n, ROUND(100.0 * n / SUM(n) OVER (PARTITION BY col), 2) AS pct
FROM (SELECT u.*, ROW_NUMBER() OVER (PARTITION BY col ORDER BY n DESC) AS rk FROM u) x
WHERE rk <= 15
ORDER BY col, n DESC;

-- Q-C2b Category distributions, 1 day, part 2 (6 columns)
WITH t AS (
    SELECT payment_source, riskaction, source, card_type, currency_code, payment_merchant_type
    FROM consolidated_db.transactions
    WHERE created_time_id = 20261209
),
u AS (
              SELECT 'payment_source' AS col, CAST(payment_source AS VARCHAR(200)) AS val, COUNT(*) AS n FROM t GROUP BY 2
    UNION ALL SELECT 'riskaction',            CAST(riskaction AS VARCHAR(200)),            COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'source',                CAST(source AS VARCHAR(200)),                COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'card_type',             CAST(card_type AS VARCHAR(200)),             COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'currency_code',         CAST(currency_code AS VARCHAR(200)),         COUNT(*) FROM t GROUP BY 2
    UNION ALL SELECT 'payment_merchant_type', CAST(payment_merchant_type AS VARCHAR(200)), COUNT(*) FROM t GROUP BY 2
)
SELECT col, val, n, ROUND(100.0 * n / SUM(n) OVER (PARTITION BY col), 2) AS pct
FROM (SELECT u.*, ROW_NUMBER() OVER (PARTITION BY col ORDER BY n DESC) AS rk FROM u) x
WHERE rk <= 15
ORDER BY col, n DESC;

-- Q-C3 Ticket-size bands for captured transactions, 7 days
--   (amount bands replace exact percentiles, which are slow on large tables)
SELECT CASE WHEN amount < 10      THEN '01: <10'
            WHEN amount < 100     THEN '02: 10-99'
            WHEN amount < 500     THEN '03: 100-499'
            WHEN amount < 1000    THEN '04: 500-999'
            WHEN amount < 5000    THEN '05: 1k-5k'
            WHEN amount < 10000   THEN '06: 5k-10k'
            WHEN amount < 50000   THEN '07: 10k-50k'
            WHEN amount < 100000  THEN '08: 50k-1L'
            WHEN amount < 500000  THEN '09: 1L-5L'
            ELSE                       '10: 5L+' END AS amt_band,
       COUNT(*) AS n,
       ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 2) AS pct,
       ROUND(SUM(amount) / 1e7, 2) AS amt_cr
FROM consolidated_db.transactions
WHERE created_time_id BETWEEN 20261201 AND 20261207
  AND action = 'capture'
GROUP BY 1
ORDER BY 1;

-- Q-C4 Round-amount share (a PayU feature idea), 7 days, captured
SELECT COUNT(*) AS n,
       MIN(amount) AS min_amt, MAX(amount) AS max_amt, ROUND(AVG(amount), 2) AS mean_amt,
       ROUND(100.0 * AVG(CASE WHEN amount = ROUND(amount, 0) AND MOD(CAST(amount AS BIGINT), 100)  = 0 THEN 1.0 ELSE 0 END), 2) AS pct_mult_100,
       ROUND(100.0 * AVG(CASE WHEN amount = ROUND(amount, 0) AND MOD(CAST(amount AS BIGINT), 1000) = 0 THEN 1.0 ELSE 0 END), 2) AS pct_mult_1000
FROM consolidated_db.transactions
WHERE created_time_id BETWEEN 20261201 AND 20261207
  AND action = 'capture';

-- Q-C5 Field coverage (% usable; placeholders such as 'na' and 9999999999 excluded), 1 day, 10 columns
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
WHERE created_time_id = 20261209;

-- Q-C6 Coverage by payment_flow (does non-seamless really carry IP and browser data?), 1 day
SELECT CAST(payment_flow AS VARCHAR(100)) AS payment_flow, COUNT(*) AS n,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(ip AS VARCHAR(100))),'') NOT IN ('na','0.0.0.0') THEN 1.0 ELSE 0 END),1) AS pct_ip,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(user_agent AS VARCHAR(1000))),'') IS NOT NULL THEN 1.0 ELSE 0 END),1) AS pct_user_agent,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(cookie_id AS VARCHAR(300))),'') IS NOT NULL THEN 1.0 ELSE 0 END),1) AS pct_cookie,
  ROUND(100.0*AVG(CASE WHEN NULLIF(LOWER(TRIM(CAST(email_clean AS VARCHAR(300)))),'') NOT IN ('na','null','none','-') THEN 1.0 ELSE 0 END),1) AS pct_email,
  ROUND(100.0*AVG(CASE WHEN NULLIF(TRIM(CAST(phone_clean AS VARCHAR(50))),'') NOT IN ('na','null','9999999999','0000000000','-') THEN 1.0 ELSE 0 END),1) AS pct_phone
FROM consolidated_db.transactions
WHERE created_time_id = 20261209
GROUP BY 1
ORDER BY n DESC
LIMIT 15;

-- Q-C7 Is transactions.id unique? 1 day
SELECT COUNT(*) AS n_rows, COUNT(DISTINCT id) AS n_ids,
       COUNT(DISTINCT merchant_txn_id) AS n_merchant_txn_ids
FROM consolidated_db.transactions
WHERE created_time_id = 20261209;

-- Q-C10 Is payment_flow fixed per merchant? 7 days
WITH m AS (
    SELECT merchant_id,
           SUM(CASE WHEN payment_flow ILIKE 'seamless%'     THEN 1 ELSE 0 END) AS n_seam,
           SUM(CASE WHEN payment_flow ILIKE 'non-seamless%' THEN 1 ELSE 0 END) AS n_nonseam,
           COUNT(*) AS n
    FROM consolidated_db.transactions
    WHERE created_time_id BETWEEN 20261201 AND 20261207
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
   SECTION T: MERCHANT x MONTH SUMMARY TABLE "mm" (the only heavy step)
   ---------------------------------------------------------------------
   * Reads 4 columns: merchant_id, created_time_id, action, amount.
   * One INSERT per 6-month chunk. Run them one at a time and note each runtime.
   * If Q-B3 suggested chunks over 25 min, split each INSERT into two
     3-month INSERTs (e.g. 20240101-20240331 and 20240401-20240630).
   * If an INSERT is cancelled at 30 min, nothing is inserted: just rerun
     that chunk as two halves.
   * If CREATE TEMP TABLE is not allowed, tell me. The fallback is to run
     only the inner SELECT of each chunk grouped by month (trend only).
   ===================================================================== */

-- Q-T0 Create the empty summary table
CREATE TEMP TABLE mm (
    merchant_id    VARCHAR(64),
    yyyymm         INT,
    n_txn          BIGINT,
    n_capture      BIGINT,
    capture_amt    DECIMAL(22,2),
    n_active_days  INT
);

-- Q-T1 Chunk 2024 H1
INSERT INTO mm
SELECT TRIM(CAST(merchant_id AS VARCHAR(64))), created_time_id / 100,
       COUNT(*), SUM(CASE WHEN action = 'capture' THEN 1 ELSE 0 END),
       SUM(CASE WHEN action = 'capture' THEN amount ELSE 0 END),
       COUNT(DISTINCT created_time_id)
FROM consolidated_db.transactions
WHERE created_time_id BETWEEN 20240101 AND 20240630
GROUP BY 1, 2;

-- Q-T2 Chunk 2024 H2
INSERT INTO mm
SELECT TRIM(CAST(merchant_id AS VARCHAR(64))), created_time_id / 100,
       COUNT(*), SUM(CASE WHEN action = 'capture' THEN 1 ELSE 0 END),
       SUM(CASE WHEN action = 'capture' THEN amount ELSE 0 END),
       COUNT(DISTINCT created_time_id)
FROM consolidated_db.transactions
WHERE created_time_id BETWEEN 20240701 AND 20241231
GROUP BY 1, 2;

-- Q-T3 Chunk 2025 H1
INSERT INTO mm
SELECT TRIM(CAST(merchant_id AS VARCHAR(64))), created_time_id / 100,
       COUNT(*), SUM(CASE WHEN action = 'capture' THEN 1 ELSE 0 END),
       SUM(CASE WHEN action = 'capture' THEN amount ELSE 0 END),
       COUNT(DISTINCT created_time_id)
FROM consolidated_db.transactions
WHERE created_time_id BETWEEN 20250101 AND 20250630
GROUP BY 1, 2;

-- Q-T4 Chunk 2025 H2
INSERT INTO mm
SELECT TRIM(CAST(merchant_id AS VARCHAR(64))), created_time_id / 100,
       COUNT(*), SUM(CASE WHEN action = 'capture' THEN 1 ELSE 0 END),
       SUM(CASE WHEN action = 'capture' THEN amount ELSE 0 END),
       COUNT(DISTINCT created_time_id)
FROM consolidated_db.transactions
WHERE created_time_id BETWEEN 20250701 AND 20251231
GROUP BY 1, 2;

-- Q-T5 Chunk 2026 H1
INSERT INTO mm
SELECT TRIM(CAST(merchant_id AS VARCHAR(64))), created_time_id / 100,
       COUNT(*), SUM(CASE WHEN action = 'capture' THEN 1 ELSE 0 END),
       SUM(CASE WHEN action = 'capture' THEN amount ELSE 0 END),
       COUNT(DISTINCT created_time_id)
FROM consolidated_db.transactions
WHERE created_time_id BETWEEN 20260101 AND 20260630
GROUP BY 1, 2;

-- Q-T6 Chunk 2026 H2 (to yesterday)
INSERT INTO mm
SELECT TRIM(CAST(merchant_id AS VARCHAR(64))), created_time_id / 100,
       COUNT(*), SUM(CASE WHEN action = 'capture' THEN 1 ELSE 0 END),
       SUM(CASE WHEN action = 'capture' THEN amount ELSE 0 END),
       COUNT(DISTINCT created_time_id)
FROM consolidated_db.transactions
WHERE created_time_id BETWEEN 20260701 AND 20261210
GROUP BY 1, 2;

-- OPTIONAL, only if Q-B2 shows 2023 data and time allows (hold history starts around Apr 2023):
-- INSERT INTO mm SELECT ... WHERE created_time_id BETWEEN 20230401 AND 20230930 GROUP BY 1, 2;
-- INSERT INTO mm SELECT ... WHERE created_time_id BETWEEN 20231001 AND 20231231 GROUP BY 1, 2;

-- Q-C1 Monthly volume, Jan 2024 onward (read from mm; also checks that every chunk loaded)
SELECT yyyymm,
       COUNT(*)                     AS n_merchants,
       SUM(n_txn)                   AS n_txn,
       SUM(n_capture)               AS n_capture,
       ROUND(SUM(capture_amt) / 1e7, 2) AS capture_amt_cr
FROM mm
GROUP BY 1
ORDER BY 1;

-- Q-C8 Merchant activity bands, last 12 full months (Dec 2025 to Nov 2026)
WITH m AS (
    SELECT merchant_id, SUM(n_txn) AS n_txn, COUNT(*) AS active_months,
           SUM(n_active_days) AS active_days, SUM(capture_amt) AS gmv
    FROM mm
    WHERE yyyymm BETWEEN 202512 AND 202611
    GROUP BY 1
)
SELECT CASE WHEN n_txn = 1        THEN '01: 1'
            WHEN n_txn <= 10      THEN '02: 2-10'
            WHEN n_txn <= 100     THEN '03: 11-100'
            WHEN n_txn <= 1000    THEN '04: 101-1k'
            WHEN n_txn <= 10000   THEN '05: 1k-10k'
            WHEN n_txn <= 100000  THEN '06: 10k-100k'
            WHEN n_txn <= 1000000 THEN '07: 100k-1M'
            ELSE                       '08: >1M' END AS txn_bucket,
       COUNT(*) AS n_merchants,
       ROUND(AVG(active_months), 1) AS avg_active_months,
       ROUND(AVG(active_days), 0)   AS avg_active_days,
       ROUND(SUM(gmv) / 1e7, 2)     AS gmv_cr
FROM m
GROUP BY 1
ORDER BY 1;

-- Q-C9 Merchant vintage: first month seen since Jan 2024 ('2024-01' also holds every older merchant)
WITH f AS (SELECT merchant_id, MIN(yyyymm) AS first_m, MAX(yyyymm) AS last_m FROM mm GROUP BY 1)
SELECT CASE WHEN first_m = 202401 THEN '202401 or earlier' ELSE CAST(first_m AS VARCHAR(6)) END AS first_month,
       COUNT(*) AS n_merchants,
       SUM(CASE WHEN last_m >= 202609 THEN 1 ELSE 0 END) AS active_since_sep26
FROM f
GROUP BY 1
ORDER BY 1;


/* =====================================================================
   SECTION D: MERCHANT MASTER (salesforce.opportunity_mv, named columns only)
   ===================================================================== */

-- Q-D1 Candidate merchant-key columns: fill rate and uniqueness
SELECT COUNT(*) AS n_rows,
       SUM(CASE WHEN CAST(isdeleted AS VARCHAR(10)) IN ('true','TRUE','1','t') THEN 1 ELSE 0 END) AS n_deleted,
       COUNT(prod_mid__c)          AS nn_prod_mid,          COUNT(DISTINCT prod_mid__c)          AS nd_prod_mid,
       COUNT(merchant_id__c)       AS nn_merchant_id,       COUNT(DISTINCT merchant_id__c)       AS nd_merchant_id,
       COUNT(prod_merchant_id__c)  AS nn_prod_merchant_id,  COUNT(DISTINCT prod_merchant_id__c)  AS nd_prod_merchant_id,
       COUNT(name)                 AS nn_name,              COUNT(DISTINCT name)                 AS nd_name,
       COUNT(accountid)            AS nn_accountid,         COUNT(DISTINCT accountid)            AS nd_accountid
FROM salesforce.opportunity_mv;

-- Q-D2 Example key values side by side (IDs only; no names)
SELECT id, name, merchant_id__c, prod_mid__c, prod_merchant_id__c, merchant_sub_id__c, parent_opportunity__c
FROM salesforce.opportunity_mv
WHERE prod_mid__c IS NOT NULL
ORDER BY createddate DESC
LIMIT 15;

-- Q-D3 Opportunities per prod_mid__c (is the master one row per merchant?)
SELECT n_opps, COUNT(*) AS n_mids
FROM (SELECT prod_mid__c, COUNT(*) AS n_opps FROM salesforce.opportunity_mv
      WHERE prod_mid__c IS NOT NULL GROUP BY 1) x
GROUP BY 1
ORDER BY 1
LIMIT 20;

-- Q-D4a Category distributions, part 1 (top 15 values per column; 9 columns)
WITH o AS (
    SELECT settlement_status__c, stagename, leadsource, partner_source__c, sub_source__c,
           business_origin__c, integration_type__c, vertical__c, on_ob_hold__c
    FROM salesforce.opportunity_mv
),
u AS (
              SELECT 'settlement_status__c' AS col, CAST(settlement_status__c AS VARCHAR(300)) AS val, COUNT(*) AS n FROM o GROUP BY 2
    UNION ALL SELECT 'stagename',            CAST(stagename AS VARCHAR(300)),           COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'leadsource',           CAST(leadsource AS VARCHAR(300)),          COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'partner_source__c',    CAST(partner_source__c AS VARCHAR(300)),   COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'sub_source__c',        CAST(sub_source__c AS VARCHAR(300)),       COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'business_origin__c',   CAST(business_origin__c AS VARCHAR(300)),  COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'integration_type__c',  CAST(integration_type__c AS VARCHAR(300)), COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'vertical__c',          CAST(vertical__c AS VARCHAR(300)),         COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'on_ob_hold__c',        CAST(on_ob_hold__c AS VARCHAR(300)),       COUNT(*) FROM o GROUP BY 2
)
SELECT col, val, n, ROUND(100.0 * n / SUM(n) OVER (PARTITION BY col), 2) AS pct
FROM (SELECT u.*, ROW_NUMBER() OVER (PARTITION BY col ORDER BY n DESC) AS rk FROM u) x
WHERE rk <= 15
ORDER BY col, n DESC;

-- Q-D4b Category distributions, part 2 (8 columns)
WITH o AS (
    SELECT merchant_business_type_account__c, business_entity_formula__c, risk_level__c,
           risk_classification_status_account__c, activation_status__c, product_name__c,
           lead_type__c, website_status__c
    FROM salesforce.opportunity_mv
),
u AS (
              SELECT 'merchant_business_type_account__c' AS col, CAST(merchant_business_type_account__c AS VARCHAR(300)) AS val, COUNT(*) AS n FROM o GROUP BY 2
    UNION ALL SELECT 'business_entity_formula__c',            CAST(business_entity_formula__c AS VARCHAR(300)),            COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'risk_level__c',                         CAST(risk_level__c AS VARCHAR(300)),                         COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'risk_classification_status_account__c', CAST(risk_classification_status_account__c AS VARCHAR(300)), COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'activation_status__c',                  CAST(activation_status__c AS VARCHAR(300)),                  COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'product_name__c',                       CAST(product_name__c AS VARCHAR(300)),                       COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'lead_type__c',                          CAST(lead_type__c AS VARCHAR(300)),                          COUNT(*) FROM o GROUP BY 2
    UNION ALL SELECT 'website_status__c',                     CAST(website_status__c AS VARCHAR(300)),                     COUNT(*) FROM o GROUP BY 2
)
SELECT col, val, n, ROUND(100.0 * n / SUM(n) OVER (PARTITION BY col), 2) AS pct
FROM (SELECT u.*, ROW_NUMBER() OVER (PARTITION BY col ORDER BY n DESC) AS rk FROM u) x
WHERE rk <= 15
ORDER BY col, n DESC;

-- Q-D5 MCC: number of distinct codes, top 30
SELECT CAST(mcc_code__c AS VARCHAR(50)) AS mcc, COUNT(*) AS n,
       ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 2) AS pct,
       COUNT(*) OVER () AS n_distinct_mcc
FROM salesforce.opportunity_mv
GROUP BY 1
ORDER BY n DESC
LIMIT 30;

-- Q-D6 Opportunities created per year, and how many are on hold now
SELECT EXTRACT(year FROM createddate) AS yr, COUNT(*) AS n_opps,
       SUM(CASE WHEN settlement_status__c ILIKE '%hold%' THEN 1 ELSE 0 END) AS n_any_hold_now
FROM salesforce.opportunity_mv
GROUP BY 1
ORDER BY 1;

-- Q-D7 Hold reasons on the master: top 30 (generic text expected)
SELECT CAST(settlement_status__c AS VARCHAR(100)) AS settlement_status,
       LEFT(CAST(risk_hold_reason__c AS VARCHAR(500)), 80) AS reason_80, COUNT(*) AS n
FROM salesforce.opportunity_mv
WHERE settlement_status__c ILIKE '%hold%'
GROUP BY 1, 2
ORDER BY n DESC
LIMIT 30;

-- Q-D8 Onboarding dates on the master. These give merchant age without scanning transactions back to 2020.
SELECT COUNT(*) AS n,
       COUNT(createddate)          AS nn_createddate,   MIN(createddate)          AS min_createddate,
       COUNT(closedate)            AS nn_closedate,     MIN(closedate)            AS min_closedate,
       COUNT(lead_created_date__c) AS nn_lead_created,  MIN(lead_created_date__c) AS min_lead_created,
       COUNT(settlement_date__c)   AS nn_settlement_dt, MIN(settlement_date__c)   AS min_settlement_dt
FROM salesforce.opportunity_mv
WHERE prod_mid__c IS NOT NULL;


/* =====================================================================
   SECTION E: RISK HOLD TABLES (small)
   ===================================================================== */

-- Q-E1 Detail table: hold type x current status
SELECT CAST(hold_type__c AS VARCHAR(100)) AS hold_type,
       CAST(current_status__c AS VARCHAR(100)) AS current_status,
       COUNT(*) AS n_records, COUNT(DISTINCT mid__c) AS n_mids,
       SUM(CASE WHEN mid__c IS NULL THEN 1 ELSE 0 END) AS n_null_mid,
       MIN(createddate) AS min_created, MAX(createddate) AS max_created
FROM salesforce.risk_status_detail_mv
GROUP BY 1, 2
ORDER BY 1, 2;

-- Q-E2 Records per (mid, hold type): expect 1
SELECT CAST(hold_type__c AS VARCHAR(100)) AS hold_type, recs_per_mid, COUNT(*) AS n_mids
FROM (SELECT hold_type__c, mid__c, COUNT(*) AS recs_per_mid
      FROM salesforce.risk_status_detail_mv GROUP BY 1, 2) x
GROUP BY 1, 2
ORDER BY 1, 2
LIMIT 30;

-- Q-E3 History table: which fields are tracked, and from when
SELECT CAST(field AS VARCHAR(200)) AS field, COUNT(*) AS n,
       COUNT(DISTINCT parentid) AS n_parents,
       MIN(createddate) AS min_dt, MAX(createddate) AS max_dt
FROM salesforce.risk_status_detail_history_mv
GROUP BY 1
ORDER BY n DESC;

-- Q-E4 Current_Status__c transitions by hold type
SELECT CAST(b.hold_type__c AS VARCHAR(100)) AS hold_type,
       CAST(c.oldvalue AS VARCHAR(100)) AS oldvalue,
       CAST(c.newvalue AS VARCHAR(100)) AS newvalue,
       COUNT(*) AS n
FROM salesforce.risk_status_detail_mv b
JOIN salesforce.risk_status_detail_history_mv c
  ON b.id = c.parentid AND c.field = 'Current_Status__c'
GROUP BY 1, 2, 3
ORDER BY 1, n DESC;

-- Q-E5 Hold starts per month by hold type (does history really begin in Apr 2023?)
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

-- Q-E6 Detail-table dates vs history: are there holds before the history starts?
SELECT CAST(hold_type__c AS VARCHAR(100)) AS hold_type,
       COUNT(*) AS n,
       COUNT(enforced_date__c) AS nn_enforced, MIN(enforced_date__c) AS min_enforced, MAX(enforced_date__c) AS max_enforced,
       COUNT(release_date__c)  AS nn_release,  MIN(release_date__c)  AS min_release,  MAX(release_date__c)  AS max_release,
       SUM(CASE WHEN enforced_date__c < '2023-04-23' THEN 1 ELSE 0 END) AS n_enforced_before_2023_04_23
FROM salesforce.risk_status_detail_mv
GROUP BY 1
ORDER BY 1;

-- Q-E7 Hold reasons and sources by hold type (top 40)
SELECT CAST(hold_type__c AS VARCHAR(100)) AS hold_type,
       LEFT(CAST(risk_hold_reason__c AS VARCHAR(500)), 70) AS reason_70,
       LEFT(CAST(source_for_risk_hold__c AS VARCHAR(200)), 30) AS source_30,
       COUNT(*) AS n
FROM salesforce.risk_status_detail_mv
GROUP BY 1, 2, 3
ORDER BY n DESC
LIMIT 40;

-- Q-E10 Master's current settlement status vs the detail table's current Post Hold status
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
   SECTION H: HOLD EPISODES TEMP TABLE "hold_ep" (Nikhil's logic, all hold types)
   One row per Not On Hold -> On Hold change, with the next status change as its end.
   qualifying = 1 if the hold lasted 30+ days, or is still open and already 30+ days old.
   ===================================================================== */

-- Q-H0 Build hold_ep (small tables only)
CREATE TEMP TABLE hold_ep AS
SELECT rec_id, mk, hold_type, start_dt, end_dt,
       DATEDIFF(day, start_dt, COALESCE(end_dt, GETDATE())) AS days,
       CASE WHEN end_dt IS NULL THEN 1 ELSE 0 END AS is_open,
       CASE WHEN DATEDIFF(day, start_dt, COALESCE(end_dt, GETDATE())) >= 30 THEN 1 ELSE 0 END AS qualifying,
       CAST(TO_CHAR(start_dt, 'YYYYMM') AS INT) AS start_m
FROM (
    SELECT b.id AS rec_id,
           TRIM(CAST(b.mid__c AS VARCHAR(64))) AS mk,
           CAST(b.hold_type__c AS VARCHAR(50)) AS hold_type,
           c.createddate AS start_dt,
           c.oldvalue, c.newvalue,
           LEAD(c.createddate) OVER (PARTITION BY b.id ORDER BY c.createddate) AS end_dt
    FROM salesforce.risk_status_detail_mv b
    JOIN salesforce.risk_status_detail_history_mv c
      ON b.id = c.parentid AND c.field = 'Current_Status__c'
) s
WHERE oldvalue = 'Not On Hold' AND newvalue = 'On Hold';

-- Q-E8 Hold episode duration buckets by hold type
SELECT hold_type,
       CASE WHEN is_open = 1 AND days < 30 THEN '9: open, <30d (too recent to judge)'
            WHEN is_open = 1               THEN '8: open, 30d+'
            WHEN days < 1    THEN '1: <1 day'
            WHEN days <= 7   THEN '2: 1-7 days'
            WHEN days < 30   THEN '3: 8-29 days'
            WHEN days <= 90  THEN '4: 30-90 days'
            WHEN days <= 180 THEN '5: 91-180 days'
            ELSE                  '6: >180 days' END AS duration_bucket,
       COUNT(*) AS n_episodes, COUNT(DISTINCT mk) AS n_mids
FROM hold_ep
GROUP BY 1, 2
ORDER BY 1, 2;

-- Q-E9 Post Hold episodes per merchant
SELECT n_holds, COUNT(*) AS n_merchants
FROM (SELECT mk, COUNT(*) AS n_holds FROM hold_ep WHERE hold_type = 'Post Hold' GROUP BY 1) x
GROUP BY 1
ORDER BY 1
LIMIT 20;


/* =====================================================================
   SECTION F: JOIN KEYS (mm + small tables; no new transaction scan)
   ===================================================================== */

-- Q-F1 Detail -> master via opportunity__c; which master column equals mid__c?
SELECT COUNT(*) AS n_detail,
       SUM(CASE WHEN o.id IS NOT NULL THEN 1 ELSE 0 END) AS n_matched_opp,
       SUM(CASE WHEN TRIM(CAST(o.prod_mid__c AS VARCHAR(64)))         = TRIM(CAST(b.mid__c AS VARCHAR(64))) THEN 1 ELSE 0 END) AS eq_prod_mid,
       SUM(CASE WHEN TRIM(CAST(o.merchant_id__c AS VARCHAR(64)))      = TRIM(CAST(b.mid__c AS VARCHAR(64))) THEN 1 ELSE 0 END) AS eq_merchant_id,
       SUM(CASE WHEN TRIM(CAST(o.prod_merchant_id__c AS VARCHAR(64))) = TRIM(CAST(b.mid__c AS VARCHAR(64))) THEN 1 ELSE 0 END) AS eq_prod_merchant_id,
       SUM(CASE WHEN TRIM(CAST(o.name AS VARCHAR(64)))                = TRIM(CAST(b.mid__c AS VARCHAR(64))) THEN 1 ELSE 0 END) AS eq_name
FROM salesforce.risk_status_detail_mv b
LEFT JOIN salesforce.opportunity_mv o ON o.id = b.opportunity__c;

-- Q-F2 Transaction merchants (active Sep-Nov 2026, from mm): match rate per candidate key
WITH tm AS (
    SELECT DISTINCT merchant_id AS mk FROM mm WHERE yyyymm BETWEEN 202609 AND 202611
),
k AS (
    SELECT 'opp.prod_mid__c' AS key_col, TRIM(CAST(prod_mid__c AS VARCHAR(64))) AS mk FROM salesforce.opportunity_mv
    UNION SELECT 'opp.merchant_id__c',      TRIM(CAST(merchant_id__c AS VARCHAR(64)))      FROM salesforce.opportunity_mv
    UNION SELECT 'opp.prod_merchant_id__c', TRIM(CAST(prod_merchant_id__c AS VARCHAR(64))) FROM salesforce.opportunity_mv
    UNION SELECT 'opp.name',                TRIM(CAST(name AS VARCHAR(64)))                FROM salesforce.opportunity_mv
    UNION SELECT 'opp.merchant_sub_id__c',  TRIM(CAST(merchant_sub_id__c AS VARCHAR(64)))  FROM salesforce.opportunity_mv
    UNION SELECT 'risk.mid__c',             mk                                             FROM hold_ep
)
SELECT k.key_col,
       (SELECT COUNT(*) FROM tm) AS n_txn_merchants,
       COUNT(DISTINCT tm.mk) AS n_matched,
       ROUND(100.0 * COUNT(DISTINCT tm.mk) / (SELECT COUNT(*) FROM tm), 1) AS pct_matched
FROM tm JOIN k ON tm.mk = k.mk
GROUP BY 1
ORDER BY pct_matched DESC;

-- Q-F3 ID ranges on both sides (do the ID spaces overlap at all?)
SELECT 'txn.merchant_id (mm, Sep-Nov 26)' AS src,
       MIN(CAST(merchant_id AS BIGINT)) AS min_id, MAX(CAST(merchant_id AS BIGINT)) AS max_id,
       COUNT(DISTINCT merchant_id) AS n
FROM mm WHERE yyyymm BETWEEN 202609 AND 202611 AND merchant_id ~ '^[0-9]+$'
UNION ALL
SELECT 'opp.prod_mid__c', MIN(CAST(prod_mid__c AS BIGINT)), MAX(CAST(prod_mid__c AS BIGINT)), COUNT(DISTINCT prod_mid__c)
FROM salesforce.opportunity_mv WHERE CAST(prod_mid__c AS VARCHAR(64)) ~ '^[0-9]+$'
UNION ALL
SELECT 'risk.mid__c', MIN(CAST(mk AS BIGINT)), MAX(CAST(mk AS BIGINT)), COUNT(DISTINCT mk)
FROM hold_ep WHERE mk ~ '^[0-9]+$';


/* =====================================================================
   SECTION G: TARGET AND BASE RATE (provisional; mm + hold_ep)
   Assumes transactions.merchant_id = risk_status_detail_mv.mid__c.
   If Q-F2 shows risk.mid__c matching poorly, stop here and send Section F.
   Month index used below: idx = year*12 + month.  Last full month = Nov 2026.
   ===================================================================== */

-- Q-G1 Monthly rate of new qualifying Post Holds among active merchants
WITH q AS (
    SELECT DISTINCT mk, start_m FROM hold_ep
    WHERE hold_type = 'Post Hold' AND qualifying = 1
)
SELECT a.yyyymm,
       COUNT(DISTINCT a.merchant_id) AS active_merchants,
       COUNT(DISTINCT q.mk)          AS new_qualifying_holds,
       ROUND(100.0 * COUNT(DISTINCT q.mk) / NULLIF(COUNT(DISTINCT a.merchant_id), 0), 3) AS pct
FROM mm a
LEFT JOIN q ON q.mk = a.merchant_id AND q.start_m = a.yyyymm
GROUP BY 1
ORDER BY 1;

-- Q-G2 Onboarding-style label by first month seen (cohorts from Feb 2024; Jan 2024 also holds older merchants)
--   pct_Xm is blank where the cohort has not yet had X months to show a hold.
WITH f AS (
    SELECT merchant_id AS mk, MIN(yyyymm) AS first_m FROM mm GROUP BY 1
),
q AS (
    SELECT mk, MIN(start_m) AS hold_m FROM hold_ep
    WHERE hold_type = 'Post Hold' AND qualifying = 1
    GROUP BY 1
),
x AS (
    SELECT f.first_m,
           (f.first_m / 100) * 12 + MOD(f.first_m, 100) AS f_idx,
           CASE WHEN q.hold_m IS NULL THEN NULL
                ELSE (q.hold_m / 100) * 12 + MOD(q.hold_m, 100) END AS h_idx
    FROM f LEFT JOIN q ON q.mk = f.mk
    WHERE f.first_m >= 202402
)
SELECT first_m, COUNT(*) AS n_merchants,
       ROUND(100.0 * AVG(CASE WHEN f_idx + 3  > 2026*12 + 11 THEN NULL
                              WHEN h_idx >= f_idx AND h_idx < f_idx + 3  THEN 1.0 ELSE 0 END), 2) AS pct_3m,
       ROUND(100.0 * AVG(CASE WHEN f_idx + 6  > 2026*12 + 11 THEN NULL
                              WHEN h_idx >= f_idx AND h_idx < f_idx + 6  THEN 1.0 ELSE 0 END), 2) AS pct_6m,
       ROUND(100.0 * AVG(CASE WHEN f_idx + 12 > 2026*12 + 11 THEN NULL
                              WHEN h_idx >= f_idx AND h_idx < f_idx + 12 THEN 1.0 ELSE 0 END), 2) AS pct_12m,
       ROUND(100.0 * AVG(CASE WHEN h_idx IS NOT NULL THEN 1.0 ELSE 0 END), 2) AS pct_ever,
       SUM(CASE WHEN h_idx < f_idx THEN 1 ELSE 0 END) AS n_hold_before_first_txn
FROM x
GROUP BY 1
ORDER BY 1;

-- Q-G3 Months from first month seen to first qualifying Post Hold (merchants first seen from Feb 2024)
WITH f AS (SELECT merchant_id AS mk, MIN(yyyymm) AS first_m FROM mm GROUP BY 1),
q AS (
    SELECT mk, MIN(start_m) AS hold_m FROM hold_ep
    WHERE hold_type = 'Post Hold' AND qualifying = 1 GROUP BY 1
),
x AS (
    SELECT ((q.hold_m / 100) * 12 + MOD(q.hold_m, 100)) - ((f.first_m / 100) * 12 + MOD(f.first_m, 100)) AS m_gap
    FROM q JOIN f ON f.mk = q.mk
    WHERE f.first_m >= 202402
)
SELECT CASE WHEN m_gap < 0   THEN '1: hold before first txn'
            WHEN m_gap = 0   THEN '2: same month'
            WHEN m_gap <= 2  THEN '3: 1-2 months'
            WHEN m_gap <= 5  THEN '4: 3-5 months'
            WHEN m_gap <= 11 THEN '5: 6-11 months'
            WHEN m_gap <= 23 THEN '6: 12-23 months'
            ELSE                  '7: 24+ months' END AS time_to_hold,
       COUNT(*) AS n_merchants
FROM x
GROUP BY 1
ORDER BY 1;
-- Also useful: how many hold merchants never appear in mm at all
-- SELECT COUNT(DISTINCT mk) FROM hold_ep WHERE hold_type='Post Hold' AND mk NOT IN (SELECT merchant_id FROM mm);

-- Q-G4 Do merchants keep transacting while on hold?
--   Only Post Hold episodes started Jul-Oct 2026, and only those merchants' transactions.
--   The transaction window is Jun-Nov 2026 (6 months), filtered to the hold merchants.
WITH h AS (
    SELECT mk, TRUNC(start_dt) AS start_d, TRUNC(COALESCE(end_dt, GETDATE())) AS end_d
    FROM hold_ep
    WHERE hold_type = 'Post Hold'
      AND start_dt >= '2026-07-01' AND start_dt < '2026-11-01'
),
d AS (   -- daily counts for the hold merchants only
    SELECT TRIM(CAST(merchant_id AS VARCHAR(64))) AS mk,
           TO_DATE(CAST(created_time_id AS VARCHAR(8)), 'YYYYMMDD') AS d,
           COUNT(*) AS n
    FROM consolidated_db.transactions
    WHERE created_time_id BETWEEN 20260601 AND 20261130
      AND TRIM(CAST(merchant_id AS VARCHAR(64))) IN (SELECT mk FROM h)
    GROUP BY 1, 2
),
x AS (
    SELECT h.mk, h.start_d,
           SUM(CASE WHEN d.d >= h.start_d - 30 AND d.d < h.start_d THEN d.n ELSE 0 END) AS txn_30d_before,
           SUM(CASE WHEN d.d >= h.start_d AND d.d < LEAST(h.end_d, h.start_d + 30) THEN d.n ELSE 0 END) AS txn_first_30d_on_hold
    FROM h LEFT JOIN d ON d.mk = h.mk
    GROUP BY 1, 2
)
SELECT COUNT(*) AS n_hold_episodes,
       SUM(CASE WHEN txn_30d_before > 0 THEN 1 ELSE 0 END)        AS n_with_txn_before,
       SUM(CASE WHEN txn_first_30d_on_hold > 0 THEN 1 ELSE 0 END) AS n_with_txn_during_hold,
       SUM(txn_30d_before) AS total_txn_before,
       SUM(txn_first_30d_on_hold) AS total_txn_during
FROM x;

-- Q-G5 Risky rate by segment: merchants active Dec 2025-Nov 2026 ever having a qualifying Post Hold
--   Uses opportunity_mv.prod_mid__c as the master key. Change it if Q-F1/Q-F2 point elsewhere.
WITH act AS (
    SELECT DISTINCT merchant_id AS mk FROM mm WHERE yyyymm BETWEEN 202512 AND 202611
),
q AS (
    SELECT DISTINCT mk FROM hold_ep WHERE hold_type = 'Post Hold' AND qualifying = 1
),
o AS (
    SELECT TRIM(CAST(prod_mid__c AS VARCHAR(64))) AS mk,
           MAX(CAST(leadsource AS VARCHAR(100)))                 AS leadsource,
           MAX(CAST(integration_type__c AS VARCHAR(100)))        AS integration_type,
           MAX(CAST(vertical__c AS VARCHAR(100)))                AS vertical,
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
   RUN ORDER
   Day 1 (all quick): A1-A5, B1-B3, D1-D3, D8, E1-E7, E10, H0, E8, E9, F1
                      (B3 tells us the chunk size for section T)
   Day 1-2 (heavy, one chunk at a time): T0-T6, then C1, C8, C9
   Then: F2, F3 (send these before G), C2-C10, D4-D7, G1-G5
   ===================================================================== */
