#!/bin/bash
#
# Terminal interface for pulling, pushing, branching and opening pull requests
# in this repository and its submodules. Offers to install missing dependencies.
set -uo pipefail

# Full fingerprint of the only key accepted by SystemUpdate.sh.
SigningKey="35A14104CDF11BA0565681206979BC4D23F60269"
ContributionPrefix="Projects/Contributions/"
Input=""
Failed=()

# Contributions are third-party repositories with feature branches for pull requests.
IsContribution() {
  [[ "$1" == "$ContributionPrefix"* ]]
}

ListSubmodules() {
  git submodule foreach --recursive --quiet 'echo "$displaypath"'
}

# Package names are listed in the same order as the commands.
InstallMissing() {
  local Commands=(git gpg whiptail gh) Missing=() Packages=() Names Manager Index Answer Sudo=()
  declare -A PackageNames=(
    [pacman]="git gnupg libnewt github-cli"
    [apt-get]="git gnupg whiptail gh"
    [dnf]="git gnupg2 newt gh"
    [zypper]="git gpg2 newt gh"
  )

  for Index in "${!Commands[@]}"; do
    command -v "${Commands[Index]}" >/dev/null || Missing+=("$Index")
  done
  [[ ${#Missing[@]} -gt 0 ]] || return 0

  for Manager in pacman apt-get dnf zypper; do
    command -v "$Manager" >/dev/null && break
    Manager=""
  done
  if [[ -z "$Manager" ]]; then
    echo "No supported package manager found." >&2
    return 1
  fi

  read -ra Names <<<"${PackageNames[$Manager]}"
  for Index in "${Missing[@]}"; do
    Packages+=("${Names[Index]}")
  done
  read -rp "Install missing packages (${Packages[*]})? [y/N] " Answer
  [[ "$Answer" == [yY] ]] || return 1

  [[ $EUID -eq 0 ]] || Sudo=(sudo)
  case "$Manager" in
    pacman) "${Sudo[@]}" pacman -S --needed "${Packages[@]}" ;;
    apt-get) "${Sudo[@]}" apt-get update && "${Sudo[@]}" apt-get install "${Packages[@]}" ;;
    *) "${Sudo[@]}" "$Manager" install "${Packages[@]}" ;;
  esac
}

# whiptail draws on stdout and returns the selection on stderr.
Dialog() {
  whiptail --title "TrafkSite Sync" "$@" 3>&1 1>&2 2>&3
}

Message() {
  Dialog --msgbox "$1" 10 70
}

Menu() {
  local Prompt="$1"
  shift
  Dialog --menu "$Prompt" 22 76 14 "$@"
}

Ask() {
  Input="$(Dialog --inputbox "$1" 10 70)" && [[ -n "$Input" ]]
}

CurrentBranch() {
  git symbolic-ref --quiet --short HEAD
}

DefaultBranch() {
  if git show-ref --verify --quiet refs/heads/main ||
     git show-ref --verify --quiet refs/remotes/origin/main; then
    echo main
  else
    echo master
  fi
}

# Submodules are checked out detached after initialization. Own repositories are
# then switched to their default branch, contributions need an explicit branch.
EnsureBranch() {
  CurrentBranch >/dev/null && return 0
  if IsContribution "$1"; then
    echo "ERROR: $1 has a detached HEAD, create a branch first." >&2
    return 1
  fi
  git checkout --quiet "$(DefaultBranch)"
}

# Checks every commit that is on no remote. %G? is locale independent:
# G = good, U = good with unknown trust.
VerifySignatures() {
  local Log Status Fingerprint Commit Result=0
  Log="$(git log --format='%h %G? %GF' HEAD --not --remotes)" || return 1
  while read -r Commit Status Fingerprint; do
    [[ -n "$Commit" ]] || continue
    if [[ "$Status" != [GU] || "$Fingerprint" != "$SigningKey" ]]; then
      echo "ERROR: Commit $Commit is not signed with $SigningKey." >&2
      Result=1
    fi
  done <<<"$Log"
  return "$Result"
}

# Merge commits are signed so that they pass VerifySignatures.
PullRepository() (
  cd "$1" && EnsureBranch "$1" || exit 1
  Branch="$(CurrentBranch)"
  git ls-remote --exit-code --heads origin "refs/heads/$Branch" >/dev/null
  case $? in
    0) git pull --no-rebase --no-edit --gpg-sign="$SigningKey" origin "$Branch" ;;
    2) echo "Branch $Branch is not on origin, nothing to pull." ;;
    *) exit 1 ;;
  esac
)

PushRepository() (
  cd "$1" && EnsureBranch "$1" || exit 1
  git add -A || exit 1
  git diff --cached --quiet || git commit -S"$SigningKey" -m "$Input" || exit 1
  VerifySignatures || exit 1
  # "check" rejects the push if a referenced submodule commit is on no remote.
  git push --recurse-submodules=check --set-upstream origin "$(CurrentBranch)"
)

# Switches to an existing local or remote branch, otherwise creates it from HEAD.
SwitchBranch() (
  cd "$1" || exit 1
  if git show-ref --verify --quiet "refs/heads/$Input" ||
     git show-ref --verify --quiet "refs/remotes/origin/$Input"; then
    git switch "$Input"
  else
    git switch --create "$Input"
  fi
)

