#!/usr/bin/env bash
# 各章 lab 的主机测试门禁：跑每个带 `test` step 的工程，并与基线比对用例数。
#
#   scripts/check-lab-tests.sh            # 跑全部并比对
#   scripts/check-lab-tests.sh --update   # 用当前实际值重写基线（新增用例后）
#
# 为什么需要它：这些 lab 是**独立工程**，没有哪个门禁会跑到它们 —— 生产仓的
# `check-all.sh` 只看自己那边。于是删掉一个 lab 的用例不会有任何东西报错。
# 本脚本把"工程的用例数"钉住：少一条即失败，多一条需显式 `--update`。
#
# 两个让"跑过"变成假象的细节（都踩过）：
#   1. `--summary all` 才会打用例数；不加时命中缓存只显示 `run test cached`。
#   2. 每个工程用**独立 --cache-dir**，否则缓存命中同样不给计数（rc=0 且零输出）。
#
# 退出码：0 全过且计数不低于基线；1 有失败/计数下降；2 前置缺失。
set -uo pipefail
cd "$(dirname "$0")/.."

SUITE=practice/zig-esp32-s31
BASE=$SUITE/lab-tests-baseline.json
ZIG=${ZIG:-$(command -v zig || true)}
[ -n "$ZIG" ] || { echo "找不到 zig（给 ZIG=<path>）" >&2; exit 2; }
PY=${PYTHON:-python3}
command -v "$PY" >/dev/null || { echo "找不到 $PY" >&2; exit 2; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fail=0
found=0
: > "$WORK/actual.json"

printf '{\n' > "$WORK/actual.json"
first=1
for b in "$SUITE"/*/build.zig; do
  d=$(dirname "$b")
  name=$(basename "$d")
  grep -q 'step("test"' "$b" 2>/dev/null || continue
  found=$((found + 1))
  log="$WORK/$name.log"
  ( cd "$d" && "$ZIG" build test --summary all --cache-dir "$WORK/cache-$name" >"$log" 2>&1 )
  rc=$?
  if [ $rc -ne 0 ]; then
    echo "FAIL $name（zig build test 退出码 $rc）"
    tail -5 "$log" | sed 's/^/     /'
    fail=1
    count=0
  else
    count=$(grep -oE '[0-9]+ tests passed' "$log" | tail -1 | grep -oE '^[0-9]+')
    count=${count:-0}
    echo "ok   $name  $count 项"
  fi
  [ $first -eq 1 ] || printf ',\n' >> "$WORK/actual.json"
  first=0
  printf '  "%s": %s' "$name" "$count" >> "$WORK/actual.json"
done
printf '\n}\n' >> "$WORK/actual.json"

[ "$found" -gt 0 ] || { echo "没有任何带 test step 的工程 —— 路径或筛选条件变了？" >&2; exit 2; }

if [ "${1:-}" = "--update" ]; then
  cp "$WORK/actual.json" "$BASE"
  echo "已重写基线：$BASE（$found 个工程）"
  exit 0
fi

[ -f "$BASE" ] || { echo "缺基线 $BASE（先跑 --update 生成）" >&2; exit 2; }

"$PY" - "$BASE" "$WORK/actual.json" <<'PY'
import json, sys

base = json.load(open(sys.argv[1]))
actual = json.load(open(sys.argv[2]))

problems = []
for name, n in sorted(actual.items()):
    want = base.get(name)
    if want is None:
        problems.append(f"{name}: 不在基线里（新工程？跑 --update）")
    elif n < want:
        problems.append(f"{name}: {n} 项 < 基线 {want} —— 用例被删了？")
    elif n > want:
        problems.append(f"{name}: {n} 项 > 基线 {want} —— 跑 --update 把新用例锁进来")

for name in sorted(set(base) - set(actual)):
    problems.append(f"{name}: 基线里有，但这次没跑到（工程改名/删了？）")

total = sum(actual.values())
if problems:
    print(f"\n合计 {total} 项，{len(problems)} 处与基线不符：")
    for p in problems:
        print("  -", p)
    sys.exit(1)
print(f"\n合计 {total} 项，与基线完全一致（{len(actual)} 个工程）")
PY
rc=$?
[ $rc -eq 0 ] && [ $fail -eq 0 ] || fail=1
[ $fail -eq 0 ] || { echo "lab 测试门禁：FAILED"; exit 1; }
echo "lab 测试门禁：OK"
