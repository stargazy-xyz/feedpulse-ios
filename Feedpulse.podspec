Pod::Spec.new do |s|
  s.name         = "Feedpulse"
  s.version      = "0.4.0"
  s.summary      = "Feedpulse iOS SDK（送信・項目定義・App Attest・該当箇所ピッカー）"
  s.homepage     = "https://github.com/stargazy-xyz/feedpulse-ios"
  s.license      = { :type => "MIT", :file => "LICENSE" }
  s.authors      = "lv-kit"
  s.source       = { :git => "https://github.com/stargazy-xyz/feedpulse-ios.git", :tag => s.version.to_s }
  s.platforms    = { :ios => "15.0" }
  s.swift_version = "6.0"
  s.frameworks   = "DeviceCheck", "Security", "CryptoKit"
  s.source_files = "Sources/Feedpulse/**/*.swift"
end
