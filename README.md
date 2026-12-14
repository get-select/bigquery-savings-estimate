# BigQuery savings estimate

Estimates how much SELECT could save you each month by moving BigQuery service accounts
from on-demand to an Enterprise reservation.

The script runs in your own BigQuery project and reads only `INFORMATION_SCHEMA` job
metadata.

## Run it

1. Open [`savings_estimate.sql`](savings_estimate.sql) in the BigQuery console.
2. Edit the settings at the top:
   - `scope`: `'ORGANIZATION'` for every project in the organization, or `'PROJECT'` for one project
   - `source_project`: any project in the organization, or the project to analyze
   - `region`: the BigQuery location, for example `us`, `eu` or `europe-west4`
   - `on_demand_usd_per_tib` and `enterprise_usd_per_slot_hour`: your prices in that region
3. For any region other than US, set the processing location to that region
   (More > Query settings > Location).
4. Run it. The result is the estimated monthly savings in USD.

From the command line:

```bash
bq query --use_legacy_sql=false --location=us < savings_estimate.sql
```

## Permissions

`bigquery.jobs.listAll` on the organization or the project, for example
`roles/bigquery.resourceViewer`.

## Cost

On a large organization the script can read many TiB of job metadata. To cap the cost,
run it from a project assigned to a small reservation, or lower `history_days`.
