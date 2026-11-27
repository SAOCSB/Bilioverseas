#!/bin/bash
# 「Bilioverseas 续签」: builds the tool and installs it for the user who runs this script.
#
#   ./install.sh               install, or update what is installed
#   ./install.sh --no-agent    the same, without setting up or starting the login job
#   ./install.sh --uninstall   stop the app, remove it and its login job (the data folder stays)
#
# What it puts where: the app in ~/Applications/BiliSigner.app, the login job in ~/Library/LaunchAgents, a link
# `bilisign` in ~/.local/bin if that folder exists, and the data in ~/Library/Application Support/BiliSigner.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The app's repository: this package sits in Tools/BiliSigner of it.
REPO="$(cd "$HERE/../.." && pwd)"

LABEL="io.github.bilioverseas.signer"
BUNDLE_ID="io.github.bilioverseas.signer"
APP_NAME="Bilioverseas 续签"
APP_VERSION="1.0"
# The hourly job of the shell script this tool replaces, and that script's folder.
RETIRED_LABEL="io.github.saocsb.bilioverseas-autosign"
OLD="$HOME/Developer/BiliOverseas-autosign"

APP="$HOME/Applications/BiliSigner.app"
EXE="$APP/Contents/MacOS/BiliSigner"
AGENTS="$HOME/Library/LaunchAgents"
DATA="${BILISIGNER_HOME:-$HOME/Library/Application Support/BiliSigner}"
DOMAIN="gui/$(id -u)"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

STAGE=""

say() { printf '%s\n' "$*"; }
die() { printf '%s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
用法：./install.sh [--no-agent | --uninstall]

  （不带参数）   安装或更新「$APP_NAME」
  --no-agent     不设置、也不启动"登录时启动"，其余照常
  --uninstall    退出并删除 App 和登录任务（数据文件夹保留）
EOF
}

# The release build of the package; prints the binary's path.
build_binary() {
  command -v swift >/dev/null 2>&1 || die "找不到 swift：先安装 Xcode，并打开一次。"
  local log="$STAGE/build.log"
  if ! swift build -c release --package-path "$HERE" >"$log" 2>&1; then
    cat "$log" >&2
    die "编译失败。"
  fi
  local folder
  folder="$(swift build -c release --package-path "$HERE" --show-bin-path)"
  [ -x "$folder/BiliSigner" ] || die "编译完了，但没有找到 $folder/BiliSigner。"
  printf '%s\n' "$folder/BiliSigner"
}

# The number of commits, else the date: something that grows from one build to the next.
build_number() {
  local count
  count="$(git -C "$REPO" rev-list --count HEAD 2>/dev/null || true)"
  if [ -n "$count" ]; then printf '%s\n' "$count"; else date +%Y%m%d.%H%M; fi
}

# The icon of the iOS app as the Mac app's. Whatever goes wrong here, the app is installed without an icon.
make_icon() {  # <Resources folder>
  local resources="$1" source="" png="" candidate width size iconset="$STAGE/AppIcon.iconset"
  source="$(find "$REPO/BiliOverseas" -type d -name 'AppIcon.appiconset' -print 2>/dev/null | head -n 1)"
  [ -n "$source" ] || return 1
  while IFS= read -r candidate; do
    width="$(sips -g pixelWidth "$candidate" 2>/dev/null | awk '/pixelWidth/ { print $2 }')"
    if [ "$width" = "1024" ]; then png="$candidate"; break; fi
  done < <(find "$source" -maxdepth 1 -type f -name '*.png' | sort)
  [ -n "$png" ] || return 1
  rm -rf "$iconset"
  mkdir -p "$iconset" || return 1
  for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$png" --out "$iconset/icon_${size}x${size}.png" >/dev/null 2>&1 || return 1
    sips -z "$((size * 2))" "$((size * 2))" "$png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null 2>&1 || return 1
  done
  iconutil -c icns "$iconset" -o "$resources/AppIcon.icns" >/dev/null 2>&1 || return 1
  [ -s "$resources/AppIcon.icns" ]
}

