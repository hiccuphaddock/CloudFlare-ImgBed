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

// 1. Ensure top-level permissions includes pull-requests: write
if (!/^\s*pull-requests:\s*write\s*$/m.test(text)) {
  const lines = text.split(/\r?\n/);
  const permIdx = lines.findIndex((l) => /^permissions:\s*$/.test(l));
  if (permIdx !== -1) {
    let insertAt = permIdx + 1;
    let keyIndent = '  ';
    while (insertAt < lines.length) {
      const line = lines[insertAt];
      if (!line.trim()) break;
      const m = line.match(/^(\s+)/);
      if (!m) break;
      keyIndent = m[1];
      insertAt++;
    }
    lines.splice(insertAt, 0, `${keyIndent}pull-requests: write`);
    text = lines.join('\n');
  }
}

// 2. Ensure actions/checkout has token: ${{ secrets.UPSTREAM_SYNC_TOKEN || secrets.GITHUB_TOKEN }}
if (!text.includes('UPSTREAM_SYNC_TOKEN')) {
  const lines = text.split(/\r?\n/);
  const checkoutIdx = lines.findIndex((l) => /uses:\s*actions\/checkout@/.test(l));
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

// 3. Ensure Setup Node.js (Node 24) step exists before id: sync
if (!/uses:\s*actions\/setup-node@/.test(text)) {
  const lines = text.split(/\r?\n/);
  const idIdx = lines.findIndex((l) => /^\s*id:\s*sync\s*$/.test(l));
  if (idIdx === -1) {
    console.error('Could not locate id: sync step in ' + file);
    process.exit(1);
  }
  let stepStart = idIdx;
  while (stepStart > 0 && !/^\s*-\s+/.test(lines[stepStart])) stepStart--;
  const dashIndent = (lines[stepStart].match(/^(\s*)/) || ['', ''])[1];
  const propIndent = dashIndent + '  ';
  const nodeStep = [
    `${dashIndent}- name: Setup Node.js`,
    `${propIndent}if: steps.breaking_guard.outputs.blocked != 'true'`,
    `${propIndent}uses: actions/setup-node@v5`,
    `${propIndent}with:`,
    `${propIndent}  node-version: '24'`,
    '',
  ];
  lines.splice(stepStart, 0, ...nodeStep);
  text = lines.join('\n');
}

// 4. Ensure id: sync step has GH_TOKEN, WRANGLER_SEND_METRICS, and delegates to fork-upstream-sync.sh
{
  const lines = text.split(/\r?\n/);
  const idIdx = lines.findIndex((l) => /^\s*id:\s*sync\s*$/.test(l));
  if (idIdx === -1) {
    console.error('Could not locate id: sync step in ' + file);
    process.exit(1);
  }
  const stepPropIndent = (lines[idIdx].match(/^(\s*)/) || ['', ''])[1];
  let stepStart = idIdx;
  while (stepStart > 0 && !/^\s*-\s+/.test(lines[stepStart])) stepStart--;
  let stepEnd = stepStart + 1;
  while (stepEnd < lines.length && !/^\s*-\s+/.test(lines[stepEnd])) stepEnd++;

  let envIdx = -1;
  let runIdx = -1;
  for (let i = stepStart; i < stepEnd; i++) {
    const indent = (lines[i].match(/^(\s*)/) || ['', ''])[1];
    if (indent === stepPropIndent && /^env:\s*$/.test(lines[i].trim())) envIdx = i;
    if (indent === stepPropIndent && /^run:\s*/.test(lines[i].trim())) runIdx = i;
  }

  if (runIdx === -1) {
    console.error('Could not locate run: block for id: sync step in ' + file);
    process.exit(1);
  }
  let runEnd = runIdx + 1;
  while (runEnd < stepEnd) {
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

  const hasGhToken = envIdx !== -1 && lines.slice(envIdx + 1, runIdx).some((l) => /^\s*GH_TOKEN:/.test(l));
  const hasWranglerEnv = envIdx !== -1 && lines.slice(envIdx + 1, runIdx).some((l) => /^\s*WRANGLER_SEND_METRICS:/.test(l));
  if (envIdx === -1) {
    const insertEnvAt = runIdx > idIdx ? idIdx + 1 : stepStart + 1;
    lines.splice(
      insertEnvAt,
      0,
      `${stepPropIndent}env:`,
      `${stepPropIndent}  GH_TOKEN: \${{ secrets.UPSTREAM_SYNC_TOKEN || secrets.GITHUB_TOKEN }}`,
      `${stepPropIndent}  WRANGLER_SEND_METRICS: 'false'`
    );
  } else {
    const additions = [];
    if (!hasGhToken) additions.push(`${stepPropIndent}  GH_TOKEN: \${{ secrets.UPSTREAM_SYNC_TOKEN || secrets.GITHUB_TOKEN }}`);
    if (!hasWranglerEnv) additions.push(`${stepPropIndent}  WRANGLER_SEND_METRICS: 'false'`);
    if (additions.length) lines.splice(envIdx + 1, 0, ...additions);
  }
  text = lines.join('\n');
}

if (
  !text.includes('UPSTREAM_SYNC_TOKEN') ||
  !text.includes('bash .github/scripts/fork-upstream-sync.sh') ||
  !/uses:\s*actions\/setup-node@/.test(text)
) {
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

run_full_verification() {
  local log_file="$1"
  if [[ -n "${FORK_SYNC_VERIFY_CMD:-}" ]]; then
    bash -e -c "$FORK_SYNC_VERIFY_CMD" >"$log_file" 2>&1
    return $?
  fi

  local status=0
  {
    WRANGLER_SEND_METRICS=false npm ci --no-audit --no-fund
    npm test
    npm run test:registry
    npm run test:server
    if jq -e '.scripts["test:edgeone"]' package.json >/dev/null 2>&1; then
      npm run test:edgeone
    fi
    npx --no-install wrangler pages functions build functions --outdir data/ci-pages-build
  } >"$log_file" 2>&1 || status=$?
  rm -rf data
  return "$status"
}

resolve_with_verified_theirs() {
  local base_head="$1"
  local upstream_ref="$2"
  local target_branch="$3"
  local initial_unresolved="$4"
  local upstream_short conflict_branch verify_log pr_url existing_pr summary_tail
  local remaining_files=()

  upstream_short="$(git rev-parse --short "$upstream_ref")"
  conflict_branch="auto-sync/conflict-${upstream_short}"
  verify_log="$(mktemp)"

  echo "Tier 2: Retrying merge with -X theirs + fork invariants + full Node 24 verification..."
  git merge --abort >/dev/null 2>&1 || true
  git reset --hard "$base_head" >/dev/null

  git merge --no-commit --no-ff -X theirs "$upstream_ref" >/dev/null 2>&1 || true

  mapfile -t remaining_files < <(git diff --name-only --diff-filter=U)
  for file in "${remaining_files[@]}"; do
    case "$file" in
      .agents/environment.json|.github/scripts/fork-upstream-sync.sh)
        echo "Tier 2 keeping fork-owned file (ours): $file"
        git checkout --ours -- "$file"
        git add -- "$file"
        ;;
      .gitignore)
        if git cat-file -e "${upstream_ref}:.gitignore" 2>/dev/null; then
          git checkout "$upstream_ref" -- .gitignore
        else
          git checkout --ours -- .gitignore
        fi
        patch_gitignore .gitignore
        git add -- .gitignore
        ;;
      .github/workflows/sync-upstream.yml)
        if git cat-file -e "${upstream_ref}:.github/workflows/sync-upstream.yml" 2>/dev/null; then
          git checkout "$upstream_ref" -- .github/workflows/sync-upstream.yml
        else
          git checkout --ours -- .github/workflows/sync-upstream.yml
        fi
        patch_sync_workflow .github/workflows/sync-upstream.yml
        git add -- .github/workflows/sync-upstream.yml
        ;;
      *)
        if git cat-file -e "${upstream_ref}:${file}" 2>/dev/null; then
          echo "Tier 2 adopting upstream version: $file"
          git checkout "$upstream_ref" -- "$file"
          git add -- "$file"
        else
          echo "Tier 2 accepting upstream deletion: $file"
          git rm -f -- "$file" >/dev/null 2>&1 || rm -f -- "$file"
          git add -u -- "$file" >/dev/null 2>&1 || true
        fi
        ;;
    esac
  done

  ensure_fork_invariants

  if run_full_verification "$verify_log"; then
    echo "Tier 2 verification passed! Committing verified merge to ${target_branch}."
    rm -rf data
    if [[ -f "$(git rev-parse --git-path MERGE_HEAD)" ]]; then
      git commit --no-edit || git commit -m "Merge upstream ${upstream_short} (auto-resolved and verified)"
    elif ! git diff --cached --quiet; then
      git commit -m "Merge upstream ${upstream_short} (auto-resolved and verified)"
    fi

    if ! validate_before_push "$base_head"; then
      echo "::error::Post-verification syntax check failed; resetting to $base_head"
      rm -f "$verify_log"
      git reset --hard "$base_head"
      return 1
    fi

    git push origin "HEAD:${target_branch}"
    rm -f "$verify_log"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
      {
        echo "### ✅ 冲突已自动解决并通过全量验证 / Conflicts auto-resolved and verified"
        echo "以下冲突文件已自动合并、保留分叉配置不变量，并通过完整测试与构建后推送至 \`${target_branch}\`："
        for u in $initial_unresolved; do
          [[ -n "$u" ]] && echo "- \`$u\`"
        done
      } >> "$GITHUB_STEP_SUMMARY"
    fi
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
      echo "updated=true" >> "$GITHUB_OUTPUT"
    fi
    return 0
  fi

  echo "::error::Tier 2 verification failed! Quarantining candidate merge to ${conflict_branch} and keeping ${target_branch} intact."
  rm -rf data
  summary_tail="$(tail -n 60 "$verify_log" 2>/dev/null || true)"
  rm -f "$verify_log"
  if [[ -f "$(git rev-parse --git-path MERGE_HEAD)" ]]; then
    git commit --no-edit || git commit -m "chore: candidate upstream merge ${upstream_short} (verification failed)"
  elif ! git diff --cached --quiet; then
    git commit -m "chore: candidate upstream merge ${upstream_short} (verification failed)"
  fi

  git push --force origin "HEAD:refs/heads/${conflict_branch}"
  git reset --hard "$base_head" >/dev/null

  pr_url=""
  if [[ -n "${GITHUB_REPOSITORY:-}" ]] && command -v gh >/dev/null 2>&1; then
    existing_pr="$(gh pr list --repo "$GITHUB_REPOSITORY" --head "$conflict_branch" --state open --json url --jq '.[0].url // empty' 2>/dev/null || true)"
    if [[ -n "$existing_pr" ]]; then
      pr_url="$existing_pr"
      gh pr comment "$pr_url" --repo "$GITHUB_REPOSITORY" --body "$(cat <<EOF
