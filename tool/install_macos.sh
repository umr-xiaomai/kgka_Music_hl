#!/usr/bin/env bash
# KA Music macOS 一键安装 / 升级脚本（$0 免付费证书，带可信 SHA-256 校验与原子回滚升级）
#
# 安全说明：
#   - 切勿通过第三方未知镜像执行未经审阅的安装脚本，请从官方仓库直接获取本脚本运行。
#   - 启用 --cn / --mirror 仅用于加速下载 .dmg 安装包本体；预期 SHA-256 校验值始终来自
#     官方 GitHub Release（或显式 --sha256 / 同目录 .sha256），校验失败立即终止，不安装。
#   - 升级时先在临时目录完成复制、去隔离、Bundle ID 与代码签名校验，再原子替换旧版本；
#     任意步骤失败自动保留或回滚旧版应用。
#
# 用法：
#   从官方仓库直连安装最新版：
#     curl -fsSL https://raw.githubusercontent.com/Misaka066/kgka_Music_hl/master/tool/install_macos.sh -o /tmp/install_ka_music.sh
#     bash /tmp/install_ka_music.sh
#   国内网络加速下载 DMG（同时强制核对官方 SHA-256）：
#     bash tool/install_macos.sh --cn
#   自定义镜像 / 显式摘要 / 本地 DMG 安装：
#     bash tool/install_macos.sh --mirror https://ghfast.top/ --sha256 <64位十六进制摘要>
#     bash tool/install_macos.sh --dmg ./kgmusic_macos_v5.0.0.dmg
set -euo pipefail

REPO=${KA_MUSIC_REPO:-Misaka066/kgka_Music_hl}
EXPECTED_BUNDLE_ID=${KA_MACOS_BUNDLE_ID:-com.hoilai.mm.music}
DEFAULT_CN_MIRRORS=(
  "https://gh-proxy.com/"
  "https://ghfast.top/"
)
MIRROR=${GITHUB_MIRROR:-}
USE_CN=false
VERSION=""
LOCAL_DMG=""
EXPECTED_SHA256=""
ALLOW_UNVERIFIED=false
TARGET_DIR="/Applications"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cn)
      USE_CN=true
      shift
      ;;
    --mirror)
      MIRROR="${2:-}"
      shift 2
      ;;
    --version)
      VERSION="${2:-}"
      shift 2
      ;;
    --dmg)
      LOCAL_DMG="${2:-}"
      shift 2
      ;;
    --sha256)
      EXPECTED_SHA256="${2:-}"
      shift 2
      ;;
    --allow-unverified)
      ALLOW_UNVERIFIED=true
      shift
      ;;
    --repo)
      REPO="${2:-}"
      shift 2
      ;;
    --dir)
      TARGET_DIR="${2:-}"
      shift 2
      ;;
    -h|--help)
      sed -n '2,22p' "$0"
      exit 0
      ;;
    *)
      echo "未知参数：$1" >&2
      exit 2
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "❌ 本脚本仅适用于 macOS" >&2
  exit 1
fi

TMP_DIR=$(mktemp -d)
MOUNT_DIR="$TMP_DIR/mnt"
mkdir -p "$MOUNT_DIR"
STAGE_DIR=""
BACKUP_APP=""
DEST_APP=""
SWAP_COMMITTED=false

cleanup() {
  # 若新版本原子替换中途失败且旧版本已移入备份，自动回滚旧版本。
  if [[ "$SWAP_COMMITTED" != true && -n "$BACKUP_APP" && -d "$BACKUP_APP" && -n "$DEST_APP" && ! -d "$DEST_APP" ]]; then
    echo "↩️  检测到安装未完成，正在自动回滚旧版本..." >&2
    mv "$BACKUP_APP" "$DEST_APP" || true
  fi
  if [[ -n "$STAGE_DIR" && -d "$STAGE_DIR" ]]; then
    rm -rf "$STAGE_DIR" || true
  fi
  if mount | grep -q "$MOUNT_DIR"; then
    hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force -quiet || true
  fi
  rm -rf "$TMP_DIR" || true
}
trap cleanup EXIT

normalize_mirror() {
  local m="$1"
  [[ -z "$m" ]] && { echo ""; return; }
  [[ "$m" != */ ]] && m="${m}/"
  echo "$m"
}

