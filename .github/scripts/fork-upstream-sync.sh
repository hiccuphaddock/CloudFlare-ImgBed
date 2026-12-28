#!/usr/bin/env bash
set -Eeuo pipefail

patch_gitignore() {
  local target="${1:-.gitignore}"
  [[ -f "$target" ]] || return 0
  node - "$target" <<'NODE'
const fs = require('fs');
const file = process.argv[2];
const text = fs.readFileSync(file, 'utf8');
const lines = text.split(/\r?\n/);
const out = [];
let inserted = false;

for (let i = 0; i < lines.length; i++) {
  const trimmed = lines[i].trim();
  if (trimmed === '.agents/' || trimmed === '.agents' || trimmed === '.agents/*') {
    if (!inserted) {
      out.push('.agents/*');
      out.push('!.agents/environment.json');
      inserted = true;
    }
    if (lines[i + 1] && lines[i + 1].trim() === '!.agents/environment.json') {
      i++;
    }
    continue;
  }
  if (trimmed === '!.agents/environment.json' && inserted) {
    continue;
  }
  out.push(lines[i]);
}

if (!inserted) {
  if (out.length && out[out.length - 1] !== '') out.push('');
  out.push('.agents/*');
  out.push('!.agents/environment.json');
  out.push('');
}

const next = out.join('\n');
if (next !== text) fs.writeFileSync(file, next);
NODE
}

patch_sync_workflow() {
  local target="${1:-.github/workflows/sync-upstream.yml}"
  [[ -f "$target" ]] || return 1
  node - "$target" <<'NODE'
const fs = require('fs');
const file = process.argv[2];
let text = fs.readFileSync(file, 'utf8');

// 1. Ensure actions/checkout has token: ${{ secrets.UPSTREAM_SYNC_TOKEN || secrets.GITHUB_TOKEN }}
if (!text.includes('UPSTREAM_SYNC_TOKEN')) {
  const lines = text.split(/\r?\n/);
  let checkoutIdx = lines.findIndex((l) => /uses:\s*actions\/checkout@/.test(l));
  if (checkoutIdx === -1) {
    console.error('Could not locate actions/checkout step in ' + file);
    process.exit(1);
  }
  const usesIndent = (lines[checkoutIdx].match(/^(\s*)/) || ['', ''])[1];
  let withIdx = -1;
  for (let i = checkoutIdx + 1; i < lines.length; i++) {
    const line = lines[i];
    if (!line.trim() || line.trim().startsWith('#')) continue;
    const indent = (line.match(/^(\s*)/) || ['', ''])[1];
    if (indent.length < usesIndent.length || line.trim().startsWith('- ')) break;
    if (indent === usesIndent && /^with:\s*$/.test(line.trim())) {
      withIdx = i;
      break;
    }
  }
  if (withIdx !== -1) {
    const keyIndent = usesIndent + '  ';
    let insertAt = withIdx + 1;
    while (insertAt < lines.length) {
      const line = lines[insertAt];
      if (!line.trim()) {
        insertAt++;
        continue;
      }
      const indent = (line.match(/^(\s*)/) || ['', ''])[1];
      if (indent.length <= usesIndent.length) break;
      insertAt++;
    }
    while (insertAt > withIdx + 1 && !lines[insertAt - 1].trim()) insertAt--;
    lines.splice(insertAt, 0, `${keyIndent}token: \${{ secrets.UPSTREAM_SYNC_TOKEN || secrets.GITHUB_TOKEN }}`);
  } else {
    lines.splice(
      checkoutIdx + 1,
      0,
      `${usesIndent}with:`,
      `${usesIndent}  token: \${{ secrets.UPSTREAM_SYNC_TOKEN || secrets.GITHUB_TOKEN }}`
    );
  }
  text = lines.join('\n');
}

// 2. Ensure id: sync step delegates to bash .github/scripts/fork-upstream-sync.sh
if (!text.includes('bash .github/scripts/fork-upstream-sync.sh')) {
  const lines = text.split(/\r?\n/);
  const idIdx = lines.findIndex((l) => /^\s*id:\s*sync\s*$/.test(l));
  if (idIdx === -1) {
    console.error('Could not locate id: sync step in ' + file);
    process.exit(1);
  }
  const stepPropIndent = (lines[idIdx].match(/^(\s*)/) || ['', ''])[1];
  let stepStart = idIdx;
  while (stepStart > 0 && !/^\s*-\s+/.test(lines[stepStart])) stepStart--;
  let runIdx = -1;
  for (let i = stepStart; i < lines.length; i++) {
    if (i > stepStart && /^\s*-\s+/.test(lines[i])) break;
    const indent = (lines[i].match(/^(\s*)/) || ['', ''])[1];
    if (indent === stepPropIndent && /^run:\s*/.test(lines[i].trim())) {
      runIdx = i;
      break;
    }
  }
  if (runIdx === -1) {
    console.error('Could not locate run: block for id: sync step in ' + file);
    process.exit(1);
  }
  let runEnd = runIdx + 1;
  while (runEnd < lines.length) {
    const line = lines[runEnd];
    if (!line.trim()) {
      runEnd++;
      continue;
    }
    const indent = (line.match(/^(\s*)/) || ['', ''])[1];
    if (indent.length <= stepPropIndent.length) break;
    runEnd++;
  }
  while (runEnd > runIdx + 1 && !lines[runEnd - 1].trim()) runEnd--;
  lines.splice(runIdx, runEnd - runIdx, `${stepPropIndent}run: bash .github/scripts/fork-upstream-sync.sh`);
  text = lines.join('\n');
}

if (!text.includes('UPSTREAM_SYNC_TOKEN') || !text.includes('bash .github/scripts/fork-upstream-sync.sh')) {
  console.error('Failed to enforce sync-upstream.yml invariants');
  process.exit(1);
}
fs.writeFileSync(file, text);
NODE
}

