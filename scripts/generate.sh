#!/bin/bash
set -euo pipefail
if ! command -v xcodegen >/dev/null; then
  HOMEBREW_NO_AUTO_UPDATE=1 brew install xcodegen
fi
plutil -lint Resources/Info.plist
plutil -lint Resources/ProgressInfo.plist
if [[ "${WITH_WIDGET:-yes}" == no ]]; then
  # XcodeGen 相对 spec 寻址，临时文件必须与原始 spec 同目录。
  spec=".curator-main-only.yml"
  trap 'rm -f "$spec"' EXIT
  ruby -ryaml -e '
    project = YAML.load_file("project.yml")
    project.fetch("targets").delete("ProgressExtension")
    project.fetch("targets").fetch("PhotoCurator").delete("dependencies")
    File.write(ARGV.fetch(0), YAML.dump(project))
  ' "$spec"
  xcodegen generate --spec "$spec"
else
  xcodegen generate --spec project.yml
fi
xcodebuild -list -project PhotoCurator.xcodeproj