extract_sha256_token() {
  printf '%s' "$1" | tr 'A-F' 'a-f' | grep -oE '[0-9a-f]{64}' | head -n 1 || true
}

# 从 GitHub Release JSON 按具体资产对象结构化解析 macOS DMG：
# 保证文件名、下载地址、官方 digest 与伴随 <name>.sha256 严格来自同一个 Release asset，
# 绝不会与同 Release 下的 iOS IPA / Windows ZIP 资产的 digest 串配。
# 输出 4 行：1) asset name  2) dmg browser_download_url  3) dmg digest  4) companion .sha256 url
parse_release_dmg_asset() {
  /usr/bin/osascript -l JavaScript -e '
ObjC.import("Foundation");
const stdinData = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
const raw = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(stdinData, $.NSUTF8StringEncoding));
let rel = null;
try {
  rel = JSON.parse(raw);
} catch (e) {
  rel = null;
}
const assets = rel && Array.isArray(rel.assets) ? rel.assets : [];
const dmgAssets = assets.filter(a =>
  a &&
  typeof a.name === "string" &&
  a.name.toLowerCase().endsWith(".dmg") &&
  typeof a.browser_download_url === "string" &&
  a.browser_download_url.length > 0
);
const dmg =
  dmgAssets.find(a => a.name.toLowerCase().startsWith("kgmusic_macos_")) ||
  dmgAssets[0] ||
  null;
if (!dmg) {
  "";
} else {
  const exactShaName = dmg.name + ".sha256";
  const shaAsset = assets.find(a =>
    a &&
    a.name === exactShaName &&
    typeof a.browser_download_url === "string" &&
    a.browser_download_url.length > 0
  );
  const rawDigest = typeof dmg.digest === "string" ? dmg.digest.trim() : "";
  const validDigest = /^sha256:[0-9a-fA-F]{64}$/i.test(rawDigest) ? rawDigest : "";
  [
    dmg.name,
    dmg.browser_download_url,
    validDigest,
    shaAsset ? shaAsset.browser_download_url : "",
  ].join("\n");
}
'
}

# 从 .sha256 文件内容中提取与目标 DMG 文件名匹配的摘要；兼容单行裸 64 位摘要。
extract_sha256_for_file() {
  local content="$1"
  local expected_name="$2"
  local line hash fname
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ -z "${line// }" ]] && continue
    hash=$(printf '%s' "$line" | awk '{print tolower($1)}')
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || continue
    fname=$(printf '%s' "$line" | sed -E 's/^[0-9a-fA-F]{64}[[:space:]]*\*?//' | sed -E 's/^[[:space:]]+//;s/[[:space:]]+$//')
    if [[ -z "$expected_name" || -z "$fname" || "$(basename "$fname")" == "$expected_name" ]]; then
      printf '%s' "$hash"
      return 0
    fi
  done <<< "$content"
  return 0
}

download_with_candidates() {
  local raw_url="$1"
  local dest="$2"
  local candidates=()

  if [[ -n "$MIRROR" ]]; then
    local prefix
    prefix=$(normalize_mirror "$MIRROR")
    candidates+=("${prefix}${raw_url}")
  elif [[ "$USE_CN" == true ]]; then
    for m in "${DEFAULT_CN_MIRRORS[@]}"; do
      candidates+=("${m}${raw_url}")
    done
  fi
  candidates+=("$raw_url")

  for url in "${candidates[@]}"; do
    echo "⬇️  正在下载：$url"
    if curl -fL --connect-timeout 15 --retry 2 --progress-bar "$url" -o "$dest"; then
      return 0
    fi
    echo "⚠️  下载失败，尝试下一个线路..." >&2
    rm -f "$dest"
  done
  return 1
}

USED_MIRROR=false
if [[ "$USE_CN" == true || -n "$MIRROR" ]]; then
  USED_MIRROR=true
fi