ensure_fork_invariants() {
  if git cat-file -e HEAD:.agents/environment.json 2>/dev/null && [[ ! -f .agents/environment.json ]]; then
    git checkout HEAD -- .agents/environment.json
  fi
  if git cat-file -e HEAD:.github/scripts/fork-upstream-sync.sh 2>/dev/null && [[ ! -f .github/scripts/fork-upstream-sync.sh ]]; then
    git checkout HEAD -- .github/scripts/fork-upstream-sync.sh
  fi
  patch_gitignore .gitignore
  patch_sync_workflow .github/workflows/sync-upstream.yml
  git add -- .gitignore .github/workflows/sync-upstream.yml
  [[ -f .agents/environment.json ]] && git add -- .agents/environment.json
  [[ -f .github/scripts/fork-upstream-sync.sh ]] && git add -- .github/scripts/fork-upstream-sync.sh
}

validate_before_push() {
  local base_head="$1"
  local f
  for f in package.json .agents/environment.json; do
    if [[ -f "$f" ]]; then
      jq empty "$f"
    fi
  done
  while IFS= read -r f; do
    [[ -n "$f" && -f "$f" ]] || continue
    case "$f" in
      *.js|*.mjs)
        node --check "$f"
        ;;
    esac
  done < <(git diff --name-only "$base_head" HEAD)
}

