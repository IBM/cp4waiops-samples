#!/usr/bin/env bash
#
# © Copyright IBM Corp. 2026
#
# Version: 5.4+
# For use with IBM Cloud Pak for AIOps 5.4.0 and later.
# For older releases use the scripts in ../v1/.
#
# Restores configuration data from a backup directory to a cluster.
# The backup directory should have been produced by backup.sh.
# By default only the resources known to restore reliably in 5.4.0 are restored
# (connections, filters, menus, tools, policies, runbooks, actions, topology, views).
# Use --include / --exclude to change the selection and --list-resources to print
# the valid resource IDs.
#
# Resources that can be restored:
#   - Algorithms
#   - Connections (v1 external API, and connections via rb endpoint using oc exec into aimanager-aio-controller pod)
#   - Filters
#   - Menus
#   - Tools
#   - Policies       (via policy-batches endpoint, in configurable chunks with 429 retry)
#   - Actions        (via RBA v1 API; 5.4.0+ injects actionId for consistent UUIDs; pre-5.4.0 falls back to dynamic IDs)
#   - Runbooks       (via POST /v2/configuration/runbooks; 5.4.0+ injects _runbookId; pre-5.4.0 falls back to dynamic IDs)
#   - Topology configuration
#   - Training definitions
#   - User preferences  (via PUT /user-preferences/me/keys/{key} — one PUT per preference key)
#   - Views
#   - Installation   (Installation CR spec allow list + ConfigMaps, via server-side apply; needs oc and yq)
#
# Resources deliberately excluded from restore:
#   - Alerts / Events / Incidents / Metering (runtime / operational data)
#   - Runbook executions                     (runtime state)
#
# IMPORTANT: This script CREATES resources.  Most resource types do not check for
#            duplicates first — run against an empty or freshly provisioned instance,
#            or pair with manual cleanup of the target before running.
#            Exception: Actions and Runbooks handle HTTP 409 Conflict via PUT/PATCH,
#            so they are safe to re-run; they will update existing items in place.

# Fail on error
set -euo pipefail

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source common functions
source "${SCRIPT_DIR}/common_functions.sh"

# ============================================
# Show usage
# ============================================
show_usage() {
    echo "Usage: $0 [OPTIONS] [BACKUP_DIR]"
    echo ""
    echo "Restore configuration data from a backup directory to the specified cluster."
    echo "By default only the resources known to restore reliably are restored"
    echo "(run --list-resources to see them)."
    echo ""
    echo "Options:"
    echo "  --cluster CLUSTER    Specify cluster: backup (default) or primary"
    echo "  --config FILE        Path to config file (default: ./geo_config.env)"
    echo "  --include LIST       Comma-separated resource IDs to restore (only these)"
    echo "  --exclude LIST       Comma-separated resource IDs to leave out of the default set"
    echo "                       --include and --exclude cannot be used together"
    echo "  --list-resources     Print the valid resource IDs and exit"
    echo "  --dry-run            Print what would be sent without making any API calls"
    echo "  -h, --help           Show this help message"
    echo ""
    echo "Arguments:"
    echo "  BACKUP_DIR           Path to the backup directory (default: most recent ./backup-* directory)"
    echo ""
    echo "Examples:"
    echo "  $0                                           # Restore to backup cluster from latest backup"
    echo "  $0 ./backup-20250101-120000                  # Restore from specific backup directory"
    echo "  $0 --cluster primary ./backup-20250101-120000"
    echo "  $0 --dry-run ./backup-20250101-120000        # Preview without making changes"
    echo "  $0 --include filters,views ./backup-20250101-120000"
    echo "  $0 --exclude policies ./backup-20250101-120000"
    echo "  $0 --list-resources                          # Show valid resource IDs"
    exit 0
}

# ============================================
# Parse command line arguments
# ============================================
parse_result=0
parse_arguments "backup" "$@" || parse_result=$?

if [[ $parse_result -eq 1 ]]; then
    show_usage
elif [[ $parse_result -eq 2 ]]; then
    exit 1
fi

TARGET_CLUSTER="$SELECTED_CLUSTER"

# Resource selection: --include / --exclude / --list-resources
selection_result=0
parse_selection_arguments ${REMAINING_ARGS[@]+"${REMAINING_ARGS[@]}"} || selection_result=$?
if [[ $selection_result -ne 0 ]]; then
    exit 1
fi

if [[ "$LIST_RESOURCES" == "true" ]]; then
    list_resources
    exit 0
fi

# Validate the selection before any login or API call. Restore default is the known-working set.
resolve_resource_selection "$RESTORE_DEFAULT_RESOURCES" || exit 1

# Check REMAINING_ARGS for --dry-run flag and backup directory
DRY_RUN=false
BACKUP_DIR=""
for arg in ${REMAINING_ARGS[@]+"${REMAINING_ARGS[@]}"}; do
    if [[ "$arg" == "--dry-run" ]]; then
        DRY_RUN=true
    elif [[ -z "$BACKUP_DIR" ]]; then
        BACKUP_DIR="$arg"
    fi
done

# If no backup directory was specified, find the most recent one
if [[ -z "$BACKUP_DIR" ]]; then
    BACKUP_DIR=$(ls -1d ./backup-* 2>/dev/null | sort | tail -1 || true)
    if [[ -z "$BACKUP_DIR" ]]; then
        echo "Error: No backup directory found. Please specify a backup directory as an argument."
        echo "       Run backup.sh first to create a backup."
        exit 1
    fi
    echo "Using most recent backup directory: ${BACKUP_DIR}"
fi

if [[ ! -d "$BACKUP_DIR" ]]; then
    echo "Error: Backup directory not found: ${BACKUP_DIR}"
    exit 1
fi

# ============================================
# Load configuration and login
# ============================================
load_geo_config

CLUSTER_DISPLAY=$(echo "$TARGET_CLUSTER" | tr '[:lower:]' '[:upper:]')
echo "Restoring configuration to ${CLUSTER_DISPLAY} cluster..."
echo "Backup directory: ${BACKUP_DIR}"
echo "Selected resources: ${SELECTED_RESOURCES}"

if [[ "$DRY_RUN" == "true" ]]; then
    echo ""
    echo "*** DRY RUN MODE — no API calls will be made ***"
    echo ""
fi

login_and_get_token "$TARGET_CLUSTER"

# ============================================
# Show backup metadata if present
# ============================================
METADATA_FILE="${BACKUP_DIR}/backup-metadata.json"
if [[ -f "${METADATA_FILE}" ]]; then
    echo ""
    echo "Backup metadata:"
    echo "  Backup timestamp : $(jq -r '.backup_timestamp' "${METADATA_FILE}")"
    echo "  Source cluster   : $(jq -r '.source_cluster' "${METADATA_FILE}")"
    echo "  Cluster endpoint : $(jq -r '.cluster_endpoint' "${METADATA_FILE}")"
    echo ""
fi

# ============================================
# Restore counters
# ============================================
TOTAL_ATTEMPTED=0
TOTAL_SUCCESS=0
TOTAL_SKIPPED=0

# Newline-separated names of the custom actions already on the target cluster.
# Filled in just before the Actions restore; restore_items skips actions in this list.
EXISTING_ACTION_NAMES=""

# ============================================
# Helper: POST each item in an items array individually
# restore_items <label> <api_path> <backup_filename>
# ============================================
restore_items() {
    local label="$1"
    local api_path="$2"
    local backup_filename="$3"
    local input_file="${BACKUP_DIR}/${backup_filename}"

    if [[ ! -f "${input_file}" ]]; then
        echo "Skipping ${label} — file not found: ${backup_filename}"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local item_count
    item_count=$(jq '.items | length' "${input_file}" 2>/dev/null || echo "0")

    if [[ "$item_count" -eq 0 ]]; then
        echo "Skipping ${label} — 0 items in backup"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    echo "Restoring ${label} (${item_count} item(s))..."

    if [[ "$DRY_RUN" == "true" ]]; then
        echo "  [dry-run] Would POST ${item_count} item(s) to ${api_path}"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local success=0
    local failed=0
    local skipped=0

    local tmp_item
    tmp_item=$(mktemp)
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_item}'" RETURN

    for i in $(seq 0 $(( item_count - 1 ))); do
        # Strip read-only / server-managed fields that cause 400 on re-POST
        jq ".items[$i] | del(._id, .id, .createdAt, .updatedAt, .created, .updated, .lastModified, .lastUpdated, .revision, .__v)" \
            "${input_file}" > "${tmp_item}"

        # Handle Actions routing and stripping
        local action_type
        action_type=$(jq -r '._actionType // empty' "${tmp_item}" 2>/dev/null || true)
        if [[ "$action_type" == "predefined" ]]; then
            local action_name
            action_name=$(jq -r '.name // "unknown"' "${tmp_item}" 2>/dev/null || echo "unknown")
            echo "  Skipping '${action_name}' (predefined system action)"
            skipped=$(( skipped + 1 ))
            continue
        elif [[ -n "$action_type" ]]; then
            # For RBA actions, strip server-managed fields.
            # The POST /actions endpoint accepts the type-specific config key as-is
            # (e.g. "http": {...} for HTTP actions) — confirmed from API example.
            # "stats" is a server-computed read-only field that must also be removed.
            jq 'del(._actionId, ._actionType, ._type, ._createdAt, ._modifiedAt, ._createdBy, ._modifiedBy, ._version, ._state, ._isLatest, .stats)' \
                "${tmp_item}" > "${tmp_item}.clean" && mv "${tmp_item}.clean" "${tmp_item}"

            # The runbook import already created the actions its runbooks embed.
            # Skip any action whose name is on the target, so no same-name duplicate is made.
            local custom_action_name
            custom_action_name=$(jq -r '.name // empty' "${tmp_item}" 2>/dev/null || true)
            if [[ -n "$custom_action_name" ]] && \
               printf '%s\n' "${EXISTING_ACTION_NAMES}" | grep -Fxq -- "${custom_action_name}"; then
                echo "  Skipping '${custom_action_name}' (already exists on target)"
                skipped=$(( skipped + 1 ))
                continue
            fi
        fi

        TOTAL_ATTEMPTED=$(( TOTAL_ATTEMPTED + 1 ))

        local resp_body
        resp_body=$(mktemp)
        HTTP_CODE=$(curl -k -X POST "${CLUSTER_CPD_ENDPOINT}${api_path}" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --data "@${tmp_item}" \
            --write-out "%{http_code}" \
            --silent \
            --output "${resp_body}")

        if [[ "${HTTP_CODE}" -ge 200 && "${HTTP_CODE}" -lt 300 ]]; then
            success=$(( success + 1 ))
            TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 ))
        else
            failed=$(( failed + 1 ))
            local item_name
            item_name=$(jq -r '.name // .algorithmName // .definitionName // .id // "unknown"' "${tmp_item}" 2>/dev/null || echo "unknown")
            echo "  Warning: HTTP ${HTTP_CODE} for item '${item_name}' (index ${i})"
            echo "    Response: $(cat "${resp_body}" 2>/dev/null | head -c 300)"
        fi
        rm -f "${resp_body}"
    done

    echo "  ${success}/${item_count} item(s) restored successfully (${skipped} skipped)"
    if [[ $failed -gt 0 ]]; then
        echo "  Warning: ${failed} item(s) failed to restore"
    fi
}

