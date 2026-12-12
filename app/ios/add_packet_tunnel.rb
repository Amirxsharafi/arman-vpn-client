require "xcodeproj"

project_path = File.join(__dir__, "Runner.xcodeproj")
project = Xcodeproj::Project.open(project_path)
runner = project.targets.find { |target| target.name == "Runner" }
raise "Runner target not found in #{project_path}" unless runner

target = project.targets.find { |item| item.name == "PacketTunnel" }
unless target
  target = project.new_target(:app_extension, "PacketTunnel", :ios, "15.0")
end

packet_group = project.main_group.find_subpath("PacketTunnel", true)
packet_group.set_path("PacketTunnel")
%w[PacketTunnelProvider.swift HevPacketFlowBridge.swift].each do |name|
  path = name
  file_ref = packet_group.files.find { |file| file.path == path }
  file_ref ||= packet_group.new_file(path)
  target.source_build_phase.add_file_reference(file_ref, true) unless
    target.source_build_phase.files_references.include?(file_ref)
end

["Frameworks/HevSocks5Tunnel.xcframework", "Frameworks/ArmanCore.xcframework"].each do |framework_path|
  framework_ref = project.frameworks_group.files.find { |file| file.path == framework_path }
  framework_ref ||= project.frameworks_group.new_file(framework_path)
  target.frameworks_build_phase.add_file_reference(framework_ref, true) unless
    target.frameworks_build_phase.files_references.include?(framework_ref)
end

target.build_configurations.each do |config|
  settings = config.build_settings
  settings["PRODUCT_NAME"] = "PacketTunnel"
  settings["PRODUCT_BUNDLE_IDENTIFIER"] = "com.armanvpn.client.PacketTunnel"
  settings["INFOPLIST_FILE"] = "PacketTunnel/Info.plist"
  settings["GENERATE_INFOPLIST_FILE"] = "NO"
  settings["CODE_SIGN_ENTITLEMENTS"] = "PacketTunnel/PacketTunnel.entitlements"
  settings["SWIFT_VERSION"] = "5.0"
  settings["IPHONEOS_DEPLOYMENT_TARGET"] = "15.0"
  settings["TARGETED_DEVICE_FAMILY"] = "1,2"
  settings["APPLICATION_EXTENSION_API_ONLY"] = "YES"
  settings["SKIP_INSTALL"] = "YES"
  settings["CODE_SIGNING_ALLOWED"] = "NO"
  settings["FRAMEWORK_SEARCH_PATHS"] = ["$(inherited)", "$(PROJECT_DIR)/Frameworks"]
end

runner.build_configurations.each do |config|
  config.build_settings["PRODUCT_BUNDLE_IDENTIFIER"] = "com.armanvpn.client"
  config.build_settings["CODE_SIGN_ENTITLEMENTS"] = "Runner/Runner.entitlements"
end

# Xcode 26's generated App Intents metadata phase creates a dependency cycle
# when Runner embeds a Network Extension: extension copy -> Thin Binary ->
# Runner Info.plist -> ExtractAppIntentsMetadata -> extension copy. The VPN
# app does not declare App Intents, so remove only that generated phase.
runner.build_phases.dup.each do |phase|
  next unless phase.is_a?(Xcodeproj::Project::Object::PBXShellScriptBuildPhase)

  script = phase.shell_script.to_s
  phase_name = phase.display_name.to_s
  if phase_name.match?(/Extract App Intents Metadata/i) ||
     script.match?(/extractAppIntentsMetadata|AppIntentsSSUTraining|ENABLE_APP_INTENTS_METADATA_GENERATION/i)
    runner.build_phases.delete(phase)
    project.objects.delete(phase)
    puts "Removed Xcode-generated phase: #{phase_name}"
  end
end

unless runner.dependencies.any? { |dependency| dependency.target == target }
  runner.add_dependency(target)
end
embed = runner.copy_files_build_phases.find { |phase| phase.name == "Embed App Extensions" }
unless embed
  embed = runner.new_copy_files_build_phase("Embed App Extensions")
  embed.dst_subfolder_spec = "13"
end
unless embed.files_references.include?(target.product_reference)
  build_file = embed.add_file_reference(target.product_reference, true)
  build_file.settings = { "ATTRIBUTES" => ["CodeSignOnCopy", "RemoveHeadersOnCopy"] }
end

project.save
puts "Added PacketTunnel extension target to #{project_path}"
