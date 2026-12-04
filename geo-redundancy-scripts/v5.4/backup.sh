#!/usr/bin/env bash
#
# © Copyright IBM Corp. 2026
#
# Version: 5.4+
# For use with IBM Cloud Pak for AIOps 5.4.0 and later.
# For older releases use the scripts in ../v1/.
#
# Exports restorable configuration data from a cluster to a local directory.
# The output directory is suitable for committing to a git repository.
# By default every resource below is exported; use --include / --exclude to
# select a subset and --list-resources to print the valid resource IDs.
#
#
# Resources exported:
#   - Algorithms
#   - Connections (v1 external API, and connections via rb endpoint using oc exec into aimanager-aio-controller pod)
#   - Filters
#   - Menus
#   - Tools
#   - Policies
#   - Runbooks
#   - Actions
#   - Topology configuration
#   - Training definitions
#   - User preferences
#   - Views
#   - Installation (Installation CR and its ConfigMaps, saved as yaml; needs oc and yq)
#
# Resources deliberately excluded:
#   - Alerts     (runtime operational data)
#   - Events     (runtime operational data)
#   - Incidents  (runtime operational data)
#   - Metering   (billing / observability data)
#   - Runbook executions (runtime state)
#   - Policy IDs / status / timeline (derived / runtime)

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
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Export restorable configuration data from the specified cluster."
    echo "Output is written to a timestamped directory that can be committed to git."
    echo "By default every resource is exported."
    echo ""
    echo "Options:"
    echo "  --cluster CLUSTER    Specify cluster: primary (default) or backup"
    echo "  --config FILE        Path to config file (default: ./geo_config.env)"
    echo "  --output DIR         Output directory (default: ./backup-<timestamp>)"
    echo "  --include LIST       Comma-separated resource IDs to back up (only these)"
    echo "  --exclude LIST       Comma-separated resource IDs to leave out (all others)"
    echo "                       --include and --exclude cannot be used together"
    echo "  --list-resources     Print the valid resource IDs and exit"
    echo "  --debug              Print the full URL and raw response for every API call"
    echo "  -h, --help           Show this help message"
    echo ""
    echo "Examples:"
    echo "  $0                                           # Backup from primary cluster"
    echo "  $0 --cluster backup                          # Backup from backup cluster"
    echo "  $0 --output ./my-backup                      # Use custom output directory"
    echo "  $0 --include filters,views,policies          # Back up only these resources"
    echo "  $0 --exclude policies                        # Back up everything except policies"
    echo "  $0 --list-resources                          # Show valid resource IDs"
    echo "  $0 --debug                                   # Show full API request/response detail"
    echo "  $0 --config /path/to/config.env --cluster backup"
    exit 0
}

# ============================================
# Parse command line arguments
# ============================================
parse_result=0
parse_arguments "primary" "$@" || parse_result=$?

if [[ $parse_result -eq 1 ]]; then
    show_usage
elif [[ $parse_result -eq 2 ]]; then
    exit 1
fi

SOURCE_CLUSTER="$SELECTED_CLUSTER"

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

# Validate the selection before any login or API call. Backup default is all resources.
resolve_resource_selection "$ALL_RESOURCES" || exit 1

