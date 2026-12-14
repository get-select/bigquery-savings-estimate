-- BigQuery savings estimate
--
-- Estimates the monthly savings from moving BigQuery service accounts from on-demand
-- to an Enterprise reservation. See README.md for permissions and cost.

DECLARE scope STRING DEFAULT 'ORGANIZATION';                -- 'ORGANIZATION' or 'PROJECT'
DECLARE source_project STRING DEFAULT 'your-project';       -- any project in the organization, or the project to analyze
DECLARE region STRING DEFAULT 'us';                          -- 'us', 'eu', 'europe-west4', ...
DECLARE on_demand_usd_per_tib FLOAT64 DEFAULT 6.25;          -- your on-demand price in this region
DECLARE enterprise_usd_per_slot_hour FLOAT64 DEFAULT 0.06;   -- your Enterprise pay-as-you-go price in this region
DECLARE history_days INT64 DEFAULT 84;                       -- whole weeks, at least 28

DECLARE end_date DATE DEFAULT CURRENT_DATE('UTC');
DECLARE start_date DATE;

SET scope = UPPER(scope);
SET region = LOWER(region);
IF scope IS NULL OR scope NOT IN ('ORGANIZATION', 'PROJECT') THEN
  RAISE USING MESSAGE = "scope must be 'ORGANIZATION' or 'PROJECT'";
END IF;
IF source_project IS NULL OR REGEXP_CONTAINS(source_project, r'[^a-zA-Z0-9_\-\.:]') THEN
  RAISE USING MESSAGE = 'source_project must be a valid project ID';
END IF;
IF region IS NULL OR REGEXP_CONTAINS(region, r'[^a-z0-9\-]') THEN
  RAISE USING MESSAGE = 'region must be a BigQuery location such as us, eu or europe-west4';
END IF;
IF history_days IS NULL OR history_days < 28 OR MOD(history_days, 7) != 0 THEN
  RAISE USING MESSAGE = 'history_days must be whole weeks, at least 28';
END IF;
IF NOT (on_demand_usd_per_tib > 0 AND enterprise_usd_per_slot_hour > 0) THEN
  RAISE USING MESSAGE = 'Prices must be positive';
END IF;

SET start_date = DATE_SUB(end_date, INTERVAL history_days DAY);

EXECUTE IMMEDIATE FORMAT("""
  CREATE TEMP TABLE sa_jobs AS
  SELECT
    project_id,
    job_id,
    creation_time,
    user_email AS principal,
    DATE(creation_time) AS usage_date,
    reservation_id IS NULL AND edition IS NULL AS is_on_demand,
    COALESCE(total_bytes_billed, 0) AS bytes_billed
  FROM `%s`.`region-%s`.INFORMATION_SCHEMA.JOBS_BY_%s
  WHERE creation_time >= TIMESTAMP(@start_date)
    AND creation_time < TIMESTAMP(@end_date)
    AND job_type = 'QUERY'
    AND ENDS_WITH(LOWER(user_email), '.gserviceaccount.com')
    AND (statement_type IS NULL OR statement_type != 'SCRIPT')
""", source_project, region, scope)
USING start_date AS start_date, end_date AS end_date;

EXECUTE IMMEDIATE FORMAT("""
  CREATE TEMP TABLE sa_job_seconds AS
  SELECT
    jobs.project_id,
    jobs.principal,
    jobs.usage_date,
    timeline.period_start,
    SUM(timeline.period_slot_ms) / 1000 AS slots
  FROM `%s`.`region-%s`.INFORMATION_SCHEMA.JOBS_TIMELINE_BY_%s AS timeline
  INNER JOIN sa_jobs AS jobs
    ON jobs.project_id = timeline.project_id
    AND jobs.job_id = timeline.job_id
    AND jobs.creation_time = timeline.job_creation_time
  WHERE jobs.is_on_demand
    AND timeline.job_creation_time >= TIMESTAMP(@start_date)
    AND timeline.job_creation_time < TIMESTAMP(@end_date)
    AND timeline.period_start >= TIMESTAMP(@start_date)
    AND ENDS_WITH(LOWER(timeline.user_email), '.gserviceaccount.com')
  GROUP BY 1, 2, 3, 4
  HAVING SUM(timeline.period_slot_ms) > 0
""", source_project, region, scope)
USING start_date AS start_date, end_date AS end_date;

