gitpush() {
  set -euo pipefail

  # ---------- config ----------
  local DEFAULT_BRANCH="${GITPUSH_DEFAULT_BRANCH:-main}"

  # ---------- colors ----------
  local COLOR_RESET="\033[0m"
  local COLOR_BLUE="\033[34m"
  local COLOR_GREEN="\033[32m"
  local COLOR_YELLOW="\033[33m"
  local COLOR_RED="\033[31m"
  local COLOR_CYAN="\033[36m"
  local COLOR_MAGENTA="\033[35m"
  local COLOR_GRAY="\033[90m"
  local COLOR_BOLD="\033[1m"

  # ---------- helpers ----------
  _gp_is_git_repo() { git rev-parse --is-inside-work-tree >/dev/null 2>&1; }

  _gp_run_git() {
    # Run git command and colorize output
    echo -e "${COLOR_GRAY}\$ git $*${COLOR_RESET}"
    git "$@" 2>&1 | while IFS= read -r line; do
      echo -e "${COLOR_CYAN}${line}${COLOR_RESET}"
    done
    return "${PIPESTATUS[0]}"
  }

  _gp_default_branch() {
    # Try to detect default branch name (main/master) from origin if possible.
    local ref
    ref="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)"
    if [[ -n "$ref" ]]; then
      echo "${ref#origin/}"
      return
    fi
    # Fall back to configured default or local branches
    if git show-ref --verify --quiet "refs/heads/$DEFAULT_BRANCH"; then echo "$DEFAULT_BRANCH"; return; fi
    if git show-ref --verify --quiet refs/heads/main; then echo "main"; return; fi
    if git show-ref --verify --quiet refs/heads/master; then echo "master"; return; fi
    echo "$DEFAULT_BRANCH"
  }

  _gp_current_branch() {
    git rev-parse --abbrev-ref HEAD 2>/dev/null || echo ""
  }

  _gp_has_staged_changes() {
    ! git diff --cached --quiet
  }

  _gp_has_any_changes() {
    ! git diff --quiet || ! git diff --cached --quiet || [[ -n "$(git ls-files --others --exclude-standard)" ]]
  }

  _gp_print_header() {
    echo
    _gp_make_banner "gitpush"
    echo
  }

  _gp_prompt() {
    local prompt="$1"
    local default="${2:-}"
    local ans=""
    if [[ -n "$default" ]]; then
      read -r -p "$prompt [$default]: " ans
      echo "${ans:-$default}"
    else
      read -r -p "$prompt: " ans
      echo "$ans"
    fi
  }

  _gp_confirm() {
    local prompt="$1"
    local default="${2:-y}" # y/n
    local ans=""
    if [[ "$default" == "y" ]]; then
      read -r -p "$prompt [Y/n]: " ans
      ans="${ans:-y}"
    else
      read -r -p "$prompt [y/N]: " ans
      ans="${ans:-n}"
    fi
    [[ "$ans" =~ ^[Yy]$ ]]
  }

  _gp_slugify_branch() {
    # Basic slugify: spaces -> -, keep alnum/._-/ , lowercase
    echo "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[[:space:]]+/-/g; s/[^a-z0-9._\/-]+/-/g; s/-+/-/g; s/^[-\/]+|[-\/]+$//g'
  }

  _gp_make_banner() {
    local text="$1"
    local text_len=${#text}
    local padding=2
    local total_width=$((text_len + padding * 2))
    
    # Calculate left and right padding for centering
    local left_pad=$padding
    local right_pad=$padding
    
    # Create border with dashes
    local dashes=$(printf '%*s' "$total_width" | tr ' ' '=')
    
    # Create padded spaces
    local spaces_left=$(printf '%*s' "$left_pad" '')
    local spaces_right=$(printf '%*s' "$right_pad" '')
    
    echo -e "${COLOR_BOLD}+${dashes}+${COLOR_RESET}"
    echo -e "${COLOR_BOLD}|${spaces_left}${COLOR_BLUE}${text}${COLOR_RESET}${COLOR_BOLD}${spaces_right}|${COLOR_RESET}"
    echo -e "${COLOR_BOLD}+${dashes}+${COLOR_RESET}"
  }

  _gp_generate_branch_name() {
    # Only generate if OPENAI_API_KEY is set
    if [[ -z "${OPENAI_API_KEY:-}" ]]; then
      return
    fi
    
    local diff
    # Try to get diff from any changes (staged or unstaged)
    diff="$(git diff --minimal 2>/dev/null || git diff --cached --minimal 2>/dev/null || true)"
    
    if [[ -z "$diff" ]]; then
      return
    fi
    
    local prompt
    prompt=$(cat <<'EOF'
Generate a short git branch name in the format: commit-type/commit-summary

Examples:
- feat/user-login
- fix/crash-on-startup
- chore/update-deps
- refactor/api-client
- docs/readme-update

Rules:
- Output ONLY the branch name (no explanation, no quotes)
- Format MUST be: commit-type/commit-summary
- Use conventional commit types: feat/fix/chore/refactor/docs/test/build/ci/perf
- Summary should be kebab-case (lowercase with hyphens)
- Keep total length under 40 characters
- Be specific and descriptive
EOF
)
    
    local model="${GITPUSH_OPENAI_MODEL:-gpt-4o-mini}"
    local full_prompt
    full_prompt=$(printf "%s\n\nDIFF:\n%s" "$prompt" "$diff")
    
    local suggested
    suggested=$(curl -s https://api.openai.com/v1/responses \
      -H "Content-Type: application/json" \
      -H "Authorization: Bearer $OPENAI_API_KEY" \
      -d "{
        \"model\": \"$model\",
        \"input\": $(printf '%s' "$full_prompt" | jq -Rs .),
        \"temperature\": 0.7,
        \"max_output_tokens\": 50
      }" 2>/dev/null | jq -r '.output[0].content[0].text // empty' | head -n 1 | tr -d '"' || true)
    
    if [[ -n "$suggested" ]]; then
      suggested=$(_gp_slugify_branch "$suggested")
      if [[ -n "$suggested" ]]; then
        echo "$suggested"
      fi
    fi
  }

  # ----- LLM commit message generation (pluggable) -----
  # It tries:
  # 1) OpenAI API (if OPENAI_API_KEY is set)
  # 2) $GITPUSH_LLM_CMD if set (must read prompt from stdin and print message to stdout)
  # 3) `llm` (Simon Willison) if installed
  # 4) `ollama` if installed (uses model from $GITPUSH_OLLAMA_MODEL or "llama3.1")
  _gp_generate_commit_message() {
    local diff
    diff="$(git diff --cached --minimal || true)"
    if [[ -z "$diff" ]]; then
      echo "chore: update"
      return
    fi

    local prompt
    prompt=$(
      cat <<'EOF'
You are generating a concise git commit message.
Rules:
- Output ONLY the commit subject line (no bullets, no body, no quotes).
- Use imperative mood.
- Prefer conventional commits style: feat/fix/chore/refactor/docs/test/build/ci/perf.
- Keep it under ~72 characters.
- Be specific about what changed.
EOF
    )

    # Try OpenAI API first (if OPENAI_API_KEY is set)
    if [[ -n "${OPENAI_API_KEY:-}" ]]; then
      local model="${GITPUSH_OPENAI_MODEL:-gpt-4o-mini}"
      local full_prompt
      full_prompt=$(printf "%s\n\nDIFF:\n%s" "$prompt" "$diff")
      
      local suggested
      suggested=$(curl -s https://api.openai.com/v1/responses \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $OPENAI_API_KEY" \
        -d "{
          \"model\": \"$model\",
          \"input\": $(printf '%s' "$full_prompt" | jq -Rs .),
          \"temperature\": 0.7,
          \"max_output_tokens\": 100
        }" 2>/dev/null | jq -r '.output[0].content[0].text // empty' | head -n 1 | tr -d '"' || true)
      
      if [[ -n "$suggested" ]]; then
        echo "$suggested"
        return
      fi
    fi

    if [[ -n "${GITPUSH_LLM_CMD:-}" ]]; then
      # shellcheck disable=SC2086
      printf "%s\n\nDIFF:\n%s\n" "$prompt" "$diff" | eval "$GITPUSH_LLM_CMD" | head -n 1
      return
    fi

    if command -v llm >/dev/null 2>&1; then
      printf "%s\n\nDIFF:\n%s\n" "$prompt" "$diff" | llm -m "${GITPUSH_LLM_MODEL:-gpt-4o-mini}" 2>/dev/null | head -n 1
      return
    fi

    if command -v ollama >/dev/null 2>&1; then
      local model="${GITPUSH_OLLAMA_MODEL:-llama3.1}"
      printf "%s\n\nDIFF:\n%s\n" "$prompt" "$diff" | ollama run "$model" 2>/dev/null | head -n 1
      return
    fi

    echo ""
  }

  # ---------- start ----------
  if ! command -v git >/dev/null 2>&1; then
    echo -e "${COLOR_RED}Error: git is not installed. Please install git first.${COLOR_RESET}"
    return 1
  fi

  _gp_is_git_repo || { echo -e "${COLOR_RED}Error: Not inside a git repo.${COLOR_RESET}"; return 1; }

  _gp_print_header

  if ! _gp_has_any_changes; then
    echo -e "${COLOR_GREEN}No changes detected (working tree clean). Nothing to do.${COLOR_RESET}"
    return 0
  fi

  local branch default_branch
  branch="$(_gp_current_branch)"
  default_branch="$(_gp_default_branch)"

  echo -e "${COLOR_BOLD}Repo:${COLOR_RESET} ${COLOR_CYAN}$(basename "$(git rev-parse --show-toplevel)")${COLOR_RESET}"
  echo -e "${COLOR_BOLD}Branch:${COLOR_RESET} ${COLOR_YELLOW}$branch${COLOR_RESET}"
  echo

  # Branch workflow: ensure we're on a feature branch
  if [[ "$branch" == "$default_branch" ]]; then
    # On default branch - must create a new branch
    echo -e "${COLOR_YELLOW}You're on '${COLOR_BOLD}$default_branch${COLOR_RESET}${COLOR_YELLOW}'. You need to create a feature branch.${COLOR_RESET}"
    echo
    
    local generated_name
    generated_name="$(_gp_generate_branch_name)"
    
    local choice new_branch
    if [[ -n "$generated_name" ]]; then
      echo -e "${COLOR_BOLD}Choose an option:${COLOR_RESET}"
      echo -e "  ${COLOR_GREEN}1)${COLOR_RESET} Use auto-generated name: ${COLOR_CYAN}$generated_name${COLOR_RESET}"
      echo -e "  ${COLOR_GREEN}2)${COLOR_RESET} Supply your own branch name"
      echo -e "  ${COLOR_RED}3)${COLOR_RESET} Quit"
      
      read -r -p "Select [1-3]: " choice
      
      case "$choice" in
        1)
          new_branch="$generated_name"
          ;;
        2)
          local raw
          raw="$(_gp_prompt "New branch name (e.g. feat/login, fix/crash, chore/deps)" "")"
          raw="$(_gp_slugify_branch "$raw")"
          if [[ -z "$raw" ]]; then
            echo "Branch name is empty. Aborting."
            return 1
          fi
          new_branch="$raw"
          ;;
        3)
          echo -e "${COLOR_RED}Aborted.${COLOR_RESET}"
          return 1
          ;;
        *)
          echo -e "${COLOR_RED}Invalid selection. Aborting.${COLOR_RESET}"
          return 1
          ;;
      esac
    else
      echo -e "${COLOR_YELLOW}Unable to auto-generate branch name. Please supply a branch name.${COLOR_RESET}"
      local raw
      raw="$(_gp_prompt "New branch name (e.g. feat/login, fix/crash, chore/deps)" "")"
      raw="$(_gp_slugify_branch "$raw")"
      if [[ -z "$raw" ]]; then
        echo -e "${COLOR_RED}Branch name is empty. Aborting.${COLOR_RESET}"
        return 1
      fi
      new_branch="$raw"
    fi
    
    if git show-ref --verify --quiet "refs/heads/$new_branch"; then
      if _gp_confirm "Branch '$new_branch' exists locally. Checkout it?" "y"; then
        _gp_run_git checkout "$new_branch"
      else
        echo -e "${COLOR_RED}Aborting.${COLOR_RESET}"
        return 1
      fi
    else
      _gp_run_git checkout -b "$new_branch"
    fi
    branch="$new_branch"
    echo -e "${COLOR_GREEN}Now on branch: ${COLOR_YELLOW}$branch${COLOR_RESET}"
    echo
  else
    # Not on default branch - ask if they want to go back to main
    echo -e "${COLOR_YELLOW}You're on '${COLOR_BOLD}$branch${COLOR_RESET}${COLOR_YELLOW}' (not the default branch).${COLOR_RESET}"
    echo
    echo -e "${COLOR_BOLD}Choose an option:${COLOR_RESET}"
    echo -e "  ${COLOR_GREEN}1)${COLOR_RESET} Continue working on '${COLOR_YELLOW}$branch${COLOR_RESET}'"
    echo -e "  ${COLOR_GREEN}2)${COLOR_RESET} Go back to '${COLOR_YELLOW}$default_branch${COLOR_RESET}' and create a new branch"
    echo -e "  ${COLOR_RED}3)${COLOR_RESET} Quit"
    
    local choice
    read -r -p "Select [1-3]: " choice
    
    case "$choice" in
      1)
        echo -e "${COLOR_GREEN}Continuing on '${COLOR_YELLOW}$branch${COLOR_RESET}${COLOR_GREEN}'...${COLOR_RESET}"
        echo
        ;;
      2)
        # Check if there are uncommitted changes
        if _gp_has_any_changes; then
          echo -e "${COLOR_RED}You have uncommitted changes. Please commit or stash them first.${COLOR_RESET}"
          return 1
        fi
        
        _gp_run_git checkout "$default_branch"
        echo -e "${COLOR_GREEN}Switched to '${COLOR_YELLOW}$default_branch${COLOR_RESET}${COLOR_GREEN}'.${COLOR_RESET}"
        echo
        
        # Now create a new branch
        local generated_name
        generated_name="$(_gp_generate_branch_name)"
        
        local choice2 new_branch
        if [[ -n "$generated_name" ]]; then
          echo -e "${COLOR_BOLD}Choose an option:${COLOR_RESET}"
          echo -e "  ${COLOR_GREEN}1)${COLOR_RESET} Use auto-generated name: ${COLOR_CYAN}$generated_name${COLOR_RESET}"
          echo -e "  ${COLOR_GREEN}2)${COLOR_RESET} Supply your own branch name"
          echo -e "  ${COLOR_RED}3)${COLOR_RESET} Quit"
          
          read -r -p "Select [1-3]: " choice2
          
          case "$choice2" in
            1)
              new_branch="$generated_name"
              ;;
            2)
              local raw
              raw="$(_gp_prompt "New branch name (e.g. feat/login, fix/crash, chore/deps)" "")"
              raw="$(_gp_slugify_branch "$raw")"
              if [[ -z "$raw" ]]; then
                echo -e "${COLOR_RED}Branch name is empty. Aborting.${COLOR_RESET}"
                return 1
              fi
              new_branch="$raw"
              ;;
            3)
              echo -e "${COLOR_RED}Aborted.${COLOR_RESET}"
              return 1
              ;;
            *)
              echo -e "${COLOR_RED}Invalid selection. Aborting.${COLOR_RESET}"
              return 1
              ;;
          esac
        else
          echo -e "${COLOR_YELLOW}Unable to auto-generate branch name. Please supply a branch name.${COLOR_RESET}"
          local raw
          raw="$(_gp_prompt "New branch name (e.g. feat/login, fix/crash, chore/deps)" "")"
          raw="$(_gp_slugify_branch "$raw")"
          if [[ -z "$raw" ]]; then
            echo -e "${COLOR_RED}Branch name is empty. Aborting.${COLOR_RESET}"
            return 1
          fi
          new_branch="$raw"
        fi
        
        if git show-ref --verify --quiet "refs/heads/$new_branch"; then
          if _gp_confirm "Branch '$new_branch' exists locally. Checkout it?" "y"; then
            _gp_run_git checkout "$new_branch"
          else
            echo -e "${COLOR_RED}Aborting.${COLOR_RESET}"
            return 1
          fi
        else
          _gp_run_git checkout -b "$new_branch"
        fi
        branch="$new_branch"
        echo -e "${COLOR_GREEN}Now on branch: ${COLOR_YELLOW}$branch${COLOR_RESET}"
        echo
        ;;
      3)
        echo -e "${COLOR_RED}Aborted.${COLOR_RESET}"
        return 1
        ;;
      *)
        echo -e "${COLOR_RED}Invalid selection. Aborting.${COLOR_RESET}"
        return 1
        ;;
    esac
  fi

  # Stage
  if _gp_confirm "Stage all changes? (git add .)" "y"; then
    _gp_run_git add .
  else
    echo -e "${COLOR_YELLOW}Okay—stage changes manually, then re-run gitpush.${COLOR_RESET}"
    return 1
  fi

  if ! _gp_has_staged_changes; then
    echo -e "${COLOR_YELLOW}No staged changes after 'git add .'. Nothing to commit.${COLOR_RESET}"
    return 0
  fi

  # Commit message flow
  local msg suggested choice
  suggested="$(_gp_generate_commit_message || true)"
  if [[ -n "$suggested" ]]; then
    echo
    echo -e "${COLOR_BOLD}Suggested commit message:${COLOR_RESET}"
    echo -e "  ${COLOR_MAGENTA}$suggested${COLOR_RESET}"
  else
    echo
    echo -e "${COLOR_YELLOW}No LLM commit message available (or none generated).${COLOR_RESET}"
  fi
  echo

  while true; do
    echo -e "${COLOR_BOLD}Choose an option:${COLOR_RESET}"
    echo -e "  ${COLOR_GREEN}1)${COLOR_RESET} Use suggested message"
    echo -e "  ${COLOR_GREEN}2)${COLOR_RESET} Edit suggested message"
    echo -e "  ${COLOR_GREEN}3)${COLOR_RESET} Re-generate suggested message"
    echo -e "  ${COLOR_GREEN}4)${COLOR_RESET} Type my own message"
    echo -e "  ${COLOR_RED}5)${COLOR_RESET} Abort"
    read -r -p "Select [1-5]: " choice

    case "$choice" in
      1)
        if [[ -n "$suggested" ]]; then
          msg="$suggested"
          break
        else
          echo -e "${COLOR_YELLOW}No suggested message. Choose another option.${COLOR_RESET}"
        fi
        ;;
      2)
        if [[ -n "$suggested" ]]; then
          msg="$(_gp_prompt "Edit message" "$suggested")"
          break
        else
          echo -e "${COLOR_YELLOW}No suggested message to edit.${COLOR_RESET}"
        fi
        ;;
      3)
        suggested="$(_gp_generate_commit_message || true)"
        if [[ -n "$suggested" ]]; then
          echo
          echo -e "${COLOR_BOLD}New suggested message:${COLOR_RESET}"
          echo -e "  ${COLOR_MAGENTA}$suggested${COLOR_RESET}"
          echo
        else
          echo -e "${COLOR_YELLOW}Still no suggestion. (LLM not configured?)${COLOR_RESET}"
        fi
        ;;
      4)
        msg="$(_gp_prompt "Commit message" "")"
        if [[ -n "$msg" ]]; then break; fi
        echo -e "${COLOR_RED}Message can't be empty.${COLOR_RESET}"
        ;;
      5)
        echo -e "${COLOR_RED}Aborted.${COLOR_RESET}"
        return 1
        ;;
      *)
        echo -e "${COLOR_YELLOW}Invalid selection.${COLOR_RESET}"
        ;;
    esac
  done

  # Commit
  echo
  echo -e "${COLOR_BOLD}About to commit with:${COLOR_RESET}"
  echo -e "  ${COLOR_MAGENTA}$msg${COLOR_RESET}"
  if ! _gp_confirm "Proceed with commit?" "y"; then
    echo -e "${COLOR_RED}Aborted.${COLOR_RESET}"
    return 1
  fi

  _gp_run_git commit -m "$msg"

  # Push (set upstream if needed)
  echo
  if git rev-parse --abbrev-ref --symbolic-full-name "@{u}" >/dev/null 2>&1; then
    echo -e "${COLOR_BOLD}Pushing to existing upstream...${COLOR_RESET}"
    _gp_run_git push
  else
    echo -e "${COLOR_BOLD}No upstream set. Setting upstream to ${COLOR_YELLOW}origin/$branch${COLOR_RESET}${COLOR_BOLD}...${COLOR_RESET}"
    _gp_run_git push -u origin "$branch"
  fi

  echo
  echo -e "${COLOR_GREEN}${COLOR_BOLD}✓ Done${COLOR_RESET}"
}