# gh targets the parent repository if origin is a fork.
CreatePullRequest() (
  Root="$PWD"
  cd "$1" || exit 1
  Branch="$(CurrentBranch)" && [[ "$Branch" != "$(DefaultBranch)" ]] || {
    echo "ERROR: $1 needs a feature branch for a pull request." >&2
    exit 1
  }
  cd "$Root" && PushRepository "$1" && cd "$1" || exit 1
  if [[ "$(gh pr view --json state --jq .state 2>/dev/null)" == "OPEN" ]]; then
    gh pr view --json url --jq .url
  else
    gh pr create --title "$Input" --body "$Input"
  fi
)

Run() {
  local Operation="$1" Repository="$2"
  echo "→ $Repository"
  "$Operation" "$Repository" || Failed+=("$Repository")
}

# Initializes missing submodules level by level. Initialized ones keep their HEAD.
InitSubmodules() {
  local Parent="$1" Path FullPath
  [[ -f "$Parent/.gitmodules" ]] || return 0

  while read -r _ Path <&3; do
    FullPath="$Parent/$Path"
    FullPath="${FullPath#./}"
    if [[ ! -e "$FullPath/.git" ]] &&
       ! git -C "$Parent" submodule update --init -- "$Path"; then
      Failed+=("$FullPath")
      continue
    fi
    InitSubmodules "$FullPath"
  done 3< <(git config --file "$Parent/.gitmodules" --get-regexp '\.path$')
}

PullAll() {
  local Submodules Repository
  Run PullRepository .
  [[ ${#Failed[@]} -eq 0 ]] || return
  InitSubmodules .

  mapfile -t Submodules < <(ListSubmodules)
  for Repository in "${Submodules[@]}"; do
    IsContribution "$Repository" || Run PullRepository "$Repository"
  done
}

# Reversed order pushes nested submodules before their parents.
PushAll() {
  local Submodules Repository
  mapfile -t Submodules < <(ListSubmodules | tac)
  for Repository in "${Submodules[@]}"; do
    IsContribution "$Repository" || Run PushRepository "$Repository"
  done
  Run PushRepository .
}

# Shows each repository with its branch and number of changed files.
ChooseRepository() {
  local Items=() Path Branch Changes
  [[ "$1" != "pull" && "$1" != "push" ]] || Items+=(all "all own repositories")
  while read -r Path; do
    Branch="$(git -C "$Path" symbolic-ref --quiet --short HEAD || echo detached)"
    Changes="$(git -C "$Path" status --porcelain | wc -l)"
    Items+=("$Path" "$Branch, $Changes changed")
  done < <(echo "."; ListSubmodules)
  Menu "Repository" "${Items[@]}"
}

ChooseBranch() {
  local Items=(new "create a new branch") Name Choice
  while read -r Name; do
    Items+=("$Name" " ")
  done < <(git -C "$1" for-each-ref --format='%(refname:lstrip=2)' refs/heads refs/remotes/origin |
    sed 's|^origin/||' | grep -vx -e HEAD -e origin | sort -u)

  Choice="$(Menu "Branch of $1" "${Items[@]}")" || return 1
  if [[ "$Choice" == "new" ]]; then
    Ask "New branch name"
  else
    Input="$Choice"
  fi
}

# Collects the input required by the action. Fails if the user cancels.
Prepare() {
  local Action="$1" Target="$2"
  case "$Action" in
    pull) return 0 ;;
    branch) ChooseBranch "$Target"; return ;;
  esac

  if ! gpg --batch --list-secret-keys "$SigningKey" >/dev/null 2>&1; then
    Message "Secret key $SigningKey is not available."
    return 1
  fi
  if [[ "$Action" == "push" ]]; then
    Ask "Commit message"
    return
  fi
  if ! command -v gh >/dev/null; then
    Message "GitHub CLI is not installed."
    return 1
  fi
  if ! gh auth status >/dev/null 2>&1; then
    clear
    gh auth login || return 1
  fi
  Ask "Pull request title"
}

Execute() {
  local Action="$1" Target="$2"
  Failed=()
  clear
  case "$Action:$Target" in
    pull:all) PullAll ;;
    push:all) PushAll ;;
    pull:*) Run PullRepository "$Target" ;;
    push:*) Run PushRepository "$Target" ;;
    branch:*) Run SwitchBranch "$Target" ;;
    pr:*) Run CreatePullRequest "$Target" ;;
  esac

  echo
  if [[ ${#Failed[@]} -eq 0 ]]; then
    echo "${Action^} complete (⌐■_■)"
  else
    echo "ERROR: $Action failed for: ${Failed[*]}" >&2
  fi
  read -rp "Press Enter to return to the menu."
}

cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
# gh is only needed for pull requests, the other commands are mandatory.
InstallMissing
for Command in git gpg whiptail; do
  if ! command -v "$Command" >/dev/null; then
    echo "ERROR: $Command is not installed." >&2
    exit 1
  fi
done
# pinentry needs the terminal to ask for the passphrase.
GPG_TTY="$(tty)"
export GPG_TTY

while Action="$(Menu "Action" \
    pull "Pull repositories" \
    push "Commit and push" \
    branch "Create or switch branch" \
    pr "Open pull request")"; do
  Target="$(ChooseRepository "$Action")" || continue
  Prepare "$Action" "$Target" && Execute "$Action" "$Target"
done
clear
