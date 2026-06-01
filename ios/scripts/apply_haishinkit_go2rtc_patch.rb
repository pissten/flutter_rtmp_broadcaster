#!/usr/bin/env ruby
# Patches HaishinKit SPM checkout for go2rtc onStatus (code-only) + Rigatta publish resume.
# Usage: ruby apply_haishinkit_go2rtc_patch.rb [path/to/HaishinKit.swift checkout]
require 'fileutils'

script_dir = File.dirname(__FILE__)
patches_dir = File.join(script_dir, '..', 'haishinkit_patches')

def find_checkout(explicit, script_dir)
  candidates = []
  candidates << File.join(script_dir, '..', 'rtmp_broadcaster', 'vendor', 'HaishinKit.swift')
  candidates << File.join(script_dir, '..', 'vendor', 'HaishinKit.swift')
  candidates << explicit if explicit && !explicit.empty?
  candidates << ENV['HAISHINKIT_CHECKOUT'] if ENV['HAISHINKIT_CHECKOUT']
  home = File.expand_path('~')
  candidates.concat(Dir.glob(File.join(home, 'Library/Developer/Xcode/DerivedData/**/SourcePackages/checkouts/HaishinKit.swift')))
  candidates.find { |p| File.directory?(File.join(p, 'RTMPHaishinKit')) }
end

checkout = find_checkout(ARGV[0], script_dir)
abort 'HaishinKit.swift checkout not found. Pass path or build once in Xcode so SPM fetches it.' unless checkout

rtmp_dir = File.join(checkout, 'RTMPHaishinKit', 'Sources', 'RTMP')
status_dest = File.join(rtmp_dir, 'RTMPStatus.swift')
status_src = File.join(patches_dir, 'RTMPStatus.swift')
abort "Missing patch: #{status_src}" unless File.exist?(status_src)

FileUtils.cp(status_src, status_dest)
puts "Rigatta HaishinKit: patched #{status_dest}"

stream_path = File.join(rtmp_dir, 'RTMPStream.swift')
vendor_stream = File.join(script_dir, '..', 'rtmp_broadcaster', 'vendor', 'HaishinKit.swift', 'RTMPHaishinKit', 'Sources', 'RTMP', 'RTMPStream.swift')
if File.exist?(vendor_stream) && File.expand_path(vendor_stream) != File.expand_path(stream_path)
  FileUtils.cp(vendor_stream, stream_path)
  puts "Rigatta HaishinKit: synced RTMPStream.swift from vendor"
elsif File.exist?(vendor_stream)
  puts 'Rigatta HaishinKit: RTMPStream.swift already at vendor path (in-repo patch)'
else
  puts 'Rigatta HaishinKit: vendor RTMPStream.swift missing — apply Rigatta patches manually to checkout'
end