# Puts the app together around the binary and signs it ad hoc.
assemble_app() {  # <binary> <BiliSigner.app to make>
  local binary="$1" bundle="$2"
  local plist="$bundle/Contents/Info.plist"
  rm -rf "$bundle"
  mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
  cp "$binary" "$bundle/Contents/MacOS/BiliSigner"
  chmod 755 "$bundle/Contents/MacOS/BiliSigner"
  cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleDisplayName</key>
	<string>$APP_NAME</string>
	<key>CFBundleExecutable</key>
	<string>BiliSigner</string>
	<key>CFBundleIdentifier</key>
	<string>$BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>$APP_NAME</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$APP_VERSION</string>
	<key>CFBundleVersion</key>
	<string>$(build_number)</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
</dict>
</plist>
EOF
  plutil -lint "$plist" >/dev/null || die "写出来的 Info.plist 不对：$plist"
  if make_icon "$bundle/Contents/Resources" && plutil -insert CFBundleIconFile -string AppIcon "$plist" >/dev/null 2>&1; then
    :
  else
    rm -f "$bundle/Contents/Resources/AppIcon.icns"
    say "（没有做成图标，不影响使用。）"
  fi
  codesign --force --sign - --identifier "$BUNDLE_ID" "$bundle" >/dev/null 2>&1 || die "给 App 签名（ad hoc）失败。"
}

# Ends the copy launchd started and any copy started by hand, and waits until they are gone: a copy that starts
# while an older one is still there finds the data folder taken and leaves at once.
stop_app() {
  local running='/BiliSigner\.app/Contents/MacOS/BiliSigner( --agent)?$' tries=0
  launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
  pkill -TERM -U "$(id -u)" -f "$running" >/dev/null 2>&1 || true
  # The app first stops the pass it is in the middle of, which takes a few seconds.
  while pgrep -U "$(id -u)" -f "$running" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [ "$tries" -gt 40 ]; then
      pkill -KILL -U "$(id -u)" -f "$running" >/dev/null 2>&1 || true
      sleep 1
      break
    fi
    sleep 0.5
  done
}

# The assembled app takes the place of the installed one.
place_app() {  # <assembled BiliSigner.app>
  mkdir -p "$(dirname "$APP")"
  rm -rf "$APP"
  mv "$1" "$APP"
}

# The first plain assignment of a variable near the top of the retired script; an empty line when there is none.
old_setting() {  # <NAME>
  local found
  found="$(sed -n '1,120p' "$OLD/autosign.sh" 2>/dev/null \
    | sed -n -E "s/^[[:space:]]*(export[[:space:]]+|readonly[[:space:]]+)?$1=[\"']?([^\"'#[:space:]]*)[\"']?.*\$/\\2/p" || true)"
  printf '%s\n' "${found%%$'\n'*}"
}

# What the retired script left behind: its XcodeGen, its clone of the repository, its settings, its hourly job.
# Nothing here is worth stopping the installation for: what cannot be taken over is made anew later.
migrate_old() {
  [ -d "$OLD" ] || return 0
  say "发现旧的自动续签脚本（$OLD），沿用它的东西："
  # Each under another name until it is whole: half a copy must not pass for the real thing.
  if [ -x "$OLD/xcodegen/xcodegen" ] && [ ! -e "$DATA/xcodegen" ]; then
    rm -rf "$DATA/xcodegen.partial"
    if cp -R "$OLD/xcodegen" "$DATA/xcodegen.partial" && mv "$DATA/xcodegen.partial" "$DATA/xcodegen"; then
      say "  · XcodeGen"
    else
      rm -rf "$DATA/xcodegen.partial"
      say "  · XcodeGen 没有复制成，略过"
    fi
  fi
  if [ -d "$OLD/bilbil_ios/.git" ] && [ ! -e "$DATA/repo" ]; then
    rm -rf "$DATA/repo.partial"
    if cp -R "$OLD/bilbil_ios" "$DATA/repo.partial" && mv "$DATA/repo.partial" "$DATA/repo"; then
      say "  · 代码仓库"
    else
      rm -rf "$DATA/repo.partial"
      say "  · 代码仓库没有复制成，略过（会重新克隆）"
    fi
  fi
  if [ ! -e "$DATA/config.json" ] && [ -f "$OLD/autosign.sh" ]; then
    local pair name key value
    for pair in TEAM_ID:teamID BUNDLE_ID:bundleID DEVICE_UDID:deviceUDID; do
      name="${pair%%:*}"
      key="${pair##*:}"
      value="$(old_setting "$name")"
      [ -n "$value" ] || continue
      # The values stay out of the terminal.
      if "$EXE" config set "$key" "$value" >/dev/null 2>&1; then
        say "  · 设置 $key"
      else
        say "  · 旧脚本里的 $name 用不上，略过（之后可以用 bilisign config set $key … 设置）"
      fi
    done
  fi
  if [ -e "$AGENTS/$RETIRED_LABEL.plist" ] || launchctl print "$DOMAIN/$RETIRED_LABEL" >/dev/null 2>&1; then
    launchctl bootout "$DOMAIN/$RETIRED_LABEL" >/dev/null 2>&1 || true
    rm -f "$AGENTS/$RETIRED_LABEL.plist"
    say "  · 旧的每小时任务已停用并删除"
  fi
  say "  旧文件夹本身没有动，确认新工具好用之后可以删掉：$OLD"
}