# ============================================
# Helper: POST a whole-file payload (e.g. topology restore, policy-batches)
# restore_file <label> <method> <api_path> <backup_filename> [<wrap_key>] [<skip_names_json>]
# If wrap_key is provided the file contents are wrapped as: { "<wrap_key>": <items_array> }
# With wrap_key "__array__", <skip_names_json> (a JSON array of names, default []) lists
# items already on the target; any item whose .name is in it is left out of the POST.
# ============================================
restore_file() {
    local label="$1"
    local method="$2"
    local api_path="$3"
    local backup_filename="$4"
    local wrap_key="${5:-}"
    local skip_names_json="${6:-[]}"
    local input_file="${BACKUP_DIR}/${backup_filename}"

    if [[ ! -f "${input_file}" ]]; then
        echo "Skipping ${label} — file not found: ${backup_filename}"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    echo "Restoring ${label}..."

    if [[ "$DRY_RUN" == "true" ]]; then
        # Print the path without its query string (it can carry the encryption token)
        echo "  [dry-run] Would ${method} to ${api_path%%\?*}"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local tmp_payload
    tmp_payload=$(mktemp)
    # Ensure temp file is cleaned up on exit from this function
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_payload}'" RETURN

    if [[ "$wrap_key" == "__array__" ]]; then
        # Unwrap the stored { "items": [...] } back to a plain array, leaving out items
        # whose name is already on the target (re-importing them would duplicate them).
        local total_len arr_len
        total_len=$(jq '.items | length' "${input_file}" 2>/dev/null || echo "0")
        jq --argjson existing "${skip_names_json}" \
            '.items | map(select(.name as $n | ($existing | index($n)) == null))' \
            "${input_file}" > "${tmp_payload}"
        # Skip if the array is empty — endpoints reject an empty array body
        arr_len=$(jq 'length' "${tmp_payload}" 2>/dev/null || echo "0")
        if [[ "$arr_len" -eq 0 ]]; then
            if [[ "$total_len" -gt 0 ]]; then
                echo "Skipping ${label} — all ${total_len} item(s) already exist on target"
            else
                echo "Skipping ${label} — 0 items in backup"
            fi
            TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
            return 0
        elif [[ "$arr_len" -lt "$total_len" ]]; then
            echo "  Skipping $(( total_len - arr_len )) item(s) already on target; importing ${arr_len}"
        fi
    elif [[ -n "$wrap_key" ]]; then
        # Build e.g. { "policies": [ ... ] } from the items array
        jq "{\"${wrap_key}\": .items}" "${input_file}" > "${tmp_payload}"
    else
        cp "${input_file}" "${tmp_payload}"
    fi

    TOTAL_ATTEMPTED=$(( TOTAL_ATTEMPTED + 1 ))

    HTTP_CODE=$(curl -k -X "${method}" "${CLUSTER_CPD_ENDPOINT}${api_path}" \
        --header "Content-Type: application/json" \
        --header "Authorization: Bearer ${JWT_TOKEN}" \
        --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
        --data "@${tmp_payload}" \
        --write-out "%{http_code}" \
        --silent \
        --output /dev/null)

    if [[ "${HTTP_CODE}" -ge 200 && "${HTTP_CODE}" -lt 300 ]]; then
        echo "  OK — HTTP ${HTTP_CODE}"
        TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 ))
    else
        echo "  Error: HTTP ${HTTP_CODE} while restoring ${label}"
        # Retry with response body for diagnostics
        echo ""
        echo "  Response body:"
        curl -k -X "${method}" "${CLUSTER_CPD_ENDPOINT}${api_path}" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --data "@${tmp_payload}" \
            --silent
        echo ""
        exit 1
    fi
}

# ============================================
# Helper: restore internal connections (v3) from connections-internal.json
# Each item is POSTed individually to POST /v3/connections via oc exec.
# restore_exec_connections <pod_name> <namespace> <backup_filename>
# ============================================
restore_exec_connections() {
    local pod_name="$1"
    local namespace="$2"
    local backup_filename="$3"
    local input_file="${BACKUP_DIR}/${backup_filename}"
    local label="Internal Connections (v3)"

    if [[ ! -f "${input_file}" ]]; then
        echo "Skipping ${label} — file not found: ${backup_filename}"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local item_count
    item_count=$(jq '.items | length' "${input_file}" 2>/dev/null || echo "0")

    if [[ "$item_count" -eq 0 ]]; then
        echo "Skipping ${label} — 0 items in backup"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    echo "Restoring ${label} (${item_count} item(s))..."

    if [[ "$DRY_RUN" == "true" ]]; then
        echo "  [dry-run] Would POST ${item_count} item(s) via oc exec to https://localhost:9443/v3/connections"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local success=0
    local failed=0

    for i in $(seq 0 $(( item_count - 1 ))); do
        local item_json item_name
        # The v3 API rejects items without connection_updated_at; default it to "null" if missing
        item_json=$(jq ".items[$i] | (if has(\"connection_updated_at\") then . else . + {connection_updated_at: \"null\"} end)" "${input_file}")
        item_name=$(echo "${item_json}" | jq -r '.connection_config.display_name // .name // "unknown"' 2>/dev/null || echo "unknown")

        TOTAL_ATTEMPTED=$(( TOTAL_ATTEMPTED + 1 ))

        # Copy JSON into the pod and curl from the in-pod file — avoids all
        # shell quoting issues that occur when piping through oc exec stdin.
        local tmp_json pod_tmp
        tmp_json=$(mktemp)
        pod_tmp="/tmp/v3_conn_restore_${i}.json"
        echo "${item_json}" > "${tmp_json}"
        oc -n "${namespace}" cp "${tmp_json}" "${pod_name}:${pod_tmp}" 2>/dev/null || true
        rm -f "${tmp_json}"

        local raw_output
        raw_output=$(oc -n "${namespace}" exec "${pod_name}" -- \
            curl -sk -X POST "https://localhost:9443/v3/connections" \
            -H "x-tenantid: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            -H "authorization: Bearer ${JWT_TOKEN}" \
            -H "Content-Type: application/json" \
            -H "Cache-Control: no-cache, no-store" \
            --data "@${pod_tmp}" \
            -w "HTTPCODE%{http_code}" 2>/dev/null || true)

        oc -n "${namespace}" exec "${pod_name}" -- rm -f "${pod_tmp}" 2>/dev/null || true

        local HTTP_CODE
        HTTP_CODE="${raw_output##*HTTPCODE}"
        HTTP_CODE="${HTTP_CODE//[^0-9]/}"
        local resp_body="${raw_output%%HTTPCODE*}"

        if [[ "${HTTP_CODE}" -ge 200 && "${HTTP_CODE}" -lt 300 ]]; then
            success=$(( success + 1 ))
            TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 ))
        else
            failed=$(( failed + 1 ))
            echo "  Warning: HTTP ${HTTP_CODE} for connection '${item_name}' (index ${i})"
            echo "    Response: $(echo "${resp_body}" | head -c 300)"
        fi
    done

    echo "  ${success}/${item_count} item(s) restored successfully"
    if [[ $failed -gt 0 ]]; then
        echo "  Warning: ${failed} item(s) failed to restore"
    fi
}

