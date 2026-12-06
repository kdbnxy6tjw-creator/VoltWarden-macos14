#!/bin/bash
# Push the macOS 14 adaptation to GitHub and trigger the cloud build.
# No Homebrew, no Apple certificate, no manual git/gh setup.
#
#   bash scripts/push-to-github.sh <GitHub用户名> [仓库名]
#
# If the automatic gh download is blocked, manually download
# gh_*_macOS_arm64.tar.gz (or macOS_amd64) from
# https://github.com/cli/cli/releases/latest into ~/Downloads and rerun.
set -euo pipefail

GH_USER="${1:-}"
REPO="${2:-VoltWarden-macos14}"
if [[ -z "$GH_USER" ]]; then
    echo "用法: bash scripts/push-to-github.sh <GitHub用户名> [仓库名]" >&2
    exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
if [[ ! -f .github/workflows/build-macos14.yml ]]; then
    echo "错误：找不到 build-macos14.yml，请在解压出的 VoltWarden-macos14 目录里运行" >&2
    exit 2
fi

# ---------------------------------------------------------------------------
# 1. Install GitHub CLI from the official binary (Homebrew NOT required).
# ---------------------------------------------------------------------------
if ! command -v gh >/dev/null 2>&1; then
    case "$(uname -m)" in
        arm64)  ARCH_PART="macOS_arm64" ;;
        x86_64) ARCH_PART="macOS_amd64" ;;
        *) echo "未知 CPU 架构: $(uname -m)" >&2; exit 2 ;;
    esac

    TARBALL="$(ls -t "$HOME"/Downloads/gh_*_"${ARCH_PART}".tar.gz 2>/dev/null | head -1 || true)"
    if [[ -z "$TARBALL" ]]; then
        echo "→ 正在从 GitHub 官方 release 下载 gh（约 14 MB）..."
        URL="$(curl -fsSL --max-time 20 \
            https://api.github.com/repos/cli/cli/releases/latest \
            | grep -o "https://[^\"]*${ARCH_PART}\.tar\.gz" | head -1 || true)"
        if [[ -z "$URL" ]]; then
            echo "自动获取下载地址失败（可能是网络问题）。" >&2
            echo "请手动打开 https://github.com/cli/cli/releases/latest" >&2
            echo "下载 gh_*_${ARCH_PART}.tar.gz 到「下载」目录，然后重跑同一条命令。" >&2
            exit 2
        fi
        TARBALL="$HOME/Downloads/$(basename "$URL")"
        if ! curl -fL --max-time 180 "$URL" -o "$TARBALL"; then
            echo "下载失败。请手动下载 gh_*_${ARCH_PART}.tar.gz 到「下载」目录并重跑。" >&2
            rm -f "$TARBALL"
            exit 2
        fi
    fi

    TMP="$(mktemp -d)"
    tar -xzf "$TARBALL" -C "$TMP"
    mkdir -p "$HOME/.local/bin"
    cp "$TMP"/gh_*_"${ARCH_PART}"/bin/gh "$HOME/.local/bin/gh"
    chmod +x "$HOME/.local/bin/gh"
    rm -rf "$TMP"
    export PATH="$HOME/.local/bin:$PATH"
    if ! grep -qF '.local/bin' "$HOME/.zshrc" 2>/dev/null; then
        echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.zshrc"
    fi
    echo "✓ gh 已装到 ~/.local/bin（完全没用 Homebrew）"
fi

gh --version | head -1

# ---------------------------------------------------------------------------
# 2. One-time browser login (OAuth, no password / PAT needed).
# ---------------------------------------------------------------------------
if ! gh auth status >/dev/null 2>&1; then
    echo ""
    echo "→ 接下来浏览器授权一次："
    echo "   按回车 → 复制终端里显示的一次性 code → 在网页粘贴确认"
    echo ""
    gh auth login --hostname github.com --git-protocol https --web
fi

# ---------------------------------------------------------------------------
# 3. Commit and push. Push triggers build-macos14.yml automatically.
# ---------------------------------------------------------------------------
git config user.name  "$GH_USER"
git config user.email "$GH_USER@users.noreply.github.com"

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git init -b main 2>/dev/null || { git init; git checkout -b main; }
fi
git branch -M main
git add .
MSG="VoltWarden v1.6 macOS 14.8 适配（免证书自用版）"
if git rev-parse --verify HEAD >/dev/null 2>&1; then
    git diff --cached --quiet || git commit -m "$MSG"
else
    git commit -m "$MSG"
fi

FULL="$GH_USER/$REPO"
if gh repo view "$FULL" >/dev/null 2>&1; then
    echo "✓ 仓库 $FULL 已存在，直接推送"
    git remote get-url origin >/dev/null 2>&1 || \
        git remote add origin "https://github.com/$FULL.git"
    git push -u origin main
else
    echo "✓ 创建公开仓库 $FULL 并推送"
    gh repo create "$FULL" --public --source=. --remote=origin --push
fi

cat <<EOF

==========================================================
推送完成，GitHub Actions 已自动开始编译（无需任何证书/secret）。

看进度：
  gh run watch \$(gh run list --workflow=build-macos14.yml --limit 1 --json databaseId --jq '.[0].databaseId')

下载产物：
  mkdir -p ~/VoltWarden-dist
  gh run download \$(gh run list --workflow=build-macos14.yml --limit 1 --json databaseId --jq '.[0].databaseId') --dir ~/VoltWarden-dist

解压后把 VoltWarden.app 放进 /Applications，然后执行：
  sudo bash "$ROOT/scripts/install-adhoc-helper.sh" /Applications/VoltWarden.app --install

编译失败看日志：
  gh run view --log-failed
==========================================================
EOF
