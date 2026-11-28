# Homebrew cask, published from the aliir74/homebrew-tap repo:
#   brew install --cask aliir74/tap/shotprompt
# Each release fills in the version and sha256 (placeholders here), attaches the
# result as shotprompt.rb and pushes it to the tap (scripts/publish-cask.sh).
cask "shotprompt" do
  version "0.4.0"
  sha256 "REPLACE_WITH_DMG_SHA256"

  url "https://github.com/aliir74/shot-prompt/releases/download/v#{version}/ShotPrompt-#{version}.dmg"
  name "ShotPrompt"
  desc "Screenshot, type a prompt, send it to Claude Code, Codex, Cursor or ChatGPT"
  homepage "https://github.com/aliir74/shot-prompt"

  depends_on macos: :ventura

  app "ShotPrompt.app"

  uninstall quit:       "io.github.aliir74.shot-prompt",
            login_item: "ShotPrompt"

  caveats <<~EOS
    ShotPrompt is not notarized yet, so macOS blocks the first open.
    Allow it in System Settings > Privacy & Security > Open Anyway, or run:
      xattr -dr com.apple.quarantine /Applications/ShotPrompt.app
  EOS

  zap trash: [
    "~/Library/Caches/ShotPrompt",
    "~/Library/Preferences/io.github.aliir74.shot-prompt.plist",
  ]
end