# ============================================
# Helper: create the SSH (SCRIPT) connector and regenerate its key pair.
# POSTs the backup item to aiops-ir-core-rba-rbs, then calls keypair?refresh=true
# to generate a new public key (the private key never leaves the source cluster).
# restore_ssh_connector_keypair <namespace> <item_json>
# ============================================
restore_ssh_connector_keypair() {
    local namespace="$1"
    local item_json="$2"
    local local_port="${RBS_LOCAL_PORT:-3005}"
    local base="https://localhost:${local_port}/api-gateway/as/as/agent"

    oc -n "${namespace}" port-forward service/aiops-ir-core-rba-rbs "${local_port}:3005" >/dev/null 2>&1 &
    local pf_pid=$!

    # Wait for the port-forward to accept connections
    local ready=false code
    for _ in $(seq 1 15); do
        code=$(curl -sk -o /dev/null --max-time 2 -w "%{http_code}" "${base}/" \
            -H "Authorization: Bearer ${JWT_TOKEN}" 2>/dev/null || true)
        if [[ -n "${code}" && "${code}" != "000" ]]; then
            ready=true
            break
        fi
        sleep 1
    done

    if [[ "$ready" != "true" ]]; then
        echo "    Could not port-forward to aiops-ir-core-rba-rbs on local port ${local_port}"
        kill "${pf_pid}" 2>/dev/null || true
        wait "${pf_pid}" 2>/dev/null || true
        return 1
    fi

    # Step 1: create the connector record from the backup item
    local create_raw create_code create_body
    create_raw=$(curl -sk -X POST "${base}" \
        -H "Authorization: Bearer ${JWT_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "${item_json}" \
        -w "HTTPCODE%{http_code}" 2>/dev/null || true)
    create_code="${create_raw##*HTTPCODE}"
    create_code="${create_code//[^0-9]/}"
    create_body="${create_raw%%HTTPCODE*}"

    if [[ -z "${create_code}" || "${create_code}" -lt 200 || "${create_code}" -ge 300 ]]; then
        echo "    SSH connector create failed (HTTP ${create_code}): $(echo "${create_body}" | head -c 300)"
        kill "${pf_pid}" 2>/dev/null || true
        wait "${pf_pid}" 2>/dev/null || true
        return 1
    fi

    # Step 2: replace the backed-up public key with a newly generated one
    local raw
    raw=$(curl -sk -X POST "${base}/SCRIPT/keypair?refresh=true" \
        -H "Authorization: Bearer ${JWT_TOKEN}" \
        -w "HTTPCODE%{http_code}" 2>/dev/null || true)

    kill "${pf_pid}" 2>/dev/null || true
    wait "${pf_pid}" 2>/dev/null || true

    local http_code body pub_key
    http_code="${raw##*HTTPCODE}"
    http_code="${http_code//[^0-9]/}"
    body="${raw%%HTTPCODE*}"
    pub_key=$(echo "${body}" | jq -r '.publicKeys.default // empty' 2>/dev/null || true)

    if [[ -n "${http_code}" && "${http_code}" -ge 200 && "${http_code}" -lt 300 && -n "${pub_key}" ]]; then
        echo "    SSH connector created with a new public key (HTTP ${http_code})."
        echo "    Copy this key to your SSH target hosts (or use 'Copy key to clipboard' in the UI):"
        echo "    ${pub_key}"
        return 0
    fi

    echo "    SSH connector was created but keypair refresh failed (HTTP ${http_code}): $(echo "${body}" | head -c 300)"
    return 1
}

# ============================================
# Helper: restore runbooks connections from connections-runbooks.json
#   SCRIPT → regenerated via the RBA service keypair endpoint (see above)
#   AWX    → POST /v1/runbooks/connections/ansible via oc exec
# Note: private keys are not backed up; users must re-add them after restore.
# restore_exec_runbooks_connections <pod_name> <namespace> <backup_filename>
# ============================================
restore_exec_runbooks_connections() {
    local pod_name="$1"
    local namespace="$2"
    local backup_filename="$3"
    local input_file="${BACKUP_DIR}/${backup_filename}"
    local label="Internal Connections (runbooks)"

    if [[ ! -f "${input_file}" ]]; then
        echo "Skipping ${label} — file not found: ${backup_filename}"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local item_count
    item_count=$(jq '.items | length' "${input_file}" 2>/dev/null || echo "0")

    if [[ "$item_count" -eq 0 ]]; then
        echo "Skipping ${label} — 0 items in backup"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    echo "Restoring ${label} (${item_count} item(s))..."
    echo "  Note: private keys are not restored — SSH connectors get a newly generated key pair"

    if [[ "$DRY_RUN" == "true" ]]; then
        echo "  [dry-run] Would POST ${item_count} item(s) via oc exec to /v1/runbooks/connections/{type}"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local success=0
    local failed=0

    for i in $(seq 0 $(( item_count - 1 ))); do
        local item_json conn_type path_segment
        item_json=$(jq ".items[$i]" "${input_file}")
        conn_type=$(echo "${item_json}" | jq -r '.type // empty')

        # Map connection type to path segment
        case "${conn_type}" in
            SCRIPT) path_segment="ssh" ;;
            AWX)    path_segment="ansible" ;;
            *)
                echo "  Warning: Unknown runbooks connection type '${conn_type}' at index ${i} — skipping"
                failed=$(( failed + 1 ))
                continue
                ;;
        esac

        TOTAL_ATTEMPTED=$(( TOTAL_ATTEMPTED + 1 ))

        if [[ "${conn_type}" == "SCRIPT" ]]; then
            if restore_ssh_connector_keypair "${namespace}" "$(echo "${item_json}" | jq -c '.')"; then
                success=$(( success + 1 ))
                TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 ))
            else
                failed=$(( failed + 1 ))
                echo "  Warning: Failed to restore connection type 'SCRIPT' (index ${i})"
            fi
            continue
        fi

        # Write JSON to a host temp file, copy it into the pod, curl from there,
        # then remove it — avoids all shell quoting issues with oc exec stdin pipes.
        local tmp_json pod_tmp
        tmp_json=$(mktemp)
        pod_tmp="/tmp/rba_conn_restore_${i}.json"
        echo "${item_json}" > "${tmp_json}"
        oc -n "${namespace}" cp "${tmp_json}" "${pod_name}:${pod_tmp}" 2>/dev/null || true
        rm -f "${tmp_json}"

        local raw_output
        raw_output=$(oc -n "${namespace}" exec "${pod_name}" -- \
            curl -sk -X POST "https://localhost:9443/v1/runbooks/connections/${path_segment}" \
            -H "x-tenantid: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            -H "authorization: Bearer ${JWT_TOKEN}" \
            -H "Content-Type: application/json" \
            -H "Cache-Control: no-cache, no-store" \
            --data "@${pod_tmp}" \
            -w "HTTPCODE%{http_code}" 2>/dev/null || true)

        oc -n "${namespace}" exec "${pod_name}" -- rm -f "${pod_tmp}" 2>/dev/null || true

        local HTTP_CODE
        HTTP_CODE="${raw_output##*HTTPCODE}"
        HTTP_CODE="${HTTP_CODE//[^0-9]/}"
        local resp_body="${raw_output%%HTTPCODE*}"

        # Always verify via GET — the POST may return a spurious non-2xx from a
        # gateway even when the connection was created successfully. The GET is
        # the authoritative source of truth.
        local verify_output verify_code
        verify_output=$(oc -n "${namespace}" exec "${pod_name}" -- \
            curl -sk -X GET "https://localhost:9443/v1/runbooks/connections" \
            -H "x-tenantid: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            -H "authorization: Bearer ${JWT_TOKEN}" \
            -H "Cache-Control: no-cache, no-store" \
            -w "HTTPCODE%{http_code}" 2>/dev/null || true)
        verify_code="${verify_output##*HTTPCODE}"
        verify_code="${verify_code//[^0-9]/}"
        local verify_body="${verify_output%%HTTPCODE*}"
        local found
        found=$(echo "${verify_body}" | jq --arg t "${conn_type}" '[.[] | select(.type == $t)] | length' 2>/dev/null || echo "0")

        if [[ "${verify_code}" -ge 200 && "${verify_code}" -lt 300 && "${found}" -gt 0 ]]; then
            success=$(( success + 1 ))
            TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 ))
        else
            failed=$(( failed + 1 ))
            echo "  Warning: Failed to restore connection type '${conn_type}' (index ${i})"
            if [[ -z "${verify_code}" || "${verify_code}" -lt 200 || "${verify_code}" -ge 300 ]]; then
                echo "    Verification GET failed (HTTP ${verify_code}): $(echo "${verify_body}" | head -c 300)"
            else
                echo "    Connection not found after POST — it may already exist or the POST was rejected"
                echo "    POST HTTP ${HTTP_CODE}: $(echo "${resp_body}" | head -c 300)"
            fi
        fi
    done

    echo "  ${success}/${item_count} item(s) restored successfully"
    if [[ $failed -gt 0 ]]; then
        echo "  Warning: ${failed} item(s) failed to restore"
    fi
}

# ============================================
# Helper: restore Connections from connections.json
# Connections use the v1 API. Each item in the backup is a ConnectionsListResponseDto
# wrapper object (shape: { code, data: [ConnectionDto] }). Individual ConnectionDto
# objects are nested inside each wrapper's .data[] array.
# The create endpoint is per-type: POST /connection-types/{type}/connections
# restore_connections <backup_filename>
# ============================================
restore_connections() {
    local backup_filename="$1"
    local input_file="${BACKUP_DIR}/${backup_filename}"
    local label="Connections"

    if [[ ! -f "${input_file}" ]]; then
        echo "Skipping ${label} — file not found: ${backup_filename}"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    # Flatten all ConnectionDto objects from every wrapper's .data[] array
    local conn_count
    conn_count=$(jq '[.items[].data[]] | length' "${input_file}" 2>/dev/null || echo "0")

    if [[ "$conn_count" -eq 0 ]]; then
        echo "Skipping ${label} — 0 items in backup"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    echo "Restoring ${label} (${conn_count} item(s))..."

    if [[ "$DRY_RUN" == "true" ]]; then
        echo "  [dry-run] Would POST ${conn_count} connection(s) to /aiops/api/v1/configuration/connection-types/{type}/connections"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local success=0
    local failed=0

    for i in $(seq 0 $(( conn_count - 1 ))); do
        local conn_json conn_type conn_name
        conn_json=$(jq "[.items[].data[]] | .[$i]" "${input_file}")
        conn_type=$(echo "${conn_json}" | jq -r '.connectionType // empty')
        conn_name=$(echo "${conn_json}" | jq -r '.name // "unknown"')

        if [[ -z "$conn_type" ]]; then
            echo "  Warning: Connection at index ${i} has no connectionType — skipping"
            failed=$(( failed + 1 ))
            continue
        fi

        # Skip log collector types — they are restored exclusively via the v3
        # internal connections path (restore_exec_connections).
        local is_log_collector=false
        for lc_type in "${LOG_COLLECTOR_TYPES[@]}"; do
            if [[ "${conn_type}" == "${lc_type}" ]]; then
                is_log_collector=true
                break
            fi
        done
        if [[ "${is_log_collector}" == "true" ]]; then
            echo "  Skipping '${conn_name}' (type: ${conn_type}) — handled by v3 internal path"
            continue
        fi

        # Build CreateConnectionDto: pick only the fields the POST endpoint accepts
        local payload
        payload=$(echo "${conn_json}" | jq '{
            name:             .name,
            displayName:      .displayName,
            deploymentType:   .deploymentType,
            connectorState:   .connectorState,
            connectionConfig: .connectionConfig
        } | with_entries(select(.value != null))')

        TOTAL_ATTEMPTED=$(( TOTAL_ATTEMPTED + 1 ))

        HTTP_CODE=$(echo "${payload}" | curl -k -X POST \
            "${CLUSTER_CPD_ENDPOINT}/aiops/api/v1/configuration/connection-types/${conn_type}/connections" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --data @- \
            --write-out "%{http_code}" \
            --silent \
            --output /dev/null)

        if [[ "${HTTP_CODE}" -ge 200 && "${HTTP_CODE}" -lt 300 ]]; then
            success=$(( success + 1 ))
            TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 ))
        else
            failed=$(( failed + 1 ))
            echo "  Warning: HTTP ${HTTP_CODE} for connection '${conn_name}' (type: ${conn_type})"
        fi
    done

    echo "  ${success}/${conn_count} connection(s) restored successfully"
    if [[ $failed -gt 0 ]]; then
        echo "  Warning: ${failed} connection(s) failed to restore"
    fi
}

