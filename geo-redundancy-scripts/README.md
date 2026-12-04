# Geo-Redundancy Scripts

Scripts to support geo-redundancy for IBM Cloud Pak for AIOps.

## Which version should I use?

| Your AIOps release | Directory to use |
|---|---|
| **5.4.0 and later** | [`latest/`](latest/) or [`v5.4/`](v5.4/) |
| **Pre-5.4.0**  | [`v1/`](v1/) |

**`latest/`** always points to the scripts for the most recent supported release.
It contains only symlinks — no duplicate files. When a new release ships, the
symlinks are updated to point to the new version directory; older versioned
directories remain unchanged.

## Version history

| Directory | AIOps release | Notes |
|---|---|---|
| [`v1/`](v1/) | Pre-5.4.0 | Original scripts. Runbook and Action IDs are generated dynamically on each cluster — nested runbook and policy→runbook references may be broken across clusters. |
| [`v5.4/`](v5.4/) | 5.4.0+ | Uses updated RBA APIs to set consistent Runbook and Action UUIDs across clusters. Preserves nested-runbook step references and policy→runbook links. |
