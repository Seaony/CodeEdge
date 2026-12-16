# 发版配置，由私有发版中心 Seaony/mac-release-hub 的 scripts/mac-release 读取，由 Mac mini Runner 执行。
APP_NAME=CodeEdge
DMG_SETTINGS=scripts/dmg/dmg-settings.py
release_validate() { scripts/validate-release.sh "$1" "${2:-}"; }