# Check REMAINING_ARGS for --output and --debug
OUTPUT_DIR=""
DEBUG=false
remaining_idx=0
while [[ $remaining_idx -lt ${#REMAINING_ARGS[@]} ]]; do
    arg="${REMAINING_ARGS[$remaining_idx]}"
    if [[ "$arg" == "--output" ]]; then
        remaining_idx=$(( remaining_idx + 1 ))
        if [[ $remaining_idx -ge ${#REMAINING_ARGS[@]} ]]; then
            echo "Error: --output requires a directory path"
            exit 1
        fi
        OUTPUT_DIR="${REMAINING_ARGS[$remaining_idx]}"
    elif [[ "$arg" == "--debug" ]]; then
        DEBUG=true
    fi
    remaining_idx=$(( remaining_idx + 1 ))
done

if [[ -z "$OUTPUT_DIR" ]]; then
    OUTPUT_DIR="./backup-$(date +%Y%m%d-%H%M%S)"
fi

# ============================================
# Load configuration and login
# ============================================
load_geo_config

CLUSTER_DISPLAY=$(echo "$SOURCE_CLUSTER" | tr '[:lower:]' '[:upper:]')
echo "NOTE:"
echo "    If you are using these scripts to replicate data, use aiopsctl’s exchange-token (https://github.com/IBM/aiopsctl) to ensure the connector’s encryption key"
echo "    gets copied over to the other cluster."
echo "    Both clusters must have the same key to decrypt all the connectors' encrypted data. If the system is clean installed you must have a backup of the"
echo "    aiopsedge-config-encryption-key secret and restore it prior to running the restore script."
echo ""

echo "Backing up configuration from ${CLUSTER_DISPLAY} cluster..."
echo "Selected resources: ${SELECTED_RESOURCES}"
login_and_get_token "$SOURCE_CLUSTER"

# ============================================
# Prepare output directory
# ============================================
mkdir -p "${OUTPUT_DIR}"
echo "Output directory: ${OUTPUT_DIR}"
echo ""

SKIPPED_RESOURCES=()
TOPOLOGY_FAILED="false"

# ============================================
# Helper: fetch a resource from inside a pod via oc exec and save to file
# fetch_exec_resource <label> <pod_name> <namespace> <internal_path> <output_filename>
#
# Runs curl against https://localhost:9443<internal_path> from within the pod.
# The response is normalised to { "items": [...] } using the same logic as
# fetch_resource — arrays are wrapped directly, objects have .items extracted,
# and anything else is wrapped in a single-element array.
# ============================================
fetch_exec_resource() {
    local label="$1"
    local pod_name="$2"
    local namespace="$3"
    local internal_path="$4"
    local output_filename="$5"
    local tmp_file="${OUTPUT_DIR}/${output_filename}.tmp"
    local out_file="${OUTPUT_DIR}/${output_filename}"

    echo "Exporting ${label}..."

    if [[ "$DEBUG" == "true" ]]; then
        echo "  [debug] oc exec ${pod_name} -- curl -sk GET https://localhost:9443${internal_path}"
    fi

    # Append a unique delimiter + HTTP code after the body so we can split portably
    # without relying on GNU head -n -1 (unavailable on macOS).
    local delimiter="HTTPCODE"
    local raw_output
    raw_output=$(oc -n "${namespace}" exec "${pod_name}" -- \
        curl -sk -X GET "https://localhost:9443${internal_path}" \
        -H "x-tenantid: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
        -H "authorization: Bearer ${JWT_TOKEN}" \
        -H "Cache-Control: no-cache, no-store" \
        -w "HTTPCODE%{http_code}" 2>/dev/null || true)

    local HTTP_CODE
    HTTP_CODE="${raw_output##*HTTPCODE}"
    HTTP_CODE="${HTTP_CODE//[^0-9]/}"
    local response_body
    response_body="${raw_output%%HTTPCODE*}"

    if [[ "$DEBUG" == "true" ]]; then
        echo "  [debug] HTTP ${HTTP_CODE} — Response body:"
        echo "${response_body}"
        echo ""
    fi

    if [[ -z "$HTTP_CODE" ]]; then
        echo "  Warning: No HTTP response received for ${label} — skipping"
        SKIPPED_RESOURCES+=("${label} (no response)")
        return
    fi

    if [[ "${HTTP_CODE}" -eq 401 || "${HTTP_CODE}" -eq 403 ]]; then
        echo "  Error: HTTP ${HTTP_CODE} (auth failure) while exporting ${label} — aborting"
        echo "  Response body: ${response_body}"
        exit 1
    fi

    if [[ "${HTTP_CODE}" -ge 200 && "${HTTP_CODE}" -lt 300 ]]; then
        echo "${response_body}" > "${tmp_file}"
        # Normalise: array → wrap directly; object → extract .items; fallback → single-element array
        if jq '{"items": (if type == "array" then . else .items // [.] end)}' \
                "${tmp_file}" > "${out_file}" 2>/dev/null; then
            rm -f "${tmp_file}"
        else
            echo "  Error: ${label} returned non-JSON (HTTP ${HTTP_CODE})"
            echo "  Response body (first 500 chars): $(echo "${response_body}" | head -c 500)"
            rm -f "${tmp_file}"
            exit 1
        fi
        local item_count
        item_count=$(jq '.items | length' "${out_file}" 2>/dev/null || echo "?")
        echo "  OK — ${item_count} item(s) → ${output_filename}"
    else
        echo "  Warning: HTTP ${HTTP_CODE} while exporting ${label} — skipping"
        echo "  Response body: ${response_body}"
        SKIPPED_RESOURCES+=("${label} (HTTP ${HTTP_CODE})")
    fi
}

# ============================================
# Helper: fetch a resource collection and save to file
# fetch_resource <label> <api_path> <output_filename> [<jq_items_expr>]
#
# <jq_items_expr> is a jq expression that extracts the items array from the
# raw API response.  It defaults to ".items" which suits most v2 endpoints.
# Override it for endpoints whose response uses a different top-level key,
# e.g. ".filters" for the filters API or ".menus" for menus.
# The file is always saved as { "items": [...] } so restore.sh can rely on
# a consistent shape regardless of what the individual API returns.
# ============================================
fetch_resource() {
    local label="$1"
    local api_path="$2"
    local output_filename="$3"
    local jq_items_expr="${4:-.items}"
    local tmp_file="${OUTPUT_DIR}/${output_filename}.tmp"
    local out_file="${OUTPUT_DIR}/${output_filename}"
    local full_url="${CLUSTER_CPD_ENDPOINT}${api_path}"

    echo "Exporting ${label}..."

    if [[ "$DEBUG" == "true" ]]; then
        echo "  [debug] GET ${full_url}"
    fi

    # Write body to tmp_file; capture HTTP status code on stdout.
    # --verbose goes to stderr (the terminal directly) so it never contaminates
    # the HTTP_CODE capture. || true prevents set -e on non-2xx.
    if [[ "$DEBUG" == "true" ]]; then
        HTTP_CODE=$(curl -k --compressed -X GET "${full_url}" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --output "${tmp_file}" \
            --write-out "%{http_code}" \
            --verbose 2>/dev/tty || true)
    else
        HTTP_CODE=$(curl -k --compressed -X GET "${full_url}" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --output "${tmp_file}" \
            --write-out "%{http_code}" \
            --silent 2>/dev/null || true)
    fi

    if [[ "$DEBUG" == "true" && -f "${tmp_file}" ]]; then
        echo "  [debug] Response body:"
        cat "${tmp_file}"
        echo ""
    fi

    # Strip any stray non-digit characters defensively
    HTTP_CODE="${HTTP_CODE//[^0-9]/}"

    if [[ -z "$HTTP_CODE" ]]; then
        echo "  Warning: No HTTP response received for ${label} — skipping"
        echo "  Response body: $(cat "${tmp_file}" 2>/dev/null || true)"
        rm -f "${tmp_file}"
        SKIPPED_RESOURCES+=("${label} (no response)")
        return
    fi

    if [[ "${HTTP_CODE}" -ge 200 && "${HTTP_CODE}" -lt 300 ]]; then
        # Normalise to { "items": [...] } so restore.sh always sees a consistent shape.
        if jq "{\"items\": (${jq_items_expr})}" "${tmp_file}" > "${out_file}" 2>/dev/null; then
            rm -f "${tmp_file}"
        else
            echo "  Error: API returned non-JSON for ${label} (HTTP ${HTTP_CODE})"
            echo "  Response body (first 500 chars):"
            head -c 500 "${tmp_file}"
            echo ""
            rm -f "${tmp_file}"
            exit 1
        fi
        local item_count
        item_count=$(jq '.items | length' "${out_file}" 2>/dev/null || echo "?")
        echo "  OK — ${item_count} item(s) → ${output_filename}"
    elif [[ "${HTTP_CODE}" -eq 401 || "${HTTP_CODE}" -eq 403 ]]; then
        echo "  Error: HTTP ${HTTP_CODE} (auth failure) while exporting ${label} — aborting"
        echo "  Response body:"
        cat "${tmp_file}" 2>/dev/null || true
        echo ""
        rm -f "${tmp_file}"
        exit 1
    else
        echo "  Warning: HTTP ${HTTP_CODE} while exporting ${label} — skipping"
        echo "  Response body: $(cat "${tmp_file}" 2>/dev/null || true)"
        rm -f "${tmp_file}"
        SKIPPED_RESOURCES+=("${label} (HTTP ${HTTP_CODE})")
    fi
}

# ============================================
# Export each resource type
# ============================================

backup_algorithms() {
    fetch_resource \
        "Algorithms" \
        "/aiops/api/v2/configuration/algorithms" \
        "algorithms.json"
}

backup_connections() {
    # Connections use the v1 API (issue-resolution API) and require decryptFields=true
    # so that sensitive fields are exported in plaintext and can be re-imported.
    # The response shape is { items: [ { code, data: [ConnectionDto] } ] } — the
    # fetch_resource helper records .items | length which equals the number of
    # ConnectionsListResponseDto wrapper objects (one per connection type queried).
    fetch_resource \
        "Connections" \
        "/aiops/api/v1/configuration/connections?decryptFields=true" \
        "connections.json"

    AIOPS_CONTROLLER_POD=$(oc get pods -n "${CLUSTER_NAMESPACE}" --no-headers \
        -o custom-columns=":metadata.name" | grep "aimanager-aio-controller" | head -1)

    if [[ -z "$AIOPS_CONTROLLER_POD" ]]; then
        echo "Warning: No aimanager-aio-controller pod found in namespace ${CLUSTER_NAMESPACE} — skipping internal connections"
        SKIPPED_RESOURCES+=("Internal Connections v3 (pod not found)")
        SKIPPED_RESOURCES+=("Internal Connections runbooks (pod not found)")
    else
        echo "Using pod for internal connections: ${AIOPS_CONTROLLER_POD}"

        fetch_exec_resource \
            "Internal Connections (v3)" \
            "${AIOPS_CONTROLLER_POD}" \
            "${CLUSTER_NAMESPACE}" \
            "/v3/connections" \
            "connections-internal.json"

        fetch_exec_resource \
            "Internal Connections (runbooks)" \
            "${AIOPS_CONTROLLER_POD}" \
            "${CLUSTER_NAMESPACE}" \
            "/v1/runbooks/connections" \
            "connections-runbooks.json"
    fi
}

backup_filters() {
    fetch_resource \
        "Filters" \
        "/aiops/api/v2/configuration/filters?all=true" \
        "filters.json"
}

backup_menus() {
    fetch_resource \
        "Menus" \
        "/aiops/api/v2/configuration/menus?all=true" \
        "menus.json"
}

backup_tools() {
    fetch_resource \
        "Tools" \
        "/aiops/api/v2/configuration/tools?all=true" \
        "tools.json"
}

backup_policies() {
    # Policies: every endpoint caps at 10,000 items per request. Work around this by
    # fetching each state (draft/enabled/disabled/archived) in pages using
    # paginationFrom offset. States are mutually exclusive so combining them gives
    # the complete set. Each page is written to disk and all are merged at the end.
    echo "Exporting Policies..."
    POLICIES_OUT="${OUTPUT_DIR}/policies.json"
    POLICIES_TMP="${OUTPUT_DIR}/policies.json.tmp"
    POLICIES_PAGES_DIR="${OUTPUT_DIR}/policies-pages"
    POLICIES_BASE_URL="${CLUSTER_CPD_ENDPOINT}/aiops/api/v2/configuration/policies"
    POLICIES_PAGE_SIZE=5000
    policies_skipped=false
    policy_page_num=0

    mkdir -p "${POLICIES_PAGES_DIR}"

    for policy_state in draft enabled disabled archived; do
        state_offset=0
        state_total=0

        while true; do
            state_url="${POLICIES_BASE_URL}?state=${policy_state}&filter%5BpaginationResponseSize%5D=${POLICIES_PAGE_SIZE}&filter%5BpaginationFrom%5D=${state_offset}"

            if [[ "$DEBUG" == "true" ]]; then
                echo "  [debug] GET ${POLICIES_BASE_URL}?state=${policy_state}&filter[paginationResponseSize]=${POLICIES_PAGE_SIZE}&filter[paginationFrom]=${state_offset}"
                P_HTTP_CODE=$(curl -k --compressed --globoff -X GET "${state_url}" \
                    --header "Content-Type: application/json" \
                    --header "Authorization: Bearer ${JWT_TOKEN}" \
                    --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                    --output "${POLICIES_TMP}" \
                    --write-out "%{http_code}" \
                    --verbose 2>/dev/tty || true)
                echo "  [debug] Response body:"
                cat "${POLICIES_TMP}" 2>/dev/null || true
                echo ""
            else
                P_HTTP_CODE=$(curl -k --compressed --globoff -X GET "${state_url}" \
                    --header "Content-Type: application/json" \
                    --header "Authorization: Bearer ${JWT_TOKEN}" \
                    --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
                    --output "${POLICIES_TMP}" \
                    --write-out "%{http_code}" \
                    --silent 2>/dev/null || true)
            fi

            P_HTTP_CODE="${P_HTTP_CODE//[^0-9]/}"

            if [[ -z "$P_HTTP_CODE" || "${P_HTTP_CODE}" -eq 0 ]]; then
                echo "  Error: No HTTP response received for Policies (state=${policy_state} offset=${state_offset})"
                rm -f "${POLICIES_TMP}"; rm -rf "${POLICIES_PAGES_DIR}"; exit 1
            elif [[ "${P_HTTP_CODE}" -eq 401 || "${P_HTTP_CODE}" -eq 403 ]]; then
                echo "  Error: HTTP ${P_HTTP_CODE} (auth failure) while exporting Policies — aborting"
                cat "${POLICIES_TMP}" 2>/dev/null || true
                rm -f "${POLICIES_TMP}"; rm -rf "${POLICIES_PAGES_DIR}"; exit 1
            elif [[ "${P_HTTP_CODE}" -lt 200 || "${P_HTTP_CODE}" -ge 300 ]]; then
                echo "  Warning: HTTP ${P_HTTP_CODE} while exporting Policies (state=${policy_state} offset=${state_offset}) — skipping"
                rm -f "${POLICIES_TMP}"; rm -rf "${POLICIES_PAGES_DIR}"
                SKIPPED_RESOURCES+=("Policies (HTTP ${P_HTTP_CODE})")
                policies_skipped=true
                break 2
            fi

            if ! jq '.' "${POLICIES_TMP}" > /dev/null 2>&1; then
                echo "  Error: Policies API returned non-JSON for state=${policy_state} offset=${state_offset} (HTTP ${P_HTTP_CODE})"
                head -c 500 "${POLICIES_TMP}"; echo ""
                rm -f "${POLICIES_TMP}"; rm -rf "${POLICIES_PAGES_DIR}"; exit 1
            fi

            page_count=$(jq '.items | length' "${POLICIES_TMP}" 2>/dev/null || echo "0")
            jq '.items' "${POLICIES_TMP}" > "${POLICIES_PAGES_DIR}/page-${policy_page_num}.json"
            rm -f "${POLICIES_TMP}"

            state_total=$(( state_total + page_count ))
            state_offset=$(( state_offset + page_count ))
            policy_page_num=$(( policy_page_num + 1 ))

            if [[ "$page_count" -lt "$POLICIES_PAGE_SIZE" ]]; then
                break  # last page for this state
            fi
        done

        echo "  state=${policy_state}: ${state_total} item(s)"
    done

    if [[ "$policies_skipped" != "true" ]]; then
        jq -s '{"items": add}' "${POLICIES_PAGES_DIR}"/page-*.json > "${POLICIES_OUT}"
        rm -rf "${POLICIES_PAGES_DIR}"
        total_count=$(jq '.items | length' "${POLICIES_OUT}" 2>/dev/null || echo "?")
        echo "  OK — ${total_count} item(s) → policies.json"
    fi
}

backup_runbooks() {
    # Runbooks: use the v2 configuration API (GET /aiops/api/v2/configuration/runbooks).
    # This returns the native runbook format with real _runbookId UUIDs and real
    # automationId UUIDs in steps — exactly what restore.sh needs to inject _runbookId
    # for consistent IDs on 5.4.0+ and to remap automationId in pre-5.4.0 mode.
    # The response is { "items": [...] }; we strip the server-managed read-only fields
    # (keeping _runbookId which restore.sh uses as the client-provided ID on POST).
    echo "Exporting Runbooks..."
    RB_TMP="${OUTPUT_DIR}/runbooks.json.tmp"
    RB_OUT="${OUTPUT_DIR}/runbooks.json"
    RB_URL="${CLUSTER_CPD_ENDPOINT}/aiops/api/v2/configuration/runbooks"

    if [[ "$DEBUG" == "true" ]]; then
        echo "  [debug] GET ${RB_URL}"
        RB_HTTP_CODE=$(curl -k --compressed -X GET "${RB_URL}" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --output "${RB_TMP}" \
            --write-out "%{http_code}" \
            --verbose 2>/dev/tty || true)
        echo "  [debug] Response body:"
        cat "${RB_TMP}" 2>/dev/null || true
        echo ""
    else
        RB_HTTP_CODE=$(curl -k --compressed -X GET "${RB_URL}" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --output "${RB_TMP}" \
            --write-out "%{http_code}" \
            --silent 2>/dev/null || true)
    fi

    RB_HTTP_CODE="${RB_HTTP_CODE//[^0-9]/}"

    if [[ "${RB_HTTP_CODE}" -ge 200 && "${RB_HTTP_CODE}" -lt 300 ]]; then
        # Strip server-managed read-only fields; keep _runbookId for restore.
        # readOnly is a nested object in the v2 response — strip it at the item level too.
        # Coerce draft from the string "true"/"false" the API sometimes returns to a bool.
        if jq '{
            "items": [
                .items[] |
                del(._id, ._rev, ._tenantId, ._dataModel, ._createdAt, ._modifiedAt,
                    ._createdBy, ._modifiedBy, ._version, ._state, ._isLatest,
                    ._type, ._canBeAutomated, .stats, .executions,
                    .canBeAutomated, .readOnly, .exampleName) |
                if .draft != null then .draft = (.draft == true or .draft == "true") else . end
            ]
        }' "${RB_TMP}" > "${RB_OUT}" 2>/dev/null; then
            rm -f "${RB_TMP}"
        else
            echo "  Error: Runbooks API returned non-JSON (HTTP ${RB_HTTP_CODE})"
            echo "  Response body (first 500 chars):"
            head -c 500 "${RB_TMP}"
            echo ""
            rm -f "${RB_TMP}"
            exit 1
        fi
        local_item_count=$(jq '.items | length' "${RB_OUT}" 2>/dev/null || echo "?")
        echo "  OK — ${local_item_count} item(s) → runbooks.json"
    elif [[ "${RB_HTTP_CODE}" -eq 401 || "${RB_HTTP_CODE}" -eq 403 ]]; then
        echo "  Error: HTTP ${RB_HTTP_CODE} (auth failure) while exporting Runbooks — aborting"
        echo "  Response body:"
        cat "${RB_TMP}" 2>/dev/null || true
        echo ""
        rm -f "${RB_TMP}"
        exit 1
    else
        echo "  Warning: HTTP ${RB_HTTP_CODE} while exporting Runbooks — skipping"
        echo "  Response body: $(cat "${RB_TMP}" 2>/dev/null || true)"
        rm -f "${RB_TMP}"
        SKIPPED_RESOURCES+=("Runbooks (HTTP ${RB_HTTP_CODE})")
    fi
}

backup_actions() {
    # Actions (RBA terminology for Tools): use the RBA v1 API.
    # The response is { "actions": [...] }; normalise to { "items": [...] } on save.
    # _actionId and _state are intentionally retained: restore.sh reads _actionId to
    # inject "actionId" for consistent IDs on 5.4.0+ and _state to append ?publish=true
    # when the source action was published.  Only .stats is stripped at backup time.
    echo "Exporting Actions..."
    ACT_TMP="${OUTPUT_DIR}/actions.json.tmp"
    ACT_OUT="${OUTPUT_DIR}/actions.json"
    ACT_URL="${CLUSTER_CPD_ENDPOINT}/aiops/api/story-manager/rba/v1/actions"

    if [[ "$DEBUG" == "true" ]]; then
        echo "  [debug] GET ${ACT_URL}"
        ACT_HTTP_CODE=$(curl -k --compressed -X GET "${ACT_URL}" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --output "${ACT_TMP}" \
            --write-out "%{http_code}" \
            --verbose 2>/dev/tty || true)
        echo "  [debug] Response body:"
        cat "${ACT_TMP}" 2>/dev/null || true
        echo ""
    else
        ACT_HTTP_CODE=$(curl -k --compressed -X GET "${ACT_URL}" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --output "${ACT_TMP}" \
            --write-out "%{http_code}" \
            --silent 2>/dev/null || true)
    fi

    ACT_HTTP_CODE="${ACT_HTTP_CODE//[^0-9]/}"

    if [[ "${ACT_HTTP_CODE}" -ge 200 && "${ACT_HTTP_CODE}" -lt 300 ]]; then
        # Response is { "actions": [...] } — normalise to { "items": [...] } and strip
        # server-computed fields that the POST /actions endpoint rejects on restore.
        if jq '{"items": [.actions[] | del(.stats)]}' "${ACT_TMP}" > "${ACT_OUT}" 2>/dev/null; then
            rm -f "${ACT_TMP}"
        else
            echo "  Error: Actions API returned non-JSON (HTTP ${ACT_HTTP_CODE})"
            echo "  Response body (first 500 chars):"
            head -c 500 "${ACT_TMP}"
            echo ""
            rm -f "${ACT_TMP}"
            exit 1
        fi

        # Enrich HTTP actions that have hasPassword=true with password from CouchDB
        action_ids_with_pwd=$(jq -r '.items[] | select(.http.hasPassword == true) | ._actionId' "${ACT_OUT}" 2>/dev/null || true)
        if [[ -n "$action_ids_with_pwd" ]]; then
            echo "  Enriching HTTP action passwords from CouchDB..."
            couch_pod=$(oc get pods -n "${CLUSTER_NAMESPACE}" -l app.kubernetes.io/name=IssueResolutionCoreCouchDB \
                --no-headers -o custom-columns=":metadata.name" 2>/dev/null | head -1 || true)
            if [[ -z "$couch_pod" ]]; then
                couch_pod=$(oc get pods -n "${CLUSTER_NAMESPACE}" --no-headers \
                    -o custom-columns=":metadata.name" 2>/dev/null | grep "couchdb" | head -1 || true)
            fi

            couch_pass=$(oc get secret -n "${CLUSTER_NAMESPACE}" aiops-ir-core-couchdb \
                -o go-template='{{.data.admin_password | base64decode}}' 2>/dev/null || true)

            if [[ -n "$couch_pod" && -n "$couch_pass" ]]; then
                couch_db=$(oc exec -n "${CLUSTER_NAMESPACE}" "${couch_pod}" -c db -- \
                    curl -sk -u "admin:${couch_pass}" 'https://localhost:6984/_all_dbs' 2>/dev/null \
                    | jq -r '.[] | select(endswith("rba-as"))' 2>/dev/null | head -1 || true)

                if [[ -n "$couch_db" ]]; then
                    for action_id in ${action_ids_with_pwd}; do
                        doc=$(oc exec -n "${CLUSTER_NAMESPACE}" "${couch_pod}" -c db -- curl -sk \
                            -u "admin:${couch_pass}" \
                            -H "Content-Type: application/json" \
                            "https://localhost:6984/${couch_db}/_find" \
                            -d "{\"selector\":{\"automationId\":\"${action_id}\",\"version\":{\"\$gt\":0}}}" 2>/dev/null \
                            | jq '.docs | max_by(.version)' 2>/dev/null || true)

                        extracted_pwd=$(echo "$doc" | jq -r '.fields[]? | select(.name == "authen").value | fromjson? | .password // empty' 2>/dev/null || true)

                        if [[ -n "$extracted_pwd" ]]; then
                            jq --arg aid "$action_id" --arg pwd "$extracted_pwd" \
                                '(.items[] | select(._actionId == $aid).http) |= ({"password": $pwd} + .)' \
                                "${ACT_OUT}" > "${ACT_OUT}.tmp" && mv "${ACT_OUT}.tmp" "${ACT_OUT}"
                            echo "    Added password for action: ${action_id}"
                        else
                            echo "    Warning: Could not extract password for action: ${action_id}"
                        fi
                    done
                else
                    echo "    Warning: Could not find rba-as database in CouchDB"
                fi
            else
                echo "    Warning: CouchDB pod or credentials not found — passwords not backed up"
            fi
        fi

        local_item_count=$(jq '.items | length' "${ACT_OUT}" 2>/dev/null || echo "?")
        echo "  OK — ${local_item_count} item(s) → actions.json"
    elif [[ "${ACT_HTTP_CODE}" -eq 401 || "${ACT_HTTP_CODE}" -eq 403 ]]; then
        echo "  Error: HTTP ${ACT_HTTP_CODE} (auth failure) while exporting Actions — aborting"
        echo "  Response body:"
        cat "${ACT_TMP}" 2>/dev/null || true
        echo ""
        rm -f "${ACT_TMP}"
        exit 1
    else
        echo "  Warning: HTTP ${ACT_HTTP_CODE} while exporting Actions — skipping"
        echo "  Response body: $(cat "${ACT_TMP}" 2>/dev/null || true)"
        rm -f "${ACT_TMP}"
        SKIPPED_RESOURCES+=("Actions (HTTP ${ACT_HTTP_CODE})")
    fi
}

backup_training_definitions() {
    fetch_resource \
        "Training definitions" \
        "/aiops/api/v2/configuration/training-definitions" \
        "training-definitions.json"
}

backup_user_preferences() {
    fetch_resource \
        "User preferences" \
        "/aiops/api/v2/configuration/user-preferences" \
        "user-preferences.json" \
        ".items"
}

backup_views() {
    fetch_resource \
        "Views" \
        "/aiops/api/v2/configuration/views?all=true" \
        "views.json"
}

backup_topology() {
    # Topology uses a dedicated backup endpoint that returns the full config blob
    echo "Exporting Topology configuration..."
    TOPOLOGY_TMP="${OUTPUT_DIR}/topology.json.tmp"
    TOPOLOGY_OUT="${OUTPUT_DIR}/topology.json"
    # Path differs by release (5.1.x vs 5.2.0+); sets TOPOLOGY_API_BASE
    resolve_topology_endpoint
    TOPO_URL="${CLUSTER_CPD_ENDPOINT}${TOPOLOGY_API_BASE}/backup"

    if [[ "$DEBUG" == "true" ]]; then
        echo "  [debug] GET ${TOPO_URL}"
    fi

    if [[ "$DEBUG" == "true" ]]; then
        TOPO_HTTP_CODE=$(curl -k --compressed -X GET "${TOPO_URL}" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --output "${TOPOLOGY_TMP}" \
            --write-out "%{http_code}" \
            --verbose 2>/dev/tty || true)
        echo "  [debug] Response body:"
        cat "${TOPOLOGY_TMP}" 2>/dev/null || true
        echo ""
    else
        TOPO_HTTP_CODE=$(curl -k --compressed -X GET "${TOPO_URL}" \
            --header "Content-Type: application/json" \
            --header "Authorization: Bearer ${JWT_TOKEN}" \
            --header "X-TenantID: cfd95b7e-3bc7-4006-a4a8-a73a79c71255" \
            --output "${TOPOLOGY_TMP}" \
            --write-out "%{http_code}" \
            --silent 2>/dev/null || true)
    fi

    TOPO_HTTP_CODE="${TOPO_HTTP_CODE//[^0-9]/}"

    if [[ "${TOPO_HTTP_CODE}" -ge 200 && "${TOPO_HTTP_CODE}" -lt 300 ]]; then
        if jq '.' "${TOPOLOGY_TMP}" > "${TOPOLOGY_OUT}" 2>/dev/null; then
            rm -f "${TOPOLOGY_TMP}"
        else
            echo "  Error: Topology API returned non-JSON (HTTP ${TOPO_HTTP_CODE})"
            echo "  Response body (first 500 chars):"
            head -c 500 "${TOPOLOGY_TMP}"
            echo ""
            rm -f "${TOPOLOGY_TMP}"
            exit 1
        fi
        echo "  OK → topology.json"
    elif [[ "${TOPO_HTTP_CODE}" -eq 401 || "${TOPO_HTTP_CODE}" -eq 403 ]]; then
        echo "  Error: HTTP ${TOPO_HTTP_CODE} (auth failure) while exporting Topology — aborting"
        echo "  Response body:"
        cat "${TOPOLOGY_TMP}" 2>/dev/null || true
        echo ""
        rm -f "${TOPOLOGY_TMP}"
        exit 1
    else
        echo "  Warning: HTTP ${TOPO_HTTP_CODE} while exporting Topology — skipping"
        echo "  Response body: $(cat "${TOPOLOGY_TMP}" 2>/dev/null || true)"
        rm -f "${TOPOLOGY_TMP}"
        SKIPPED_RESOURCES+=("Topology (HTTP ${TOPO_HTTP_CODE})")
        # A backup silently missing topology is easy to overlook — fail the run at the end
        TOPOLOGY_FAILED="true"
    fi
}

backup_installation() {
    # Kubernetes resources, read with oc. Nothing is validated here; restore.sh does that.
    # Everything is collected first and the files are written at the end, so an error
    # leaves no installation files behind (and it is not listed in backup-metadata.json).
    # An error only skips this resource; the other resources continue.
    echo "Exporting Installation resources..."

    local ns="${CLUSTER_NAMESPACE}"
    local installation_yaml product_yaml size_profile_yaml ui_config_yaml feature_flag_yaml
    local ncodl_name ncodl_yaml=""
    local overrides_name overrides_yaml=""

    if ! installation_check_tools; then
        SKIPPED_RESOURCES+=("Installation (missing tool)")
        return 0
    fi

    installation_yaml=$(get_installation_cr "$ns") || { SKIPPED_RESOURCES+=("Installation (read failed)"); return 0; }
    if yaml_is_empty "$installation_yaml"; then
        installation_error "The Installation could not be found"
        SKIPPED_RESOURCES+=("Installation (not found)")
        return 0
    fi

    product_yaml=$(get_configmap "$ns" "product-configmap") || { SKIPPED_RESOURCES+=("Installation (read failed)"); return 0; }
    if yaml_is_empty "$product_yaml"; then
        installation_error "The product ConfigMap could not be found"
        SKIPPED_RESOURCES+=("Installation (product ConfigMap not found)")
        return 0
    fi

    # These ConfigMaps are optional: not found is allowed (saved as an empty file), an error is not
    size_profile_yaml=$(get_configmap "$ns" "aiops-custom-size-profile") || { SKIPPED_RESOURCES+=("Installation (read failed)"); return 0; }
    ui_config_yaml=$(get_configmap "$ns" "aiops-ui-configurations") || { SKIPPED_RESOURCES+=("Installation (read failed)"); return 0; }
    feature_flag_yaml=$(get_configmap "$ns" "feature-flag-configmap") || { SKIPPED_RESOURCES+=("Installation (read failed)"); return 0; }

    ncodl_name=$(get_properties_configmap_name "$installation_yaml") || { SKIPPED_RESOURCES+=("Installation (read failed)"); return 0; }
    if [[ -n "$ncodl_name" ]]; then
        ncodl_yaml=$(get_configmap "$ns" "$ncodl_name") || { SKIPPED_RESOURCES+=("Installation (read failed)"); return 0; }
        # The Installation points at this ConfigMap, so it must exist or the restored Installation would break
        if yaml_is_empty "$ncodl_yaml"; then
            installation_error "The ConfigMap ${ncodl_name} is missing"
            SKIPPED_RESOURCES+=("Installation (ConfigMap ${ncodl_name} missing)")
            return 0
        fi
    fi

    # spec.resourceOverrides is optional, but when set the ConfigMap it names must exist
    overrides_name=$(get_resource_overrides_configmap_name "$installation_yaml") || { SKIPPED_RESOURCES+=("Installation (read failed)"); return 0; }
    if [[ -n "$overrides_name" ]]; then
        overrides_yaml=$(get_configmap "$ns" "$overrides_name") || { SKIPPED_RESOURCES+=("Installation (read failed)"); return 0; }
        if yaml_is_empty "$overrides_yaml"; then
            installation_error "The ConfigMap ${overrides_name} referenced by spec.resourceOverrides is missing"
            SKIPPED_RESOURCES+=("Installation (ConfigMap ${overrides_name} missing)")
            return 0
        fi
    fi

    # Hard coded file names. Optional files that have no content are still written (empty)
    local file content
    for file in \
        "${INSTALLATION_FILE}" "${INSTALLATION_NCODL_FILE}" "${INSTALLATION_SIZE_PROFILE_FILE}" \
        "${INSTALLATION_UI_CONFIG_FILE}" "${INSTALLATION_FEATURE_FLAG_FILE}" "${INSTALLATION_PRODUCT_FILE}" \
        "${INSTALLATION_RESOURCE_OVERRIDES_FILE}"; do
        case "$file" in
            "${INSTALLATION_FILE}")              content="$installation_yaml" ;;
            "${INSTALLATION_NCODL_FILE}")        content="$ncodl_yaml" ;;
            "${INSTALLATION_SIZE_PROFILE_FILE}") content="$size_profile_yaml" ;;
            "${INSTALLATION_UI_CONFIG_FILE}")    content="$ui_config_yaml" ;;
            "${INSTALLATION_FEATURE_FLAG_FILE}") content="$feature_flag_yaml" ;;
            "${INSTALLATION_RESOURCE_OVERRIDES_FILE}") content="$overrides_yaml" ;;
            *)                                   content="$product_yaml" ;;
        esac
        if yaml_is_empty "$content"; then
            : > "${OUTPUT_DIR}/${file}" || true
        else
            printf '%s\n' "$content" > "${OUTPUT_DIR}/${file}" || true
        fi
        if [[ ! -f "${OUTPUT_DIR}/${file}" ]]; then
            installation_error "Could not write ${file} to the backup folder"
            local cleanup_file
            for cleanup_file in $(resource_files installation); do rm -f "${OUTPUT_DIR}/${cleanup_file}"; done
            SKIPPED_RESOURCES+=("Installation (write failed)")
            return 0
        fi
    done
    echo "  OK → $(resource_files installation | tr ' ' ',' | sed 's/,/, /g')"
}