# ============================================
# Helper: restore Algorithms
#
# The POST /algorithms endpoint re-registers algorithms.  Live API testing shows:
#   - Only runtimeName "SPARK" or "LUIGI" is accepted by the endpoint
#   - Required fields: algorithmName, algorithmDescription, isEnabled,
#                      runtimeName, configBase64, configType
#   - The backup stores the config as manifestBase64 (YAML) — map it to
#     configBase64 and set configType="YAML"
#
# Algorithms with runtimeName K8s / GENAI / LADGS are system-managed components;
# the API provides no update path for them.  They are skipped with a notice.
# ============================================
restore_algorithms() {
    local input_file="${BACKUP_DIR}/algorithms.json"
    local label="Algorithms"

    if [[ ! -f "${input_file}" ]]; then
        echo "Skipping ${label} — file not found: algorithms.json"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local item_count
    item_count=$(jq '.items | length' "${input_file}" 2>/dev/null || echo "0")

    if [[ "$item_count" -eq 0 ]]; then
        echo "Skipping ${label} — 0 items in backup"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    echo "Restoring ${label} (${item_count} item(s))..."

    if [[ "$DRY_RUN" == "true" ]]; then
        local spark_count
        spark_count=$(jq '[.items[] | select(.runtimeName == "SPARK" or .runtimeName == "LUIGI")] | length' "${input_file}")
        echo "  [dry-run] Would POST ${spark_count} SPARK/LUIGI item(s) to /aiops/api/v2/configuration/algorithms"
        echo "  [dry-run] Would skip $(( item_count - spark_count )) system-managed item(s) (K8s/GENAI/LADGS/…)"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local success=0
    local failed=0
    local skipped=0

    local tmp_item resp_body
    tmp_item=$(mktemp)
    resp_body=$(mktemp)
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_item}' '${resp_body}'" RETURN

    for i in $(seq 0 $(( item_count - 1 ))); do
        local alg_name runtime
        alg_name=$(jq -r ".items[$i].algorithmName // empty" "${input_file}")
        runtime=$(jq -r ".items[$i].runtimeName // empty" "${input_file}")

        if [[ -z "$alg_name" ]]; then
            echo "  Warning: item at index ${i} has no algorithmName — skipping"
            skipped=$(( skipped + 1 ))
            continue
        fi

        # Only SPARK and LUIGI can be POSTed; other runtimes are system-managed
        if [[ "$runtime" != "SPARK" && "$runtime" != "LUIGI" ]]; then
            echo "  Skipping '${alg_name}' (runtimeName=${runtime} — system-managed, no API update path)"
            skipped=$(( skipped + 1 ))
            continue
        fi

        # Map backup fields to the POST envelope.
        # manifestBase64 contains YAML; send as configBase64 with configType=YAML.
        jq ".items[$i] | {
              algorithmName:        .algorithmName,
              algorithmDescription: .algorithmDescription,
              isEnabled:            .isEnabled,
              runtimeName:          .runtimeName,
              configBase64:         .manifestBase64,
              configType:           \"YAML\"
            }" "${input_file}" > "${tmp_item}"

        TOTAL_ATTEMPTED=$(( TOTAL_ATTEMPTED + 1 ))

        HTTP_CODE=$(curl -k -X POST \
            "${CLUSTER_CPD_ENDPOINT}/aiops/api/v2/configuration/algorithms" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --data "@${tmp_item}" \
            --write-out "%{http_code}" \
            --silent \
            --output "${resp_body}")

        if [[ "${HTTP_CODE}" -ge 200 && "${HTTP_CODE}" -lt 300 ]]; then
            success=$(( success + 1 ))
            TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 ))
        else
            failed=$(( failed + 1 ))
            echo "  Warning: HTTP ${HTTP_CODE} for item '${alg_name}' (index ${i})"
            echo "    Response: $(jq -c '.' "${resp_body}" 2>/dev/null | head -c 300)"
        fi
    done

    echo "  ${success}/${item_count} item(s) restored successfully (${skipped} system-managed skipped)"
    if [[ $failed -gt 0 ]]; then
        echo "  Warning: ${failed} item(s) failed to restore"
    fi
}

# ============================================
# Restore each resource type
# ============================================

# Log collector connection types handled exclusively by the v3 internal
# endpoint (restore_exec_connections). These are skipped in restore_connections
# to avoid duplicates and to let the v3 path be the single source of truth.
LOG_COLLECTOR_TYPES=("logdna" "humio" "elk" "custom" "splunk")

# Connections are always restored as one group (never split into sub-types): the
# internal Zeno connection manager must run before the gRPC connection manager so
# that log collector Kafka topics are generated correctly.
restore_connections_group() {
    restore_connections "connections.json"

    # Internal connections are only reachable via localhost:9443 inside the controller
    # pod. We locate the pod once and reuse it for both endpoints.
    AIOPS_CONTROLLER_POD=$(oc get pods -n "${CLUSTER_NAMESPACE}" --no-headers \
        -o custom-columns=":metadata.name" | grep "aimanager-aio-controller" | head -1)

    if [[ -z "$AIOPS_CONTROLLER_POD" ]]; then
        echo "Warning: No aimanager-aio-controller pod found in namespace ${CLUSTER_NAMESPACE} — skipping internal connections restore"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 2 ))
    else
        echo "Using pod for internal connections restore: ${AIOPS_CONTROLLER_POD}"

        restore_exec_connections \
            "${AIOPS_CONTROLLER_POD}" \
            "${CLUSTER_NAMESPACE}" \
            "connections-internal.json"

        restore_exec_runbooks_connections \
            "${AIOPS_CONTROLLER_POD}" \
            "${CLUSTER_NAMESPACE}" \
            "connections-runbooks.json"
    fi
}
# ============================================
# Helper: POST one batch of policies [slice_start, slice_end] (0-based, inclusive)
# to the policy-batches endpoint.
#
# Endpoint constraints (confirmed with API team):
#   - POST /policy-batches hard limit: 2 MB per request
#   - Application timeout: 300s (set in common-api-server config)
#   - Effective timeout: ~60s from the OpenShift/nginx ingress gateway sitting in
#     front of the app, which has its own proxy_read_timeout (nginx default: 60s).
#     The 504 "upstream request timeout" responses come from nginx, not the app.
#   - Rate limit: 200 requests/hr — designed assuming ~5000 small (~4 KB) policies
#     per batch (i.e. ~9 requests total).  When policies are 30–341 KB each, far
#     fewer fit per batch, so the request count rises and rate-limit headroom shrinks.
#
# Error handling — only ONE retry path fires per invocation (elif chain):
#
#   HTTP 429 — rate limited: sleep for `reset` seconds (the actual window expiry;
#               `retryAfter` is a hardcoded 3600 boilerplate and is ignored),
#               then retry once.
#
#   HTTP 504 / curl timeout (empty / "000") — nginx gateway cut the connection
#               before the app finished (payload too large to index within ~60s).
#               Fall back to individual POSTs via POST /policies (one per policy).
#               Each request carries exactly one policy so the nginx timeout is
#               only a concern for policies individually >~60s to index (~341 KB).
#               Does not re-POST the whole batch, so no duplicates are created.
#
#   HTTP 413 — payload too large (> 2 MB hard limit): split in half and recurse.
#               Byte-budget batching (POLICY_MAX_BATCH_BYTES) prevents this in
#               normal operation.
#
# curl --max-time: POLICY_CURL_TIMEOUT_S (60s) for normal-sized batch payloads;
#   POLICY_CURL_TIMEOUT_LARGE_S (180s) for large payloads and all individual POSTs.
#
# Updates the caller's policy_success / policy_failed counters directly (serial).
# Usage: post_policy_slice <slice_start> <slice_end>
# ============================================
post_policy_slice() {
    local slice_start="$1"
    local slice_end="$2"
    local chunk_size=$(( slice_end - slice_start + 1 ))

    local p_tmp p_resp
    p_tmp=$(mktemp)
    p_resp=$(mktemp)
    # shellcheck disable=SC2064
    trap "rm -f '${p_tmp}' '${p_resp}'" RETURN

    jq -c --argjson s "$slice_start" --argjson e "$slice_end" \
        '{"policies": [.items[$s:($e+1)][] | del(.id, .status, .hash, .revision)]}' \
        "${POLICY_FILE}" > "${p_tmp}"

    # Choose timeout based on payload size: large single-policy batches need more
    # time than the gateway's default timeout allows.
    local payload_bytes curl_timeout
    payload_bytes=$(wc -c < "${p_tmp}" | tr -d ' ')
    if [[ $payload_bytes -gt $POLICY_LARGE_THRESHOLD_BYTES ]]; then
        curl_timeout=$POLICY_CURL_TIMEOUT_LARGE_S
    else
        curl_timeout=$POLICY_CURL_TIMEOUT_S
    fi

    # || true: curl exit 28 (timeout) must not abort under set -euo pipefail.
    # An empty/000 http_code is treated as a gateway timeout by the branch below.
    local http_code
    http_code=$(curl -k -X POST \
        "${CLUSTER_CPD_ENDPOINT}/aiops/api/v2/configuration/policy-batches" \
        --header "Content-Type: application/json" \
        --header "Authorization: Bearer ${JWT_TOKEN}" \
        --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
        --data "@${p_tmp}" \
        --write-out "%{http_code}" \
        --max-time "${curl_timeout}" \
        --silent \
        --output "${p_resp}") || true

    if [[ "${http_code}" -eq 429 ]]; then
        # Use `reset` — the actual seconds until the window expires.
        # `retryAfter` is a boilerplate 3600 and is ignored.
        local wait_s
        wait_s=$(jq -r '.reset // 0' "${p_resp}" 2>/dev/null || echo "0")
        if [[ $wait_s -lt 1 ]]; then wait_s=1; fi
        echo "  Rate limited (HTTP 429) at index ${slice_start}..${slice_end}; waiting ${wait_s}s for window reset..."
        sleep "${wait_s}"
        http_code=$(curl -k -X POST \
            "${CLUSTER_CPD_ENDPOINT}/aiops/api/v2/configuration/policy-batches" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --data "@${p_tmp}" \
            --write-out "%{http_code}" \
            --max-time "${curl_timeout}" \
            --silent \
            --output "${p_resp}") || true

    elif [[ "${http_code}" -eq 504 ]] || [[ -z "${http_code}" ]] || [[ "${http_code}" == "000" ]]; then
        # Batch endpoint timed out (gateway 504 or curl timeout).
        # Fall back to individual POSTs: one policy at a time via
        # POST /aiops/api/v2/configuration/policies.
        # This avoids the combined-payload timeout problem — each request
        # carries exactly one policy regardless of its size — and avoids
        # creating duplicates since we never re-POST the whole batch.
        echo "  Batch timeout at index ${slice_start}..${slice_end} (payload ${payload_bytes} bytes) — falling back to individual POSTs..."
        local i_tmp i_resp i_code i_name
        i_tmp=$(mktemp)
        i_resp=$(mktemp)
        # shellcheck disable=SC2064
        trap "rm -f '${i_tmp}' '${i_resp}'" RETURN
        local i _first_individual=true
        for i in $(seq "${slice_start}" "${slice_end}"); do
            # Brief pause between individual POSTs to avoid 502 gateway overload
            # from rapid-fire requests when a large batch falls back.
            if [[ "${_first_individual}" == "true" ]]; then
                _first_individual=false
            else
                sleep 2
            fi
            jq -c --argjson i "$i" \
                '.items[$i] | del(.id, .status, .hash, .revision)' \
                "${POLICY_FILE}" > "${i_tmp}"
            i_name=$(jq -r '.metadata.name // .id // "unknown"' "${i_tmp}" 2>/dev/null || echo "unknown")
            i_code=$(curl -k -X POST \
                "${CLUSTER_CPD_ENDPOINT}/aiops/api/v2/configuration/policies" \
                --header "Content-Type: application/json" \
                --header "Authorization: Bearer ${JWT_TOKEN}" \
                --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                --data "@${i_tmp}" \
                --write-out "%{http_code}" \
                --max-time "${POLICY_CURL_TIMEOUT_LARGE_S}" \
                --silent \
                --output "${i_resp}") || true
            if [[ "${i_code}" -ge 200 && "${i_code}" -lt 300 ]]; then
                policy_success=$(( policy_success + 1 ))
                TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 ))
            else
                policy_failed=$(( policy_failed + 1 ))
                echo "    Warning: HTTP ${i_code} for policy '${i_name}' (index ${i})"
                echo "      Response: $(cat "${i_resp}" 2>/dev/null | head -c 300)"
            fi
        done
        return

    elif [[ "${http_code}" -eq 413 ]]; then
        # Payload too large — split in half and recurse.
        if [[ $chunk_size -eq 1 ]]; then
            policy_failed=$(( policy_failed + 1 ))
            local policy_name
            policy_name=$(jq -r '.policies[0].metadata.name // .policies[0].id // "unknown"' "${p_tmp}" 2>/dev/null || echo "unknown")
            echo "  Warning: HTTP 413 for single policy '${policy_name}' (index ${slice_start}) — policy too large to send"
            echo "    Response: $(cat "${p_resp}" 2>/dev/null | head -c 300)"
            return
        fi
        local mid=$(( (slice_start + slice_end) / 2 ))
        echo "  Payload too large (HTTP 413) at index ${slice_start}..${slice_end}; splitting into [${slice_start}..${mid}] and [$(( mid + 1 ))..${slice_end}]..."
        post_policy_slice "${slice_start}" "${mid}"
        post_policy_slice "$(( mid + 1 ))" "${slice_end}"
        return
    fi

    if [[ "${http_code}" -ge 200 && "${http_code}" -lt 300 ]]; then
        policy_success=$(( policy_success + chunk_size ))
        TOTAL_SUCCESS=$(( TOTAL_SUCCESS + chunk_size ))
    else
        policy_failed=$(( policy_failed + chunk_size ))
        echo "  Warning: HTTP ${http_code} for policies at index ${slice_start}..${slice_end}"
        echo "    Response: $(cat "${p_resp}" 2>/dev/null | head -c 300)"
    fi
}