DMG_PATH="$LOCAL_DMG"
if [[ -z "$DMG_PATH" ]]; then
  if [[ -n "$VERSION" ]]; then
    API_URL="https://api.github.com/repos/${REPO}/releases/tags/${VERSION}"
  else
    API_URL="https://api.github.com/repos/${REPO}/releases/latest"
  fi
  echo "🔍 查询官方发布信息：${REPO} (${VERSION:-latest})"
  RELEASE_JSON=$(curl -fsSL --connect-timeout 15 -H "Accept: application/vnd.github+json" "$API_URL")
  PARSED_ASSET=$(printf '%s' "$RELEASE_JSON" | parse_release_dmg_asset)
  ASSET_NAME=$(printf '%s\n' "$PARSED_ASSET" | sed -n '1p')
  ASSET_URL=$(printf '%s\n' "$PARSED_ASSET" | sed -n '2p')
  API_DIGEST=$(printf '%s\n' "$PARSED_ASSET" | sed -n '3p')
  SHA_ASSET_URL=$(printf '%s\n' "$PARSED_ASSET" | sed -n '4p')
  if [[ -z "$ASSET_URL" || -z "$ASSET_NAME" ]]; then
    echo "❌ 未在 Release 中找到 .dmg 资产，请检查仓库或版本号" >&2
    exit 1
  fi
  echo "📦 匹配到 macOS 资产：${ASSET_NAME}"

  # 优先从可信官方渠道获取对应 DMG 资产的预期 SHA-256（绝不经由第三方镜像拉取校验摘要）：
  # 1) 用户显式传入 --sha256
  # 2) 同一 DMG 资产对象的 GitHub API digest 字段（sha256:...）
  # 3) 直连 GitHub Release 同名 <dmg>.sha256 文件并核对文件名
  if [[ -z "$EXPECTED_SHA256" && -n "$API_DIGEST" ]]; then
    EXPECTED_SHA256=$(extract_sha256_token "$API_DIGEST")
  fi
  if [[ -z "$EXPECTED_SHA256" && -n "$SHA_ASSET_URL" ]]; then
    echo "🔐 从官方 Release 获取同名校验文件：${ASSET_NAME}.sha256"
    SHA_TEXT=$(curl -fsSL --connect-timeout 15 "$SHA_ASSET_URL" 2>/dev/null || true)
    EXPECTED_SHA256=$(extract_sha256_for_file "$SHA_TEXT" "$ASSET_NAME")
  fi

  if [[ "$USED_MIRROR" == true && -z "$EXPECTED_SHA256" && "$ALLOW_UNVERIFIED" != true ]]; then
    echo "❌ 已启用镜像加速但无法从官方渠道获取 SHA-256 校验值，已拒绝安装以防镜像篡改。" >&2
    echo "   请改用官方直连，或核对官方 Release 摘要后通过 --sha256 <64位摘要> 指定。" >&2
    exit 1
  fi

  DMG_PATH="$TMP_DIR/${ASSET_NAME}"
  download_with_candidates "$ASSET_URL" "$DMG_PATH" || {
    echo "❌ 所有下载线路均失败，请检查网络或通过 --mirror 指定镜像" >&2
    exit 1
  }
else
  sidecar="${DMG_PATH}.sha256"
  if [[ -z "$EXPECTED_SHA256" && ( -e "$sidecar" || -L "$sidecar" ) ]]; then
    if [[ ! -f "$sidecar" ]] || ! content=$(cat "$sidecar"); then
      echo "❌ 无法读取本地校验文件：$sidecar" >&2
      exit 1
    fi
    EXPECTED_SHA256=$(extract_sha256_for_file "$content" "$(basename "$DMG_PATH")")
    if [[ -z "$EXPECTED_SHA256" ]]; then
      echo "❌ 本地校验文件格式错误或与 DMG 文件名不匹配：$sidecar" >&2
      exit 1
    fi
  fi
fi

if [[ ! -f "$DMG_PATH" ]]; then
  echo "❌ 未找到镜像文件：$DMG_PATH" >&2
  exit 1
fi

ACTUAL_SHA256=$(shasum -a 256 "$DMG_PATH" | awk '{print tolower($1)}')
if [[ -n "$EXPECTED_SHA256" ]]; then
  EXPECTED_SHA256=$(extract_sha256_token "$EXPECTED_SHA256")
  if [[ -z "$EXPECTED_SHA256" ]]; then
    echo "❌ 提供的 --sha256 格式无效（需 64 位十六进制 SHA-256）" >&2
    exit 1
  fi
  if [[ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]]; then
    echo "❌ DMG SHA-256 校验失败，已中止安装！" >&2
    echo "   预期：$EXPECTED_SHA256" >&2
    echo "   实际：$ACTUAL_SHA256" >&2
    exit 1
  fi
  echo "✅ DMG SHA-256 校验通过：$ACTUAL_SHA256"
