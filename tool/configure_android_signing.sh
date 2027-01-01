#!/usr/bin/env bash
# 仅供 CI 在干净的工作区内配置签名。
set -euo pipefail
: "${GITHUB_OUTPUT:?需要 GitHub Actions 输出路径}"
if [[ -z "$KEYSTORE_B64$STORE_PASSWORD$KEY_ALIAS$KEY_PASSWORD" ]]; then
  echo "::warning::未提供签名 Secrets，release APK 使用 debug 签名，仅供测试，不发布"
  echo "release_signed=false" >> "$GITHUB_OUTPUT"
  exit 0
fi
missing=0
if [[ -z "$KEYSTORE_B64" ]]; then
  echo "::error::缺少 Secret: ANDROID_KEYSTORE_BASE64"
  missing=1
fi
if [[ -z "${STORE_PASSWORD//[[:space:]]/}" ]]; then
  echo "::error::缺少 Secret: ANDROID_KEYSTORE_PASSWORD"
  missing=1
fi
if [[ -z "${KEY_ALIAS//[[:space:]]/}" ]]; then
  echo "::error::缺少 Secret: ANDROID_KEY_ALIAS"
  missing=1
fi
if [[ -z "${KEY_PASSWORD//[[:space:]]/}" ]]; then
  echo "::error::缺少 Secret: ANDROID_KEY_PASSWORD"
  missing=1
fi
if (( missing != 0 )); then
  exit 1
fi

STORE_FILE="release.keystore"
if ! printf '%s' "$KEYSTORE_B64" | base64 --decode > "android/$STORE_FILE"; then
  echo "::error::ANDROID_KEYSTORE_BASE64 不是有效的 base64 数据"
  exit 1
fi
if [[ ! -s "android/$STORE_FILE" ]]; then
  echo "::error::签名文件为空或不存在: android/$STORE_FILE"
  exit 1
fi
# 与 Gradle 的 Properties.load(InputStream) 配对，保留空白、反斜杠和非 ASCII 字符。
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
writer="$work/WriteSigningProperties.java"
cat > "$writer" <<'JAVA'
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Properties;

class WriteSigningProperties {
    public static void main(String[] args) throws Exception {
        var signing = new Properties();
        signing.setProperty("storeFile", args[0]);
        signing.setProperty("storePassword", System.getenv("STORE_PASSWORD"));
        signing.setProperty("keyAlias", System.getenv("KEY_ALIAS"));
        signing.setProperty("keyPassword", System.getenv("KEY_PASSWORD"));
        for (var key : new String[] {"storePassword", "keyAlias", "keyPassword"}) {
            if (signing.getProperty(key).codePoints().allMatch(
                    c -> Character.isWhitespace(c) || Character.isSpaceChar(c))) {
                System.err.println("::error::签名配置仅含空白: " + key);
                System.exit(1);
            }
        }
        try (var out = Files.newOutputStream(Path.of("android/key.properties"))) {
            signing.store(out, null);
        }
    }
}
JAVA
java "$writer" "$STORE_FILE"
echo "release_signed=true" >> "$GITHUB_OUTPUT"
echo "已写入 android/key.properties，release 使用 Secret 注入的正式证书签名"
