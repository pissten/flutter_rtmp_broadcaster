
Pod::Spec.new do |s|

  s.name         = "LFLiveKit"
  s.version      = "2.6-rigatta"
  s.summary      = "LFLiveKit 2.6 with Rigatta RTMP/GPS streaming patches."
  s.homepage     = "https://github.com/LaiFengiOS/LFLiveKit"
  s.license      = { :type => "MIT", :file => "LICENSE" }
  s.author       = { "chenliming" => "chenliming777@qq.com" }
  s.platform     = :ios, "15.0"
  s.ios.deployment_target = "15.0"
  s.source       = { :path => "." }
  s.source_files  = "LFLiveKit/**/*.{h,m,mm,cpp,c}"
  s.public_header_files = ['LFLiveKit/*.h', 'LFLiveKit/objects/*.h', 'LFLiveKit/configuration/*.h']

  s.frameworks = "VideoToolbox", "AudioToolbox","AVFoundation","Foundation","UIKit"
  s.libraries = "c++", "z"

  s.requires_arc = true
end
