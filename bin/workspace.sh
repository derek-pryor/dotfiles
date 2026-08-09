#!/usr/bin/env bash
set -euo pipefail

REPOS_DIR="${REPOS_DIR:-$HOME/repos}"
WORKSPACES_DIR="${WORKSPACES_DIR:-$HOME/workspaces}"
BASH_STATE_DIR="${BASH_STATE_DIR:-$HOME/.local/state/bash}"

usage() {
    cat <<EOF
Usage: $(basename "$0") <command> [args]

Commands:
  new <name>        Create a workspace with selected git worktrees
  switch [<name>]   Attach to or switch to a workspace tmux session
  cleanup [<name>]  Remove selected workspace worktrees and directories
EOF
}

die() {
    echo "workspace.sh: $*" >&2
    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

quote() {
    printf "%q" "$1"
}

validate_workspace_name() {
    local name="$1"

    [[ -n "$name" ]] || die "workspace name is required"
    [[ "$name" != *:* ]] || die "workspace name cannot contain ':'"
    [[ "$name" != */* ]] || die "workspace name cannot contain '/'"
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || die "workspace name can only contain letters, numbers, '.', '_', and '-'"
    git check-ref-format --branch "$name" >/dev/null 2>&1 || die "invalid git branch/workspace name: $name"
}

list_repositories() {
    local git_dir

    [[ -d "$REPOS_DIR" ]] || die "repository directory does not exist: $REPOS_DIR"

    while IFS= read -r -d '' git_dir; do
        dirname "$git_dir"
    done < <(find "$REPOS_DIR"/ -name .git -type d -print0) | sort
}

choose_repositories() {
    local workspace_name="$1"
    local selected
    local repos

    echo "Collecting repositories from $REPOS_DIR..." >&2
    repos="$(list_repositories)"
    [[ -n "$repos" ]] || die "no repositories with .git directories found in $REPOS_DIR"

    if ! selected="$(
        printf "%s\n" "$repos" |
            gum choose --no-limit --height 20 --header "Select repositories for workspace '$workspace_name'"
    )"; then
        die "repository selection cancelled"
    fi

    [[ -n "$selected" ]] || die "no repositories selected"
    printf "%s\n" "$selected"
}

workspace_bashrc_path() {
    local name="$1"

    printf "%s/workspace-%s.bashrc" "$BASH_STATE_DIR" "$name"
}

workspace_history_path() {
    local name="$1"

    printf "%s/workspace-%s.history" "$BASH_STATE_DIR" "$name"
}

write_workspace_bashrc() {
    local name="$1"
    local bashrc
    local histfile

    mkdir -p "$BASH_STATE_DIR"

    bashrc="$(workspace_bashrc_path "$name")"
    histfile="$(workspace_history_path "$name")"
    touch "$histfile"

    {
        printf "if [ -f \"\$HOME/.bashrc\" ]; then . \"\$HOME/.bashrc\"; fi\n"
        printf "export HISTFILE=%s\n" "$(quote "$histfile")"
        printf "shopt -s histappend\n"
        printf "history -c\n"
        printf "history -r\n"
        printf "workspace_history_sync() { history -a; history -n; }\n"
        printf "if [[ \"\${PROMPT_COMMAND:-}\" != *workspace_history_sync* ]]; then\n"
        printf "    PROMPT_COMMAND=\"workspace_history_sync\${PROMPT_COMMAND:+; \$PROMPT_COMMAND}\"\n"
        printf "fi\n"
    } >"$bashrc"
}

ensure_workspace_session() {
    local name="$1"
    local workspace_dir="$2"
    local bashrc

    require_command tmux
    require_command vim

    if tmux has-session -t "$name" 2>/dev/null; then
        return
    fi

    write_workspace_bashrc "$name"
    bashrc="$(workspace_bashrc_path "$name")"

    mkdir -p "$workspace_dir"
    touch "$workspace_dir/Session.vim"

    tmux new-session -d -s "$name" -n editor -c "$workspace_dir" \
        "vim -S Session.vim -c Obsession"
    tmux new-window -t "$name:1" -n agent -c "$workspace_dir" \
        "bash --rcfile $(quote "$bashrc") -i"
}

attach_or_switch() {
    local name="$1"

    if [[ -n "${TMUX:-}" ]]; then
        tmux switch-client -t "$name"
    else
        tmux attach-session -t "$name"
    fi
}

new_workspace() {
    local name="$1"
    local workspace_dir="$WORKSPACES_DIR/$name"
    local repo

    require_command git
    require_command gum
    require_command tmux
    validate_workspace_name "$name"

    [[ ! -e "$workspace_dir" ]] || die "workspace already exists: $workspace_dir"
    mkdir -p "$workspace_dir"

    while IFS= read -r repo; do
        [[ -n "$repo" ]] || continue
        echo "Updating $repo"
        git -C "$repo" pull --ff-only

	repo_url=$(git -C "$repo" config --get remote.origin.url)
	repo_name=$(basename "$repo_url")

        echo "Creating worktree for $repo_name"
        git -C "$repo" worktree add -b "$name" "$workspace_dir/$repo_name"
    done < <(choose_repositories "$name")

    ensure_workspace_session "$name" "$workspace_dir"
    attach_or_switch "$name"
}

list_workspaces() {
    local workspace

    [[ -d "$WORKSPACES_DIR" ]] || die "workspace directory does not exist: $WORKSPACES_DIR"

    for workspace in "$WORKSPACES_DIR"/*; do
        [[ -d "$workspace" ]] || continue
        basename "$workspace"
    done | sort
}

choose_workspace() {
    local selected
    local workspaces

    require_command gum

    workspaces="$(list_workspaces)"
    [[ -n "$workspaces" ]] || die "no workspaces found in $WORKSPACES_DIR"

    if ! selected="$(
        printf "%s\n" "$workspaces" |
            gum choose --height 20 --header "Select workspace"
    )"; then
        die "workspace selection cancelled"
    fi

    [[ -n "$selected" ]] || die "no workspace selected"
    printf "%s\n" "$selected"
}

switch_workspace() {
    local name="${1:-}"
    local workspace_dir

    require_command git
    require_command tmux

    if [[ -z "$name" ]]; then
        name="$(choose_workspace)"
    fi

    validate_workspace_name "$name"
    workspace_dir="$WORKSPACES_DIR/$name"
    [[ -d "$workspace_dir" ]] || die "workspace does not exist: $workspace_dir"

    ensure_workspace_session "$name" "$workspace_dir"
    attach_or_switch "$name"
}

workspace_created_epoch() {
    local path="$1"
    local epoch

    if epoch="$(stat -c %W "$path" 2>/dev/null)" && [[ "$epoch" != "0" && "$epoch" != "-1" ]]; then
        printf "%s\n" "$epoch"
        return
    fi

    if epoch="$(stat -c %Y "$path" 2>/dev/null)"; then
        printf "%s\n" "$epoch"
        return
    fi

    if epoch="$(stat -f %B "$path" 2>/dev/null)" && [[ "$epoch" != "0" && "$epoch" != "-1" ]]; then
        printf "%s\n" "$epoch"
        return
    fi

    stat -f %m "$path"
}

two_month_cutoff_epoch() {
    date -d "2 months ago" +%s 2>/dev/null || date -v-2m +%s
}

workspace_worktrees() {
    local workspace_dir="$1"
    local candidate

    for candidate in "$workspace_dir"/*; do
        [[ -d "$candidate" ]] || continue
        git -C "$candidate" rev-parse --is-inside-work-tree >/dev/null 2>&1 || continue
        printf "%s\n" "$candidate"
    done
}

worktree_remote_branch_exists() {
    local worktree="$1"
    local branch
    local upstream
    local remote
    local remote_branch

    branch="$(git -C "$worktree" symbolic-ref --quiet --short HEAD 2>/dev/null)" || return 0
    upstream="$(git -C "$worktree" for-each-ref --format="%(upstream:short)" "refs/heads/$branch")"

    if [[ -n "$upstream" ]]; then
        remote="${upstream%%/*}"
        remote_branch="${upstream#*/}"
    else
        remote="origin"
        remote_branch="$branch"
    fi

    git -C "$worktree" show-ref --verify --quiet "refs/remotes/$remote/$remote_branch"
}

worktree_has_unpushed_commits() {
    local worktree="$1"
    local branch
    local upstream

    branch="$(git -C "$worktree" symbolic-ref --quiet --short HEAD 2>/dev/null)" || return 0
    upstream="$(git -C "$worktree" for-each-ref --format="%(upstream:short)" "refs/heads/$branch")"

    if [[ -n "$upstream" ]]; then
        [[ "$(git -C "$worktree" rev-list --count "$upstream..HEAD")" != "0" ]]
        return
    fi

    [[ -z "$(git -C "$worktree" branch -r --contains HEAD)" ]]
}

worktree_is_dirty() {
    local worktree="$1"

    [[ -n "$(git -C "$worktree" status --porcelain)" ]] || worktree_has_unpushed_commits "$worktree"
}

workspace_labels() {
    local workspace_dir="$1"
    local cutoff
    local created
    local worktree
    local old=false
    local merged=false
    local dirty=false

    cutoff="$(two_month_cutoff_epoch)"
    created="$(workspace_created_epoch "$workspace_dir")"

    if [[ "$created" -lt "$cutoff" ]]; then
        old=true
    fi

    while IFS= read -r worktree; do
        [[ -n "$worktree" ]] || continue
        if ! worktree_remote_branch_exists "$worktree"; then
            merged=true
        fi
        if worktree_is_dirty "$worktree"; then
            dirty=true
        fi
    done < <(workspace_worktrees "$workspace_dir")

    $old && printf " (old)"
    $merged && printf " (merged)"
    $dirty && printf " (dirty)"
    return 0
}

choose_cleanup_workspaces() {
    local item
    local label
    local name
    local selected
    local workspace
    local -a items=()
    declare -gA CLEANUP_LABEL_TO_NAME=()

    require_command gum

    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        workspace="$WORKSPACES_DIR/$name"
        label="$name$(workspace_labels "$workspace")"
        CLEANUP_LABEL_TO_NAME["$label"]="$name"
        items+=("$label")
    done < <(list_workspaces)

    ((${#items[@]} > 0)) || die "no workspaces found in $WORKSPACES_DIR"

    if ! selected="$(
        printf "%s\n" "${items[@]}" |
            gum choose --no-limit --height 20 --header "Select workspaces to clean up"
    )"; then
        die "cleanup selection cancelled"
    fi

    [[ -n "$selected" ]] || die "no workspaces selected"

    while IFS= read -r item; do
        [[ -n "$item" ]] || continue
        printf "%s\n" "${CLEANUP_LABEL_TO_NAME[$item]}"
    done <<<"$selected"
}

cleanup_one_workspace() {
    local name="$1"
    local workspace_dir="$WORKSPACES_DIR/$name"
    local failed=false
    local worktree

    [[ -d "$workspace_dir" ]] || die "workspace does not exist: $workspace_dir"

    while IFS= read -r worktree; do
        [[ -n "$worktree" ]] || continue
        echo "Removing worktree $worktree"
        if ! git -C "$worktree" worktree remove "$worktree"; then
            failed=true
        fi
    done < <(workspace_worktrees "$workspace_dir")

    if $failed; then
        die "failed to remove one or more worktrees in $workspace_dir"
    fi

    if tmux has-session -t "$name" 2>/dev/null; then
        echo "Killing tmux session $name"
        tmux kill-session -t "$name"
    fi

    echo "Removing workspace directory $workspace_dir"
    rm -rf -- "$workspace_dir"
}

cleanup_workspaces() {
    local name="${1:-}"
    local selected

    require_command git
    require_command tmux

    if [[ -n "$name" ]]; then
        validate_workspace_name "$name"
        cleanup_one_workspace "$name"
        return
    fi

    while IFS= read -r selected; do
        [[ -n "$selected" ]] || continue
        cleanup_one_workspace "$selected"
    done < <(choose_cleanup_workspaces)
}

main() {
    local command="${1:-}"

    case "$command" in
        new)
            shift
            [[ $# -eq 1 ]] || die "usage: $(basename "$0") new <name>"
            new_workspace "$1"
            ;;
        switch)
            shift
            [[ $# -le 1 ]] || die "usage: $(basename "$0") switch [<name>]"
            switch_workspace "${1:-}"
            ;;
        cleanup)
            shift
            [[ $# -le 1 ]] || die "usage: $(basename "$0") cleanup [<name>]"
            cleanup_workspaces "${1:-}"
            ;;
        -h|--help|help)
            usage
            ;;
        "")
            usage
            exit 1
            ;;
        *)
            die "unknown command: $command"
            ;;
    esac
}

main "$@"
