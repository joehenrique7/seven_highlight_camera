#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint seven_highlight_camera.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'seven_highlight_camera'
  s.version          = '0.5.0'
  s.summary          = 'Buffer circular de video para highlights do Atleta do Volei.'
  s.description      = <<-DESC
Buffer circular de video para highlights do Atleta do Volei.
                       DESC
  s.homepage         = 'https://github.com/joehenrique7/seven_highlight_camera'
  s.license          = { :file => '../LICENSE' }
  s.author           = 'Atleta do Volei'
  s.source           = { :path => '.' }
  s.source_files = 'seven_highlight_camera/Sources/seven_highlight_camera/**/*'
  s.dependency 'Flutter'
  s.platform = :ios, '15.0'
  s.frameworks = 'AVFoundation', 'AVKit', 'VideoToolbox', 'CoreMedia', 'Photos', 'WatchConnectivity'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'

  # If your plugin requires a privacy manifest, for example if it uses any
  # required reason APIs, update the PrivacyInfo.xcprivacy file to describe your
  # plugin's privacy impact, and then uncomment this line. For more information,
  # see https://developer.apple.com/documentation/bundleresources/privacy_manifest_files
  # s.resource_bundles = {'seven_highlight_camera_privacy' => ['seven_highlight_camera/Sources/seven_highlight_camera/PrivacyInfo.xcprivacy']}
end