Updated candidate upstream merge for \`${upstream_short}\`. Full verification failed again.

Conflicted files: ${initial_unresolved}

\`\`\`text
${summary_tail}
\`\`\`
EOF
)" >/dev/null 2>&1 || true
    else
      pr_url="$(gh pr create --repo "$GITHUB_REPOSITORY" \
        --base "$target_branch" \
        --head "$conflict_branch" \
        --title "chore(sync): review upstream merge ${upstream_short} (tests failed)" \
        --body "$(cat <<EOF
## Automated Upstream Sync Fallback

Tier 2 auto-resolution merged upstream commit \`${upstream_short}\` using \`-X theirs\` while preserving fork invariants, but the full verification suite failed. \`${target_branch}\` was kept intact at \`${base_head:0:8}\`.

### Initially conflicted files
$(for u in $initial_unresolved; do echo "- \`$u\`"; done)

### Verification log tail
\`\`\`text
${summary_tail}
\`\`\`
EOF
)" 2>/dev/null || true)"
    fi
  fi

  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
      echo "### ⚠️ 自动合并后测试未通过，已隔离到修复分支 / Verification failed; quarantined merge"
      echo "- 候选分支 / Branch: \`${conflict_branch}\`"
      [[ -n "$pr_url" ]] && echo "- 修复 PR / PR: ${pr_url}"
      echo "- 主分支 \`${target_branch}\` 未被修改，仍停留在 \`${base_head:0:8}\`。"
    } >> "$GITHUB_STEP_SUMMARY"
  fi
  return 1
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
          echo "Tier 1 auto-resolving fork-owned file (ours): $file"
          git checkout --ours -- "$file"
          git add -- "$file"
          ;;
        .gitignore)
          echo "Tier 1 auto-resolving .gitignore (theirs + fork unignore rule)"
          git checkout --theirs -- .gitignore
          patch_gitignore .gitignore
          git add -- .gitignore
          ;;
        .github/workflows/sync-upstream.yml)
          echo "Tier 1 auto-resolving .github/workflows/sync-upstream.yml (theirs + fork sync wiring)"
          git checkout --theirs -- .github/workflows/sync-upstream.yml
          patch_sync_workflow .github/workflows/sync-upstream.yml
          git add -- .github/workflows/sync-upstream.yml
          ;;
        frontend-dist/*)
          echo "Tier 1 auto-resolving prebuilt frontend asset (theirs): $file"
          git checkout --theirs -- "$file"
          git add -- "$file"
          ;;
        package-lock.json)
          if [[ "$pkg_modified_by_fork" == "false" ]]; then
            echo "Tier 1 auto-resolving package-lock.json (theirs; fork did not modify package.json)"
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
      local all_unresolved="${unresolved[*]} ${remaining[*]}"
      resolve_with_verified_theirs "$base_head" "$upstream_ref" "$target_branch" "$all_unresolved"
      return $?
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

permissions:
  contents: write
  actions: write
  issues: write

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

  # Scenario A: Tier 1 simultaneous conflicts in sync-upstream.yml, .gitignore, and frontend-dist
  printf 'node_modules\n.agents/\n.edgeone/\n' > "$tmpdir/upstream/.gitignore"
  cat > "$tmpdir/upstream/.github/workflows/sync-upstream.yml" <<'YAML'
name: Upstream Sync

permissions:
  contents: write
  actions: write
  issues: write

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
  grep -q "pull-requests: write" "$tmpdir/fork/.github/workflows/sync-upstream.yml"
  grep -q "UPSTREAM_SYNC_TOKEN" "$tmpdir/fork/.github/workflows/sync-upstream.yml"
  grep -q "actions/setup-node@v5" "$tmpdir/fork/.github/workflows/sync-upstream.yml"
  grep -q "WRANGLER_SEND_METRICS: 'false'" "$tmpdir/fork/.github/workflows/sync-upstream.yml"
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

  # Scenario C: Tier 2 business-code conflict passes verification -> merges & pushes to main
  printf 'export function handler() { return "fork-custom"; }\n' > "$tmpdir/fork/functions/hello.js"
  git -C "$tmpdir/fork" commit -am "fork business logic" >/dev/null
  git -C "$tmpdir/fork" push origin main >/dev/null 2>&1

  printf 'export function handler() { return "upstream-v3"; }\n' > "$tmpdir/upstream/functions/hello.js"
  git -C "$tmpdir/upstream" commit -am "upstream business logic" >/dev/null
  git -C "$tmpdir/fork" fetch --quiet cloudflare-imgbed-upstream "+refs/heads/main:refs/remotes/cloudflare-imgbed-upstream/main"

  : > "$tmpdir/gh_out_c"
  (
    cd "$tmpdir/fork"
    FORK_SYNC_VERIFY_CMD='node --check functions/hello.js' GITHUB_OUTPUT="$tmpdir/gh_out_c" bash .github/scripts/fork-upstream-sync.sh
  )
  grep -q "updated=true" "$tmpdir/gh_out_c"
  git -C "$tmpdir/fork" merge-base --is-ancestor refs/remotes/cloudflare-imgbed-upstream/main HEAD
  grep -q "upstream-v3" "$tmpdir/fork/functions/hello.js"
  grep -q "UPSTREAM_SYNC_TOKEN" "$tmpdir/fork/.github/workflows/sync-upstream.yml"
  grep -qxF "!.agents/environment.json" "$tmpdir/fork/.gitignore"

  # Scenario D: Tier 3 business-code conflict fails verification -> keeps main intact & pushes quarantine branch
  printf 'export function handler() { return "fork-v4"; }\n' > "$tmpdir/fork/functions/hello.js"
  git -C "$tmpdir/fork" commit -am "fork business logic v4" >/dev/null
  git -C "$tmpdir/fork" push origin main >/dev/null 2>&1
  local safe_head upstream_v4_short
  safe_head="$(git -C "$tmpdir/fork" rev-parse HEAD)"

  printf 'export function handler() { return "upstream-v4-broken"; }\n' > "$tmpdir/upstream/functions/hello.js"
  git -C "$tmpdir/upstream" commit -am "upstream business logic v4" >/dev/null
  git -C "$tmpdir/fork" fetch --quiet cloudflare-imgbed-upstream "+refs/heads/main:refs/remotes/cloudflare-imgbed-upstream/main"
  upstream_v4_short="$(git -C "$tmpdir/fork" rev-parse --short refs/remotes/cloudflare-imgbed-upstream/main)"

  if (cd "$tmpdir/fork" && FORK_SYNC_VERIFY_CMD='false' bash .github/scripts/fork-upstream-sync.sh >/dev/null 2>&1); then
    echo "Expected Tier 3 verification failure to exit non-zero!" >&2
    return 1
  fi
  [[ "$(git -C "$tmpdir/fork" rev-parse HEAD)" == "$safe_head" ]]
  [[ "$(git --git-dir="$tmpdir/origin.git" rev-parse refs/heads/main)" == "$safe_head" ]]
  git --git-dir="$tmpdir/origin.git" rev-parse --verify "refs/heads/auto-sync/conflict-${upstream_v4_short}" >/dev/null
  [[ -z "$(git -C "$tmpdir/fork" status --porcelain)" ]]

  echo "Self-test passed: Scenarios A (Tier 1), B (idempotent), C (Tier 2 verified auto-merge), and D (Tier 3 quarantine branch) all passed."
}

if [[ "${1:-}" == "--self-test" ]]; then
  run_self_test
else
  run_sync
fi
