#!/bin/bash
set -euo pipefail

# ============================================================
# AI Pre-check 脚本
# 使用 code-common-issues-review skill 对暂存区变更进行常见问题检查
#
# 用法：
#   ./precheck.sh                            # 默认使用 codex
#   ./precheck.sh --backend codex            # 使用 codex，默认模型 gpt-5.4/high
#   ./precheck.sh --backend claude           # 使用 Claude skill
#   ./precheck.sh --backend codex --model gpt-5.2 --effort high
# ============================================================

BACKEND="codex"
CODEX_DEFAULT_MODEL="gpt-5.4"
CODEX_DEFAULT_EFFORT="high"
CLAUDE_DEFAULT_MODEL="sonnet"
CLAUDE_DEFAULT_EFFORT="high"
MODEL=""
EFFORT=""

usage() {
    echo "用法: $0 [--backend claude|codex] [--model MODEL] [--effort EFFORT]"
    echo "Codex 默认：--model ${CODEX_DEFAULT_MODEL} --effort ${CODEX_DEFAULT_EFFORT}"
    echo "Claude 默认：--model ${CLAUDE_DEFAULT_MODEL} --effort ${CLAUDE_DEFAULT_EFFORT}"
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --backend)
            if [[ $# -lt 2 || -z "${2-}" || "${2-}" == -* ]]; then
                echo "错误：--backend 需要指定 claude 或 codex"
                usage
            fi
            BACKEND="$2"
            shift 2
            ;;
        --model)
            if [[ $# -lt 2 || -z "${2-}" || "${2-}" == -* ]]; then
                echo "错误：--model 需要指定模型名称"
                usage
            fi
            MODEL="$2"
            shift 2
            ;;
        --effort)
            if [[ $# -lt 2 || -z "${2-}" || "${2-}" == -* ]]; then
                echo "错误：--effort 需要指定推理强度"
                usage
            fi
            EFFORT="$2"
            shift 2
            ;;
        -h|--help)
            usage
            ;;
        *)
            echo "未知参数: $1"
            usage
            ;;
    esac
done

if [[ "$BACKEND" != "claude" && "$BACKEND" != "codex" ]]; then
    echo "错误：--backend 仅支持 claude 或 codex"
    exit 1
fi

if [ "$BACKEND" = "codex" ]; then
    MODEL="${MODEL:-$CODEX_DEFAULT_MODEL}"
    EFFORT="${EFFORT:-$CODEX_DEFAULT_EFFORT}"
elif [ "$BACKEND" = "claude" ]; then
    MODEL="${MODEL:-$CLAUDE_DEFAULT_MODEL}"
    EFFORT="${EFFORT:-$CLAUDE_DEFAULT_EFFORT}"
fi

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"

if [ -z "$REPO_ROOT" ]; then
    echo "错误：当前目录不在 git 仓库中"
    exit 1
fi

CHECK_DIR="${REPO_ROOT}/tmp_build"
CHECK_FILE="${CHECK_DIR}/ai_precheck_result.json"
SKILL_INVOCATION='$code-common-issues-review'
TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
if [ "$BACKEND" = "claude" ]; then
    SKILL_PATH="${REPO_ROOT}/.claude/skills/code-common-issues-review/SKILL.md"
else
    SKILL_PATH="${REPO_ROOT}/.codex/skills/code-common-issues-review/SKILL.md"
fi

if [ ! -f "$SKILL_PATH" ]; then
    echo "错误：未找到 ${SKILL_INVOCATION} skill 文件：${SKILL_PATH}"
    exit 1
fi
cd "$REPO_ROOT"

echo "检查范围：由 agent 执行 staged diff 命令，排除 UT 文件"
echo "后端引擎：${BACKEND}"
if [ -n "$MODEL" ]; then
    echo "模型：${MODEL}"
fi
if [ -n "$EFFORT" ]; then
    echo "推理强度：${EFFORT}"
fi
echo "正在分析..."

# ---------- 1. 构建 prompt ----------
PROMPT=$(cat <<'PROMPT'
请使用 __SKILL_INVOCATION__ 的 AI precheck JSON mode。
本地 skill 文件路径：__SKILL_PATH__

当前工作目录已经是仓库根目录。只输出完整的 AI check JSON 对象，不要输出 Markdown 或额外说明。
metadata 中以下运行时值必须使用脚本给定值：
- timestamp: __TIMESTAMP__
- backend: __BACKEND__
- skill: __SKILL_INVOCATION__
- skill_path: __SKILL_PATH__
PROMPT
)
PROMPT=${PROMPT//__TIMESTAMP__/$TIMESTAMP}
PROMPT=${PROMPT//__BACKEND__/$BACKEND}
PROMPT=${PROMPT//__SKILL_INVOCATION__/$SKILL_INVOCATION}
PROMPT=${PROMPT//__SKILL_PATH__/$SKILL_PATH}

# ---------- 2. 调用 AI ----------
run_claude() {
    local claude_args
    claude_args=(
        -p
        --output-format json
        --max-budget-usd 1
        --no-session-persistence
    )
    if [ -n "$MODEL" ]; then
        claude_args+=(--model "$MODEL")
    fi
    if [ -n "$EFFORT" ]; then
        claude_args+=(--effort "$EFFORT")
    fi

    local raw_output
    local claude_exit
    set +e
    raw_output=$(claude "${claude_args[@]}" <<< "$PROMPT" 2>&1)
    claude_exit=$?
    set -e

    if [ $claude_exit -ne 0 ]; then
        echo "错误：claude 命令执行失败 (exit code: $claude_exit)" >&2
        echo "$raw_output" >&2
        exit 1
    fi

    echo "$raw_output" | python3 -c "
import json, sys
wrapper = json.load(sys.stdin)
if wrapper.get('is_error'):
    sys.exit('claude 返回了错误')
result = wrapper.get('result')
if isinstance(result, (dict, list)):
    print(json.dumps(result, ensure_ascii=False))
else:
    print(result or '')
"
}

run_codex() {
    local output_file stderr_file
    output_file=$(mktemp -t ai-check-output.XXXXXX.txt)
    stderr_file=$(mktemp -t ai-check-stderr.XXXXXX.txt)

    local codex_args
    codex_args=(
        exec
        --sandbox read-only
        --ephemeral
        -C "$REPO_ROOT"
        -o "$output_file"
    )
    if [ -n "$MODEL" ]; then
        codex_args+=(--model "$MODEL")
    fi
    if [ -n "$EFFORT" ]; then
        codex_args+=(-c "model_reasoning_effort=\"$EFFORT\"")
    fi

    local codex_exit
    set +e
    codex "${codex_args[@]}" <<< "$PROMPT" >/dev/null 2>"$stderr_file"
    codex_exit=$?
    set -e

    if [ $codex_exit -ne 0 ]; then
        echo "错误：codex 命令执行失败 (exit code: $codex_exit)" >&2
        echo "--- codex stderr ---" >&2
        cat "$stderr_file" >&2
        rm -f "$output_file" "$stderr_file"
        exit 1
    fi

    rm -f "$stderr_file"

    # 读取输出文件作为结果
    cat "$output_file"
    rm -f "$output_file"
}

RAW_OUTPUT=""
if [ "$BACKEND" = "claude" ]; then
    RAW_OUTPUT=$(run_claude)
elif [ "$BACKEND" = "codex" ]; then
    RAW_OUTPUT=$(run_codex)
fi

# ---------- 3. 验证结果 ----------
FULL_RESULT=$(AI_TIMESTAMP="$TIMESTAMP" \
    AI_BACKEND="$BACKEND" \
    AI_SKILL_INVOCATION="$SKILL_INVOCATION" \
    AI_SKILL_PATH="$SKILL_PATH" \
    python3 -c "
import json
import os
import sys

try:
    result = json.loads(sys.stdin.read())
except Exception as exc:
    sys.exit(f'错误：AI 返回结果无法解析为 JSON: {exc}')

expected = {
    'timestamp': os.environ['AI_TIMESTAMP'],
    'backend': os.environ['AI_BACKEND'],
    'skill': os.environ['AI_SKILL_INVOCATION'],
    'skill_path': os.environ['AI_SKILL_PATH'],
}
for key, value in expected.items():
    if result.get(key) != value:
        sys.exit(f'错误：AI 返回的 {key} 不匹配，期望 {value!r}，实际 {result.get(key)!r}')

if not isinstance(result.get('check_definitions'), list) or not result['check_definitions']:
    sys.exit('错误：AI 返回结果缺少非空 check_definitions')
if not isinstance(result.get('checks'), dict) or not result['checks']:
    sys.exit('错误：AI 返回结果缺少非空 checks')
if not isinstance(result.get('diff_hash'), str) or not result['diff_hash']:
    sys.exit('错误：AI 返回结果缺少 diff_hash')
if not isinstance(result.get('diff_size'), int):
    sys.exit('错误：AI 返回结果缺少整数 diff_size')

print(json.dumps(result, indent=2, ensure_ascii=False))
" <<< "$RAW_OUTPUT")

# ---------- 4. 写入文件 ----------
mkdir -p "$CHECK_DIR"
echo "$FULL_RESULT" > "$CHECK_FILE"

# ---------- 5. 摘要输出 ----------
echo ""
echo "========== 检查完成 =========="
echo "diff hash : $(AI_CHECK_FILE="$CHECK_FILE" python3 -c "import json, os; print(json.load(open(os.environ['AI_CHECK_FILE']))['diff_hash'][:16])")"
echo "结果文件 : ${CHECK_FILE}"
echo ""

python3 -c "
import json, sys

data = json.loads(sys.stdin.read())
checks = data['checks']

for item in data['check_definitions']:
    name = item['key']
    c = checks[name]
    label = item['label']
    status = c['status']
    if status == 'pass':
        print(f'  {label}: 通过')
    elif status == 'attention':
        print(f'  {label}: 需要注意 ({len(c[\"findings\"])} 条)')
        for f in c['findings']:
            print(f'    [{f[\"severity\"]}] {f[\"file\"]}:{f[\"line\"]} — {f[\"description\"]}')
    else:
        print(f'  {label}: 存在问题 ({len(c[\"findings\"])} 条)')
        for f in c['findings']:
            print(f'    [{f[\"severity\"]}] {f[\"file\"]}:{f[\"line\"]} — {f[\"description\"]}')

print()
" <<< "$FULL_RESULT"
