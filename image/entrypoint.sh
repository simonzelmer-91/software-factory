#!/usr/bin/env bash
# Startet einen Factory-Job: Repo holen, Branch auschecken, Claude Code oder Gemini CLI mit Playbook laufen lassen.
# Erwartet: REPO, ISSUE, BRANCH, PROVIDER (claude|gemini), MODEL, WORKFLOW, GH_TOKEN,
# CLAUDE_CODE_OAUTH_TOKEN / ANTHROPIC_API_KEY (bei claude) oder GEMINI_API_KEY (bei gemini)
# und /work/prompt.md (vom Runner geschrieben).
set -euo pipefail

log() { echo "[factory] $*"; }

: "${REPO:?}" "${ISSUE:?}" "${BRANCH:?}"
PROVIDER="${PROVIDER:-claude}"
MODEL="${MODEL:-opus}"
export PHASE="${PHASE:-build}"   # check = prüfen, build = entwickeln, accept = unabhängige Abnahme
WORKFLOW="${WORKFLOW:-starter-kit}"

# Workflow-Skills als Nutzer-Skills bereitstellen (landen nicht im Ziel-Repo)
mkdir -p "$HOME/.claude/skills" "$HOME/.gemini/skills" "$HOME/.gemini/antigravity-cli/skills"
if [ -d "/factory/workflows/$WORKFLOW/skills" ]; then
  cp -r "/factory/workflows/$WORKFLOW/skills/." "$HOME/.claude/skills/"
  cp -r "/factory/workflows/$WORKFLOW/skills/." "$HOME/.gemini/skills/"
  cp -r "/factory/workflows/$WORKFLOW/skills/." "$HOME/.gemini/antigravity-cli/skills/"
fi

gh auth setup-git >/dev/null
GH_LOGIN=$(gh api user --jq .login)
GH_ID=$(gh api user --jq .id)
git config --global user.name "$GH_LOGIN (Software Factory)"
git config --global user.email "${GH_ID}+${GH_LOGIN}@users.noreply.github.com"
git config --global init.defaultBranch main

cd /work
if [ ! -d repo/.git ]; then
  log "Klone $REPO"
  gh repo clone "$REPO" repo -- --quiet
fi
cd repo
git fetch --quiet origin
# Reste eines abgebrochenen Laufs (z. B. Nutzungslimit) sichern, sonst scheitert der Checkout
if [ "$PHASE" != "accept" ]; then
  CUR=$(git symbolic-ref --quiet --short HEAD || true)
  if [ -n "$(git status --porcelain)" ]; then
    git config user.email >/dev/null || git config user.email "factory@localhost"
    git config user.name >/dev/null || git config user.name "Software Factory"
    git add -A
    git commit --quiet --no-verify -m "wip: Zwischenstand eines abgebrochenen Laufs"
  fi
  if git rev-parse --verify -q "origin/$CUR" >/dev/null; then BASE="origin/$CUR"; else BASE=$(git rev-parse --verify -q origin/HEAD || git rev-parse --verify -q origin/main || true); fi
  if [ -n "$CUR" ] && [ -n "$BASE" ] && [ -n "$(git rev-list "$BASE..HEAD")" ]; then
    if [ "$CUR" = "$BRANCH" ] && { [ "$BASE" != "origin/$CUR" ] || git merge-base --is-ancestor "origin/$CUR" HEAD; }; then
      git push --quiet origin "HEAD:refs/heads/$CUR" && log "Zwischenstand auf $CUR gepusht, der Lauf macht dort weiter"
    else
      RESCUE="rettung/$CUR-$(date -u +%Y%m%d-%H%M%S)"
      git push --quiet origin "HEAD:refs/heads/$RESCUE" && log "Zwischenstand gesichert in $RESCUE"
    fi
  fi
fi
git reset --quiet --hard
DEFAULT_BRANCH=$(gh repo view "$REPO" --json defaultBranchRef --jq .defaultBranchRef.name)
if git ls-remote --exit-code --heads origin "$BRANCH" >/dev/null 2>&1; then
  git checkout --quiet -B "$BRANCH" "origin/$BRANCH"
  # Die Abnahme startet immer mit genau dem gepushten Stand, ohne Reste früherer Läufe
  if [ "$PHASE" = "accept" ]; then git reset --quiet --hard "origin/$BRANCH" && git clean -ffdxq; fi
else
  git checkout --quiet -B "$BRANCH" "origin/$DEFAULT_BRANCH"
fi

# Abhängigkeiten installieren (zum Entwickeln und für die Abnahme nötig)
if [ "$PHASE" != "check" ] && [ -f .factory/setup.json ]; then
  INSTALL=$(jq -r '.install // empty' .factory/setup.json)
  if [ -n "$INSTALL" ]; then
    log "Setup: $INSTALL"
    bash -lc "$INSTALL" > /work/setup.log 2>&1 || log "Setup fehlgeschlagen (siehe /work/setup.log), der Agent kümmert sich"
  fi
fi

export FACTORY_DEFAULT_BRANCH="$DEFAULT_BRANCH"
log "Starte $PROVIDER ($MODEL, Phase: $PHASE, Workflow: $WORKFLOW) für $REPO#$ISSUE auf $BRANCH"
set +e
if [ "$PROVIDER" = "gemini" ]; then
  if [ -d /gemini-auth ]; then
    cp -r /gemini-auth/. "$HOME/.gemini/"
    # Skills nach dem Auth-Copy sicherstellen
    if [ -d "/factory/workflows/$WORKFLOW/skills" ]; then
      mkdir -p "$HOME/.gemini/skills" "$HOME/.gemini/antigravity-cli/skills"
      cp -r "/factory/workflows/$WORKFLOW/skills/." "$HOME/.gemini/skills/"
      cp -r "/factory/workflows/$WORKFLOW/skills/." "$HOME/.gemini/antigravity-cli/skills/"
    fi
  fi
  if [ -n "${GEMINI_API_KEY:-}" ]; then
    export ANTIGRAVITY_MODEL_PROVIDER="${ANTIGRAVITY_MODEL_PROVIDER:-gemini}"
  fi
  {
    cat /factory/playbook.md
    echo ""
    echo "---"
    echo ""
    cat /work/prompt.md
  } > /work/gemini-prompt.md
  agy -p "$(cat /work/gemini-prompt.md)" \
    --model "$MODEL" \
    --dangerously-skip-permissions \
    --output-format json \
    > /work/claude.jsonl 2> /work/claude.err
  CODE=$?
else
  claude -p "$(cat /work/prompt.md)" \
    --append-system-prompt-file /factory/playbook.md \
    --add-dir "/factory/workflows/$WORKFLOW" \
    --model "$MODEL" \
    --dangerously-skip-permissions \
    --output-format stream-json --verbose \
    > /work/claude.jsonl 2> /work/claude.err
  CODE=$?
fi
set -e
log "$PROVIDER beendet mit Exit-Code $CODE"
tail -n 1 /work/claude.jsonl | jq -r '"Ergebnis: " + ((.result // .status // "-") | tostring | .[0:500])' 2>/dev/null || true
exit $CODE
