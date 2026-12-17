#!/bin/bash

set -euo pipefail

TASK_ROOT=${TASK_ROOT:-"${HOME}/tasks"}
WORKSPACES_DIR="${WORKSPACES_DIR:-"${HOME}/workspaces"}"
QUEUED_DIR="${TASK_ROOT}/queued"
STARTED_DIR="${TASK_ROOT}/started"
COMPLETED_DIR="${TASK_ROOT}/completed"
PAGER="-p"

printHelp() {
    cat << EOF
Usage: $0 <add|start|complete|list|view|edit|note> [task name]

Actions:
  add       Create a queued task
  start     Move a queued task to started and create its workspace
  complete  Verify linked resources, complete the task, and optionally clean up
  list      List tasks. Optional state: queued, started, completed, all
  view      Render a task with glow if available
  edit      Edit a task file
  note      Append a note to a task

If a task name is omitted, add prompts for a name and other actions prompt
with gum to choose from available tasks.

Environment:
  TASK_ROOT       Defaults to ~/tasks
  WORKSPACES_DIR  Defaults to ~/workspaces
  TASK_NO_GUM     Set to 1 to use plain shell prompts instead of gum
EOF
}

die() {
    echo "$*" >&2
    exit 1
}

has() {
    command -v "$1" >/dev/null 2>&1
}

hasGum() {
    [ "${TASK_NO_GUM:-0}" != "1" ] && has gum
}

ensureDirs() {
    mkdir -p "$QUEUED_DIR" "$STARTED_DIR" "$COMPLETED_DIR"
}

trim() {
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

slugify() {
    printf '%s' "$*" |
        trim |
        tr '[:upper:]' '[:lower:]' |
        sed -e 's/[[:space:]]\+/-/g' \
            -e 's/[^a-z0-9._-]/-/g' \
            -e 's/-\+/-/g' \
            -e 's/^-//' \
            -e 's/-$//'
}

promptInput() {
    local prompt=$1
    local placeholder=${2:-}

    if hasGum; then
        gum input --prompt "${prompt}: " --placeholder "$placeholder"
    else
        local value
        read -r -p "${prompt}: " value
        printf '%s\n' "$value"
    fi
}

promptSecret() {
    local prompt=$1
    local value

    if hasGum; then
        gum input --password --prompt "${prompt}: "
    else
        read -r -s -p "${prompt}: " value
        printf '\n' >&2
        printf '%s\n' "$value"
    fi
}

confirm() {
    local prompt=$1

    if hasGum; then
        gum confirm "$prompt"
    else
        local value
        read -r -p "${prompt} [y/N] " value
        case "$value" in
            y|Y|yes|YES) return 0 ;;
            *) return 1 ;;
        esac
    fi
}

uniqueLines() {
    awk 'NF && !seen[$0]++'
}

extractJiraKeys() {
    tr '[:lower:]' '[:upper:]' |
        grep -Eo '[A-Z][A-Z0-9]+-[0-9]+' |
        uniqueLines || true
}

extractNvbugIds() {
    grep -Eo '[0-9]+' |
        uniqueLines || true
}

extractMrUrls() {
    grep -Eo 'https?://[^][()[:space:]]+/-/merge_requests/[0-9]+' |
        sed 's/[\\,]$//' |
        uniqueLines || true
}

urlEncode() {
    local value=$1

    if has jq; then
        jq -nr --arg value "$value" '$value | @uri'
    else
        printf '%s' "$value" | sed 's#/#%2F#g'
    fi
}

taskNameFromArgs() {
    if [ "$#" -eq 0 ]; then
        printf ''
    else
        printf '%s' "$*"
    fi
}

formatLink() {
    local kind=$1
    local item=$2
    local url

    case "$kind" in
        jira) url="https://jirasw.nvidia.com/browse/${item}" ;;
        nvbug) url="https://nvbugs/${item}" ;;
        *) die "Unknown link type: $kind" ;;
    esac
    printf '[%s](%s)' "$item" "$url"
}

printReferenceLines() {
    local field=$1
    local kind=$2
    shift 2
    local item

    if [ "$#" -eq 0 ]; then
        printf '%s: \\\n' "$field"
        return
    fi

    for item in "$@"; do
        printf '%s: ' "$field"
        formatLink "$kind" "$item"
        printf '\\\n'
    done
}

