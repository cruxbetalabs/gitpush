gitpush() {
  set -euo pipefail

  # ---------- helpers ----------
  _gp_is_git_repo() { git rev-parse --is-inside-work-tree >/dev/null 2>&1; }

  _gp_default_branch() {
    # Try to detect default branch name (main/master) from origin if possible.
    local ref
    ref="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)"
    if [[ -n "$ref" ]]; then
      echo "${ref#origin/}"
      return
    fi
    # Fall back to main/master heuristics
    if git show-ref --verify --quiet refs/heads/main; then echo "main"; return; fi
    if git show-ref --verify --quiet refs/heads/master; then echo "master"; return; fi
    echo "main"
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
    
    # Blue color for text
    local blue="\033[34m"
    local reset="\033[0m"
    
    echo "+${dashes}+"
    echo -e "|${spaces_left}${blue}${text}${reset}${spaces_right}|"
    echo "+${dashes}+"
  }

  _gp_generate_branch_name() {
    # Only generate if OPENAI_API_KEY is set
    if [[ -z "${OPENAI_API_KEY:-}" ]]; then
      return
    fi
    
    local diff
    diff="$(git diff --cached --minimal 2>/dev/null || git diff --minimal 2>/dev/null || true)"
    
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
  _gp_is_git_repo || { echo "Not inside a git repo."; return 1; }

  _gp_print_header

  if ! _gp_has_any_changes; then
    echo "No changes detected (working tree clean). Nothing to do."
    return 0
  fi

  local branch default_branch
  branch="$(_gp_current_branch)"
  default_branch="$(_gp_default_branch)"

  echo "Repo: $(basename "$(git rev-parse --show-toplevel)")"
  echo "Branch: $branch"
  echo

  # Branch workflow: ensure we're on a feature branch
  if [[ "$branch" == "$default_branch" ]]; then
    # On default branch - must create a new branch
    echo "You're on '$default_branch'. You need to create a feature branch."
    echo
    
    local generated_name
    generated_name="$(_gp_generate_branch_name)"
    
    local choice new_branch
    if [[ -n "$generated_name" ]]; then
      echo "Choose an option:"
      echo "  1) Use auto-generated name: $generated_name"
      echo "  2) Supply your own branch name"
      echo "  3) Quit"
      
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
          echo "Aborted."
          return 1
          ;;
        *)
          echo "Invalid selection. Aborting."
          return 1
          ;;
      esac
    else
      echo "No OpenAI API key found. Please supply a branch name."
      local raw
      raw="$(_gp_prompt "New branch name (e.g. feat/login, fix/crash, chore/deps)" "")"
      raw="$(_gp_slugify_branch "$raw")"
      if [[ -z "$raw" ]]; then
        echo "Branch name is empty. Aborting."
        return 1
      fi
      new_branch="$raw"
    fi
    
    if git show-ref --verify --quiet "refs/heads/$new_branch"; then
      if _gp_confirm "Branch '$new_branch' exists locally. Checkout it?" "y"; then
        git checkout "$new_branch"
      else
        echo "Aborting."
        return 1
      fi
    else
      git checkout -b "$new_branch"
    fi
    branch="$new_branch"
    echo "Now on branch: $branch"
    echo
  else
    # Not on default branch - ask if they want to go back to main
    echo "You're on '$branch' (not the default branch)."
    echo
    echo "Choose an option:"
    echo "  1) Continue working on '$branch'"
    echo "  2) Go back to '$default_branch' and create a new branch"
    echo "  3) Quit"
    
    local choice
    read -r -p "Select [1-3]: " choice
    
    case "$choice" in
      1)
        echo "Continuing on '$branch'..."
        echo
        ;;
      2)
        # Check if there are uncommitted changes
        if _gp_has_any_changes; then
          echo "You have uncommitted changes. Please commit or stash them first."
          return 1
        fi
        
        git checkout "$default_branch"
        echo "Switched to '$default_branch'."
        echo
        
        # Now create a new branch
        local generated_name
        generated_name="$(_gp_generate_branch_name)"
        
        local choice2 new_branch
        if [[ -n "$generated_name" ]]; then
          echo "Choose an option:"
          echo "  1) Use auto-generated name: $generated_name"
          echo "  2) Supply your own branch name"
          echo "  3) Quit"
          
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
                echo "Branch name is empty. Aborting."
                return 1
              fi
              new_branch="$raw"
              ;;
            3)
              echo "Aborted."
              return 1
              ;;
            *)
              echo "Invalid selection. Aborting."
              return 1
              ;;
          esac
        else
          echo "No OpenAI API key found. Please supply a branch name."
          local raw
          raw="$(_gp_prompt "New branch name (e.g. feat/login, fix/crash, chore/deps)" "")"
          raw="$(_gp_slugify_branch "$raw")"
          if [[ -z "$raw" ]]; then
            echo "Branch name is empty. Aborting."
            return 1
          fi
          new_branch="$raw"
        fi
        
        if git show-ref --verify --quiet "refs/heads/$new_branch"; then
          if _gp_confirm "Branch '$new_branch' exists locally. Checkout it?" "y"; then
            git checkout "$new_branch"
          else
            echo "Aborting."
            return 1
          fi
        else
          git checkout -b "$new_branch"
        fi
        branch="$new_branch"
        echo "Now on branch: $branch"
        echo
        ;;
      3)
        echo "Aborted."
        return 1
        ;;
      *)
        echo "Invalid selection. Aborting."
        return 1
        ;;
    esac
  fi

  # Stage
  if _gp_confirm "Stage all changes? (git add .)" "y"; then
    git add .
  else
    echo "Okay—stage changes manually, then re-run gitpush."
    return 1
  fi

  if ! _gp_has_staged_changes; then
    echo "No staged changes after 'git add .'. Nothing to commit."
    return 0
  fi

  # Commit message flow
  local msg suggested choice
  suggested="$(_gp_generate_commit_message || true)"
  if [[ -n "$suggested" ]]; then
    echo
    echo "Suggested commit message:"
    echo "  $suggested"
  else
    echo
    echo "No LLM commit message available (or none generated)."
  fi
  echo

  while true; do
    echo "Choose an option:"
    echo "  1) Use suggested message"
    echo "  2) Edit suggested message"
    echo "  3) Re-generate suggested message"
    echo "  4) Type my own message"
    echo "  5) Abort"
    read -r -p "Select [1-5]: " choice

    case "$choice" in
      1)
        if [[ -n "$suggested" ]]; then
          msg="$suggested"
          break
        else
          echo "No suggested message. Choose another option."
        fi
        ;;
      2)
        if [[ -n "$suggested" ]]; then
          msg="$(_gp_prompt "Edit message" "$suggested")"
          break
        else
          echo "No suggested message to edit."
        fi
        ;;
      3)
        suggested="$(_gp_generate_commit_message || true)"
        if [[ -n "$suggested" ]]; then
          echo
          echo "New suggested message:"
          echo "  $suggested"
          echo
        else
          echo "Still no suggestion. (LLM not configured?)"
        fi
        ;;
      4)
        msg="$(_gp_prompt "Commit message" "")"
        if [[ -n "$msg" ]]; then break; fi
        echo "Message can't be empty."
        ;;
      5)
        echo "Aborted."
        return 1
        ;;
      *)
        echo "Invalid selection."
        ;;
    esac
  done

  # Commit
  echo
  echo "About to commit with:"
  echo "  $msg"
  if ! _gp_confirm "Proceed with commit?" "y"; then
    echo "Aborted."
    return 1
  fi

  git commit -m "$msg"

  # Push (set upstream if needed)
  echo
  if git rev-parse --abbrev-ref --symbolic-full-name "@{u}" >/dev/null 2>&1; then
    echo "Pushing to existing upstream..."
    git push
  else
    echo "No upstream set. Setting upstream to origin/$branch ..."
    git push -u origin "$branch"
  fi

  echo
  echo "Done"
}