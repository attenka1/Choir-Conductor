#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
plutil -lint 'Choir Master.xcodeproj/project.pbxproj' AdMob-Info.plist 'Choir Master/PrivacyInfo.xcprivacy'
python3 Tests/LocalizationChecks/check.py