WITH seconds AS (
  SELECT
    project_id,
    principal,
    period_start,
    SUM(slots) AS slots,
    CEIL(SUM(slots) / 50) * 50 AS billed_slots
  FROM sa_job_seconds
  GROUP BY 1, 2, 3
),

reservation AS (
  SELECT
    job_seconds.project_id,
    job_seconds.principal,
    job_seconds.usage_date,
    SUM(seconds.billed_slots * job_seconds.slots / seconds.slots) / 3600 * enterprise_usd_per_slot_hour AS reservation_usd
  FROM sa_job_seconds AS job_seconds
  INNER JOIN seconds USING (project_id, principal, period_start)
  GROUP BY 1, 2, 3
),

daily AS (
  SELECT
    jobs.project_id,
    jobs.principal,
    jobs.usage_date,
    COUNT(*) AS jobs,
    COUNTIF(NOT jobs.is_on_demand) AS reserved_jobs,
    SUM(IF(jobs.is_on_demand, jobs.bytes_billed, 0)) / POW(2, 40) * on_demand_usd_per_tib AS on_demand_usd,
    SUM(IF(jobs.is_on_demand, jobs.bytes_billed, 0)) / POW(2, 40) * on_demand_usd_per_tib
      - ANY_VALUE(COALESCE(reservation.reservation_usd, 0)) AS savings_usd
  FROM sa_jobs AS jobs
  LEFT JOIN reservation USING (project_id, principal, usage_date)
  GROUP BY 1, 2, 3
),

accounts AS (
  SELECT
    project_id,
    principal,
    SUM(IF(usage_date >= DATE_SUB(end_date, INTERVAL 28 DAY), jobs, 0)) AS recent_jobs,
    SUM(IF(usage_date >= DATE_SUB(end_date, INTERVAL 28 DAY), reserved_jobs, 0)) AS recent_reserved_jobs,
    SUM(IF(usage_date >= DATE_SUB(end_date, INTERVAL 28 DAY), on_demand_usd, 0)) / 4 AS weekly_on_demand_usd,
    SUM(IF(usage_date >= DATE_SUB(end_date, INTERVAL 28 DAY), savings_usd, 0)) / 4 AS weekly_savings_usd,
    DATE_SUB(end_date, INTERVAL 7 * DIV(DATE_DIFF(end_date, GREATEST(
      MIN(usage_date),
      COALESCE(DATE_ADD(MAX(IF(reserved_jobs > 0, usage_date, NULL)), INTERVAL 1 DAY), MIN(usage_date))
    ), DAY), 7) DAY) AS since
  FROM daily
  GROUP BY 1, 2
),

weeks AS (
  SELECT
    accounts.project_id,
    accounts.principal,
    DIV(DATE_DIFF(daily.usage_date, accounts.since, DAY), 7) AS week,
    SUM(daily.savings_usd) AS savings_usd
  FROM accounts
  INNER JOIN daily USING (project_id, principal)
  WHERE daily.usage_date >= accounts.since
  GROUP BY 1, 2, 3
),

week_totals AS (
  SELECT
    project_id,
    principal,
    SUM(savings_usd) AS total,
    SUM(IF(week >= 4, savings_usd, 0)) AS later,
    SUM(IF(week >= 4, savings_usd * savings_usd, 0)) AS later_squared
  FROM weeks
  GROUP BY 1, 2
),

candidates AS (
  SELECT
    accounts.*,
    week_totals.total,
    week_totals.later,
    week_totals.later_squared,
    DIV(DATE_DIFF(end_date, accounts.since, DAY), 7) - 4 AS n
  FROM accounts
  INNER JOIN week_totals USING (project_id, principal)
)

SELECT ROUND(COALESCE(SUM(weekly_savings_usd), 0) * 52 / 12, 2) AS monthly_savings_usd
FROM candidates
WHERE recent_jobs > 0
  AND recent_reserved_jobs = 0
  AND weekly_on_demand_usd >= 10
  AND n >= 0
  AND IF(
    n >= 6,
    SAFE_DIVIDE(later, n) > SQRT(GREATEST(SAFE_DIVIDE(later_squared - SAFE_DIVIDE(later * later, n), (n - 1) * n), 0)),
    total > 0
  );
