cask "glance" do
  version "1.2.1"
  sha256 "4b31ef2321c47ed1f87f237c61a92bc2a7bf762af80a2a276cdc47aea22d5904"

  url "https://github.com/adikondepudi/glance/releases/download/v#{version}/Glance-#{version}.dmg"
  name "Glance"
  desc "Lightweight menu bar break reminder"
  homepage "https://github.com/adikondepudi/glance"

  # Once GitHub releases follow "vX.Y.Z" tags with a "Glance-X.Y.Z.dmg" asset,
  # this lets `brew livecheck` and `brew bump-cask-pr` find new versions automatically.
  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates false
  depends_on macos: :sonoma

  app "glance.app", target: "Glance.app"

  zap trash: [
    "~/Library/Preferences/com.glance.app.plist",
    "~/Library/Saved Application State/com.glance.app.savedState",
    "~/Library/HTTPStorages/com.glance.app",
  ]
end