taskStateForPath() {
    local file=$1

    case "$file" in
        "$QUEUED_DIR"/*) printf 'queued' ;;
        "$STARTED_DIR"/*) printf 'started' ;;
        "$COMPLETED_DIR"/*) printf 'completed' ;;
        *) printf 'unknown' ;;
    esac
}

collectTaskFiles() {
    local dir

    for dir in "$@"; do
        if [ -d "$dir" ]; then
            find "$dir" -maxdepth 1 -type f -name '*.md' -printf '%p\n'
        fi
    done | sort
}

selectTaskFile() {
    local prompt=$1
    shift
    local files=()
    local labels=()
    local file
    local state
    local choice
    local i

    mapfile -t files < <(collectTaskFiles "$@")
    [ "${#files[@]}" -gt 0 ] || die "No tasks available"

    for file in "${files[@]}"; do
        state=$(taskStateForPath "$file")
        labels+=("$(basename "${file%.md}") [${state}]")
    done

    if hasGum; then
        choice=$(printf '%s\n' "${labels[@]}" | gum filter --header "$prompt")
    else
        PS3="${prompt}: "
        select choice in "${labels[@]}"; do
            [ -n "$choice" ] && break
        done
    fi

    [ -n "$choice" ] || die "No task selected"

    for i in "${!labels[@]}"; do
        if [ "${labels[$i]}" = "$choice" ]; then
            printf '%s\n' "${files[$i]}"
            return
        fi
    done

    die "Selected task was not found"
}

findTaskFile() {
    local name=$1
    shift
    local slug
    local base
    local dir
    local candidate
    local matches=()

    slug=$(slugify "$name")
    base=${name%.md}

    for dir in "$@"; do
        for candidate in "${dir}/${base}.md" "${dir}/${slug}.md"; do
            if [ -f "$candidate" ]; then
                matches+=("$candidate")
            fi
        done
    done

    if [ "${#matches[@]}" -eq 0 ]; then
        die "Task not found: $name"
    fi

    printf '%s\n' "${matches[0]}"
}

getTaskFile() {
    local prompt=$1
    local name=$2
    shift 2

    if [ -n "$name" ]; then
        findTaskFile "$name" "$@"
    else
        selectTaskFile "$prompt" "$@"
    fi
}

metadataLines() {
    local field=$1
    local file=$2

    grep -E "^${field}:" "$file" || true
}

fileJiras() {
    metadataLines "JIRA" "$1" | extractJiraKeys
}

fileNvbugs() {
    metadataLines "NVBug" "$1" | extractNvbugIds
}

fileMrs() {
    metadataLines "MR" "$1" | extractMrUrls
}

taskTitle() {
    local file=$1
    local title

    title=$(sed -n 's/^# Task //p' "$file" | head -n 1)
    if [ -n "$title" ]; then
        printf '%s\n' "$title"
    else
        basename "${file%.md}"
    fi
}

workspaceName() {
    grep -E '^Workspace:' "$1" |
        sed -n 's/^Workspace: \[\([^]]*\)\].*/\1/p' |
        head -n 1 || true
}

workspacePath() {
    local file=$1
    local path
    local name
    local home_prefix

    path=$(grep -E '^Workspace:' "$file" |
        sed -n 's/^Workspace: \[[^]]*\](\([^)]*\)).*/\1/p' |
        head -n 1 || true)

    if [ -n "$path" ]; then
        home_prefix="$(printf '%s/' '~')"
        if [ "${path:0:2}" = "$home_prefix" ]; then
            printf '%s/%s\n' "$HOME" "${path:2}"
        else
            printf '%s\n' "$path"
        fi
        return
    fi

    name=$(workspaceName "$file")
    if [ -n "$name" ]; then
        printf '%s/%s\n' "$WORKSPACES_DIR" "$name"
    fi
}

updateMetadataField() {
    local field=$1
    local value=$2
    local file=$3
    local tmp

    tmp=$(mktemp)
    awk -v field="$field" -v value="$value" '
        BEGIN {
            marker = field ":"
            updated = 0
        }
        index($0, marker) == 1 {
            printf "%s %s\\\n", marker, value
            updated = 1
            next
        }
        { print }
        END {
            if (!updated) {
                printf "%s %s\\\n", marker, value
            }
        }
    ' "$file" > "$tmp"
    mv "$tmp" "$file"
}

