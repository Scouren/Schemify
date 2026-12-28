# The 1.0.0 release for Homebrew (README, Install). `tools/owner/release` renders the next one.
class Schemify < Formula
  desc "Schematic capture for analog/mixed-signal IC design"
  homepage "https://github.com/Scouren/Schemify"
  version "1.0.0"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/Scouren/Schemify/releases/download/v1.0.0/schemify-v1.0.0-macos-aarch64.tar.gz"
      sha256 "e94ab5ab7daf5c77e3bec2ce3b951885f968b6681587b155761bfc0628d6fc0e"
    end
    on_intel do
      url "https://github.com/Scouren/Schemify/releases/download/v1.0.0/schemify-v1.0.0-macos-x86_64.tar.gz"
      sha256 "fd33902bec3a13684721a08598726c17ba498454f27bbc860ec5562070fce3b4"
    end
  end
  on_linux do
    on_intel do
      url "https://github.com/Scouren/Schemify/releases/download/v1.0.0/schemify-v1.0.0-linux-x86_64.tar.gz"
      sha256 "b4f279eaca2a1b8fbd40da369873c00765f9d11650b47b9b63a042c170efd280"
    end
  end

  def install
    bin.install "schemify", "schemify-gui"
  end

  def caveats
    <<~EOS
      Simulation runs an external simulator: ESpice (the default) from
      https://github.com/Scouren/ESpice, or ngspice (`brew install ngspice`).
    EOS
  end

  test do
    assert_match "schemify 1.0.0", shell_output("#{bin}/schemify --version")
  end
end