# ============================================
# Policies: POST to the policy-batches endpoint.
#
# Batching strategy — two hard limits applied simultaneously:
#   POLICY_MAX_BATCH_BYTES (1 MB)  — prevents HTTP 413 payload-too-large errors.
#   POLICY_MAX_BATCH_COUNT (50)    — keeps per-request indexing work bounded.
# Batches are built greedily: a new batch starts whenever the next policy would
# exceed either limit.  A single policy larger than the byte budget is sent alone.
#
# Pacing — POLICY_BATCH_SLEEP_S between batches (serial, POLICY_PARALLEL_JOBS=1):
#   The policy engine indexes synchronously.  Firing batches continuously saturates
#   the indexer and causes sustained HTTP 504 gateway timeouts.  A sleep between
#   batches lets the queue drain before the next request arrives.
#   Sleep also controls the API request rate vs the 200-req/hr rate limit:
#   with ~170 batches (8205 policies at 50/batch) a 20s sleep = ~170 req/hr < 200.
#
# Pre-flight rate-limit check: before entering the loop a probe request is made.
#   If the server is already rate-limited (429) we sleep for `reset` seconds once
#   so the loop starts with a full quota.
#
# 504 / timeout: nginx gateway cut the connection — fall back to individual POSTs.
# 429 mid-loop:  sleep for `reset` seconds (actual window expiry), retry once.
# 413:           byte-budget batching prevents this; recursive split as safety net.
# ============================================
restore_policies() {
    POLICY_FILE="${BACKUP_DIR}/policies.json"
    POLICY_MAX_BATCH_BYTES=1048576       # 1 MB — well under the 2 MB hard limit; leaves headroom
    POLICY_MAX_BATCH_COUNT=50            # max policies per batch; ~170 batches for large-policy datasets
                                         # (rate limit designed for 5K policies/batch at ~4 KB each = 9
                                         # requests; at 30 KB avg a 50-policy batch = ~1.5 MB, so count
                                         # matters more than bytes for staying under the nginx timeout)
    POLICY_BATCH_SLEEP_S=20              # sleep between batches — paces indexer + keeps req/hr < 200
    POLICY_CURL_TIMEOUT_S=60             # curl timeout for normal-sized batches (matches nginx timeout)
    POLICY_CURL_TIMEOUT_LARGE_S=180      # curl timeout for large payloads and individual POST fallbacks
    POLICY_LARGE_THRESHOLD_BYTES=51200   # 50 KB — batches above this use the large timeout
    POLICY_PARALLEL_JOBS=1               # serial: parallel jobs cause indexer saturation (504s)

    if [[ ! -f "${POLICY_FILE}" ]]; then
        echo "Skipping Policies — file not found: policies.json"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
    else
        policy_count=$(jq '.items | length' "${POLICY_FILE}" 2>/dev/null || echo "0")

        if [[ "$policy_count" -eq 0 ]]; then
            echo "Skipping Policies — 0 items in backup"
            TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        else
            # Build batch boundaries respecting both byte-budget and count limits.
            # Output: newline-separated "start end" pairs written to a temp file.
            policy_boundaries_file=$(mktemp)
            # shellcheck disable=SC2064
            trap "rm -f '${policy_boundaries_file}'" RETURN

            jq --argjson max_bytes "$POLICY_MAX_BATCH_BYTES" \
               --argjson max_count "$POLICY_MAX_BATCH_COUNT" -r '
              def OVERHEAD: 16;
              def SEP: 1;
              .items | to_entries |
              reduce .[] as $entry (
                { batch_start: 0, batch_bytes: OVERHEAD, batch_count: 0, idx: 0, out: [] };
                ($entry.value | del(.id, .status, .hash, .revision) | tojson | length) as $sz |
                if ((.batch_bytes + $sz + (if .idx > .batch_start then SEP else 0 end)) > $max_bytes
                       and .idx > .batch_start)
                   or (.batch_count >= $max_count)
                then
                  .out += ["\(.batch_start) \(.idx - 1)"] |
                  .batch_start = .idx | .batch_bytes = OVERHEAD + $sz |
                  .batch_count = 1   | .idx += 1
                else
                  .batch_bytes += $sz + (if .idx > .batch_start then SEP else 0 end) |
                  .batch_count += 1  | .idx += 1
                end
              ) |
              .out += ["\(.batch_start) \(.idx - 1)"] | .out[]
            ' "${POLICY_FILE}" > "${policy_boundaries_file}"

            batch_count=$(wc -l < "${policy_boundaries_file}" | tr -d ' ')
            echo "Restoring Policies (${policy_count} item(s), max ${POLICY_MAX_BATCH_COUNT}/batch, ${batch_count} batch(es))..."

            if [[ "$DRY_RUN" == "true" ]]; then
                echo "  [dry-run] Would POST ${policy_count} policy/policies in ${batch_count} batch(es) to /aiops/api/v2/configuration/policy-batches"
                TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
            else
                # Pre-flight: if already rate-limited, sleep once before the loop so
                # all batches start with a full quota.
                _pf_resp=$(mktemp)
                _pf_code=$(jq -c --argjson s 0 --argjson e 0 \
                    '{"policies": [.items[0:1][] | del(.id, .status, .hash, .revision)]}' \
                    "${POLICY_FILE}" | \
                    curl -k -X POST \
                        "${CLUSTER_CPD_ENDPOINT}/aiops/api/v2/configuration/policy-batches" \
                        --header "Content-Type: application/json" \
                        --header "Authorization: Bearer ${JWT_TOKEN}" \
                        --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                        --data @- \
                        --write-out "%{http_code}" \
                        --max-time 60 \
                        --silent \
                        --output "${_pf_resp}") || true
                if [[ "${_pf_code}" -eq 429 ]]; then
                    _pf_wait=$(jq -r '.reset // 0' "${_pf_resp}" 2>/dev/null || echo "0")
                    if [[ $_pf_wait -lt 1 ]]; then _pf_wait=1; fi
                    echo "  Rate limited before batch loop; waiting ${_pf_wait}s for rate-limit window to reset..."
                    sleep "${_pf_wait}"
                fi
                rm -f "${_pf_resp}"

                policy_success=0
                policy_failed=0
                TOTAL_ATTEMPTED=$(( TOTAL_ATTEMPTED + policy_count ))

                batch_index=0
                while IFS= read -r boundary; do
                    read -r b_start b_end <<< "${boundary}"

                    # Sleep between batches (skip before the very first).
                    if [[ $batch_index -gt 0 && $POLICY_BATCH_SLEEP_S -gt 0 ]]; then
                        sleep "${POLICY_BATCH_SLEEP_S}"
                    fi

                    echo "  Batch $(( batch_index + 1 ))/${batch_count}: policies ${b_start}..${b_end} ($(( b_end - b_start + 1 )) items)..."

                    # Run serially in the current shell so policy_success/policy_failed
                    # are updated directly (no subshell, no result files needed).
                    post_policy_slice "${b_start}" "${b_end}"

                    batch_index=$(( batch_index + 1 ))
                done < "${policy_boundaries_file}"

                rm -f "${policy_boundaries_file}"

                echo "  ${policy_success}/${policy_count} item(s) restored successfully"
                if [[ $policy_failed -gt 0 ]]; then
                    echo "  Warning: ${policy_failed} item(s) failed to restore"
                fi
            fi
        fi
    fi
}