check_xcodegen() {
  local place
  for place in "$DATA/xcodegen/xcodegen" /opt/homebrew/bin/xcodegen /usr/local/bin/xcodegen; do
    [ -x "$place" ] && return 0
  done
  say "注意：没有找到 XcodeGen，编译要用它。安装：brew install xcodegen"
  say "      （或者把 xcodegen 和它旁边的资源文件夹放到 $DATA/xcodegen/）"
}

# `bilisign` on the command line, where there is a folder for such links.
link_cli() {
  [ -d "$HOME/.local/bin" ] || return 0
  ln -sfn "$EXE" "$HOME/.local/bin/bilisign" || true
}

next_steps() {  # <1 when the login job was set up and the app started>
  local cli="$EXE"
  [ -L "$HOME/.local/bin/bilisign" ] && cli="bilisign"
  say ""
  say "装好了：$APP（「$APP_NAME」）"
  say ""
  say "接下来："
  if [ "$1" = "1" ]; then
    say "  1. 菜单栏右上角多了一个印章图标。第一次会问是否允许通知，点「允许」。"
  else
    say "  1. 打开 $APP，菜单栏右上角会出现一个印章图标。第一次会问是否允许通知，点「允许」。"
  fi
  say "  2. 点图标 →「安装到 iPhone」。这一步要向 Apple 申请签名，Mac 必须是解锁的（锁屏时做不了）；"
  say "     iPhone 要和 Mac 连同一个 Wi-Fi，或者插着数据线。"
  say "  3. 第一次装好后，在 iPhone 上打开 设置 → 通用 → VPN 与设备管理，信任开发者。"
  say "  之后的续签和更新都是自动的。"
  say ""
  say "命令行：$cli help"
  say "数据文件夹：$DATA"
}

uninstall() {
  stop_app
  rm -f "$AGENTS/$LABEL.plist"
  rm -rf "$APP"
  if [ -L "$HOME/.local/bin/bilisign" ] && [ "$(readlink "$HOME/.local/bin/bilisign")" = "$EXE" ]; then
    rm -f "$HOME/.local/bin/bilisign"
  fi
  say "已卸载「$APP_NAME」：App 和登录任务都删掉了。"
  say "数据文件夹还在（设置、代码仓库、编译结果、日志）：$DATA"
  say "不再需要的话，自己删掉它就行。"
}

install_all() {  # <1 to set up the login job>
  local with_agent="$1" binary started=0
  STAGE="$(mktemp -d "${TMPDIR:-/tmp}/bilisigner-install.XXXXXX")"
  trap 'rm -rf "$STAGE"' EXIT

  say "正在编译（第一次要一两分钟）…"
  binary="$(build_binary)"
  assemble_app "$binary" "$STAGE/BiliSigner.app"

  stop_app
  place_app "$STAGE/BiliSigner.app"
  # So that the system knows the app by its name and icon before it first asks to show notifications.
  if [ -x "$LSREGISTER" ]; then "$LSREGISTER" -f "$APP" >/dev/null 2>&1 || true; fi

  mkdir -p "$DATA"
  migrate_old
  check_xcodegen

  if [ "$with_agent" = "1" ]; then
    if "$EXE" agent install; then
      started=1
    else
      say "登录任务没有启动成功：可以自己打开 $APP，或稍后运行 $EXE agent install。"
    fi
  fi
  link_cli
  next_steps "$started"
}

main() {
  local mode=install with_agent=1 argument
  for argument in "$@"; do
    case "$argument" in
      --no-agent) with_agent=0 ;;
      --uninstall) mode=uninstall ;;
      -h | --help) usage; exit 0 ;;
      *) usage >&2; exit 2 ;;
    esac
  done
  [ "$(uname -s)" = "Darwin" ] || die "这个工具只能在 macOS 上用。"
  [ "$(id -u)" != "0" ] || die "不要用 sudo 运行：它装在当前用户自己的文件夹里。"
  if [ "$mode" = "uninstall" ]; then uninstall; else install_all "$with_agent"; fi
}

# Run, unless the file is being sourced (to try its pieces one by one).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
