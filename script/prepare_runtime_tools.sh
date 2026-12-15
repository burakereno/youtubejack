#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_DIR="$ROOT_DIR/Sources/YouTubeJack/Resources/bin"
LICENSE_DIR="$ROOT_DIR/Sources/YouTubeJack/Resources/licenses"
FORCE="${YOUTUBEJACK_FORCE_RUNTIME:-0}"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "$BIN_DIR" "$LICENSE_DIR"

download() {
  local url="$1"
  local destination="$2"
  curl --retry 2 --retry-max-time 180 --connect-timeout 15 --max-time 180 --proto '=https' --tlsv1.2 -L --fail --silent --show-error "$url" -o "$destination"
}

sha256_of() {
  shasum -a 256 "$1" | awk '{print $1}'
}

is_prepared() {
  [[ "$FORCE" != "1" && -x "$1" && "$(sha256_of "$1")" == "$2" ]]
}

verify_download() {
  [[ "$(sha256_of "$1")" == "$2" ]] || { echo "Checksum mismatch for $1" >&2; exit 1; }
}

prepare_ytdlp() {
  local version=2026.12.12 binary="$WORK_DIR/yt-dlp_macos"
  local checksum=1f5896e8d8f6a29c97ce1b9831923284cbe852d086a52b9d7286065e5bbed619
  is_prepared "$BIN_DIR/yt-dlp" "$checksum" && return
  download "https://github.com/yt-dlp/yt-dlp/releases/download/$version/yt-dlp_macos" "$binary"
  verify_download "$binary" "$checksum"
  install -m 0755 "$binary" "$BIN_DIR/yt-dlp"
}

prepare_ffmpeg() {
  local build archive_sha binary_sha archive="$WORK_DIR/ffmpeg.zip"
  case "$(uname -m)" in
    arm64)
      build=arm64/1795207104_9.1
      archive_sha=1f66e9a690a7f1c9e60b012379f8869c11818d1797f45b21dbb2f2564ba61ae1
      binary_sha=bc18dd239c4e699e080f0d92d3707004a160da54e12f8d4946e4145080143d40 ;;
    x86_64)
      build=amd64/1795212433_9.1
      archive_sha=35b3d82cccc2c1d644d49d15f5e57eb913a08ef68f798042c90eecec62c51f1e
      binary_sha=1d6e304464619a50c36dfc9a6a2f08bc124cef7f7901fa66158b9d5df1da9be2 ;;
    *) echo "Unsupported FFmpeg architecture" >&2; exit 1 ;;
  esac
  is_prepared "$BIN_DIR/ffmpeg" "$binary_sha" && return
  download "https://ffmpeg.martin-riedl.de/download/macos/$build/ffmpeg.zip" "$archive"
  verify_download "$archive" "$archive_sha"
  ditto -x -k "$archive" "$WORK_DIR/ffmpeg"
  local binary
  binary="$(find "$WORK_DIR/ffmpeg" -type f -name ffmpeg -print -quit)"
  verify_download "$binary" "$binary_sha"
  install -m 0755 "$binary" "$BIN_DIR/ffmpeg"
}

prepare_node() {
  local version="22.23.5" arch checksum binary_sha
  case "$(uname -m)" in
    arm64) arch=arm64; binary_sha=ff9365ccf73e95b7ac69867418124973addde63043650c0db96bd6a722c53cd8; checksum=e7131995759b61a0170b646010d2ad35a5d37b4cb0d471f3e8317eac6f742f3d ;;
    x86_64) arch=x64; binary_sha=25cc84c694014b6c97991915ce3916c331344d7f8f15f73544ae59c05b0778db; checksum=c53383238206b9ae4db23c5d8a63645e2e753bec8ab51a49cc81939aa64e9422 ;;
    *) echo "Unsupported Node.js architecture" >&2; exit 1 ;;
  esac
  if is_prepared "$BIN_DIR/node" "$binary_sha" && [[ -f "$LICENSE_DIR/node-LICENSE" ]]; then
    return
  fi
  local name="node-v$version-darwin-$arch"
  local archive="$WORK_DIR/node.tar.gz"
  download "https://nodejs.org/dist/v$version/$name.tar.gz" "$archive"
  [[ "$(sha256_of "$archive")" == "$checksum" ]] || { echo "Node.js checksum mismatch" >&2; exit 1; }
  tar -xzf "$archive" -C "$WORK_DIR" "$name/bin/node" "$name/LICENSE"
  verify_download "$WORK_DIR/$name/bin/node" "$binary_sha"
  install -m 0755 "$WORK_DIR/$name/bin/node" "$BIN_DIR/node"
  install -m 0644 "$WORK_DIR/$name/LICENSE" "$LICENSE_DIR/node-LICENSE"
}

prepare_ytdlp
prepare_ffmpeg
prepare_node

cat >"$LICENSE_DIR/runtime-tools-notice.txt" <<'NOTICE'
YouTubeJack bundles command-line runtime tools so users do not need Homebrew.

yt-dlp:
- Source: https://github.com/yt-dlp/yt-dlp
- Bundled from the official macOS release asset.
- The app can install newer yt-dlp releases into Application Support/YouTubeJack/bin.

Node.js:
- Node.js runs the JavaScript required by yt-dlp. Its license is in node-LICENSE.
- Source: https://nodejs.org/

FFmpeg:
- Source project: https://ffmpeg.org/
- macOS binary build provider used by the development packaging script:
  https://ffmpeg.martin-riedl.de/
- Current development build is a GPL-enabled FFmpeg build. Review and satisfy
  FFmpeg/GPL license obligations before public distribution.
NOTICE

echo "Runtime tools prepared in $BIN_DIR"