moveTaskFile() {
    local file=$1
    local dir=$2
    local dest

    dest="${dir}/$(basename "$file")"

    mkdir -p "$dir"
    if [ -e "$dest" ] && [ "$file" != "$dest" ]; then
        die "Destination already exists: $dest"
    fi

    mv "$file" "$dest"
    printf '%s\n' "$dest"
}

runWorkspaceCreate() {
    local name=$1

    if ! has workspace.sh; then
        echo "workspace.sh not found; skipped workspace creation for ${name}" >&2
        return 0
    fi

    workspace.sh new "$name"
}

linkTaskIntoWorkspace() {
    local task_file=$1
    local workspace=$2
    local workspace_dir="${WORKSPACES_DIR}/${workspace}"
    local link="${workspace_dir}/task.md"
    local target

    mkdir -p "$workspace_dir"
    target=$(readlink "$link" 2>/dev/null || true)

    if [ -e "$link" ] || [ -L "$link" ]; then
        if [ "$target" = "$task_file" ]; then
            return 0
        fi
        echo "Workspace task link already exists and points elsewhere: $link" >&2
        return 1
    fi

    ln -s "$task_file" "$link"
}

runWorkspaceCleanup() {
    local name=$1

    if ! has workspace.sh; then
        echo "workspace.sh not found; skipped workspace cleanup for ${name}" >&2
        return 0
    fi

    workspace.sh cleanup "$name"
}

statusFromOutput() {
    local output=$1
    local status=""

    if has jq; then
        status=$(printf '%s\n' "$output" |
            jq -r '
                [
                    .fields.status.name?,
                    .status.name?,
                    .status?,
                    .state?,
                    .data.fields.status.name?,
                    .data.status.name?,
                    .data.status?,
                    .data.state?,
                    .data.bug.fields.status.name?,
                    .data.bug.status.name?,
                    .data.bug.status?,
                    .data.bug.state?,
                    .data.bug.bug_status?,
                    .data.bugStatus?,
                    .data.bug_status?,
                    .data.disposition?
                ] | map(select((type == "string" or type == "number") and . != "")) | first // empty
            ' 2>/dev/null |
            head -n 1 || true)
    fi

    if [ -z "$status" ]; then
        status=$(printf '%s\n' "$output" |
            awk -F': *' 'tolower($1) ~ /^(status|state|bug status|bug_status|disposition)$/ {print $2; exit}' || true)
    fi

    printf '%s\n' "$status"
}

assigneeFromOutput() {
    local output=$1
    local assignee=""

    if has jq; then
        assignee=$(printf '%s\n' "$output" |
            jq -r '
                [
                    .fields.assignee.accountId?,
                    .fields.assignee.emailAddress?,
                    .fields.assignee.name?,
                    .fields.assignee.displayName?,
                    .assignee.accountId?,
                    .assignee.emailAddress?,
                    .assignee.name?,
                    .assignee.displayName?
                ] | map(select((type == "string" or type == "number") and . != "")) | first // empty
            ' 2>/dev/null |
            head -n 1 || true)
    fi

    if [ -z "$assignee" ]; then
        assignee=$(printf '%s\n' "$output" |
            awk -F': *' 'tolower($1) == "assignee" {print $2; exit}' || true)
    fi

    printf '%s\n' "$assignee"
}

normalizeStatus() {
    printf '%s' "$1" |
        trim |
        tr '[:upper:]' '[:lower:]'
}

jiraAuthenticated() {
    jira me >/dev/null 2>&1
}

ensureJiraAuth() {
    if ! has jira; then
        echo "JIRA: jira CLI not found" >&2
        return 1
    fi

    if jiraAuthenticated; then
        return 0
    fi

    echo "JIRA authentication is required before checking JIRA references." >&2
    if confirm "Run jira init now?"; then
        if ! jira init; then
            echo "JIRA: jira init failed" >&2
            return 1
        fi

        if jiraAuthenticated; then
            return 0
        fi
        echo "JIRA: authentication still failed after jira init" >&2
        return 1
    fi

    echo "Run 'jira init' before completing tasks with JIRA references." >&2
    return 1
}

