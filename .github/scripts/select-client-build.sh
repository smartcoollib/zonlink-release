#!/usr/bin/env bash
set -euo pipefail

case "$SOURCE_BRANCH" in main|test) ;; *) echo 'Invalid source branch' >&2; exit 1 ;; esac
[[ "$SOURCE_SHA" =~ ^[0-9a-f]{40}$ ]] || { echo 'Invalid source SHA' >&2; exit 1; }
case "$PLATFORM" in verify|auto|all|android|ios|macos|windows) ;; *) exit 1 ;; esac
case "$TARGET_ENVIRONMENT" in test|prod) ;; *) exit 1 ;; esac

# 环境与源分支绑定：测试包只能来自 test 分支，生产包只能来自 main 分支。
# auto 模式的环境由源分支推导（main→prod、test→test），天然满足约束；
# verify 只校验私库读取权限、不产出安装包，不施加此限制。
if [[ "$PLATFORM" != auto && "$PLATFORM" != verify ]]; then
  if [[ "$TARGET_ENVIRONMENT" == prod && "$SOURCE_BRANCH" != main ]]; then
    echo 'Production builds must come from the main branch.' >&2
    exit 1
  fi
  if [[ "$TARGET_ENVIRONMENT" == test && "$SOURCE_BRANCH" != test ]]; then
    echo 'Test builds must come from the test branch.' >&2
    exit 1
  fi
fi

# Only trusted branch history is fetched. No private worktree, logs or artifacts are produced here.
scratch=$(mktemp -d "$RUNNER_TEMP/ruslink.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
umask 077
printf '%s\n' "${RUSLINK_SOURCE_KEY:?Missing source deploy key}" > "$scratch/key"
printf '%s\n' 'github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl' > "$scratch/known_hosts"
export GIT_SSH_COMMAND="ssh -i '$scratch/key' -o IdentitiesOnly=yes -o BatchMode=yes -o HostKeyAlgorithms=ssh-ed25519 -o StrictHostKeyChecking=yes -o UserKnownHostsFile='$scratch/known_hosts'"
git init -q --bare "$scratch/source.git"
cd "$scratch/source.git"
if ! git -c protocol.version=2 fetch --quiet --filter=blob:none --no-tags \
  git@github.com:smartcoollib/RusLink.git "refs/heads/$SOURCE_BRANCH:refs/heads/source" > "$scratch/fetch.log" 2>&1; then
  echo 'Unable to read the source repository' >&2
  exit 1
fi
rm "$scratch/key"
if ! git merge-base --is-ancestor "$SOURCE_SHA" refs/heads/source 2>/dev/null; then
  echo 'The source SHA is outside the requested trusted branch' >&2
  exit 1
fi
echo 'Verified the requested commit belongs to the trusted source branch.'

if [[ "$PLATFORM" == verify ]]; then exit 0; fi

build_environment=$TARGET_ENVIRONMENT
ios_environment=$TARGET_ENVIRONMENT
baseline=''
superseded=false
if [[ "$PLATFORM" == auto ]]; then
  build_environment=test
  if [[ "$SOURCE_BRANCH" == main ]]; then build_environment=prod; fi
  ios_environment=prod

  # Compare against the last successful automatic release, including changes
  # from failed or skipped intermediate dispatches.
  if gh run list --repo "$GITHUB_REPOSITORY" --workflow mobile-build.yml \
    --event workflow_dispatch --status success --limit 100 --json displayTitle \
    --jq '.[].displayTitle' > "$scratch/runs"; then
    while IFS= read -r title; do
      [[ "$title" =~ ^Auto\ $SOURCE_BRANCH\ ([0-9a-f]{40})$ ]] || continue
      previous=${BASH_REMATCH[1]}
      if git merge-base --is-ancestor "$SOURCE_SHA" "$previous" 2>/dev/null; then
        superseded=true
        break
      fi
      if git merge-base --is-ancestor "$previous" "$SOURCE_SHA" 2>/dev/null; then
        baseline=$previous
        break
      fi
    done < "$scratch/runs"
  fi
fi

if [[ -n "$baseline" ]]; then
  git diff --no-renames --name-only -z "$baseline" "$SOURCE_SHA" > "$scratch/changes"
fi

{
  printf 'environment=%s\nios_environment=%s\n' "$build_environment" "$ios_environment"
  for target in android ios macos windows; do
    selected=false
    if [[ "$PLATFORM" == all || "$PLATFORM" == "$target" ]]; then
      selected=true
    elif [[ "$PLATFORM" == auto && "$superseded" == false ]]; then
      if [[ -z "$baseline" ]]; then
        selected=true
      else
        while IFS= read -r -d '' path; do
          case "$path" in
            apps/mobile/"$target"/*|apps/mobile/pubspec.yaml|apps/mobile/pubspec.lock|apps/mobile/scripts/ci/*|.github/actions/mobile-setup/*|.github/workflows/"$target"-build.yml|.github/workflows/mobile-build.yml)
              selected=true ;;
            apps/mobile/lib/*|apps/mobile/assets/*|apps/mobile/l10n.yaml)
              if [[ "$target" != windows || "$build_environment" != test ]]; then selected=true; fi ;;
          esac
        done < "$scratch/changes"
      fi
    fi
    printf '%s=%s\n' "$target" "$selected"
  done
} >> "$GITHUB_OUTPUT"
