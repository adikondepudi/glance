cask "glance" do
  version "1.3.0"
  sha256 "b825d0b7f2aae6044e0e743da870690f6f68a7be3bfe87fb4e5fe16adcff3061"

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

  auto_updates true
  depends_on macos: :sonoma

  app "glance.app", target: "Glance.app"

  zap trash: [
    "~/Library/Preferences/com.glance.app.plist",
    "~/Library/Saved Application State/com.glance.app.savedState",
    "~/Library/Caches/com.glance.app",
    "~/Library/HTTPStorages/com.glance.app",
  ]
end