nvbugsAuthenticated() {
    local output

    if ! output=$(nvbugs-cli auth status --json 2>/dev/null); then
        return 1
    fi

    if has jq; then
        [ "$(printf '%s\n' "$output" | jq -r '.data.authenticated // false' 2>/dev/null)" = "true" ]
    else
        printf '%s\n' "$output" | grep -Eq '"authenticated"[[:space:]]*:[[:space:]]*true'
    fi
}

ensureNvbugsAuth() {
    local token

    if ! has nvbugs-cli; then
        echo "NVBugs: nvbugs-cli not found" >&2
        return 1
    fi

    if nvbugsAuthenticated; then
        return 0
    fi

    echo "NVBugs authentication is required before checking NVBug references." >&2
    echo "Generate a token at: https://nv-auth.nvidia.com/tokens" >&2
    if confirm "Configure nvbugs-cli token now?"; then
        token=$(promptSecret "NVBugs API token")
        [ -n "$token" ] || {
            echo "NVBugs: token cannot be empty" >&2
            return 1
        }

        if ! nvbugs-cli auth set-token "$token" >/dev/null; then
            echo "NVBugs: failed to store token" >&2
            return 1
        fi

        if nvbugsAuthenticated; then
            return 0
        fi

        echo "NVBugs: authentication still failed after setting token" >&2
        return 1
    fi

    echo "Run 'nvbugs-cli auth set-token <token>' before completing tasks with NVBug references." >&2
    return 1
}

glabAuthenticated() {
    local host=$1

    glab auth status --hostname "$host" >/dev/null 2>&1
}

ensureGlabAuth() {
    local host=$1

    if ! has glab; then
        echo "GitLab ${host}: glab CLI not found" >&2
        return 1
    fi

    if glabAuthenticated "$host"; then
        return 0
    fi

    echo "GitLab authentication is required before checking MR references on ${host}." >&2
    if confirm "Run glab auth login --hostname ${host} now?"; then
        if ! glab auth login --hostname "$host"; then
            echo "GitLab ${host}: glab auth login failed" >&2
            return 1
        fi

        if glabAuthenticated "$host"; then
            return 0
        fi
        echo "GitLab ${host}: authentication still failed after glab auth login" >&2
        return 1
    fi

    echo "Run 'glab auth login --hostname ${host}' before completing tasks with MR references." >&2
    return 1
}

checkJiraDone() {
    local key=$1
    local output
    local status

    if ! output=$(jira issue view "$key" --raw 2>/dev/null); then
        echo "JIRA ${key}: query failed" >&2
        return 1
    fi

    status=$(statusFromOutput "$output")
    if [ "$(normalizeStatus "$status")" = "done" ]; then
        echo "JIRA ${key}: Done"
        return 0
    fi

    echo "JIRA ${key}: expected Done, found ${status:-unknown}" >&2
    return 1
}

jiraIssueRaw() {
    local key=$1

    jira issue view "$key" --raw 2>/dev/null
}

prepareJiraForStart() {
    local key=$1
    local me=$2
    local output
    local assignee
    local status
    local normalized_status

    if ! output=$(jiraIssueRaw "$key"); then
        echo "JIRA ${key}: query failed" >&2
        return 1
    fi

    assignee=$(assigneeFromOutput "$output")
    if [ -z "$assignee" ] || [ "$(normalizeStatus "$assignee")" = "unassigned" ]; then
        if ! jira issue assign "$key" "$me" >/dev/null; then
            echo "JIRA ${key}: failed to assign to ${me}" >&2
            return 1
        fi
        echo "JIRA ${key}: assigned to ${me}"
    else
        echo "JIRA ${key}: already assigned"
    fi

    status=$(statusFromOutput "$output")
    normalized_status=$(normalizeStatus "$status")
    case "$normalized_status" in
        backlog|"selected for development")
            if ! jira issue move "$key" "In Progress" >/dev/null; then
                echo "JIRA ${key}: failed to move to In Progress" >&2
                return 1
            fi
            echo "JIRA ${key}: moved to In Progress"
            ;;
        *)
            echo "JIRA ${key}: status ${status:-unknown}; not moved"
            ;;
    esac
}