run_sync() {
  local upstream_ref="${UPSTREAM_REF:-refs/remotes/cloudflare-imgbed-upstream/main}"
  local target_branch="${TARGET_BRANCH:-main}"
  local base_head merge_base pkg_modified_by_fork=false

  if git merge-base --is-ancestor "$upstream_ref" HEAD; then
    echo "Fork is already up to date."
    return 0
  fi

  base_head="$(git rev-parse HEAD)"
  merge_base="$(git merge-base HEAD "$upstream_ref")"
  if ! git diff --quiet "$merge_base" HEAD -- package.json; then
    pkg_modified_by_fork=true
  fi

  git config user.name "GH Action - Upstream Sync"
  git config user.email "action@github.com"
  git log --oneline "HEAD..$upstream_ref"

  if ! git merge --no-commit --no-ff "$upstream_ref"; then
    local conflicted=()
    local unresolved=()
    mapfile -t conflicted < <(git diff --name-only --diff-filter=U)
    echo "Detected merge conflicts in: ${conflicted[*]}"

    for file in "${conflicted[@]}"; do
      case "$file" in
        .agents/environment.json|.github/scripts/fork-upstream-sync.sh)
          echo "Auto-resolving fork-owned file (ours): $file"
          git checkout --ours -- "$file"
          git add -- "$file"
          ;;
        .gitignore)
          echo "Auto-resolving .gitignore (theirs + fork unignore rule)"
          git checkout --theirs -- .gitignore
          patch_gitignore .gitignore
          git add -- .gitignore
          ;;
        .github/workflows/sync-upstream.yml)
          echo "Auto-resolving .github/workflows/sync-upstream.yml (theirs + fork sync wiring)"
          git checkout --theirs -- .github/workflows/sync-upstream.yml
          patch_sync_workflow .github/workflows/sync-upstream.yml
          git add -- .github/workflows/sync-upstream.yml
          ;;
        frontend-dist/*)
          echo "Auto-resolving prebuilt frontend asset (theirs): $file"
          git checkout --theirs -- "$file"
          git add -- "$file"
          ;;
        package-lock.json)
          if [[ "$pkg_modified_by_fork" == "false" ]]; then
            echo "Auto-resolving package-lock.json (theirs; fork did not modify package.json)"
            git checkout --theirs -- package-lock.json
            git add -- package-lock.json
          else
            unresolved+=("$file")
          fi
          ;;
        *)
          unresolved+=("$file")
          ;;
      esac
    done

    local remaining=()
    mapfile -t remaining < <(git diff --name-only --diff-filter=U)
    if (( ${#unresolved[@]} > 0 || ${#remaining[@]} > 0 )); then
      echo "::error::Cannot safely auto-resolve non-trivial code conflicts: ${unresolved[*]} ${remaining[*]}"
      if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        {
          echo "### ❌ 检测到业务代码合并冲突 / Non-trivial code conflict detected"
          echo "以下文件存在需语义合并的代码冲突，已中止直接推送以保护 \`main\`（定时修复 Agent 将自动介入创建修复 PR）："
          for u in "${unresolved[@]}" "${remaining[@]}"; do
            [[ -n "$u" ]] && echo "- \`$u\`"
          done
        } >> "$GITHUB_STEP_SUMMARY"
      fi
      git merge --abort || true
      return 1
    fi
  fi

  ensure_fork_invariants

  if [[ -f "$(git rev-parse --git-path MERGE_HEAD)" ]]; then
    git commit --no-edit
  elif ! git diff --cached --quiet; then
    git commit -m "chore: preserve fork sync invariants"
  fi

  if ! validate_before_push "$base_head"; then
    echo "::error::Pre-push syntax validation failed; resetting to $base_head"
    git reset --hard "$base_head"
    return 1
  fi

  git push origin "HEAD:${target_branch}"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "updated=true" >> "$GITHUB_OUTPUT"
  fi
}

run_self_test() {
  local script_path tmpdir
  script_path="$(realpath "$0")"
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' RETURN

  git init --bare -b main "$tmpdir/origin.git" >/dev/null
  git init -b main "$tmpdir/upstream" >/dev/null
  git -C "$tmpdir/upstream" config user.name "Upstream"
  git -C "$tmpdir/upstream" config user.email "upstream@example.com"

  mkdir -p "$tmpdir/upstream/.github/workflows" "$tmpdir/upstream/frontend-dist" "$tmpdir/upstream/functions"
  printf '{"name":"test","type":"module"}\n' > "$tmpdir/upstream/package.json"
  printf 'node_modules\n.agents/\n' > "$tmpdir/upstream/.gitignore"
  cat > "$tmpdir/upstream/.github/workflows/sync-upstream.yml" <<'YAML'
name: Upstream Sync
jobs:
  sync_latest_from_upstream:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout target repo
        uses: actions/checkout@v6
        with:
          ref: main
          fetch-depth: 0

      - name: Sync upstream changes
        id: sync
        if: steps.breaking_guard.outputs.blocked != 'true'
        shell: bash
        run: |
          echo "upstream default sync"
YAML
  printf 'export const v = 1;\n' > "$tmpdir/upstream/frontend-dist/app.js"
  printf 'export function handler() { return 1; }\n' > "$tmpdir/upstream/functions/hello.js"
  git -C "$tmpdir/upstream" add -A
  git -C "$tmpdir/upstream" commit -m "initial upstream" >/dev/null

  git clone "$tmpdir/upstream" "$tmpdir/fork" >/dev/null 2>&1
  git -C "$tmpdir/fork" remote set-url origin "$tmpdir/origin.git"
  git -C "$tmpdir/fork" config user.name "Fork"
  git -C "$tmpdir/fork" config user.email "fork@example.com"
  mkdir -p "$tmpdir/fork/.agents" "$tmpdir/fork/.github/scripts"
  printf '{"install":"npm ci"}\n' > "$tmpdir/fork/.agents/environment.json"
  cp "$script_path" "$tmpdir/fork/.github/scripts/fork-upstream-sync.sh"
  chmod +x "$tmpdir/fork/.github/scripts/fork-upstream-sync.sh"
  (
    cd "$tmpdir/fork"
    patch_gitignore .gitignore
    patch_sync_workflow .github/workflows/sync-upstream.yml
  )
  git -C "$tmpdir/fork" add -A
  git -C "$tmpdir/fork" commit -m "fork setup" >/dev/null
  git -C "$tmpdir/fork" push -u origin main >/dev/null 2>&1

  # Scenario A: Upstream creates conflicting edits in sync-upstream.yml, .gitignore, and frontend-dist
  printf 'node_modules\n.agents/\n.edgeone/\n' > "$tmpdir/upstream/.gitignore"
  cat > "$tmpdir/upstream/.github/workflows/sync-upstream.yml" <<'YAML'
name: Upstream Sync
jobs:
  sync_latest_from_upstream:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout target repo
        uses: actions/checkout@v6
        with:
          ref: main
          fetch-depth: 0
          persist-credentials: true

      - name: Sync upstream changes
        id: sync
        if: steps.breaking_guard.outputs.blocked != 'true'
        shell: bash
        run: |
          echo "new upstream sync v2"
          git push origin HEAD:main
YAML
  printf 'export const v = 2;\n' > "$tmpdir/upstream/frontend-dist/app.js"
  git -C "$tmpdir/fork" commit --allow-empty -m "fork divergence" >/dev/null
  printf 'export const v = 99;\n' > "$tmpdir/fork/frontend-dist/app.js"
  git -C "$tmpdir/fork" add frontend-dist/app.js
  git -C "$tmpdir/fork" commit -m "local dist tweak" >/dev/null
  git -C "$tmpdir/fork" push origin main >/dev/null 2>&1

  git -C "$tmpdir/upstream" add -A
  git -C "$tmpdir/upstream" commit -m "upstream workflow + gitignore update" >/dev/null

  git -C "$tmpdir/fork" remote add cloudflare-imgbed-upstream "$tmpdir/upstream"
  git -C "$tmpdir/fork" fetch --quiet cloudflare-imgbed-upstream "+refs/heads/main:refs/remotes/cloudflare-imgbed-upstream/main"
  (
    cd "$tmpdir/fork"
    GITHUB_OUTPUT="$tmpdir/gh_out" bash .github/scripts/fork-upstream-sync.sh
  )

  grep -q "updated=true" "$tmpdir/gh_out"
  git -C "$tmpdir/fork" merge-base --is-ancestor refs/remotes/cloudflare-imgbed-upstream/main HEAD
  grep -q "UPSTREAM_SYNC_TOKEN" "$tmpdir/fork/.github/workflows/sync-upstream.yml"
  grep -q "persist-credentials: true" "$tmpdir/fork/.github/workflows/sync-upstream.yml"
  grep -q "bash .github/scripts/fork-upstream-sync.sh" "$tmpdir/fork/.github/workflows/sync-upstream.yml"
  grep -qxF ".agents/*" "$tmpdir/fork/.gitignore"
  grep -qxF "!.agents/environment.json" "$tmpdir/fork/.gitignore"
  grep -qxF ".edgeone/" "$tmpdir/fork/.gitignore"
  grep -q "export const v = 2;" "$tmpdir/fork/frontend-dist/app.js"
  jq empty "$tmpdir/fork/.agents/environment.json"

  # Scenario B: Idempotent up-to-date check
  local out_b
  out_b="$(cd "$tmpdir/fork" && bash .github/scripts/fork-upstream-sync.sh)"
  [[ "$out_b" == *"Fork is already up to date."* ]]

  # Scenario C: Semantic conflict in functions/hello.js must abort cleanly without corrupting HEAD
  printf 'export function handler() { return "fork-custom"; }\n' > "$tmpdir/fork/functions/hello.js"
  git -C "$tmpdir/fork" commit -am "fork business logic" >/dev/null
  git -C "$tmpdir/fork" push origin main >/dev/null 2>&1
  local safe_head
  safe_head="$(git -C "$tmpdir/fork" rev-parse HEAD)"

  printf 'export function handler() { return "upstream-v3"; }\n' > "$tmpdir/upstream/functions/hello.js"
  git -C "$tmpdir/upstream" commit -am "upstream business logic" >/dev/null
  git -C "$tmpdir/fork" fetch --quiet cloudflare-imgbed-upstream "+refs/heads/main:refs/remotes/cloudflare-imgbed-upstream/main"

  if (cd "$tmpdir/fork" && bash .github/scripts/fork-upstream-sync.sh >/dev/null 2>&1); then
    echo "Expected semantic code conflict to fail, but it succeeded!" >&2
    return 1
  fi
  [[ "$(git -C "$tmpdir/fork" rev-parse HEAD)" == "$safe_head" ]]
  [[ -z "$(git -C "$tmpdir/fork" status --porcelain)" ]]

  echo "Self-test passed: auto-resolved fork config conflicts, preserved ancestry, and rejected unsafe code conflicts."
}

if [[ "${1:-}" == "--self-test" ]]; then
  run_self_test
else
  run_sync
fi
