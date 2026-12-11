cask "tiffin" do
  version "0.3.10"
  sha256 "cc77902b82408327c8ef777e32f7b6b24ff63445058b997321196785429e634f"

  url "https://github.com/helloashif/tiffin/releases/download/v#{version}/Tiffin-#{version}.dmg"
  name "Tiffin"
  desc "All-in-one local development environment"
  homepage "https://github.com/helloashif/tiffin"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :monterey

  app "Tiffin.app"
  binary "#{appdir}/Tiffin.app/Contents/MacOS/tiffin"

  uninstall quit:   "dev.tiffin.app",
            script: {
              executable:   "#{appdir}/Tiffin.app/Contents/MacOS/tiffin",
              args:         ["stop"],
              must_succeed: false,
            }

  zap trash: [
    "~/.tiffin",
    "~/Library/Application Support/Tiffin",
    "~/Library/Caches/Tiffin",
    "~/Library/LaunchAgents/dev.tiffin.app.plist",
    "~/Library/LaunchAgents/dev.tiffin.tiffind.plist",
    "~/Library/Logs/Tiffin",
  ]

  caveats <<~EOS
    Tiffin is not code-signed yet, so macOS blocks it until you run:
      xattr -dr com.apple.quarantine /Applications/Tiffin.app

    HTTPS and .test names need one password prompt:
      tiffin elevate

    Before uninstalling, undo that with:
      tiffin unelevate
  EOS
end
