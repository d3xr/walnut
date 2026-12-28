#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
python3 scripts/guard.py
python3 scripts/legal.py --check
python3 scripts/check_localization.py
python3 scripts/check_project.py
python3 Integration/LoopKit/AdapterProject/generate.py
walnut_sim_id="${WALNUT_SIMULATOR_UDID:-$(xcrun simctl list devices available --json | python3 -c 'import json,sys; d=json.load(sys.stdin); print(next(x["udid"] for group in d["devices"].values() for x in group if "iPhone" in x["name"]))')}"
xcodebuild -project Integration/LoopKit/AdapterProject/WalnutLoopKitAdapter.xcodeproj \
  -scheme WalnutLoopKitAdapter -configuration Debug \
  -destination "platform=iOS Simulator,id=$walnut_sim_id" \
  -parallel-testing-enabled NO \
  -derivedDataPath build/WalnutAdapterDD -clonedSourcePackagesDirPath .work/walnut-adapter-packages \
  -onlyUsePackageVersionsFromResolvedFile -disableAutomaticPackageResolution \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- "$@" test
