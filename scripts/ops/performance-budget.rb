#!/usr/bin/env ruby
# frozen_string_literal: true

# Size and shape budget for a built Transcripted.app, run by build.sh and
# build-beta.sh: app and Resources size caps, the bundled Parakeet model folder,
# the one release icon in Resources, and (when build.sh's launch smoke wrote a
# report) the launch-to-interactive time.

require "find"
require "json"
require "optparse"
require "pathname"

REPO_ROOT = Pathname.new(__dir__).join("../..").expand_path
EXPECTED_PARAKEET_MODEL_DIR = "parakeet-tdt-0.6b-v3"
EXPECTED_RESOURCE_ICONS = ["Transcripted.icns"].freeze
# Sized for two bundled models: the Nemotron 3 diarizer (~190 MB) and the
# ReDimNet2 voiceprint (15 MB). A distribution build measured 808 / 702 MiB.
MAX_APP_BYTES = 850 * 1024 * 1024
MAX_RESOURCES_BYTES = 740 * 1024 * 1024
# Launch-to-interactive ceiling (kernel process-start -> menu-bar UI ready).
# Callers pass --max-launch-interactive-ms tuned to the machine.
MAX_LAUNCH_TO_INTERACTIVE_MS = 1_500.0

options = {
  app_path: REPO_ROOT.join("build/Transcripted.app").to_s,
  max_app_bytes: MAX_APP_BYTES,
  max_resources_bytes: MAX_RESOURCES_BYTES,
  launch_ui_smoke_path: nil,
  max_launch_to_interactive_ms: MAX_LAUNCH_TO_INTERACTIVE_MS,
  allow_missing_parakeet_model: false
}

OptionParser.new do |parser|
  parser.on("--app PATH", "Path to Transcripted.app") { |path| options[:app_path] = path }
  parser.on("--max-app-mb MB", Integer, "Expanded app size budget") { |mb| options[:max_app_bytes] = mb * 1024 * 1024 }
  parser.on("--max-resources-mb MB", Integer, "Resources directory size budget") { |mb| options[:max_resources_bytes] = mb * 1024 * 1024 }
  parser.on("--launch-ui-smoke PATH", "Launch UI smoke report JSON for the launch-to-interactive budget") { |path| options[:launch_ui_smoke_path] = path }
  parser.on("--max-launch-interactive-ms MS", Float, "Launch-to-interactive budget in ms") { |ms| options[:max_launch_to_interactive_ms] = ms }
  parser.on("--allow-missing-parakeet-model", "Allow thin builds that download the Parakeet model after launch") { options[:allow_missing_parakeet_model] = true }
end.parse!

def directory_size(path)
  return File.size(path) if File.file?(path)
  return 0 unless File.exist?(path)

  total = 0
  Find.find(path) { |entry| total += File.size(entry) if File.file?(entry) }
  total
end

def mib(bytes)
  format("%.1f MiB", bytes.to_f / (1024 * 1024))
end

def fail_budget!(errors)
  return if errors.empty?

  # Flush the summary first so the reasons print below the measurements.
  $stdout.flush
  warn "Performance budget failed:"
  errors.each { |error| warn "- #{error}" }
  exit 1
end

app_path = Pathname.new(options[:app_path]).expand_path
fail_budget!(["Missing app bundle: #{app_path}"]) unless app_path.directory?

errors = []
resources_path = app_path.join("Contents/Resources")
parakeet_models_path = resources_path.join("parakeet-models")
app_size = directory_size(app_path.to_s)
resources_size = directory_size(resources_path.to_s)

errors << "Expanded app is #{mib(app_size)}, above #{mib(options[:max_app_bytes])}" if app_size > options[:max_app_bytes]
if resources_size > options[:max_resources_bytes]
  errors << "Resources are #{mib(resources_size)}, above #{mib(options[:max_resources_bytes])}"
end

model_dirs = if parakeet_models_path.directory?
  parakeet_models_path.children.select(&:directory?).map { |path| path.basename.to_s }.sort
else
  []
end
if options[:allow_missing_parakeet_model]
  unless model_dirs.empty? || model_dirs == [EXPECTED_PARAKEET_MODEL_DIR]
    errors << "Expected no Parakeet model directory or #{EXPECTED_PARAKEET_MODEL_DIR.inspect}, found #{model_dirs.inspect}"
  end
elsif model_dirs != [EXPECTED_PARAKEET_MODEL_DIR]
  errors << "Expected one Parakeet model directory #{EXPECTED_PARAKEET_MODEL_DIR.inspect}, found #{model_dirs.inspect}"
end

resource_icons = resources_path.children
  .select { |path| [".icns", ".png"].include?(path.extname.downcase) }
  .map { |path| path.basename.to_s }
  .sort
unless resource_icons == EXPECTED_RESOURCE_ICONS
  errors << "Expected release resource icons #{EXPECTED_RESOURCE_ICONS.inspect}, found #{resource_icons.inspect}"
end

launch_interactive_ms = nil
if options[:launch_ui_smoke_path]
  smoke_path = Pathname.new(options[:launch_ui_smoke_path]).expand_path
  if !smoke_path.file?
    errors << "Missing launch UI smoke report: #{smoke_path}"
  else
    begin
      value = JSON.parse(File.read(smoke_path))["launchToInteractiveMs"]
      launch_interactive_ms = begin
        Float(value)
      rescue TypeError, ArgumentError
        nil
      end
      budget = options[:max_launch_to_interactive_ms]
      if launch_interactive_ms.nil?
        errors << "Launch UI smoke report #{smoke_path} is missing launchToInteractiveMs"
      elsif launch_interactive_ms > budget
        errors << "Launch to interactive is #{format("%.1fms", launch_interactive_ms)}, above #{format("%.1fms", budget)}"
      end
    rescue JSON::ParserError => error
      errors << "Launch UI smoke report #{smoke_path} is not valid JSON: #{error.message}"
    end
  end
end

puts errors.empty? ? "Performance budget OK" : "Performance budget FAILED (#{errors.length} over budget)"
puts "Expanded app: #{mib(app_size)}"
puts "Resources: #{mib(resources_size)}"
puts "Parakeet model: #{model_dirs.first || "not bundled (runtime download)"}"
puts "Resource icons: #{resource_icons.join(", ")}"
if launch_interactive_ms
  puts "Launch to interactive: #{format("%.1fms", launch_interactive_ms)} " \
       "(budget #{format("%.1fms", options[:max_launch_to_interactive_ms])})"
end

fail_budget!(errors)
