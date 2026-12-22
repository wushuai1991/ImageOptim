#!/bin/bash
#
# 校验构建过程有没有改动 submodule 里**被跟踪**的文件。
#
# 为什么只查被跟踪的文件：
#   - 构建会在 submodule 里生成未跟踪产物（如 pngquant/src/Cargo.lock），那是正常的，
#     不构成"指针漂移"，也会让每次 git status 都带噪声。
#   - 真正危险的是被跟踪内容被改写：那意味着本地构建与 CI 产物不可复现，并且
#     `git add -A` 时极易把第三方代码的改动混进本项目提交。
#
# 用法：在完整构建之后执行；有改动则退出码 1。
#
set -uo pipefail

cd "$(dirname "$0")/.." || exit 2

status=0
while IFS= read -r path; do
    [ -n "$path" ] || continue
    if [ ! -d "$path/.git" ] && [ ! -f "$path/.git" ]; then
        echo "skip (未初始化): $path"
        continue
    fi

    changed=$(git -C "$path" status --porcelain --untracked-files=no)
    if [ -n "$changed" ]; then
        echo "ERROR: submodule '$path' 里有被跟踪文件被改动（构建不应修改第三方源码）：" >&2
        echo "$changed" >&2
        status=1
    fi
done < <(git config --file .gitmodules --get-regexp '^submodule\..*\.path$' | awk '{print $2}')

if [ "$status" -eq 0 ]; then
    echo "OK: 所有 submodule 的被跟踪内容未被构建修改"
fi

exit "$status"