prepareJirasForStart() {
    local file=$1
    local me
    local failed=0
    local key
    local jiras=()

    mapfile -t jiras < <(fileJiras "$file")
    [ "${#jiras[@]}" -gt 0 ] || return 0

    ensureJiraAuth || return 1
    if ! me=$(jira me 2>/dev/null); then
        echo "JIRA: failed to identify current user" >&2
        return 1
    fi

    for key in "${jiras[@]}"; do
        prepareJiraForStart "$key" "$me" || failed=1
    done

    return "$failed"
}

checkNvbugClosed() {
    local id=$1
    local output
    local status

    if ! output=$(nvbugs-cli bug get "$id" --json 2>/dev/null); then
        echo "NVBug ${id}: query failed" >&2
        return 1
    fi

    status=$(statusFromOutput "$output")
    if [ "$(normalizeStatus "$status")" = "closed" ]; then
        echo "NVBug ${id}: Closed"
        return 0
    fi

    echo "NVBug ${id}: expected Closed, found ${status:-unknown}" >&2
    return 1
}

mrHostRepoAndIid() {
    local url=$1
    local rest
    local host
    local repo
    local iid

    rest=${url#http://}
    rest=${rest#https://}
    host=${rest%%/*}
    rest=${rest#*/}
    repo=${rest%/-/merge_requests/*}
    iid=${rest##*/}

    printf '%s %s %s\n' "$host" "$repo" "$iid"
}

mrHost() {
    local url=$1
    local host
    local repo
    local iid

    read -r host repo iid < <(mrHostRepoAndIid "$url")
    printf '%s\n' "$host"
}

mrRepoPath() {
    local url=$1
    local host
    local repo
    local iid

    read -r host repo iid < <(mrHostRepoAndIid "$url")
    printf '%s\n' "$repo"
}

repoBasename() {
    local repo=$1
    local base

    base=$(basename "$repo")
    printf '%s\n' "${base%.git}"
}

normalizeRepoPath() {
    printf '%s' "$1" |
        sed -e 's#\\#/#g' \
            -e 's#^/*##' \
            -e 's#/*$##' \
            -e 's#\.git$##' |
        tr '[:upper:]' '[:lower:]'
}

remoteRepoPath() {
    local remote=$1
    local path

    case "$remote" in
        http://*|https://*)
            path=${remote#http://}
            path=${path#https://}
            path=${path#*/}
            ;;
        *@*:*)
            path=${remote#*:}
            ;;
        *)
            path=$remote
            ;;
    esac

    normalizeRepoPath "$path"
}

worktreeRepoPath() {
    local worktree=$1
    local remote

    remote=$(git -C "$worktree" config --get remote.origin.url || true)
    if [ -n "$remote" ]; then
        remoteRepoPath "$remote"
    else
        normalizeRepoPath "$(basename "$worktree")"
    fi
}

workspaceGitRepos() {
    local workspace_dir=$1
    local candidate

    if [ ! -d "$workspace_dir" ]; then
        return
    fi

    for candidate in "$workspace_dir"/*; do
        [ -d "$candidate" ] || continue
        git -C "$candidate" rev-parse --is-inside-work-tree >/dev/null 2>&1 || continue
        printf '%s\n' "$candidate"
    done
}

repoHasListedMr() {
    local worktree=$1
    shift
    local repo
    local repo_base
    local mr_repo
    local mr_base

    repo=$(worktreeRepoPath "$worktree")
    repo_base=$(repoBasename "$repo")

    for mr_repo in "$@"; do
        mr_repo=$(normalizeRepoPath "$mr_repo")
        mr_base=$(repoBasename "$mr_repo")
        if [ "$repo" = "$mr_repo" ] || [ "$repo_base" = "$mr_base" ]; then
            return 0
        fi
    done

    return 1
}

workspaceReposCleanAndCovered() {
    local file=$1
    local workspace_dir
    local worktree
    local failed=0
    local repos=()
    local mr_repos=()
    local mrs=()
    local item

    workspace_dir=$(workspacePath "$file")
    [ -n "$workspace_dir" ] || {
        echo "Workspace: no workspace reference found" >&2
        return 1
    }

    if [ ! -d "$workspace_dir" ]; then
        echo "Workspace: directory not found: $workspace_dir" >&2
        return 1
    fi

    mapfile -t repos < <(workspaceGitRepos "$workspace_dir")
    [ "${#repos[@]}" -gt 0 ] || {
        echo "Workspace: no git repos or worktrees found in $workspace_dir" >&2
        return 1
    }

    mapfile -t mrs < <(fileMrs "$file")
    mapfile -t mr_repos < <(
        for item in "${mrs[@]}"; do
            mrRepoPath "$item"
        done | uniqueLines
    )

    for worktree in "${repos[@]}"; do
        if ! repoHasListedMr "$worktree" "${mr_repos[@]}"; then
            echo "Workspace: $(basename "$worktree") has no listed MR" >&2
            failed=1
        fi

        if [ -n "$(git -C "$worktree" status --porcelain)" ]; then
            echo "Workspace: $(basename "$worktree") has uncommitted changes" >&2
            failed=1
        fi
    done

    return "$failed"
}

checkMrMerged() {
    local url=$1
    local host
    local repo
    local iid
    local encodedRepo
    local output
    local status

    read -r host repo iid < <(mrHostRepoAndIid "$url")
    encodedRepo=$(urlEncode "$repo")
    if ! output=$(glab api --hostname "$host" "projects/${encodedRepo}/merge_requests/${iid}" 2>/dev/null); then
        echo "MR ${url}: query failed" >&2
        return 1
    fi

    status=$(statusFromOutput "$output")
    if [ "$(normalizeStatus "$status")" = "merged" ]; then
        echo "MR ${url}: merged"
        return 0
    fi

    echo "MR ${url}: expected merged, found ${status:-unknown}" >&2
    return 1
}

checkReferencesCompleted() {
    local file=$1
    local failed=0
    local item
    local jiras=()
    local nvbugs=()
    local mrs=()
    local mrHosts=()
    local mrAuthFailed=0

    mapfile -t jiras < <(fileJiras "$file")
    mapfile -t nvbugs < <(fileNvbugs "$file")
    mapfile -t mrs < <(fileMrs "$file")
    mapfile -t mrHosts < <(for item in "${mrs[@]}"; do mrHost "$item"; done | uniqueLines)

    workspaceReposCleanAndCovered "$file" || failed=1

    if [ "${#jiras[@]}" -gt 0 ]; then
        if ensureJiraAuth; then
            for item in "${jiras[@]}"; do
                checkJiraDone "$item" || failed=1
            done
        else
            failed=1
        fi
    fi

    if [ "${#nvbugs[@]}" -gt 0 ]; then
        if ensureNvbugsAuth; then
            for item in "${nvbugs[@]}"; do
                checkNvbugClosed "$item" || failed=1
            done
        else
            failed=1
        fi
    fi

    if [ "${#mrs[@]}" -gt 0 ]; then
        mrAuthFailed=0
        for item in "${mrHosts[@]}"; do
            ensureGlabAuth "$item" || mrAuthFailed=1
        done

        if [ "$mrAuthFailed" -eq 0 ]; then
            for item in "${mrs[@]}"; do
                checkMrMerged "$item" || failed=1
            done
        else
            failed=1
        fi
    fi

    return "$failed"
}

cmdAdd() {
    local displayName
    local slug
    local file
    local today
    local jiraInput
    local nvbugInput
    local jiraKeys=()
    local nvbugIds=()

    displayName=$(taskNameFromArgs "$@")
    if [ -z "$displayName" ]; then
        displayName=$(promptInput "Task name")
    fi

    slug=$(slugify "$displayName")
    [ -n "$slug" ] || die "Task name cannot be empty"

    file="${QUEUED_DIR}/${slug}.md"
    [ ! -e "$file" ] || die "Task already exists: $file"

    jiraInput=$(promptInput "JIRA ticket(s)" "PROJ-123 PROJ-456")
    nvbugInput=$(promptInput "NVBug number(s)" "123456 789012")
    mapfile -t jiraKeys < <(printf '%s\n' "$jiraInput" | extractJiraKeys)
    mapfile -t nvbugIds < <(printf '%s\n' "$nvbugInput" | extractNvbugIds)

    today=$(date +%F)
    {
        printf '# Task %s\n\n' "$displayName"
        printf '## Metadata\n'
        printf 'Created: %s\\\n' "$today"
        printf 'Started: \\\n'
        printf 'Completed: \\\n\n'
        printReferenceLines "JIRA" jira "${jiraKeys[@]}"
        printReferenceLines "NVBug" nvbug "${nvbugIds[@]}"
        printf '\n'
        printf 'MR: \\\n\n'
        printf 'Workspace: \\\n\n'
        printf '## Notes\n'
        printf -- '- \n'
    } > "$file"

    echo "Created $file"
}

cmdStart() {
    local name
    local file
    local workspace
    local today
    local startedFile

    name=$(taskNameFromArgs "$@")
    file=$(getTaskFile "Start which task?" "$name" "$QUEUED_DIR")
    workspace=$(taskTitle "$file")
    today=$(date +%F)

    if ! prepareJirasForStart "$file"; then
        die "Start blocked because one or more JIRA tickets could not be prepared"
    fi

    updateMetadataField "Started" "$today" "$file"
    updateMetadataField "Workspace" "[${workspace}](~/workspaces/${workspace})" "$file"
    startedFile=$(moveTaskFile "$file" "$STARTED_DIR")

    echo "Started $startedFile"
    runWorkspaceCreate "$workspace"
    linkTaskIntoWorkspace "$startedFile" "$workspace"
}

cmdComplete() {
    local name
    local file
    local completedFile
    local workspace
    local today

    name=$(taskNameFromArgs "$@")
    file=$(getTaskFile "Complete which task?" "$name" "$STARTED_DIR")

    if ! checkReferencesCompleted "$file"; then
        die "Completion blocked until references are done, closed, merged, and workspace repos are clean with listed MRs"
    fi

    today=$(date +%F)
    updateMetadataField "Completed" "$today" "$file"
    workspace=$(workspaceName "$file")
    completedFile=$(moveTaskFile "$file" "$COMPLETED_DIR")

    echo "Completed $completedFile"

    if [ -n "$workspace" ] && confirm "Delete workspace ${workspace}?"; then
        runWorkspaceCleanup "$workspace"
    fi
}

cmdList() {
    local state=${1:-all}
    local dirs=()
    local file

    case "$state" in
        queued) dirs=("$QUEUED_DIR") ;;
        started|current) dirs=("$STARTED_DIR") ;;
        completed) dirs=("$COMPLETED_DIR") ;;
        all) dirs=("$QUEUED_DIR" "$STARTED_DIR" "$COMPLETED_DIR") ;;
        *) die "Unknown state: $state" ;;
    esac

    while IFS= read -r file; do
        printf '%-12s %s\n' "$(taskStateForPath "$file")" "$(basename "${file%.md}")"
    done < <(collectTaskFiles "${dirs[@]}")
}

cmdView() {
    local name
    local file

    name=$(taskNameFromArgs "$@")
    file=$(getTaskFile "View which task?" "$name" "$QUEUED_DIR" "$STARTED_DIR" "$COMPLETED_DIR")

    if has glow; then
        glow "$PAGER" "$file"
    else
        less "$file"
    fi
}

cmdEdit() {
    local name
    local file

    name=$(taskNameFromArgs "$@")
    file=$(getTaskFile "Edit which task?" "$name" "$QUEUED_DIR" "$STARTED_DIR" "$COMPLETED_DIR")

    exec "${EDITOR:-vim}" "$file"
}

cmdNote() {
    local name
    local file
    local note

    if [ "$#" -gt 0 ]; then
        name=$1
        shift
    else
        name=""
    fi

    file=$(getTaskFile "Add note to which task?" "$name" "$QUEUED_DIR" "$STARTED_DIR")
    note=$(taskNameFromArgs "$@")
    if [ -z "$note" ]; then
        note=$(promptInput "Note")
    fi
    [ -n "$note" ] || die "Note cannot be empty"

    printf -- '- %s\n' "$note" >> "$file"
    echo "Updated $file"
}

main() {
    local command=${1:-}

    case "$command" in
        -h|--help|help)
            printHelp
            exit 0
            ;;
    esac

    [ -n "$command" ] || {
        printHelp
        exit 1
    }

    shift
    ensureDirs

    case "$command" in
        add) cmdAdd "$@" ;;
        start) cmdStart "$@" ;;
        complete) cmdComplete "$@" ;;
        list|ls) cmdList "${1:-all}" ;;
        view) cmdView "$@" ;;
        edit) cmdEdit "$@" ;;
        note) cmdNote "$@" ;;
        *)
            echo "Unknown command: $command" >&2
            printHelp
            exit 1
            ;;
    esac
}

main "$@"
