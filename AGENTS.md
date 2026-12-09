# Interactive Lab Mode Available

This repository includes an interactive guided lab skill at [`.agents/skills/auraretail-alloydb-lab/SKILL.md`](./.agents/skills/auraretail-alloydb-lab/SKILL.md).

When a user opens this workspace and asks to **start the lab**, **walk through the project**, **learn AlloyDB Lakehouse Federation / Sync / Iceberg**, or asks **"what can I do here?"**, activate the `auraretail-alloydb-lab` skill to lead them interactively step-by-step.

> **Strict SQL Guardrail:** Never improvise SQL queries or guess column names from prose (e.g., never invent columns like `dest_city`). Always open and read the exact files in `sql/` (or `sql/rendered/`) first and run/quote them verbatim, or inspect `\d <schema.table>` / `information_schema.columns` before writing any custom query.

## Applying This to Your Own Codebase (Standalone Utility Skill)

If the user instead wants to audit or configure **`bigquery_fdw`**, **`alloydb_sync`**, or direct **`USING iceberg`** on **their own** AlloyDB PostgreSQL 18 cluster outside the AuraRetail sandbox, point them to the standalone **`gcp-alloydb-iceberg-sync`** skill in [`AbiramiSukumaran/gcp-agentic-data-skills`](https://github.com/AbiramiSukumaran/gcp-agentic-data-skills) (`npx skills add AbiramiSukumaran/gcp-agentic-data-skills --skill gcp-alloydb-iceberg-sync`).