# ============================================
# Run the selected resource exports
# ============================================
for resource_id in ${ALL_RESOURCES}; do
    if resource_selected "$resource_id"; then
        "backup_${resource_id//-/_}"
    fi
done

# ============================================
# Write backup metadata
# ============================================
# "resources" lists only the resources that were selected AND actually written,
# so restore.sh and readers can trust it.
BACKED_UP_RESOURCES=()
for resource_id in ${SELECTED_RESOURCES}; do
    for resource_file in $(resource_files "$resource_id"); do
        if [[ -f "${OUTPUT_DIR}/${resource_file}" ]]; then
            BACKED_UP_RESOURCES+=("$resource_id")
            break
        fi
    done
done
RESOURCES_JSON="[]"
if [[ ${#BACKED_UP_RESOURCES[@]} -gt 0 ]]; then
    RESOURCES_JSON=$(printf '%s\n' "${BACKED_UP_RESOURCES[@]}" | jq -R . | jq -s .)
fi
METADATA_FILE="${OUTPUT_DIR}/backup-metadata.json"
jq -n \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg cluster "${SOURCE_CLUSTER}" \
    --arg endpoint "${CLUSTER_CPD_ENDPOINT}" \
    --argjson resources "${RESOURCES_JSON}" \
    '{backup_timestamp: $ts, source_cluster: $cluster, cluster_endpoint: $endpoint, resources: $resources}' \
    > "${METADATA_FILE}"
echo ""
echo "Metadata written → backup-metadata.json"

# ============================================
# Summary
# ============================================
echo ""
echo "============================================"
echo " Backup complete"
echo "============================================"
echo " Source cluster  : ${SOURCE_CLUSTER}"
echo " Output directory: ${OUTPUT_DIR}"
echo " Files created:"
for f in "${OUTPUT_DIR}"/*.json "${OUTPUT_DIR}"/*.yaml; do
    if [[ -f "${f}" ]]; then
        echo "   $(basename "${f}")"
    fi
done
if [[ ${#SKIPPED_RESOURCES[@]} -gt 0 ]]; then
    echo ""
    echo " Skipped resources (not available on this cluster):"
    for r in "${SKIPPED_RESOURCES[@]}"; do
        echo "   - ${r}"
    done
fi
echo ""
echo "To commit to git:"
echo "  git add ${OUTPUT_DIR}"
echo "  git commit -m \"chore: config backup from ${SOURCE_CLUSTER} $(date -u +%Y-%m-%dT%H:%M:%SZ)\""

if [[ "${TOPOLOGY_FAILED}" == "true" ]]; then
    echo ""
    echo "ERROR: backup is INCOMPLETE — Topology configuration could not be exported." >&2
    exit 1
fi
