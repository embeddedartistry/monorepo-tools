#!/bin/bash

# Split monorepo and push all main branches and all tags into specified remotes
# You must first build the monorepo via "monorepo_build" (uses same parameters as "monorepo_split")
#
# If subdirectory is not specified remote name will be used instead.
#
# You can also override the branch to be merged in, if main is not appropriate.
# But you must specify a directory for this to work (this can match the remote name if this is the
# desired behavior).
#
# GPG Signature Preservation:
# This script automatically preserves GPG commit signatures during the split process by:
# 1. Storing signatures in commit messages before filtering (store_signatures.py)
# 2. Restoring signatures from messages after filtering (restore_signatures.py)
# Requires Python 3.6+ and Git 2.34+ for signature support.
#
# Usage: monorepo_split.sh <remote-name>[:<subdirectory>][:<branch>] <remote-name>[:<subdirectory>][:<branch>] ...
#
# Example: monorepo_split.sh main-repository package-alpha:packages/alpha:master \
#           package-beta:packages/beta:production
#
# Set MONOREPO_FORCE_PUSH=1 to force-push the branch (e.g., after rewriting an
# already-exported commit). Tags are never force-pushed.

# Check provided arguments
if [ "$#" -lt "1" ]; then
    echo 'Please provide at least 1 remote for splitting'
    echo 'Usage: monorepo_split.sh <remote-name>[:<subdirectory>] <remote-name>[:<subdirectory>] ...'
    echo 'Example: monorepo_split.sh main-repository package-alpha:packages/alpha package-beta:packages/beta'
    exit 1
fi
# Get directory of the other scripts
MONOREPO_SCRIPT_DIR=$(dirname "$0")

CHECKPOINT=main-checkpoint

# Never recurse into submodules from this script, regardless of user configuration
# (e.g., submodule.recurse=true). Recursing into a broken submodule makes the reset back
# to the checkpoint fail, leaving 'main' pointing at the split history. This also applies
# to the git commands run by git filter-repo.
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=submodule.recurse
export GIT_CONFIG_VALUE_0=false

print_recovery_instructions() {
    echo
    echo "ERROR: 'main' could not be restored to '$CHECKPOINT'."
    echo "The monorepo history is safe on '$CHECKPOINT'. To recover:"
    echo "    git -c submodule.recurse=false reset --hard $CHECKPOINT"
    echo "    git log --oneline -1    # verify this is your monorepo HEAD"
    echo "    git branch -d $CHECKPOINT"
}

# Reset 'main' to the checkpoint and verify that it worked
restore_checkpoint() {
    git checkout -q main && git reset -q --hard "$CHECKPOINT" \
        && [ "$(git rev-parse main)" == "$(git rev-parse "$CHECKPOINT")" ]
}

#####################
# Pre-flight checks #
#####################

if git rev-parse --verify -q "refs/heads/$CHECKPOINT" > /dev/null; then
    echo "ERROR: Branch '$CHECKPOINT' already exists, probably left by a failed split."
    echo "Make sure 'main' is correct (compare it with '$CHECKPOINT'), then delete the branch"
    echo "before splitting again. Continuing would reset 'main' to the stale checkpoint."
    exit 1
fi

if [ "$(git symbolic-ref -q --short HEAD)" != "main" ]; then
    echo "ERROR: Check out 'main' before splitting."
    exit 1
fi

if [ -n "$(git status --porcelain --untracked-files=no --ignore-submodules=all)" ]; then
    echo "ERROR: The working tree has uncommitted changes to tracked files. Commit or stash them first."
    exit 1
fi

# A submodule .git file that points to a missing or invalid repository breaks
# the checkouts and resets performed during the split.
BROKEN_GITFILES=$(find . -path ./.git -prune -o -name .git -type f -print | while read -r GITFILE; do
    git -C "$(dirname "$GITFILE")" rev-parse --git-dir > /dev/null 2>&1 || echo "    $GITFILE"
done)
if [ -n "$BROKEN_GITFILES" ]; then
    echo "ERROR: These submodule .git files do not point to a valid repository:"
    echo "$BROKEN_GITFILES"
    echo "Repair or remove these submodule checkouts (e.g., 'invoke mono.reset') before splitting."
    exit 1
fi

##############
# Checkpoint #
##############

git branch "$CHECKPOINT" main || exit 1

# If the script exits unexpectedly, try to put 'main' back
on_exit() {
    if git rev-parse --verify -q "refs/heads/$CHECKPOINT" > /dev/null \
        && [ "$(git rev-parse main)" != "$(git rev-parse "$CHECKPOINT")" ]; then
        restore_checkpoint || print_recovery_instructions
    fi
}
trap on_exit EXIT