restore_runbooks() {
    # Runbooks: restore one at a time via POST /aiops/api/v2/configuration/runbooks.
    #
    # 5.4.0+ consistent-ID path:
    #   Each runbook is POSTed with its primary-cluster ID injected as "_runbookId" so
    #   the UUID is identical on the backup cluster.  This keeps nested-runbook step
    #   references (runbookId inside steps of type "runbook") and policy→runbook links
    #   intact without any remapping.
    #   On HTTP 409 Conflict the runbook already exists; a PATCH to the same ID is used.
    #
    # Pre-5.4.0 fallback (RBA_LEGACY_MODE == "true", set by restore_actions):
    #   If the server rejects "_runbookId" with HTTP 400, the field is stripped and the
    #   runbook is re-POSTed, letting the server assign a new ID.  Before posting, every
    #   step whose automationId matches a primary-cluster action ID is remapped to the
    #   new ID recorded in RBA_ACTION_ID_MAP_FILE by restore_actions.
    #   Nested-runbook step references (runbookId) cannot be remapped automatically
    #   because runbooks are restored in backup-file order and child runbooks may not
    #   have been created yet when the parent is posted; this is a known limitation of
    #   the pre-5.4.0 path and is documented in the warning printed at the end.
    #
    # In both paths, non-numeric runbookVersion inside step definitions is removed
    # (RBA defaults to the latest published version when the field is absent).

    local input_file="${BACKUP_DIR}/runbooks.json"

    # RBA_LEGACY_MODE and RBA_ACTION_ID_MAP_FILE are set by restore_actions which
    # always runs before restore_runbooks (registry order: runbooks → actions).
    # Guard against the case where only runbooks are restored (--include runbooks).
    RBA_LEGACY_MODE="${RBA_LEGACY_MODE:-false}"
    RBA_ACTION_ID_MAP_FILE="${RBA_ACTION_ID_MAP_FILE:-}"

    if [[ ! -f "${input_file}" ]]; then
        echo "Skipping Runbooks — file not found: runbooks.json"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local item_count
    item_count=$(jq '.items | length' "${input_file}" 2>/dev/null || echo "0")

    if [[ "$item_count" -eq 0 ]]; then
        echo "Skipping Runbooks — 0 items in backup"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    echo "Restoring Runbooks (${item_count} item(s))..."

    if [[ "$DRY_RUN" == "true" ]]; then
        if [[ "$RBA_LEGACY_MODE" == "true" ]]; then
            echo "  [dry-run] Would POST ${item_count} runbook(s) to /aiops/api/v2/configuration/runbooks (pre-5.4.0 legacy mode — no _runbookId)"
        else
            echo "  [dry-run] Would POST ${item_count} runbook(s) to /aiops/api/v2/configuration/runbooks with _runbookId (5.4.0+ mode)"
        fi
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local success=0
    local failed=0

    local tmp_item resp_body
    tmp_item=$(mktemp)
    resp_body=$(mktemp)
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_item}' '${resp_body}'" RETURN

    local runbooks_url="${CLUSTER_CPD_ENDPOINT}/aiops/api/v2/configuration/runbooks"

    for i in $(seq 0 $(( item_count - 1 ))); do
        local primary_runbook_id rb_name
        primary_runbook_id=$(jq -r ".items[$i]._runbookId // .items[$i].runbookId // .items[$i].id // empty" \
            "${input_file}" 2>/dev/null || true)
        rb_name=$(jq -r ".items[$i].name // \"unknown\"" "${input_file}" 2>/dev/null || echo "unknown")

        # Strip server-managed / read-only fields and normalise the payload.
        # Non-numeric runbookVersion in step definitions is removed so RBA defaults
        # to the latest published version (a string value causes a 400 on some builds).
        # draft may come back from the v2 API as the string "true"/"false" — coerce to bool.
        jq ".items[$i]
            | del(.runbookId, .id, ._id, ._rev, ._tenantId, ._dataModel,
                  ._runbookId, ._createdAt, ._modifiedAt, ._createdBy, ._modifiedBy,
                  ._version, ._state, ._isLatest, .stats, .executions,
                  .readOnly, .canBeAutomated, .exampleName)
            | if .draft != null then .draft = (.draft == true or .draft == \"true\") else . end
            | if .steps then
                .steps |= map(
                  if .runbookVersion != null and (.runbookVersion | type) != \"number\" then
                    del(.runbookVersion)
                  else . end
                )
              else . end" \
            "${input_file}" > "${tmp_item}"

        # In pre-5.4.0 legacy mode remap every step's automationId using the
        # primary→new-ID table written by restore_actions.
        if [[ "$RBA_LEGACY_MODE" == "true" && -n "$RBA_ACTION_ID_MAP_FILE" && -f "$RBA_ACTION_ID_MAP_FILE" ]]; then
            local map_json
            map_json=$(awk '{print "{\"" $1 "\": \"" $2 "\"}"}' "${RBA_ACTION_ID_MAP_FILE}" \
                | jq -s 'add // {}' 2>/dev/null || echo "{}")
            if [[ "$map_json" != "{}" ]]; then
                jq --argjson map "$map_json" '
                    if .steps then
                        .steps |= map(
                            if .automationId and ($map[.automationId] != null) then
                                .automationId = $map[.automationId]
                            else . end
                        )
                    else . end' \
                    "${tmp_item}" > "${tmp_item}.remapped" && mv "${tmp_item}.remapped" "${tmp_item}"
            fi
        fi

        TOTAL_ATTEMPTED=$(( TOTAL_ATTEMPTED + 1 ))

        local http_code

        # ── 5.4.0+ path: inject _runbookId ───────────────────────────────────
        # If primary_runbook_id is empty (e.g. backup was taken with pre-5.4.0 v1 scripts
        # that used exportFormat=true and did not capture _runbookId), the condition is
        # false and we fall to the else branch — posting without _runbookId so the server
        # assigns a new ID.  A v1 backup restored onto a 5.4.0 cluster still works; it
        # just won't have consistent IDs (same behaviour as restoring with v1 scripts).
        if [[ -n "$primary_runbook_id" && "$RBA_LEGACY_MODE" == "false" ]]; then
            jq --arg rid "$primary_runbook_id" '. + {"_runbookId": $rid}' \
                "${tmp_item}" > "${tmp_item}.with_id" && mv "${tmp_item}.with_id" "${tmp_item}"

            http_code=$(curl -k -X POST "${runbooks_url}" \
                --header "Content-Type: application/json" \
                --header "Authorization: Bearer ${JWT_TOKEN}" \
                --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                --data "@${tmp_item}" \
                --write-out "%{http_code}" \
                --silent \
                --output "${resp_body}" 2>/dev/null || true)

            # ── Fallback: server rejected _runbookId (pre-5.4.0) ──────────────
            # Also handle ARBR334E ("ID already in use") — RBA returns 400 for this
            # conflict instead of a true 409; treat it the same as a 409 Conflict.
            if [[ "${http_code}" -eq 400 ]]; then
                local resp_text
                resp_text=$(cat "${resp_body}" 2>/dev/null || true)
                if echo "${resp_text}" | grep -qiE 'ARBR334E|already in use'; then
                    # ID conflict — fall through to the PATCH block below
                    http_code=409
                elif echo "${resp_text}" | grep -qiE '_runbookId|runbookId|additional properties'; then
                    echo "  Note: server rejected _runbookId for '${rb_name}' — switching to legacy mode"
                    RBA_LEGACY_MODE="true"
                    jq 'del(._runbookId)' "${tmp_item}" > "${tmp_item}.no_id" && mv "${tmp_item}.no_id" "${tmp_item}"
                    http_code=$(curl -k -X POST "${runbooks_url}" \
                        --header "Content-Type: application/json" \
                        --header "Authorization: Bearer ${JWT_TOKEN}" \
                        --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                        --data "@${tmp_item}" \
                        --write-out "%{http_code}" \
                        --silent \
                        --output "${resp_body}" 2>/dev/null || true)
                fi
            fi
        else
            # Legacy mode: post without _runbookId
            jq 'del(._runbookId)' "${tmp_item}" > "${tmp_item}.no_id" && mv "${tmp_item}.no_id" "${tmp_item}"
            http_code=$(curl -k -X POST "${runbooks_url}" \
                --header "Content-Type: application/json" \
                --header "Authorization: Bearer ${JWT_TOKEN}" \
                --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                --data "@${tmp_item}" \
                --write-out "%{http_code}" \
                --silent \
                --output "${resp_body}" 2>/dev/null || true)
        fi

        # ── 409 Conflict: runbook already exists — update via PATCH ───────────
        if [[ "${http_code}" -eq 409 ]] && [[ -n "$primary_runbook_id" ]]; then
            echo "  Runbook '${rb_name}' already exists (HTTP 409) — updating via PATCH /${primary_runbook_id}"
            jq 'del(._runbookId)' "${tmp_item}" > "${tmp_item}.patch" && mv "${tmp_item}.patch" "${tmp_item}"
            http_code=$(curl -k -X PATCH "${runbooks_url}/${primary_runbook_id}" \
                --header "Content-Type: application/json" \
                --header "Authorization: Bearer ${JWT_TOKEN}" \
                --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                --data "@${tmp_item}" \
                --write-out "%{http_code}" \
                --silent \
                --output "${resp_body}" 2>/dev/null || true)
        fi

        if [[ "${http_code}" -ge 200 && "${http_code}" -lt 300 ]]; then
            success=$(( success + 1 ))
            TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 ))
        else
            failed=$(( failed + 1 ))
            echo "  Warning: HTTP ${http_code} for runbook '${rb_name}' (index ${i})"
            echo "    Response: $(cat "${resp_body}" 2>/dev/null | head -c 300)"
        fi
    done

    echo "  ${success}/${item_count} runbook(s) restored successfully"
    if [[ "$RBA_LEGACY_MODE" == "true" ]]; then
        echo "  Note: running in pre-5.4.0 legacy mode — runbook IDs differ from primary cluster"
        echo "        nested runbook step references (runbookId) may be broken"
    fi
    if [[ $failed -gt 0 ]]; then
        echo "  Warning: ${failed} runbook(s) failed to restore"
    fi
}