elif [[ "$ALLOW_UNVERIFIED" != true && -z "$LOCAL_DMG" ]]; then
  echo "❌ 缺少可信 SHA-256 校验摘要，拒绝安装。如确认来源可信，请传入 --sha256 <摘要> 或 --allow-unverified。" >&2
  exit 1
else
  echo "⚠️  跳过 SHA-256 摘要比对（本地 DMG 无伴随 .sha256 或已传 --allow-unverified），当前摘要：$ACTUAL_SHA256"
fi

echo "💿 正在挂载镜像..."
hdiutil attach "$DMG_PATH" -nobrowse -readonly -mountpoint "$MOUNT_DIR" -quiet

SRC_APP="$MOUNT_DIR/KA Music.app"
if [[ ! -d "$SRC_APP" ]]; then
  SRC_APP=$(find "$MOUNT_DIR" -maxdepth 2 -name "*.app" -type d | head -n 1 || true)
fi
if [[ -z "$SRC_APP" || ! -d "$SRC_APP" ]]; then
  echo "❌ 镜像内未找到 .app 应用包" >&2
  exit 1
fi

if [[ ! -w "$TARGET_DIR" ]]; then
  echo "⚠️  $TARGET_DIR 无直接写权限，回退安装到 $HOME/Applications"
  TARGET_DIR="$HOME/Applications"
  mkdir -p "$TARGET_DIR"
fi

# 原子升级：先在目标同分区临时暂存区完成复制、去隔离、Bundle ID 与签名校验，
# 全部通过后再替换旧版本；中途任何失败都不会丢失现有应用。
DEST_APP="$TARGET_DIR/KA Music.app"
STAGE_DIR="$TARGET_DIR/.KA_Music_staging.$$"
STAGED_APP="$STAGE_DIR/KA Music.app"
BACKUP_APP="$TARGET_DIR/.KA_Music_backup.$$.app"

mkdir -p "$STAGE_DIR"
echo "📦 正在暂存并校验新版本..."
ditto "$SRC_APP" "$STAGED_APP"
xattr -cr "$STAGED_APP"

STAGED_PLIST="$STAGED_APP/Contents/Info.plist"
if [[ ! -f "$STAGED_PLIST" ]]; then
  echo "❌ 新版本缺少 Info.plist，已中止安装（保留原有版本）" >&2
  exit 1
fi
ACTUAL_BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$STAGED_PLIST" 2>/dev/null || echo "")
if [[ "$ACTUAL_BUNDLE_ID" != "$EXPECTED_BUNDLE_ID" ]]; then
  echo "❌ 新版本 Bundle ID ($ACTUAL_BUNDLE_ID) 与预期 ($EXPECTED_BUNDLE_ID) 不符，已中止安装（保留原有版本）" >&2
  exit 1
fi
if ! codesign --verify --deep --strict "$STAGED_APP"; then
  echo "❌ 新版本代码签名校验失败，已中止安装（保留原有版本）" >&2
  exit 1
fi

echo "🔄 校验通过，正在原子替换至：$DEST_APP"
if [[ -d "$DEST_APP" ]]; then
  mv "$DEST_APP" "$BACKUP_APP"
fi
if ! mv "$STAGED_APP" "$DEST_APP"; then
  echo "❌ 替换应用失败，正在回滚旧版本..." >&2
  if [[ -d "$BACKUP_APP" && ! -d "$DEST_APP" ]]; then
    mv "$BACKUP_APP" "$DEST_APP"
  fi
  exit 1
fi

SWAP_COMMITTED=true
if [[ -d "$BACKUP_APP" ]]; then
  rm -rf "$BACKUP_APP"
fi
rm -rf "$STAGE_DIR"

echo "✅ 安装完成！现在可以直接从启动台或应用程序打开「KA Music」："
echo "   open \"$DEST_APP\""