for PARAM in $@; do
    # Parse parameters in format <remote-name>[:<subdirectory>]
    PARAM_ARR=(${PARAM//:/ })
    REMOTE=${PARAM_ARR[0]}
    SUBDIRECTORY=${PARAM_ARR[1]}
    if [ "$SUBDIRECTORY" == "" ]; then
        SUBDIRECTORY=$REMOTE
    fi
    BRANCH_TO_MERGE=${PARAM_ARR[2]}
    if [ "$BRANCH_TO_MERGE" == "" ]; then
        BRANCH_TO_MERGE=main
    fi

    # Capture remote URL before git-filter-repo removes it
    REMOTE_URL=$(git remote get-url $REMOTE 2>/dev/null)
    if [ $? -eq 0 ]; then
        echo "Captured remote URL for '$REMOTE': $REMOTE_URL"
    else
        echo "Warning: Remote '$REMOTE' does not exist. Skipping."
        continue
    fi

    # Rewrite git history of main branch
    echo "Splitting repository for the remote '$REMOTE' from subdirectory $SUBDIRECTORY"
    git checkout main

    # Clear any previous filter-repo metadata to avoid conflicts with signature restoration
    if [ -d .git/filter-repo ]; then
        echo "Clearing previous filter-repo metadata..."
        rm -rf .git/filter-repo
    fi

    # Check if there are any GPG signatures in the repository
    HAS_SIGNATURES=$(git log main $(git tag -l) --show-signature 2>&1 | grep -c "gpgsig" || true)

    # Store GPG signatures in commit messages before filtering (only if signatures exist).
    # If storing or restoring fails, don't push: the rewritten commits would not match the
    # previously exported history (and a force push would replace it).
    SIGNATURES_OK=1
    if [ "$HAS_SIGNATURES" -gt 0 ]; then
        echo "Found $HAS_SIGNATURES GPG signature(s), storing in commit messages..."
        python3 $MONOREPO_SCRIPT_DIR/store_signatures.py --refs main $(git tag -l)
        if [ $? -ne 0 ]; then
            echo "ERROR: Failed to store signatures."
            SIGNATURES_OK=0
        fi
    else
        echo "No GPG signatures found, skipping signature preservation..."
    fi

    $MONOREPO_SCRIPT_DIR/rewrite_history_from.sh $SUBDIRECTORY main $(git tag -l)
    if [ $? -eq 0 ]; then
        # Restore GPG signatures from commit messages after filtering (only if they were stored)
        if [ "$HAS_SIGNATURES" -gt 0 ]; then
            echo "Restoring GPG signatures from commit messages..."
            python3 $MONOREPO_SCRIPT_DIR/restore_signatures.py --refs main $(git tag -l)
            if [ $? -ne 0 ]; then
                echo "ERROR: Failed to restore signatures."
                SIGNATURES_OK=0
            fi
        fi

        # Restore remote URL after git-filter-repo removed it
        if [ ! -z "$REMOTE_URL" ]; then
            git remote remove $REMOTE 2>/dev/null
            git remote add $REMOTE "$REMOTE_URL"
            echo "Restored remote '$REMOTE' with URL: $REMOTE_URL"
        fi

        if [ "$SIGNATURES_OK" != "1" ]; then
            echo "Not pushing to '$REMOTE': signature preservation failed."
            FAILED_REMOTES="$FAILED_REMOTES $REMOTE(signatures)"
        else
            echo "Pushing changes made on 'main' and all tags into '$REMOTE/$BRANCH_TO_MERGE'"
            if [ "$MONOREPO_FORCE_PUSH" == "1" ]; then
                echo "Force-pushing (MONOREPO_FORCE_PUSH=1)"
                git push --tags $REMOTE +main:$BRANCH_TO_MERGE || FAILED_REMOTES="$FAILED_REMOTES $REMOTE(push)"
            else
                git push --tags $REMOTE main:$BRANCH_TO_MERGE || FAILED_REMOTES="$FAILED_REMOTES $REMOTE(push)"
            fi
            git lfs push $REMOTE main || FAILED_REMOTES="$FAILED_REMOTES $REMOTE(lfs-push)"
        fi
    else
        echo "Splitting repository for the remote '$REMOTE' failed! Not pushing anything into it."
        FAILED_REMOTES="$FAILED_REMOTES $REMOTE"
    fi

    # Put the monorepo history back before the next split. Stop if that fails:
    # continuing would split (and push) the wrong history.
    if ! restore_checkpoint; then
        trap - EXIT
        print_recovery_instructions
        exit 1
    fi
    $MONOREPO_SCRIPT_DIR/tag_refs_restore.sh
done

trap - EXIT
git branch -d "$CHECKPOINT"

if [ -n "$FAILED_REMOTES" ]; then
    echo "ERROR: Splitting failed for:$FAILED_REMOTES"
    exit 1
fi