restore_actions() {
    # Actions (RBA terminology for Runbook Actions): restore via the RBA v1 API, one per POST.
    #
    # 5.4.0+ consistent-ID path:
    #   Each action is POSTed with its original primary-cluster ID injected as "actionId"
    #   so the UUID is identical on the backup cluster.  This preserves runbook step
    #   references (automationId) and policy→runbook links without any remapping.
    #   If the action was published (_state == "published") ?publish=true is appended.
    #   On HTTP 409 Conflict the action already exists; a PUT to the same ID is used instead.
    #
    # Pre-5.4.0 fallback:
    #   If the server rejects the "actionId" field with HTTP 400 (error code ARBR016E or
    #   body containing "actionId"), we strip the field and re-POST, letting the server
    #   generate a new ID.  The primary→new-ID mapping is recorded in ACTION_ID_MAP so
    #   restore_runbooks can remap every step's automationId before posting runbooks.
    #   Once one action triggers the fallback all subsequent actions also skip "actionId"
    #   to avoid pointless round-trips.
    #
    # ACTION_ID_MAP is a newline-separated "primary_id new_id" file written to a temp
    # file path stored in RBA_ACTION_ID_MAP_FILE.  It is consumed by restore_runbooks.
    # RBA_LEGACY_MODE is set to "true" when the fallback is active.

    local input_file="${BACKUP_DIR}/actions.json"

    # Initialise the shared state consumed by restore_runbooks
    RBA_LEGACY_MODE="false"
    RBA_ACTION_ID_MAP_FILE=$(mktemp)
    # shellcheck disable=SC2064
    trap "rm -f '${RBA_ACTION_ID_MAP_FILE}'" EXIT

    if [[ ! -f "${input_file}" ]]; then
        echo "Skipping Actions — file not found: actions.json"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local item_count
    item_count=$(jq '.items | length' "${input_file}" 2>/dev/null || echo "0")

    if [[ "$item_count" -eq 0 ]]; then
        echo "Skipping Actions — 0 items in backup"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    echo "Restoring Actions (${item_count} item(s))..."

    if [[ "$DRY_RUN" == "true" ]]; then
        echo "  [dry-run] Would POST ${item_count} action(s) to /aiops/api/story-manager/rba/v1/actions"
        echo "  [dry-run] Injecting actionId for consistent IDs (5.4.0+ mode)"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local success=0
    local failed=0
    local skipped=0

    local tmp_item resp_body
    tmp_item=$(mktemp)
    resp_body=$(mktemp)
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_item}' '${resp_body}'" RETURN

    local actions_base_url="${CLUSTER_CPD_ENDPOINT}/aiops/api/story-manager/rba/v1/actions"

    for i in $(seq 0 $(( item_count - 1 ))); do
        # Skip predefined system actions — they cannot be re-created
        local action_type
        action_type=$(jq -r ".items[$i]._actionType // empty" "${input_file}" 2>/dev/null || true)
        if [[ "$action_type" == "predefined" ]]; then
            local action_name
            action_name=$(jq -r ".items[$i].name // \"unknown\"" "${input_file}" 2>/dev/null || echo "unknown")
            echo "  Skipping '${action_name}' (predefined system action)"
            skipped=$(( skipped + 1 ))
            continue
        fi

        # Capture the primary-cluster ID and published state before stripping fields
        local primary_action_id action_state action_name publish_qs
        primary_action_id=$(jq -r ".items[$i]._actionId // .items[$i].id // empty" "${input_file}" 2>/dev/null || true)
        action_state=$(jq -r ".items[$i]._state // empty" "${input_file}" 2>/dev/null || true)
        action_name=$(jq -r ".items[$i].name // \"unknown\"" "${input_file}" 2>/dev/null || echo "unknown")

        # ?publish=true only when the source action was in published state
        publish_qs=""
        if [[ "$action_state" == "published" ]]; then
            publish_qs="?publish=true"
        fi

        # Strip all server-managed / read-only fields.
        # Also strip outputFilter (ARBR004E) and top-level type (ARBR016E).
        jq ".items[$i]
            | del(._actionId, ._actionType, ._type, ._createdAt, ._modifiedAt,
                  ._createdBy, ._modifiedBy, ._version, ._state, ._isLatest,
                  .stats, .outputFilter, .type)" \
            "${input_file}" > "${tmp_item}"

        TOTAL_ATTEMPTED=$(( TOTAL_ATTEMPTED + 1 ))

        # ── 5.4.0+ path: inject the primary-cluster actionId ──────────────────
        # If primary_action_id is empty (e.g. backup was taken with pre-5.4.0 v1 scripts
        # that did not capture _actionId), the condition is false and we fall straight
        # to the else branch — posting without actionId so the server assigns a new ID.
        # This is intentional: a v1 backup restored onto a 5.4.0 cluster still works,
        # it just won't have consistent IDs (same behaviour as restoring with v1 scripts).
        local post_url="${actions_base_url}${publish_qs}"
        local http_code new_action_id

        if [[ -n "$primary_action_id" && "$RBA_LEGACY_MODE" == "false" ]]; then
            jq --arg aid "$primary_action_id" '. + {"actionId": $aid}' \
                "${tmp_item}" > "${tmp_item}.with_id" && mv "${tmp_item}.with_id" "${tmp_item}"

            http_code=$(curl -k -X POST "${post_url}" \
                --header "Content-Type: application/json" \
                --header "Authorization: Bearer ${JWT_TOKEN}" \
                --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                --data "@${tmp_item}" \
                --write-out "%{http_code}" \
                --silent \
                --output "${resp_body}" 2>/dev/null || true)

            # ── Fallback: server rejected actionId (pre-5.4.0) ────────────────
            if [[ "${http_code}" -eq 400 ]]; then
                local resp_text
                resp_text=$(cat "${resp_body}" 2>/dev/null || true)
                if echo "${resp_text}" | grep -qiE 'ARBR016E|actionId'; then
                    echo "  Note: server rejected actionId — switching to legacy (pre-5.4.0) mode for all remaining actions"
                    RBA_LEGACY_MODE="true"
                    # Strip actionId and re-POST without it
                    jq 'del(.actionId)' "${tmp_item}" > "${tmp_item}.no_id" && mv "${tmp_item}.no_id" "${tmp_item}"
                    http_code=$(curl -k -X POST "${post_url}" \
                        --header "Content-Type: application/json" \
                        --header "Authorization: Bearer ${JWT_TOKEN}" \
                        --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                        --data "@${tmp_item}" \
                        --write-out "%{http_code}" \
                        --silent \
                        --output "${resp_body}" 2>/dev/null || true)
                fi
            fi
        else
            # Legacy mode already active: post without actionId
            jq 'del(.actionId)' "${tmp_item}" > "${tmp_item}.no_id" && mv "${tmp_item}.no_id" "${tmp_item}"
            http_code=$(curl -k -X POST "${post_url}" \
                --header "Content-Type: application/json" \
                --header "Authorization: Bearer ${JWT_TOKEN}" \
                --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                --data "@${tmp_item}" \
                --write-out "%{http_code}" \
                --silent \
                --output "${resp_body}" 2>/dev/null || true)
        fi

        # ── 409 Conflict: action already exists — update via PUT ───────────────
        if [[ "${http_code}" -eq 409 ]] && [[ -n "$primary_action_id" ]]; then
            echo "  Action '${action_name}' already exists (HTTP 409) — updating via PUT /${primary_action_id}"
            jq 'del(.actionId)' "${tmp_item}" > "${tmp_item}.put" && mv "${tmp_item}.put" "${tmp_item}"
            http_code=$(curl -k -X PUT "${actions_base_url}/${primary_action_id}${publish_qs}" \
                --header "Content-Type: application/json" \
                --header "Authorization: Bearer ${JWT_TOKEN}" \
                --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                --data "@${tmp_item}" \
                --write-out "%{http_code}" \
                --silent \
                --output "${resp_body}" 2>/dev/null || true)
        fi

        if [[ "${http_code}" -ge 200 && "${http_code}" -lt 300 ]]; then
            success=$(( success + 1 ))
            TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 ))
            # In legacy mode record primary→new ID so restore_runbooks can remap steps
            if [[ "$RBA_LEGACY_MODE" == "true" && -n "$primary_action_id" ]]; then
                new_action_id=$(jq -r '._actionId // .id // empty' "${resp_body}" 2>/dev/null || true)
                if [[ -n "$new_action_id" ]]; then
                    echo "${primary_action_id} ${new_action_id}" >> "${RBA_ACTION_ID_MAP_FILE}"
                fi
            fi
        else
            failed=$(( failed + 1 ))
            echo "  Warning: HTTP ${http_code} for action '${action_name}' (index ${i})"
            echo "    Response: $(cat "${resp_body}" 2>/dev/null | head -c 300)"
        fi
    done

    echo "  ${success}/${item_count} action(s) restored successfully (${skipped} skipped)"
    if [[ "$RBA_LEGACY_MODE" == "true" ]]; then
        echo "  Note: running in pre-5.4.0 legacy mode — action IDs differ from primary cluster"
        echo "        nested runbook and policy→runbook references may be broken"
    fi
    if [[ $failed -gt 0 ]]; then
        echo "  Warning: ${failed} action(s) failed to restore"
    fi
}

# ============================================
# User preferences: one PUT per key per user item in the backup.
# Endpoint: PUT /aiops/api/v2/configuration/user-preferences/{user-id}/keys/{key}
# Body:     { "value": { "<key>": <value> } }
# This is a server-side upsert — the user-id and key are created if absent.
# The backup file stores { "items": [...] } where each item is a flat object of
# preference key/value pairs (e.g. { "fontSize": 16, "useRowColoring": true }).
# The GET response from the downstream user-config service does not include a
# userId field, so we use "me" as the user-id for all items (REST convention
# for the token-bearing authenticated user).
# ============================================
restore_user_preferences() {
    local input_file="${BACKUP_DIR}/user-preferences.json"
    local label="User preferences"

    if [[ ! -f "${input_file}" ]]; then
        echo "Skipping ${label} — file not found: user-preferences.json"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local item_count
    item_count=$(jq '.items | length' "${input_file}" 2>/dev/null || echo "0")

    if [[ "$item_count" -eq 0 ]]; then
        echo "Skipping ${label} — 0 items in backup"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    # Count total keys across all items for the progress line
    local total_keys
    total_keys=$(jq '[.items[] | keys | length] | add // 0' "${input_file}" 2>/dev/null || echo "0")

    echo "Restoring ${label} (${item_count} item(s), ${total_keys} key(s))..."

    if [[ "$DRY_RUN" == "true" ]]; then
        echo "  [dry-run] Would PUT ${total_keys} key(s) to /aiops/api/v2/configuration/user-preferences/me/keys/{key}"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
        return 0
    fi

    local success=0
    local failed=0

    local tmp_payload
    tmp_payload=$(mktemp)
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_payload}'" RETURN

    for i in $(seq 0 $(( item_count - 1 ))); do
        local keys
        keys=$(jq -r ".items[$i] | keys[]" "${input_file}" 2>/dev/null || true)

        while IFS= read -r key; do
            # Build body: { "value": { "<key>": <value> } }
            jq --arg k "$key" --argjson idx "$i" \
                '{"value": {($k): .items[$idx][$k]}}' \
                "${input_file}" > "${tmp_payload}"

            TOTAL_ATTEMPTED=$(( TOTAL_ATTEMPTED + 1 ))

            local resp_body
            resp_body=$(mktemp)
            HTTP_CODE=$(curl -k -X PUT \
                "${CLUSTER_CPD_ENDPOINT}/aiops/api/v2/configuration/user-preferences/me/keys/${key}" \
                --header "Content-Type: application/json" \
                --header "Authorization: Bearer ${JWT_TOKEN}" \
                --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                --data "@${tmp_payload}" \
                --write-out "%{http_code}" \
                --silent \
                --output "${resp_body}")

            if [[ "${HTTP_CODE}" -ge 200 && "${HTTP_CODE}" -lt 300 ]]; then
                success=$(( success + 1 ))
                TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 ))
            else
                failed=$(( failed + 1 ))
                echo "  Warning: HTTP ${HTTP_CODE} for key '${key}' (item index ${i})"
                echo "    Response: $(cat "${resp_body}" 2>/dev/null | head -c 300)"
            fi
            rm -f "${resp_body}"
        done <<< "$keys"
    done

    echo "  ${success}/${total_keys} key(s) restored successfully"
    if [[ $failed -gt 0 ]]; then
        echo "  Warning: ${failed} key(s) failed to restore"
    fi
}

