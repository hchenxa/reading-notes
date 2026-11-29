#!/bin/bash
# Auto-generate _sidebar.md from directory structure
# Runs in GitHub Actions before deployment

set -e

ROOT="$(cd "$(dirname "$0")" && pwd)"
SIDEBAR="$ROOT/_sidebar.md"

# Directories to skip
# istio-<x>.<y>.<z>/ 是下载下来的发行包（自带 README.md），不是笔记目录，必须排除
SKIP_DIRS="node_modules|\.venv|\.git|\.github|\.claude|_sass|_includes|kind|python/sample|python/pytest|appium/sample|javascript/example|javascript/project|go/gin/templates|go/rpc|go/socket|go/tips|go/go-kit|istio-[0-9]+\.[0-9]+\.[0-9]+"

echo "* [Home](/)" > "$SIDEBAR"

# Find all directories containing README.md (top-level topics)
for dir in $(find "$ROOT" -maxdepth 1 -type d | sort); do
  dirname=$(basename "$dir")

  # Skip root, hidden dirs, and excluded dirs
  if [ "$dir" = "$ROOT" ] || [[ "$dirname" =~ ^\. ]] || echo "$dirname" | grep -qE "^($SKIP_DIRS)$"; then
    continue
  fi

  # Skip if no README.md
  if [ ! -f "$dir/README.md" ]; then
    continue
  fi

  # Extract title from first H1 heading, fallback to directory name
  title=$(grep -m1 '^# ' "$dir/README.md" | sed 's/^# //')
  if [ -z "$title" ]; then
    title="$dirname"
  fi

  echo "" >> "$SIDEBAR"
  # 主题标题本身就是入口:点它就直接显示该目录的 README(也就是"概览"内容)。
  # 不再单独出一行「概览」—— 概览本来就是介绍这个目录的,不该和目录分家。
  echo "* [**$title**](/$dirname/)" >> "$SIDEBAR"

  # Find sub-pages (non-README .md files and subdirectory READMEs)
  for md in $(find "$dir" -name "*.md" ! -name "README.md" -maxdepth 1 | sort); do
    fname=$(basename "$md" .md)
    sub_title=$(grep -m1 '^# ' "$md" | sed 's/^# //')
    if [ -z "$sub_title" ]; then
      sub_title="$fname"
    fi
    echo "  * [$sub_title](/$dirname/$fname)" >> "$SIDEBAR"
  done

  # Find subdirectory READMEs (one level deep)
  for subdir in $(find "$dir" -mindepth 1 -maxdepth 1 -type d | sort); do
    subdirname=$(basename "$subdir")

    # Skip excluded dirs
    if echo "$dirname/$subdirname" | grep -qE "$SKIP_DIRS"; then
      continue
    fi

    if [ -f "$subdir/README.md" ]; then
      sub_title=$(grep -m1 '^# ' "$subdir/README.md" | sed 's/^# //')
      if [ -z "$sub_title" ]; then
        sub_title="$subdirname"
      fi
      echo "  * [$sub_title](/$dirname/$subdirname/)" >> "$SIDEBAR"

      # 二级主题(如 argo-proj/argocd/00-xxx.md)也要展开,否则迁移到
      # 分组目录后的章节不会出现在侧边栏。
      for md in $(find "$subdir" -maxdepth 1 -name "*.md" ! -name "README.md" | sort); do
        fname=$(basename "$md" .md)
        sub_page_title=$(grep -m1 '^# ' "$md" | sed 's/^# //')
        if [ -z "$sub_page_title" ]; then
          sub_page_title="$fname"
        fi
        echo "    * [$sub_page_title](/$dirname/$subdirname/$fname)" >> "$SIDEBAR"
      done
    fi
  done
done

echo "Generated _sidebar.md"