# ============================================
# Installation: Installation CR + ConfigMaps (Kubernetes resources)
#
# Unlike the other resources this uses oc / yq, not the REST APIs, and it updates
# in place with server-side apply; nothing is deleted on the target.
# Everything is read, verified and transformed BEFORE anything is applied, so an
# error in those steps leaves the cluster untouched. Blockers (product version or
# spec.size mismatch) stop the installation resource as a whole. An error only
# skips this resource: it is logged, the other resources continue and the exit
# code is not changed.
#
# PARTIAL APPLY: the applies are separate oc calls and are not atomic. If one fails
# after an earlier one succeeded, the cluster is left partially updated (no rollback)
# and the remaining applies are skipped. Re-running is safe because server-side
# apply is idempotent. For a rollback point run "backup.sh --cluster backup" first.
# ============================================
# Usage: apply_installation_yaml <label> <yaml>   (returns 1 to stop the installation resource)
apply_installation_yaml() {
    local label="$1" yaml="$2" rc=0
    if ! yaml_is_empty "$yaml" && [[ "$DRY_RUN" != "true" ]]; then
        TOTAL_ATTEMPTED=$(( TOTAL_ATTEMPTED + 1 ))
    fi
    apply_kube_yaml "$label" "$yaml" || rc=$?
    case "$rc" in
        0) TOTAL_SUCCESS=$(( TOTAL_SUCCESS + 1 )) ;;
        2) TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 )) ;;
        *) return 1 ;;
    esac
}

# Reads a backup yaml file into the variable named by $2. The backup always writes all
# six files (empty when the resource was optional and missing), so a missing file means
# an incomplete backup.
read_installation_backup_file() {
    local file="$1" var="$2"
    if [[ ! -f "${BACKUP_DIR}/${file}" ]]; then
        installation_error "${file} is missing from the backup folder (incomplete backup)"
        return 1
    fi
    printf -v "$var" '%s' "$(cat "${BACKUP_DIR}/${file}")"
}

restore_installation() {
    echo "Restoring Installation resources..."
    local ns="${CLUSTER_NAMESPACE}"
    local source_installation source_product source_ncodl source_size_profile source_ui_config source_feature_flag
    local target_installation target_product
    local new_installation current_projected new_ncodl new_size_profile new_ui_config new_feature_flag
    local source_overrides new_overrides overrides_name

    # --- VERIFICATION (nothing is changed) ---
    installation_check_tools || return 0
    load_installation_allowlist || return 0

    target_installation=$(get_installation_cr "$ns") || return 0
    if yaml_is_empty "$target_installation"; then
        installation_error "The target cluster's Installation could not be found"
        return 0
    fi
    target_product=$(get_configmap "$ns" "product-configmap") || return 0
    if yaml_is_empty "$target_product"; then
        installation_error "The target cluster's product ConfigMap could not be found"
        return 0
    fi

    read_installation_backup_file "${INSTALLATION_PRODUCT_FILE}" source_product || return 0
    if yaml_is_empty "$source_product"; then
        installation_error "The backup's product ConfigMap is missing"
        return 0
    fi
    read_installation_backup_file "${INSTALLATION_FILE}" source_installation || return 0
    if yaml_is_empty "$source_installation"; then
        installation_error "The backup's Installation is missing"
        return 0
    fi

    # Blockers: these stop the installation resource only (not filters, views, and so on)
    is_product_version_compatible "$source_product" "$target_product" || return 0
    is_installation_compatible "$source_installation" "$target_installation" || return 0

    # --- LOAD the ConfigMaps from the backup ---
    read_installation_backup_file "${INSTALLATION_NCODL_FILE}" source_ncodl || return 0
    read_installation_backup_file "${INSTALLATION_SIZE_PROFILE_FILE}" source_size_profile || return 0
    read_installation_backup_file "${INSTALLATION_UI_CONFIG_FILE}" source_ui_config || return 0
    read_installation_backup_file "${INSTALLATION_FEATURE_FLAG_FILE}" source_feature_flag || return 0
    read_installation_backup_file "${INSTALLATION_RESOURCE_OVERRIDES_FILE}" source_overrides || return 0

    # spec.resourceOverrides is optional, but when the backed up Installation sets it the ConfigMap
    # must be in the backup. Otherwise stop before anything is applied.
    overrides_name=$(get_resource_overrides_configmap_name "$source_installation") || return 0
    if [[ -n "$overrides_name" ]] && yaml_is_empty "$source_overrides"; then
        installation_error "The ConfigMap ${overrides_name} referenced by spec.resourceOverrides is missing from the backup"
        return 0
    fi

    # --- TRANSFORMATION ---
    new_installation=$(transform_installation "$source_installation" "$target_installation" "$ns") || return 0
    new_ncodl=$(transform_configmap "$ns" "$source_ncodl") || return 0
    new_size_profile=$(transform_configmap "$ns" "$source_size_profile") || return 0
    new_ui_config=$(transform_configmap "$ns" "$source_ui_config") || return 0
    new_feature_flag=$(transform_configmap "$ns" "$source_feature_flag") || return 0
    new_overrides=$(transform_configmap "$ns" "$source_overrides") || return 0

    # --- DIFF FOR LOGS ---
    # Project the target's current Installation through the same allow list so only the managed fields are compared
    current_projected=$(transform_installation "$target_installation" "$target_installation" "$ns") || return 0
    echo "  Installation changes (allow listed fields only):"
    echo "  (Note: Fields present on the target cluster but omitted in the backup are preserved and will not be deleted for safety)"
    diff_yaml "$current_projected" "$new_installation" | sed 's/^/    /'

    # --- APPLY ---
    # The Custom Properties ConfigMap is applied first because the Installation refers to it
    apply_installation_yaml "ConfigMap (Custom Properties)" "$new_ncodl" || return 0
    # The resource overrides ConfigMap is also referenced by the Installation, so it goes before it
    apply_installation_yaml "ConfigMap (Resource Overrides)" "$new_overrides" || return 0
    # Nothing to change on the Installation: do not call the API at all
    if yaml_equal "$current_projected" "$new_installation"; then
        echo "  Skipping Installation — no changes to the allow listed fields"
        TOTAL_SKIPPED=$(( TOTAL_SKIPPED + 1 ))
    else
        apply_installation_yaml "Installation" "$new_installation" || return 0
    fi
    # These do not depend on the Installation. If the Installation apply failed they are not attempted
    apply_installation_yaml "ConfigMap aiops-custom-size-profile" "$new_size_profile" || return 0
    apply_installation_yaml "ConfigMap aiops-ui-configurations" "$new_ui_config" || return 0
    apply_installation_yaml "ConfigMap feature-flag-configmap" "$new_feature_flag" || return 0
}

# ============================================
# Run the selected resources, in registry order
# ============================================
# A resource is "in the backup" when it appears in backup-metadata.json
# (.resources). Backups without a manifest fall back to file presence.
resource_in_backup() {
    local id="$1" f
    if [[ -f "${METADATA_FILE}" ]] && jq -e '.resources | type == "array"' "${METADATA_FILE}" >/dev/null 2>&1; then
        jq -e --arg r "$id" '.resources | index($r) != null' "${METADATA_FILE}" >/dev/null 2>&1
        return $?
    fi
    for f in $(resource_files "$id"); do
        if [[ -f "${BACKUP_DIR}/${f}" ]]; then
            return 0
        fi
    done
    return 1
}

NOT_IN_BACKUP=()
for resource_id in ${ALL_RESOURCES}; do
    resource_selected "$resource_id" || continue
    if ! resource_in_backup "$resource_id"; then
        echo "Skipping $(resource_description "$resource_id") — not in backup"
        NOT_IN_BACKUP+=("$resource_id")
        continue
    fi
    case "$resource_id" in
        algorithms)           restore_algorithms ;;
        connections)          restore_connections_group ;;
        filters)              restore_items "Filters" "/aiops/api/v2/configuration/filters" "filters.json" ;;
        menus)                restore_items "Menus" "/aiops/api/v2/configuration/menus" "menus.json" ;;
        tools)                restore_items "Tools" "/aiops/api/v2/configuration/tools" "tools.json" ;;
        policies)             restore_policies ;;
        runbooks)             restore_runbooks ;;
        actions)              restore_actions ;;
        topology)             resolve_topology_endpoint
                              restore_file "Topology configuration" "POST" "${TOPOLOGY_API_BASE}/restore" "topology.json" ;;
        training-definitions) restore_items "Training definitions" "/aiops/api/v2/configuration/training-definitions" "training-definitions.json" ;;
        user-preferences)     restore_user_preferences ;;
        views)                restore_items "Views" "/aiops/api/v2/configuration/views" "views.json" ;;
        installation)         restore_installation ;;
    esac
done

# ============================================
# Summary
# ============================================
echo ""
echo "============================================"
echo " Restore complete"
echo "============================================"
echo " Target cluster  : ${TARGET_CLUSTER}"
echo " Backup directory: ${BACKUP_DIR}"
echo " Resources       : ${SELECTED_RESOURCES}"
if [[ ${#NOT_IN_BACKUP[@]} -gt 0 ]]; then
    echo " Not in backup   : ${NOT_IN_BACKUP[*]}"
fi

if [[ "$DRY_RUN" == "true" ]]; then
    echo " Mode            : DRY RUN (no changes made)"
else
    echo " Attempted       : ${TOTAL_ATTEMPTED}"
    echo " Succeeded       : ${TOTAL_SUCCESS}"
    echo " Skipped         : ${TOTAL_SKIPPED}"
fi
echo ""
